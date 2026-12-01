#include "capsomnia_core.hpp"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <errno.h>
#include <fcntl.h>
#include <fstream>
#include <iomanip>
#include <poll.h>
#include <pwd.h>
#include <sstream>
#include <stdexcept>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <unordered_map>

namespace capsomnia {

namespace fs = std::filesystem;

double monotonic_now() {
    using namespace std::chrono;
    return duration<double>(steady_clock::now().time_since_epoch()).count();
}

double wall_now() {
    using namespace std::chrono;
    return duration<double>(system_clock::now().time_since_epoch()).count();
}

int clamp_auto_off_minutes(int minutes) {
    if (minutes < 0) return 0;
    if (minutes > kMaxCustomMinutes) return kMaxCustomMinutes;
    return minutes;
}

nlohmann::json default_prefs() {
    return nlohmann::json{
        {"dedicated_caps_lock_mode", true},
        {"show_menu_bar_icon", true},
        {"keep_display_awake", true},
        {"lock_on_lid_open", false},
        {"power_save_on_lid_close", true},
        {"keep_hotspot_alive", false},
        {"ignore_external_caps_lock_off_while_lid_closed", false},
        {"auto_off_minutes", 0},
        {"language", "auto"},
        {"launch_at_login", true},
        {"shortcut", kDefaultShortcut},
        {"did_complete_initial_setup", false},
    };
}

std::string resolve_cli_key_alias(const std::string& key) {
    static const std::unordered_map<std::string, std::string> kAliases = {
        {"dedicated-caps-lock-mode", "dedicated_caps_lock_mode"},
        {"dedicated_caps_lock_mode", "dedicated_caps_lock_mode"},
        {"prevent-all-caps", "dedicated_caps_lock_mode"},
        {"show-menu-bar-icon", "show_menu_bar_icon"},
        {"show_menu_bar_icon", "show_menu_bar_icon"},
        {"keep-display-awake", "keep_display_awake"},
        {"keep_display_awake", "keep_display_awake"},
        {"lock-on-lid-open", "lock_on_lid_open"},
        {"lock_on_lid_open", "lock_on_lid_open"},
        {"power-save-on-lid-close", "power_save_on_lid_close"},
        {"power_save_on_lid_close", "power_save_on_lid_close"},
        {"keep-hotspot-alive", "keep_hotspot_alive"},
        {"keep_hotspot_alive", "keep_hotspot_alive"},
        {"ignore-external-caps-lock-off-while-lid-closed", "ignore_external_caps_lock_off_while_lid_closed"},
        {"ignore_external_caps_lock_off_while_lid_closed", "ignore_external_caps_lock_off_while_lid_closed"},
        {"auto-off-minutes", "auto_off_minutes"},
        {"auto_off_minutes", "auto_off_minutes"},
        {"language", "language"},
        {"launch-at-login", "launch_at_login"},
        {"launch_at_login", "launch_at_login"},
        {"shortcut", "shortcut"},
        {"did-complete-initial-setup", "did_complete_initial_setup"},
        {"did_complete_initial_setup", "did_complete_initial_setup"},
    };
    auto it = kAliases.find(key);
    return it != kAliases.end() ? it->second : key;
}

static bool json_truthy(const nlohmann::json& v) {
    if (v.is_boolean()) return v.get<bool>();
    if (v.is_number_integer()) return v.get<int64_t>() != 0;
    if (v.is_number_float()) return v.get<double>() != 0.0;
    if (v.is_string()) return !v.get<std::string>().empty();
    if (v.is_null()) return false;
    return !v.empty();
}

nlohmann::json normalize_prefs(const nlohmann::json& raw) {
    nlohmann::json merged = default_prefs();
    if (raw.is_object()) {
        for (auto it = raw.begin(); it != raw.end(); ++it) {
            std::string key = resolve_cli_key_alias(it.key());
            if (merged.contains(key)) {
                merged[key] = it.value();
            }
        }
    }
    const char* bool_keys[] = {
        "dedicated_caps_lock_mode",
        "show_menu_bar_icon",
        "keep_display_awake",
        "lock_on_lid_open",
        "power_save_on_lid_close",
        "keep_hotspot_alive",
        "ignore_external_caps_lock_off_while_lid_closed",
        "launch_at_login",
        "did_complete_initial_setup",
    };
    for (const char* k : bool_keys) {
        merged[k] = json_truthy(merged[k]);
    }
    int mins = 0;
    try {
        if (merged["auto_off_minutes"].is_number_integer()) {
            mins = clamp_auto_off_minutes(merged["auto_off_minutes"].get<int>());
        } else if (merged["auto_off_minutes"].is_number_float()) {
            mins = clamp_auto_off_minutes(static_cast<int>(merged["auto_off_minutes"].get<double>()));
        } else if (merged["auto_off_minutes"].is_string()) {
            mins = clamp_auto_off_minutes(std::stoi(merged["auto_off_minutes"].get<std::string>()));
        }
    } catch (...) {
        mins = 0;
    }
    merged["auto_off_minutes"] = mins;

    std::string lang = merged["language"].is_string() ? merged["language"].get<std::string>() : "auto";
    if (lang != "auto" && lang != "ja" && lang != "en") {
        lang = "auto";
    }
    merged["language"] = lang;

    std::string sc;
    if (merged["shortcut"].is_string()) {
        sc = merged["shortcut"].get<std::string>();
    }
    if (sc.empty()) {
        sc = kDefaultShortcut;
    }
    merged["shortcut"] = sc;
    return merged;
}

static std::string to_lower_ascii(std::string s) {
    for (char& c : s) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return s;
}

static std::string trim_ascii(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && std::isspace(static_cast<unsigned char>(s[a]))) ++a;
    size_t b = s.size();
    while (b > a && std::isspace(static_cast<unsigned char>(s[b - 1]))) --b;
    return s.substr(a, b - a);
}

std::string resolve_language(const std::string& pref_lang, const std::optional<std::string>& env_lang) {
    if (pref_lang == "ja" || pref_lang == "en") {
        return pref_lang;
    }
    std::string probe;
    if (env_lang.has_value() && !env_lang->empty()) {
        probe = *env_lang;
    } else if (const char* lc = std::getenv("LC_ALL"); lc && *lc) {
        probe = lc;
    } else if (const char* lg = std::getenv("LANG"); lg && *lg) {
        probe = lg;
    } else {
        probe = "ja";
    }
    probe = to_lower_ascii(probe);
    return probe.rfind("ja", 0) == 0 ? "ja" : "en";
}

bool parse_bool_str(const std::string& value) {
    std::string low = to_lower_ascii(trim_ascii(value));
    if (low == "1" || low == "true" || low == "yes" || low == "on") return true;
    if (low == "0" || low == "false" || low == "no" || low == "off") return false;
    throw std::invalid_argument("invalid boolean: '" + value + "'");
}

int parse_duration_seconds(const std::string& spec) {
    std::string text = trim_ascii(spec);
    if (text.empty()) {
        throw std::invalid_argument("empty duration");
    }
    bool all_digits = true;
    for (char c : text) {
        if (!std::isdigit(static_cast<unsigned char>(c))) {
            all_digits = false;
            break;
        }
    }
    long long secs = 0;
    if (all_digits) {
        try {
            secs = std::stoll(text);
        } catch (...) {
            throw std::invalid_argument("invalid duration: '" + spec + "'");
        }
    } else {
        size_t pos = 0;
        while (pos < text.size()) {
            size_t num_start = pos;
            while (pos < text.size() && std::isdigit(static_cast<unsigned char>(text[pos]))) {
                ++pos;
            }
            if (pos == num_start) {
                throw std::invalid_argument("invalid duration: '" + spec + "'");
            }
            long long num = 0;
            try {
                num = std::stoll(text.substr(num_start, pos - num_start));
            } catch (...) {
                throw std::invalid_argument("invalid duration: '" + spec + "'");
            }
            while (pos < text.size() && std::isspace(static_cast<unsigned char>(text[pos]))) {
                ++pos;
            }
            if (pos >= text.size()) {
                throw std::invalid_argument("invalid duration: '" + spec + "'");
            }
            char u = static_cast<char>(std::tolower(static_cast<unsigned char>(text[pos])));
            ++pos;
            if (u == 's') {
                secs += num;
            } else if (u == 'm') {
                secs += num * 60;
            } else if (u == 'h') {
                secs += num * 3600;
            } else {
                throw std::invalid_argument("invalid duration: '" + spec + "'");
            }
        }
    }
    if (secs < 1 || secs > static_cast<long long>(kMaxCustomMinutes) * 60) {
        throw std::invalid_argument("duration must be between 1s and 24h: '" + spec + "'");
    }
    return static_cast<int>(secs);
}

std::string format_countdown(double remaining_sec) {
    int total = std::max(0, static_cast<int>(remaining_sec));
    int hours = total / 3600;
    int minutes = (total % 3600) / 60;
    int seconds = total % 60;
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d", hours, minutes, seconds);
    return buf;
}

std::string format_compact_duration(int minutes) {
    if (minutes <= 0) return "∞";
    int hours = minutes / 60;
    int mins = minutes % 60;
    if (hours == 0) return std::to_string(mins) + "m";
    if (mins == 0) return std::to_string(hours) + "h";
    return std::to_string(hours) + "h " + std::to_string(mins) + "m";
}

void AutoOffTimerState::set_saved_default(int minutes) {
    saved_default_minutes = clamp_auto_off_minutes(minutes);
}

void AutoOffTimerState::start_for_awake_on(double now) {
    if (saved_default_minutes > 0) {
        active_duration_seconds = saved_default_minutes * 60;
        is_one_shot = false;
        deadline_monotonic = now + static_cast<double>(*active_duration_seconds);
    } else {
        clear();
    }
}

void AutoOffTimerState::set_one_shot(int seconds, double now) {
    if (seconds < 1 || seconds > kMaxCustomMinutes * 60) {
        throw std::invalid_argument("seconds out of range");
    }
    active_duration_seconds = seconds;
    is_one_shot = true;
    deadline_monotonic = now + static_cast<double>(seconds);
}

void AutoOffTimerState::apply_saved_default_while_on(int minutes, double now) {
    set_saved_default(minutes);
    if (is_one_shot) return;
    if (saved_default_minutes <= 0) {
        clear();
    } else {
        active_duration_seconds = saved_default_minutes * 60;
        deadline_monotonic = now + static_cast<double>(*active_duration_seconds);
    }
}

bool AutoOffTimerState::restart(double now) {
    if (!active_duration_seconds.has_value() || *active_duration_seconds <= 0) {
        return false;
    }
    deadline_monotonic = now + static_cast<double>(*active_duration_seconds);
    return true;
}

void AutoOffTimerState::cancel() { clear(); }

void AutoOffTimerState::clear() {
    active_duration_seconds.reset();
    is_one_shot = false;
    deadline_monotonic.reset();
}

std::optional<double> AutoOffTimerState::remaining_seconds(double now) const {
    if (!deadline_monotonic.has_value()) return std::nullopt;
    return std::max(0.0, *deadline_monotonic - now);
}

bool AutoOffTimerState::is_expired(double now) const {
    return deadline_monotonic.has_value() && now >= *deadline_monotonic;
}

nlohmann::json AutoOffTimerState::status_dict(bool awake_on, double now) const {
    auto rem = awake_on ? remaining_seconds(now) : std::nullopt;
    nlohmann::json j;
    j["active"] = (awake_on && deadline_monotonic.has_value());
    j["saved_default_minutes"] = saved_default_minutes;
    j["one_shot"] = (awake_on && is_one_shot);
    if (awake_on && active_duration_seconds.has_value()) {
        j["duration_seconds"] = *active_duration_seconds;
    } else {
        j["duration_seconds"] = nullptr;
    }
    if (rem.has_value()) {
        j["remaining_seconds"] = static_cast<int>(*rem);
        j["remaining_formatted"] = format_countdown(*rem);
    } else {
        j["remaining_seconds"] = nullptr;
        j["remaining_formatted"] = nullptr;
    }
    return j;
}

bool should_reassert_on_external_off(
    bool preference_enabled,
    bool sleep_prevention_active,
    bool recent_user_action,
    bool auto_off_in_progress,
    std::optional<bool> clamshell_closed
) {
    return preference_enabled && sleep_prevention_active && !recent_user_action && !auto_off_in_progress &&
           clamshell_closed.has_value() && *clamshell_closed;
}

bool LidOpenLockTracker::needs_lock_check(bool eligible, std::optional<bool> clamshell_closed) const {
    return eligible && last_closed_.has_value() && *last_closed_ && clamshell_closed.has_value() &&
           !*clamshell_closed;
}

std::optional<std::string> LidOpenLockTracker::update(
    bool eligible,
    std::optional<bool> clamshell_closed,
    std::optional<bool> is_locked,
    double now
) {
    if (!eligible || !clamshell_closed.has_value()) {
        last_closed_.reset();
        return std::nullopt;
    }
    bool opened = last_closed_.has_value() && *last_closed_ && !*clamshell_closed;
    last_closed_ = clamshell_closed;
    if (!opened) {
        return std::nullopt;
    }
    if (is_locked.has_value() && *is_locked) {
        last_event = LidOpenLockEvent{now, "already_locked"};
        return std::nullopt;
    }
    if (!is_locked.has_value()) {
        last_event = LidOpenLockEvent{now, "state_unavailable"};
        return std::nullopt;
    }
    last_event = LidOpenLockEvent{now, "locked"};
    return std::string("lock");
}

bool is_mobile_hotspot_route(const std::optional<std::string>& gateway, const std::optional<std::string>& src_ip) {
    if (!gateway.has_value() || gateway->empty() || !src_ip.has_value() || src_ip->empty()) {
        return false;
    }
    const std::string& gw = *gateway;
    const std::string& ip = *src_ip;
    bool gw_match = (gw == "172.20.10.1" || gw == "192.168.43.1" || gw == "192.168.137.1");
    if (!gw_match) return false;
    return ip.rfind("172.20.10.", 0) == 0 || ip.rfind("192.168.43.", 0) == 0 || ip.rfind("192.168.137.", 0) == 0;
}

std::tuple<std::optional<std::string>, std::optional<std::string>, std::optional<std::string>>
parse_default_route_json(const std::string& raw_json) {
    try {
        auto data = nlohmann::json::parse(raw_json);
        if (!data.is_array() || data.empty()) return {};
        const nlohmann::json* best = nullptr;
        int best_metric = 0;
        for (const auto& item : data) {
            if (!item.is_object()) continue;
            int m = item.value("metric", 0);
            if (!best || m < best_metric) {
                best = &item;
                best_metric = m;
            }
        }
        if (!best) return {};
        std::optional<std::string> dev, gw, src;
        if (best->contains("dev") && (*best)["dev"].is_string()) dev = (*best)["dev"].get<std::string>();
        if (best->contains("gateway") && (*best)["gateway"].is_string()) gw = (*best)["gateway"].get<std::string>();
        if (best->contains("prefsrc") && (*best)["prefsrc"].is_string()) src = (*best)["prefsrc"].get<std::string>();
        return {dev, gw, src};
    } catch (...) {
        return {};
    }
}

std::optional<bool> parse_lid_state_text(const std::string& text) {
    std::string low = to_lower_ascii(text);
    if (low.find("closed") != std::string::npos) return true;
    if (low.find("open") != std::string::npos) return false;
    return std::nullopt;
}

static fs::path home_dir() {
    if (const char* h = std::getenv("HOME"); h && *h) return fs::path(h);
    if (struct passwd* pw = getpwuid(getuid()); pw && pw->pw_dir) return fs::path(pw->pw_dir);
    return fs::path("/tmp");
}

fs::path xdg_config_path() {
    const char* env = std::getenv("XDG_CONFIG_HOME");
    fs::path base = (env && *env) ? fs::path(env) : (home_dir() / ".config");
    return base / "capsomnia" / "settings.json";
}

fs::path xdg_state_dir() {
    const char* env = std::getenv("XDG_STATE_HOME");
    fs::path base = (env && *env) ? fs::path(env) : (home_dir() / ".local" / "state");
    return base / "capsomnia";
}

fs::path runtime_dir() {
    const char* env = std::getenv("XDG_RUNTIME_DIR");
    fs::path base = (env && *env) ? fs::path(env) : fs::path("/run/user/" + std::to_string(getuid()));
    return base / "capsomnia";
}

std::optional<std::string> read_text_file(const fs::path& path) {
    std::ifstream ifs(path);
    if (!ifs) return std::nullopt;
    std::ostringstream ss;
    ss << ifs.rdbuf();
    return ss.str();
}

bool write_text_file(const fs::path& path, const std::string& content) {
    std::ofstream ofs(path, std::ios::binary | std::ios::trunc);
    if (!ofs) return false;
    ofs.write(content.data(), static_cast<std::streamsize>(content.size()));
    return ofs.good();
}

nlohmann::json load_prefs(const std::optional<fs::path>& path) {
    fs::path target = path.value_or(xdg_config_path());
    auto raw_text = read_text_file(target);
    if (!raw_text.has_value()) return default_prefs();
    try {
        return normalize_prefs(nlohmann::json::parse(*raw_text));
    } catch (...) {
        return default_prefs();
    }
}

nlohmann::json save_prefs(const nlohmann::json& prefs, const std::optional<fs::path>& path) {
    fs::path target = path.value_or(xdg_config_path());
    nlohmann::json normalized = normalize_prefs(prefs);
    std::error_code ec;
    fs::create_directories(target.parent_path(), ec);
    fs::path tmp = target;
    tmp += ".tmp";
    write_text_file(tmp, normalized.dump(2) + "\n");
    chmod(tmp.c_str(), 0600);
    fs::rename(tmp, target, ec);
    return normalized;
}

std::string tr(const std::string& lang, const std::string& key) {
    static const std::unordered_map<std::string, std::string> kJa = {
        {"app_name", "画面常時オン (Capsomnia)"},
        {"subtitle_on", "画面常時オン・蓋閉じ処理継続中（自動減光・ロック・スリープを抑止）"},
        {"subtitle_off", "通常のスリープ・自動消灯動作"},
        {"subtitle_err", "スリープ抑止の検証に失敗しました（再試行中）"},
        {"btn_turn_on", "ON にする"},
        {"btn_turn_off", "OFF にする"},
        {"sec_daily", "日常のコントロール"},
        {"keep_display_awake", "蓋閉じ中も画面セッションを維持（最小輝度 / Computer Use）"},
        {"keep_display_awake_desc", "蓋を閉じた後も内蔵画面の輝度を最小に下げてセッションを維持します（OFF 時は蓋閉じ中のみ消灯し処理は継続）。"},
        {"lock_on_lid_open", "蓋を開けたら画面をロック"},
        {"lock_on_lid_open_desc", "画面常時オンの間、蓋が開いたことを検出すると hyprlock で画面をロックします。"},
        {"power_save_on_lid_close", "蓋閉じ中は自動で省電力モード"},
        {"power_save_on_lid_close_desc", "蓋を閉じている間だけ power-save を自動で有効化し、蓋を開けるか OFF にすると通常モードへ戻します。"},
        {"auto_off_timer", "自動オフタイマー"},
        {"auto_off_timer_desc", "満了すると画面常時オンをオフにし、蓋が閉じていればスリープします。"},
        {"timer_off", "無制限 (∞)"},
        {"timer_custom", "カスタム"},
        {"timer_restart", "リセット"},
        {"timer_remaining", "残り時間"},
        {"sec_advanced", "詳細設定"},
        {"show_menubar", "バーにステータスを表示"},
        {"prevent_all_caps", "Caps Lock でオン/オフ（大文字固定を防ぐ）"},
        {"prevent_all_caps_desc", "オンの間、Caps Lock キーを大文字ロックせず画面常時オンの物理スイッチ兼ランプとして使います（Shift での大文字入力は維持）。"},
        {"shortcut_label", "切り替えショートカット"},
        {"ignore_external_off", "蓋閉じ中の外部 Caps Lock オフを無視"},
        {"keep_hotspot", "テザリング時に接続を維持"},
        {"keep_hotspot_desc", "モバイル共有ゲートウェイへ1分ごとに疎通確認を送りアイドル切断を防ぎます。"},
        {"language", "言語"},
        {"show_welcome", "ウェルカムガイドを表示…"},
        {"lid_open", "蓋: 開"},
        {"lid_closed", "蓋: 閉"},
        {"lid_unknown", "蓋: 不明"},
        {"welcome_title", "画面常時オン (Capsomnia) へようこそ"},
        {"welcome_body", "バーのボタン・Caps Lock キー・ショートカットから「画面常時オン」を切り替えられます。\nオンの間は自動減光・ロック・消灯を抑止し、蓋を閉じても AI エージェントや SSH・ビルドを継続できます。"},
        {"welcome_start", "始める"},
        {"custom_hours", "時間"},
        {"custom_minutes", "分"},
        {"custom_apply", "適用"},
    };
    static const std::unordered_map<std::string, std::string> kEn = {
        {"app_name", "Keep Screen On (Capsomnia)"},
        {"subtitle_on", "Keep Screen On active (keeps display & closed-lid tasks running)"},
        {"subtitle_off", "Normal idle & sleep behavior"},
        {"subtitle_err", "Sleep prevention verification failed (retrying)"},
        {"btn_turn_on", "Turn ON"},
        {"btn_turn_off", "Turn OFF"},
        {"sec_daily", "Day-to-day Controls"},
        {"keep_display_awake", "Keep display session alive while lid closed (min backlight)"},
        {"keep_display_awake_desc", "Dims built-in backlight to minimum while lid is closed; if off, blanks built-in display on lid close while keeping tasks running."},
        {"lock_on_lid_open", "Lock when lid opens"},
        {"lock_on_lid_open_desc", "Locks the screen with hyprlock after detecting a closed-to-open lid transition while active."},
        {"power_save_on_lid_close", "Auto power-save while lid closed"},
        {"power_save_on_lid_close_desc", "Automatically enables power-save while the lid is closed and restores normal mode when opened or turned off."},
        {"auto_off_timer", "Auto-off timer"},
        {"auto_off_timer_desc", "When expired, turns Keep Screen On off and sleeps immediately if the lid is closed."},
        {"timer_off", "Off (∞)"},
        {"timer_custom", "Custom"},
        {"timer_restart", "Restart"},
        {"timer_remaining", "Remaining"},
        {"sec_advanced", "Advanced Settings"},
        {"show_menubar", "Show indicator in bar"},
        {"prevent_all_caps", "Toggle with Caps Lock (prevent all-caps)"},
        {"prevent_all_caps_desc", "Uses Caps Lock LED & key purely as a keep-awake switch without locking uppercase input (Shift still works)."},
        {"shortcut_label", "Toggle shortcut"},
        {"ignore_external_off", "Ignore external Caps Lock off while lid closed"},
        {"keep_hotspot", "Keep hotspot connected"},
        {"keep_hotspot_desc", "Sends a tiny local gateway probe once per minute on recognized mobile hotspots."},
        {"language", "Language"},
        {"show_welcome", "Show Welcome Guide…"},
        {"lid_open", "Lid: Open"},
        {"lid_closed", "Lid: Closed"},
        {"lid_unknown", "Lid: Unknown"},
        {"welcome_title", "Welcome to Keep Screen On (Capsomnia)"},
        {"welcome_body", "Toggle Keep Screen On from the top bar, Caps Lock, or your shortcut.\nWhile active, idle dim/lock/DPMS-off are inhibited and tasks continue running even with the lid closed."},
        {"welcome_start", "Get Started"},
        {"custom_hours", "Hours"},
        {"custom_minutes", "Minutes"},
        {"custom_apply", "Apply"},
    };
    std::string resolved = resolve_language(lang);
    const auto& table = (resolved == "ja") ? kJa : kEn;
    auto it = table.find(key);
    return it != table.end() ? it->second : key;
}

nlohmann::json ok_response(const nlohmann::json& result) {
    return nlohmann::json{{"ok", true}, {"result", result}};
}

nlohmann::json err_response(const std::string& message) {
    return nlohmann::json{{"ok", false}, {"error", message}};
}

CommandResult run_command(
    const std::vector<std::string>& argv,
    const std::optional<std::string>& stdin_data,
    int timeout_ms
) {
    CommandResult res;
    if (argv.empty()) return res;

    int in_pipe[2] = {-1, -1};
    int out_pipe[2] = {-1, -1};
    int err_pipe[2] = {-1, -1};
    if (stdin_data.has_value() && pipe(in_pipe) != 0) return res;
    if (pipe(out_pipe) != 0) {
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        return res;
    }
    if (pipe(err_pipe) != 0) {
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        close(out_pipe[0]); close(out_pipe[1]);
        return res;
    }

    pid_t pid = fork();
    if (pid < 0) {
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        return res;
    }
    if (pid == 0) {
        if (stdin_data.has_value()) {
            dup2(in_pipe[0], STDIN_FILENO);
            close(in_pipe[0]); close(in_pipe[1]);
        } else {
            int devnull = open("/dev/null", O_RDONLY);
            if (devnull >= 0) {
                dup2(devnull, STDIN_FILENO);
                close(devnull);
            }
        }
        dup2(out_pipe[1], STDOUT_FILENO);
        dup2(err_pipe[1], STDERR_FILENO);
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);

        std::vector<char*> cargv;
        cargv.reserve(argv.size() + 1);
        for (const auto& a : argv) cargv.push_back(const_cast<char*>(a.c_str()));
        cargv.push_back(nullptr);
        execvp(cargv[0], cargv.data());
        _exit(127);
    }

    res.started = true;
    close(out_pipe[1]);
    close(err_pipe[1]);
    if (stdin_data.has_value()) {
        close(in_pipe[0]);
        const char* p = stdin_data->data();
        size_t rem = stdin_data->size();
        while (rem > 0) {
            ssize_t n = write(in_pipe[1], p, rem);
            if (n <= 0) break;
            p += n;
            rem -= static_cast<size_t>(n);
        }
        close(in_pipe[1]);
    }

    fcntl(out_pipe[0], F_SETFL, O_NONBLOCK);
    fcntl(err_pipe[0], F_SETFL, O_NONBLOCK);

    bool out_open = true;
    bool err_open = true;
    double deadline = timeout_ms > 0 ? (monotonic_now() + timeout_ms / 1000.0) : 0.0;
    bool timed_out = false;

    while (out_open || err_open) {
        int wait_ms = 200;
        if (timeout_ms > 0) {
            double rem = (deadline - monotonic_now()) * 1000.0;
            if (rem <= 0) {
                timed_out = true;
                break;
            }
            wait_ms = std::min(wait_ms, static_cast<int>(rem) + 1);
        }
        struct pollfd pfds[2];
        int nfds = 0;
        int out_idx = -1, err_idx = -1;
        if (out_open) {
            out_idx = nfds;
            pfds[nfds++] = {out_pipe[0], POLLIN, 0};
        }
        if (err_open) {
            err_idx = nfds;
            pfds[nfds++] = {err_pipe[0], POLLIN, 0};
        }
        int pr = poll(pfds, nfds, wait_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        char buf[4096];
        if (out_idx >= 0 && (pfds[out_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(out_pipe[0], buf, sizeof(buf));
            if (n > 0) res.stdout_str.append(buf, static_cast<size_t>(n));
            else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) out_open = false;
        }
        if (err_idx >= 0 && (pfds[err_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(err_pipe[0], buf, sizeof(buf));
            if (n > 0) res.stderr_str.append(buf, static_cast<size_t>(n));
            else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) err_open = false;
        }
    }
    close(out_pipe[0]);
    close(err_pipe[0]);

    if (timed_out) {
        kill(pid, SIGKILL);
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (!timed_out && WIFEXITED(status)) {
        res.exit_code = WEXITSTATUS(status);
    } else {
        res.exit_code = -1;
    }
    return res;
}

bool spawn_detached(const std::vector<std::string>& argv) {
    if (argv.empty()) return false;
    pid_t pid = fork();
    if (pid < 0) return false;
    if (pid == 0) {
        setsid();
        pid_t pid2 = fork();
        if (pid2 != 0) _exit(0);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        std::vector<char*> cargv;
        cargv.reserve(argv.size() + 1);
        for (const auto& a : argv) cargv.push_back(const_cast<char*>(a.c_str()));
        cargv.push_back(nullptr);
        execvp(cargv[0], cargv.data());
        _exit(127);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return true;
}

std::string control_socket_path() {
    return (runtime_dir() / "control.sock").string();
}

bool ensure_daemon_running() {
    std::string sock_path = control_socket_path();
    std::error_code ec;
    if (fs::exists(sock_path, ec)) return true;
    run_command({"systemctl", "--user", "start", "capsomniad.service"}, std::nullopt, 5000);
    for (int i = 0; i < 25; ++i) {
        if (fs::exists(sock_path, ec)) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    return fs::exists(sock_path, ec);
}

nlohmann::json send_control(const std::vector<std::string>& args, bool auto_start) {
    std::string sock_path = control_socket_path();
    std::error_code ec;
    if (auto_start && !fs::exists(sock_path, ec)) {
        ensure_daemon_running();
    }
    nlohmann::json req = {{"version", 1}, {"arguments", args}};
    std::string payload = req.dump() + "\n";
    std::string last_err = "daemon unavailable";

    for (int attempt = 0; attempt < 3; ++attempt) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) {
            last_err = std::strerror(errno);
            continue;
        }
        struct timeval tv;
        tv.tv_sec = 8;
        tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

        struct sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);

        if (connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0) {
            last_err = std::strerror(errno);
            close(fd);
            if (attempt < 2 && auto_start) {
                ensure_daemon_running();
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
                continue;
            }
            return err_response(last_err);
        }

        const char* p = payload.data();
        size_t rem = payload.size();
        bool write_ok = true;
        while (rem > 0) {
            ssize_t n = send(fd, p, rem, MSG_NOSIGNAL);
            if (n <= 0) {
                last_err = std::strerror(errno);
                write_ok = false;
                break;
            }
            p += n;
            rem -= static_cast<size_t>(n);
        }
        if (!write_ok) {
            close(fd);
            if (attempt < 2 && auto_start) {
                ensure_daemon_running();
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
                continue;
            }
            return err_response(last_err);
        }

        std::string buf;
        char chunk[4096];
        while (buf.find('\n') == std::string::npos && buf.size() < 65536) {
            ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
            if (n <= 0) break;
            buf.append(chunk, static_cast<size_t>(n));
        }
        close(fd);

        if (buf.empty()) {
            return err_response("empty response from daemon");
        }
        auto nl = buf.find('\n');
        std::string line = (nl != std::string::npos) ? buf.substr(0, nl) : buf;
        try {
            return nlohmann::json::parse(line);
        } catch (const std::exception& e) {
            return err_response(std::string("invalid response: ") + e.what());
        }
    }
    return err_response(last_err);
}

} // namespace capsomnia
