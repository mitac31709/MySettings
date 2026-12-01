#include "capsomniad.hpp"
#include "capsomnia_helperd.hpp"

#include <gio/gunixfdlist.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <errno.h>
#include <fstream>
#include <glob.h>
#include <poll.h>
#include <sstream>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <unordered_map>

namespace capsomnia {

namespace fs = std::filesystem;

static void dlog(const std::string& msg) {
    std::fprintf(stdout, "capsomniad: %s\n", msg.c_str());
    std::fflush(stdout);
}

static std::string trim_str(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && std::isspace(static_cast<unsigned char>(s[a]))) ++a;
    size_t b = s.size();
    while (b > a && std::isspace(static_cast<unsigned char>(s[b - 1]))) --b;
    return s.substr(a, b - a);
}

static std::string to_lower_str(std::string s) {
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

std::string normalize_hyprland_shortcut(const std::string& shortcut) {
    static const std::unordered_map<std::string, std::string> kModAliases = {
        {"mod4", "SUPER"}, {"super", "SUPER"}, {"win", "SUPER"}, {"meta", "SUPER"}, {"logo", "SUPER"},
        {"mod1", "ALT"}, {"alt", "ALT"},
        {"control", "CTRL"}, {"ctrl", "CTRL"},
        {"shift", "SHIFT"},
    };
    std::vector<std::string> parts;
    std::stringstream ss(shortcut);
    std::string tok;
    while (std::getline(ss, tok, '+')) {
        tok = trim_str(tok);
        if (!tok.empty()) parts.push_back(tok);
    }
    if (parts.empty()) return "";
    std::vector<std::string> out;
    out.reserve(parts.size());
    for (size_t i = 0; i < parts.size(); ++i) {
        std::string low = to_lower_str(parts[i]);
        auto it = kModAliases.find(low);
        if (i + 1 < parts.size() && it != kModAliases.end()) {
            out.push_back(it->second);
        } else if (parts[i].size() == 1 && std::isalpha(static_cast<unsigned char>(parts[i][0]))) {
            out.push_back(std::string(1, static_cast<char>(std::toupper(static_cast<unsigned char>(parts[i][0])))));
        } else {
            out.push_back(parts[i]);
        }
    }
    std::string joined;
    for (size_t i = 0; i < out.size(); ++i) {
        if (i > 0) joined += " + ";
        joined += out[i];
    }
    return joined;
}

static bool is_socket_file(const fs::path& p) {
    struct stat st{};
    return stat(p.c_str(), &st) == 0 && S_ISSOCK(st.st_mode);
}

std::optional<std::string> find_hyprland_instance() {
    const char* rt_env = std::getenv("XDG_RUNTIME_DIR");
    std::string rt = (rt_env && *rt_env) ? rt_env : ("/run/user/" + std::to_string(getuid()));
    if (const char* sig = std::getenv("HYPRLAND_INSTANCE_SIGNATURE"); sig && *sig) {
        fs::path p = fs::path(rt) / "hypr" / sig / ".socket.sock";
        if (is_socket_file(p)) return std::string(sig);
    }
    glob_t g{};
    std::string pat = rt + "/hypr/*/.socket.sock";
    if (glob(pat.c_str(), 0, nullptr, &g) == 0) {
        std::vector<std::string> matches;
        for (size_t i = 0; i < g.gl_pathc; ++i) matches.emplace_back(g.gl_pathv[i]);
        globfree(&g);
        std::sort(matches.begin(), matches.end());
        for (const auto& m : matches) {
            fs::path p(m);
            if (is_socket_file(p)) return p.parent_path().filename().string();
        }
    }
    return std::nullopt;
}

std::vector<std::string> build_hyprctl_argv(const std::string& instance, const std::vector<std::string>& args) {
    std::vector<std::string> argv = {"hyprctl", "-i", instance};
    argv.insert(argv.end(), args.begin(), args.end());
    return argv;
}

std::pair<bool, std::string> run_hyprctl(const std::vector<std::string>& args, int timeout_ms) {
    auto inst = find_hyprland_instance();
    if (!inst.has_value()) return {false, "hyprland instance unavailable"};
    auto res = run_command(build_hyprctl_argv(*inst, args), std::nullopt, timeout_ms);
    std::string out = trim_str(res.stdout_str);
    std::string err = trim_str(res.stderr_str);
    if (res.exit_code == 0) return {true, out};
    if (!err.empty()) return {false, err};
    if (!out.empty()) return {false, out};
    return {false, "hyprctl exited with code " + std::to_string(res.exit_code)};
}

static bool hypr_output_looks_error(const std::string& out) {
    if (out.empty() || out == "ok") return false;
    std::string low = to_lower_str(out);
    return low.find("error") != std::string::npos || low.find("expected") != std::string::npos;
}

std::pair<bool, std::string> run_hypr_eval(const std::string& lua_code, int timeout_ms) {
    auto [ok, out] = run_hyprctl({"eval", lua_code}, timeout_ms);
    if (!ok) return {false, out};
    if (hypr_output_looks_error(out)) return {false, out};
    return {true, out};
}

std::string build_dpms_lua(const std::string& out_name, const std::string& state) {
    return "hl.dsp.dpms({ action = " + nlohmann::json(state).dump() +
           ", monitor = " + nlohmann::json(out_name).dump() + " })";
}

std::pair<bool, std::string> set_output_dpms(const std::string& out_name, const std::string& state) {
    auto [ok, out] = run_hyprctl({"dispatch", build_dpms_lua(out_name, state)});
    if (!ok) return {false, out};
    if (hypr_output_looks_error(out)) return {false, out};
    return {true, out};
}

std::optional<std::string> get_builtin_output_name() {
    auto [ok, out] = run_hyprctl({"-j", "monitors", "all"});
    if (!ok || out.empty()) return std::nullopt;
    try {
        auto arr = nlohmann::json::parse(out);
        if (!arr.is_array()) return std::nullopt;
        for (const auto& item : arr) {
            if (!item.is_object()) continue;
            std::string name = item.value("name", "");
            if (name.rfind("eDP", 0) == 0 || name.rfind("LVDS", 0) == 0 || name.rfind("DSI", 0) == 0) {
                return name;
            }
        }
    } catch (...) {}
    return std::nullopt;
}

std::optional<bool> read_lid_closed() {
    glob_t g{};
    if (glob("/proc/acpi/button/lid/*/state", 0, nullptr, &g) != 0) return std::nullopt;
    std::vector<std::string> paths;
    for (size_t i = 0; i < g.gl_pathc; ++i) paths.emplace_back(g.gl_pathv[i]);
    globfree(&g);
    std::sort(paths.begin(), paths.end());
    for (const auto& p : paths) {
        auto txt = read_text_file(p);
        if (!txt.has_value()) continue;
        auto parsed = parse_lid_state_text(*txt);
        if (parsed.has_value()) return parsed;
    }
    return std::nullopt;
}

std::optional<bool> is_hyprlock_running() {
    auto r1 = run_command({"pgrep", "-x", "hyprlock"}, std::nullopt, 2000);
    if (!r1.started) return std::nullopt;
    if (r1.exit_code == 0) return true;
    auto r2 = run_command({"pgrep", "-x", ".hyprlock-wrapped"}, std::nullopt, 2000);
    if (!r2.started) return std::nullopt;
    return r2.exit_code == 0;
}

std::optional<BacklightInfo> read_backlight_info() {
    auto r = run_command({"brightnessctl", "-m", "-c", "backlight", "info"}, std::nullopt, 2000);
    if (r.exit_code != 0) return std::nullopt;
    std::string first_line;
    std::istringstream iss(r.stdout_str);
    if (!std::getline(iss, first_line)) return std::nullopt;
    std::vector<std::string> parts;
    std::stringstream ss(trim_str(first_line));
    std::string tok;
    while (std::getline(ss, tok, ',')) parts.push_back(tok);
    if (parts.size() < 5) return std::nullopt;
    try {
        return BacklightInfo{parts[0], std::stoi(parts[2]), std::stoi(parts[4])};
    } catch (...) {
        return std::nullopt;
    }
}

bool set_backlight_raw(const std::string& device, int raw) {
    auto r = run_command(
        {"brightnessctl", "-q", "-d", device, "set", std::to_string(std::max(0, raw))},
        std::nullopt,
        2000
    );
    return r.exit_code == 0;
}

static CapsomniaDaemon* g_daemon_instance = nullptr;

static gboolean daemon_on_signal_idle(gpointer data) {
    auto* d = static_cast<CapsomniaDaemon*>(data);
    if (d) d->shutdown();
    return G_SOURCE_REMOVE;
}

static void daemon_sig_handler(int) {
    if (g_daemon_instance) {
        g_idle_add(daemon_on_signal_idle, g_daemon_instance);
    }
}

CapsomniaDaemon::CapsomniaDaemon() {
    const char* hs = std::getenv("CAPS_HELPER_SOCKET");
    helper_socket = (hs && *hs) ? hs : kDefaultHelperSocketPath;
    rt_dir = runtime_dir();
    state_dir = xdg_state_dir();
    config_path = xdg_config_path();
    control_socket_path_file = rt_dir / "control.sock";
    waybar_json_path = rt_dir / "waybar.json";
    keep_display_marker = rt_dir / "keep-display-awake";
    brightness_backup_path = state_dir / "saved-brightness.json";

    prefs = load_prefs(config_path);
    timer.set_saved_default(prefs.value("auto_off_minutes", 0));
}

CapsomniaDaemon::~CapsomniaDaemon() {
    release_inhibitor();
    if (bus_) {
        g_object_unref(bus_);
        bus_ = nullptr;
    }
    if (loop_) {
        g_main_loop_unref(loop_);
        loop_ = nullptr;
    }
}

bool CapsomniaDaemon::ensure_bus() {
    if (bus_ != nullptr) return true;
    GError* err = nullptr;
    bus_ = g_bus_get_sync(G_BUS_TYPE_SYSTEM, nullptr, &err);
    if (!bus_) {
        if (err) {
            last_error_msg = std::string("system bus unavailable: ") + err->message;
            g_error_free(err);
        }
        return false;
    }
    return true;
}

nlohmann::json CapsomniaDaemon::helper_call(const nlohmann::json& payload, double timeout_sec) {
    if (test_helper_call) return test_helper_call(payload, timeout_sec);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return err_response(std::strerror(errno));
    struct timeval tv;
    tv.tv_sec = static_cast<time_t>(timeout_sec);
    tv.tv_usec = static_cast<suseconds_t>((timeout_sec - static_cast<double>(tv.tv_sec)) * 1e6);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::strncpy(addr.sun_path, helper_socket.c_str(), sizeof(addr.sun_path) - 1);
    if (connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0) {
        std::string err = std::strerror(errno);
        close(fd);
        return err_response(err);
    }
    std::string raw = payload.dump() + "\n";
    if (send(fd, raw.data(), raw.size(), MSG_NOSIGNAL) != static_cast<ssize_t>(raw.size())) {
        std::string err = std::strerror(errno);
        close(fd);
        return err_response(err);
    }
    std::string buf;
    char chunk[4096];
    while (buf.find('\n') == std::string::npos && buf.size() < 65536) {
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) break;
        buf.append(chunk, static_cast<size_t>(n));
    }
    close(fd);
    if (buf.empty()) return err_response("empty helper response");
    auto nl = buf.find('\n');
    std::string line = (nl != std::string::npos) ? buf.substr(0, nl) : buf;
    try {
        return nlohmann::json::parse(line);
    } catch (const std::exception& e) {
        return err_response(e.what());
    }
}

bool CapsomniaDaemon::acquire_inhibitor() {
    if (inhibit_fd.has_value()) return true;
    if (test_acquire_inhibitor_fd) {
        auto fd = test_acquire_inhibitor_fd();
        if (fd.has_value()) {
            inhibit_fd = *fd;
            return true;
        }
        return false;
    }
    if (!ensure_bus()) return false;
    GError* err = nullptr;
    GUnixFDList* fd_list = nullptr;
    GVariant* params = g_variant_new(
        "(ssss)",
        "handle-lid-switch:sleep:idle",
        "Capsomnia",
        "Caps Lock keep-awake switch is ON",
        "block"
    );
    GVariant* res = g_dbus_connection_call_with_unix_fd_list_sync(
        bus_,
        "org.freedesktop.login1",
        "/org/freedesktop/login1",
        "org.freedesktop.login1.Manager",
        "Inhibit",
        params,
        G_VARIANT_TYPE("(h)"),
        G_DBUS_CALL_FLAGS_NONE,
        3000,
        nullptr,
        &fd_list,
        nullptr,
        &err
    );
    if (!res) {
        last_error_msg = std::string("logind Inhibit failed: ") + (err ? err->message : "unknown");
        if (err) g_error_free(err);
        dlog(*last_error_msg);
        return false;
    }
    gint32 idx = -1;
    g_variant_get(res, "(h)", &idx);
    g_variant_unref(res);

    if (!fd_list) {
        last_error_msg = "logind Inhibit returned no FD list";
        dlog(*last_error_msg);
        return false;
    }
    gint n_fds = 0;
    gint* fds = g_unix_fd_list_steal_fds(fd_list, &n_fds);
    g_object_unref(fd_list);

    if (idx < 0 || idx >= n_fds) {
        for (gint i = 0; i < n_fds; ++i) close(fds[i]);
        g_free(fds);
        last_error_msg = "invalid FD index in stolen FD list";
        dlog(*last_error_msg);
        return false;
    }
    inhibit_fd = fds[idx];
    for (gint i = 0; i < n_fds; ++i) {
        if (i != idx) close(fds[i]);
    }
    g_free(fds);
    return true;
}

bool CapsomniaDaemon::release_inhibitor() {
    if (inhibit_fd.has_value()) {
        close(*inhibit_fd);
        inhibit_fd.reset();
    }
    return true;
}

bool CapsomniaDaemon::verify_inhibitor_present() {
    if (!ensure_bus()) return false;
    GError* err = nullptr;
    GVariant* res = g_dbus_connection_call_sync(
        bus_,
        "org.freedesktop.login1",
        "/org/freedesktop/login1",
        "org.freedesktop.login1.Manager",
        "ListInhibitors",
        nullptr,
        G_VARIANT_TYPE("(a(ssssuu))"),
        G_DBUS_CALL_FLAGS_NONE,
        3000,
        nullptr,
        &err
    );
    if (!res) {
        last_error_msg = std::string("ListInhibitors failed: ") + (err ? err->message : "unknown");
        if (err) g_error_free(err);
        return false;
    }
    bool found = false;
    GVariantIter* iter = nullptr;
    g_variant_get(res, "(a(ssssuu))", &iter);
    const gchar *what = nullptr, *who = nullptr, *why = nullptr, *mode = nullptr;
    guint32 uid = 0, pid = 0;
    guint32 my_pid = static_cast<guint32>(getpid());
    while (g_variant_iter_loop(iter, "(&s&s&s&suu)", &what, &who, &why, &mode, &uid, &pid)) {
        if (std::strcmp(who, "Capsomnia") == 0 && std::strcmp(mode, "block") == 0 && pid == my_pid) {
            std::string ws(what);
            if (ws.find("handle-lid-switch") != std::string::npos && ws.find("sleep") != std::string::npos) {
                found = true;
                break;
            }
        }
    }
    g_variant_iter_free(iter);
    g_variant_unref(res);
    return found;
}

bool CapsomniaDaemon::is_sleep_preparing() {
    if (test_is_sleep_preparing) return test_is_sleep_preparing();
    if (!ensure_bus()) return false;
    GError* err = nullptr;
    GVariant* res = g_dbus_connection_call_sync(
        bus_,
        "org.freedesktop.login1",
        "/org/freedesktop/login1",
        "org.freedesktop.DBus.Properties",
        "Get",
        g_variant_new("(ss)", "org.freedesktop.login1.Manager", "PreparingForSleep"),
        G_VARIANT_TYPE("(v)"),
        G_DBUS_CALL_FLAGS_NONE,
        1000,
        nullptr,
        &err
    );
    if (!res) {
        if (err) g_error_free(err);
        return false;
    }
    GVariant* inner = nullptr;
    g_variant_get(res, "(v)", &inner);
    bool val = inner && g_variant_is_of_type(inner, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(inner);
    if (inner) g_variant_unref(inner);
    g_variant_unref(res);
    return val;
}

bool CapsomniaDaemon::request_system_sleep(const std::string& reason) {
    if (is_sleep_preparing()) {
        dlog("skipping " + reason + " suspend request (logind suspend already in progress)");
        return true;
    }
    auto res = helper_call({{"cmd", "suspend"}}, 5.0);
    return res.value("ok", false);
}

bool CapsomniaDaemon::request_system_sleep_if_closed() {
    auto lid = test_read_lid_closed ? test_read_lid_closed() : read_lid_closed();
    if (!lid.has_value() || !*lid) {
        dlog("skipping immediate sleep (lid not closed)");
        return false;
    }
    return request_system_sleep("auto_off_timer");
}

void CapsomniaDaemon::sync_hypr_xkb() {
    bool dedicated = prefs.value("dedicated_caps_lock_mode", true);
    if (applied_xkb_dedicated.has_value() && *applied_xkb_dedicated == dedicated) return;
    if (!find_hyprland_instance().has_value()) return;
    std::string opt = dedicated ? "caps:none" : "";
    auto [ok, err] = run_hypr_eval("hl.config({ input = { kb_options = " + nlohmann::json(opt).dump() + " } })");
    if (ok) {
        applied_xkb_dedicated = dedicated;
    } else {
        dlog("hyprland kb_options update failed: " + err);
    }
}

void CapsomniaDaemon::sync_hypr_shortcut() {
    std::string desired = normalize_hyprland_shortcut(prefs.value("shortcut", ""));
    if (applied_shortcut.has_value() && *applied_shortcut == desired) return;
    if (!find_hyprland_instance().has_value()) return;
    if (applied_shortcut.has_value() && !applied_shortcut->empty()) {
        run_hypr_eval("hl.unbind(" + nlohmann::json(*applied_shortcut).dump() + ")");
    }
    if (!desired.empty()) {
        auto [ok, err] = run_hypr_eval(
            "hl.bind(" + nlohmann::json(desired).dump() +
            ", hl.dsp.exec_cmd(\"cpsm toggle --no-sleep\"), { locked = true, dont_inhibit = true })"
        );
        if (ok) {
            applied_shortcut = desired;
        } else {
            dlog("hyprland shortcut bind failed (" + desired + "): " + err);
        }
    } else {
        applied_shortcut = "";
    }
}

void CapsomniaDaemon::save_brightness_backup(const std::string& device, int raw) {
    std::error_code ec;
    fs::create_directories(state_dir, ec);
    fs::path tmp = brightness_backup_path;
    tmp += ".tmp";
    write_text_file(tmp, nlohmann::json{{"device", device}, {"raw", raw}}.dump() + "\n");
    fs::rename(tmp, brightness_backup_path, ec);
}

void CapsomniaDaemon::restore_saved_brightness(const std::string& reason) {
    std::error_code ec;
    if (!fs::exists(brightness_backup_path, ec)) {
        dimmed_device.reset();
        return;
    }
    auto txt = read_text_file(brightness_backup_path);
    if (txt.has_value()) {
        try {
            auto data = nlohmann::json::parse(*txt);
            std::string dev = data.value("device", "");
            int raw = data.at("raw").get<int>();
            if (!dev.empty()) {
                if (set_backlight_raw(dev, raw)) {
                    dlog("restored brightness=" + std::to_string(raw) + " on " + dev + " (" + reason + ")");
                } else {
                    dlog("failed to restore brightness on " + dev + " (" + reason + ")");
                }
            }
        } catch (const std::exception& e) {
            dlog("brightness backup read failed (" + reason + "): " + e.what());
        }
    }
    fs::remove(brightness_backup_path, ec);
    dimmed_device.reset();
}

void CapsomniaDaemon::sync_keep_display_marker() {
    std::error_code ec;
    if (awake_on) {
        if (!fs::exists(keep_display_marker, ec)) {
            fs::create_directories(rt_dir, ec);
            std::ofstream ofs(keep_display_marker, std::ios::app);
        }
    } else if (fs::exists(keep_display_marker, ec)) {
        fs::remove(keep_display_marker, ec);
    }
}

void CapsomniaDaemon::sync_display_for_lid(std::optional<bool> lid_closed, std::optional<double> now_override) {
    sync_keep_display_marker();
    bool keep_disp = prefs.value("keep_display_awake", true);
    double cur = now_override.value_or(monotonic_now());

    auto get_builtin = [&]() -> std::optional<std::string> {
        return test_get_builtin_output_name ? test_get_builtin_output_name() : get_builtin_output_name();
    };
    auto set_dpms = [&](const std::string& out_name, const std::string& st) -> std::pair<bool, std::string> {
        return test_set_output_dpms ? test_set_output_dpms(out_name, st) : set_output_dpms(out_name, st);
    };

    if (!awake_on) {
        next_dpms_retry_at = 0.0;
        restore_saved_brightness("awake_off");
        if (did_power_off_builtin_display && lid_closed.has_value() && !*lid_closed) {
            if (auto out_name = get_builtin(); out_name.has_value()) {
                set_dpms(*out_name, "on");
            }
            did_power_off_builtin_display = false;
        }
        return;
    }

    std::error_code ec;
    if (keep_disp) {
        next_dpms_retry_at = 0.0;
        if (did_power_off_builtin_display) {
            if (auto out_name = get_builtin(); out_name.has_value()) {
                set_dpms(*out_name, "on");
            }
            did_power_off_builtin_display = false;
        }
        if (lid_closed.has_value() && *lid_closed) {
            if (!fs::exists(brightness_backup_path, ec)) {
                if (auto info = read_backlight_info(); info.has_value()) {
                    int min_raw = info->max_raw >= 1 ? 1 : 0;
                    save_brightness_backup(info->device, info->raw);
                    if (info->raw > min_raw) {
                        set_backlight_raw(info->device, min_raw);
                    }
                    dimmed_device = info->device;
                }
            }
        } else if (lid_closed.has_value() && !*lid_closed) {
            restore_saved_brightness("lid_open");
        }
    } else {
        restore_saved_brightness("keep_display_awake_off");
        if (lid_closed.has_value() && *lid_closed) {
            if (!did_power_off_builtin_display && cur >= next_dpms_retry_at) {
                if (auto out_name = get_builtin(); out_name.has_value()) {
                    auto [ok, err] = set_dpms(*out_name, "off");
                    if (ok) {
                        did_power_off_builtin_display = true;
                        next_dpms_retry_at = 0.0;
                    } else {
                        dlog("DPMS off failed on " + *out_name + ": " + err);
                        next_dpms_retry_at = cur + kDpmsRetryCooldownSec;
                    }
                } else {
                    next_dpms_retry_at = cur + kDpmsRetryCooldownSec;
                }
            }
        } else if (lid_closed.has_value() && !*lid_closed) {
            next_dpms_retry_at = 0.0;
            if (did_power_off_builtin_display) {
                if (auto out_name = get_builtin(); out_name.has_value()) {
                    set_dpms(*out_name, "on");
                }
                did_power_off_builtin_display = false;
            }
        }
    }
}

static bool invoke_power_save_cmd(bool enable) {
    const char* env_bin = std::getenv("CAPS_POWER_SAVE_CMD");
    std::string bin = (env_bin && *env_bin) ? std::string(env_bin) : std::string("power-save");
    std::vector<std::string> argv = enable
        ? std::vector<std::string>{bin, "on", "--reason=lid-closed", "--no-notify"}
        : std::vector<std::string>{bin, "off", "--reason=lid-open", "--no-notify"};
    auto res = run_command(argv, std::nullopt, 5000);
    if (res.exit_code != 0) {
        dlog(
            std::string("power-save ") + (enable ? "on" : "off") + " failed (exit=" +
            std::to_string(res.exit_code) + "): " + trim_str(res.stderr_str)
        );
        return false;
    }
    return true;
}

void CapsomniaDaemon::sync_power_save_for_lid(std::optional<bool> lid_closed, std::optional<double> now_override) {
    bool want = awake_on &&
        prefs.value("power_save_on_lid_close", true) &&
        lid_closed.has_value() &&
        *lid_closed;
    double cur = now_override.value_or(monotonic_now());

    auto apply = [&](bool enable) -> bool {
        return test_set_power_save ? test_set_power_save(enable) : invoke_power_save_cmd(enable);
    };

    if (want) {
        if (!did_enable_power_save && cur >= next_power_save_retry_at) {
            if (apply(true)) {
                did_enable_power_save = true;
                next_power_save_retry_at = 0.0;
                dlog("lid closed while active -> enabled power-save");
            } else {
                next_power_save_retry_at = cur + kPowerSaveRetryCooldownSec;
            }
        }
    } else {
        next_power_save_retry_at = 0.0;
        if (did_enable_power_save) {
            apply(false);
            did_enable_power_save = false;
            dlog("lid opened or keep-awake off -> restored power-save");
        }
    }
}

bool CapsomniaDaemon::apply_awake_state(bool target_on, const std::string& reason, bool is_user_action) {
    std::lock_guard<std::recursive_mutex> guard(lock_);
    double now = monotonic_now();
    if (is_user_action) {
        user_action_bypass_until = now + kUserBypassExternalGuardSec;
    }

    bool was_on = awake_on;
    awake_on = target_on;

    if (target_on && !was_on) {
        timer.start_for_awake_on(now);
    } else if (!target_on) {
        timer.clear();
    }

    if (target_on) {
        bool inh_ok = acquire_inhibitor();
        bool present = inh_ok ? verify_inhibitor_present() : false;
        confirmed_sleep_inhibited = present;
    } else {
        release_inhibitor();
        confirmed_sleep_inhibited = verify_inhibitor_present();
    }

    bool dedicated = prefs.value("dedicated_caps_lock_mode", true);
    sync_hypr_xkb();
    auto h_res = helper_call({
        {"cmd", "set_mode"},
        {"dedicated", dedicated},
        {"led_on", target_on},
    });
    if (h_res.value("ok", false) && !dedicated && is_user_action) {
        h_res = helper_call({{"cmd", "set_led"}, {"on", target_on}, {"use_shift", true}});
    }

    helper_connected = h_res.value("ok", false);
    if (!helper_connected) {
        last_error_msg = h_res.value("error", std::string("helper unavailable"));
        status_error = true;
        next_helper_retry_at = now + kHelperRetryIntervalSec;
    } else if (target_on && !confirmed_sleep_inhibited) {
        status_error = true;
        next_helper_retry_at = now + kHelperRetryIntervalSec;
    } else if (!target_on && confirmed_sleep_inhibited) {
        status_error = true;
        last_error_msg = "inhibitor still present after release";
        next_helper_retry_at = now + kHelperRetryIntervalSec;
    } else {
        status_error = false;
        last_error_msg.reset();
    }

    next_verify_at = now + kSleepVerifyIntervalSec;
    auto lid_closed = test_read_lid_closed ? test_read_lid_closed() : read_lid_closed();
    sync_display_for_lid(lid_closed);
    sync_power_save_for_lid(lid_closed, now);
    write_waybar_status(lid_closed, true);
    dlog(
        "apply_awake_state target=" + std::string(target_on ? "True" : "False") +
        " reason=" + reason + " error=" + std::string(status_error ? "True" : "False")
    );
    return !status_error;
}

void CapsomniaDaemon::write_waybar_status(std::optional<bool> lid_closed, bool force_signal) {
    std::error_code ec;
    fs::create_directories(rt_dir, ec);
    double now = monotonic_now();
    std::string lang = resolve_language(prefs.value("language", "auto"));
    auto rem = awake_on ? timer.remaining_seconds(now) : std::nullopt;
    bool show_icon = prefs.value("show_menu_bar_icon", true);

    std::string cls, text, state_label;
    if (status_error) {
        cls = "error";
        text = "<span color='#e06c75'>●</span>";
        state_label = (lang == "en") ? "ERROR" : "エラー";
    } else if (awake_on) {
        cls = "on";
        if (rem.has_value()) {
            text = "<span color='#34c759'>●</span> <span color='#9fe7e7'>" + format_countdown(*rem) + "</span>";
        } else {
            text = "<span color='#34c759'>●</span>";
        }
        state_label = "ON";
    } else {
        cls = "off";
        text = show_icon ? "<span color='#6b7785'>●</span>" : "";
        state_label = "OFF";
    }
    if (!show_icon && !status_error && !awake_on) {
        cls = "hidden";
    }

    std::string lid_str;
    if (lid_closed.has_value() && *lid_closed) lid_str = (lang == "ja") ? "閉" : "Closed";
    else if (lid_closed.has_value() && !*lid_closed) lid_str = (lang == "ja") ? "開" : "Open";
    else lid_str = (lang == "ja") ? "不明" : "Unknown";

    bool keep_disp = prefs.value("keep_display_awake", true);
    std::string disp_str = keep_disp
        ? ((lang == "ja") ? "最小輝度で維持" : "Keep alive (min backlight)")
        : ((lang == "ja") ? "消灯して処理継続" : "Blank screen, keep running");

    bool ded = prefs.value("dedicated_caps_lock_mode", true);
    std::string caps_str = ded
        ? ((lang == "ja") ? "有効（大文字固定なし）" : "Enabled (dedicated)")
        : ((lang == "ja") ? "LED 連動（通常 CapsLock）" : "LED linked");

    int saved_mins = prefs.value("auto_off_minutes", 0);
    std::string timer_str = rem.has_value()
        ? format_countdown(*rem)
        : (saved_mins > 0 ? format_compact_duration(saved_mins) : "∞");

    std::vector<std::string> tip_lines;
    if (lang == "ja") {
        tip_lines = {
            "画面常時オン (Capsomnia): " + state_label,
            std::string("蓋閉じ処理継続: ") + (awake_on ? "有効" : "通常（スリープ）"),
            "蓋閉じ時の画面: " + disp_str,
            "Caps Lock 切替: " + caps_str,
            "自動オフタイマー: " + timer_str,
            "蓋の状態: " + lid_str,
        };
        if (last_error_msg.has_value()) tip_lines.push_back("エラー: " + *last_error_msg);
        tip_lines.push_back("");
        tip_lines.push_back("左クリック: ON/OFF 切替 / 右クリック: コントロールセンター / 中クリック: 詳細設定");
    } else {
        tip_lines = {
            "Keep Screen On (Capsomnia): " + state_label,
            std::string("Closed-lid tasks: ") + (awake_on ? "Active" : "Normal (sleep)"),
            "Closed-lid display: " + disp_str,
            "Caps Lock switch: " + caps_str,
            "Auto-off timer: " + timer_str,
            "Lid: " + lid_str,
        };
        if (last_error_msg.has_value()) tip_lines.push_back("Error: " + *last_error_msg);
        tip_lines.push_back("");
        tip_lines.push_back("Left click: Toggle / Right click: Control Center / Middle click: Settings");
    }

    std::string tooltip;
    for (size_t i = 0; i < tip_lines.size(); ++i) {
        if (i > 0) tooltip += "\n";
        tooltip += tip_lines[i];
    }

    nlohmann::json obj = {
        {"text", text},
        {"tooltip", tooltip},
        {"class", cls},
        {"awake_on", awake_on},
        {"sleep_inhibited", confirmed_sleep_inhibited},
        {"status_error", status_error},
        {"error_message", last_error_msg.has_value() ? nlohmann::json(*last_error_msg) : nlohmann::json(nullptr)},
        {"lid_closed", lid_closed.has_value() ? nlohmann::json(*lid_closed) : nlohmann::json(nullptr)},
        {"hotspot_active", hotspot_active.load()},
        {"power_save_active", did_enable_power_save},
        {"timer", timer.status_dict(awake_on, now)},
        {"settings", {
            {"dedicated_caps_lock_mode", ded},
            {"show_menu_bar_icon", show_icon},
            {"keep_display_awake", keep_disp},
            {"lock_on_lid_open", prefs.value("lock_on_lid_open", false)},
            {"power_save_on_lid_close", prefs.value("power_save_on_lid_close", true)},
            {"keep_hotspot_alive", prefs.value("keep_hotspot_alive", false)},
            {"auto_off_minutes", saved_mins},
            {"shortcut", prefs.value("shortcut", "")},
        }},
    };

    std::string payload = obj.dump();
    int cur_sec = rem.has_value() ? static_cast<int>(*rem) : -1;
    if (force_signal || !last_waybar_payload.has_value() || payload != *last_waybar_payload ||
        !last_waybar_tick_sec.has_value() || cur_sec != *last_waybar_tick_sec) {
        fs::path tmp = waybar_json_path;
        tmp += ".tmp";
        write_text_file(tmp, payload + "\n");
        fs::rename(tmp, waybar_json_path, ec);
        last_waybar_payload = payload;
        last_waybar_tick_sec = cur_sec;
    }
}

void CapsomniaDaemon::handle_hardware_event(const nlohmann::json& event) {
    std::string ev_type = event.value("event", "");
    std::lock_guard<std::recursive_mutex> guard(lock_);
    double now = monotonic_now();
    bool dedicated = prefs.value("dedicated_caps_lock_mode", true);
    if (ev_type == "capslock_key_down") {
        if (dedicated) {
            apply_awake_state(!awake_on, "hardware_capslock_key", true);
        }
    } else if (ev_type == "led_changed") {
        if (dedicated) return;
        bool led_on = event.value("on", false);
        if (led_on) {
            pending_off_at.reset();
            if (!awake_on) apply_awake_state(true, "hardware_led_on");
        } else {
            auto lid_closed = test_read_lid_closed ? test_read_lid_closed() : read_lid_closed();
            bool recent_user = now < user_action_bypass_until;
            if (should_reassert_on_external_off(
                    prefs.value("ignore_external_caps_lock_off_while_lid_closed", false),
                    awake_on,
                    recent_user,
                    auto_off_in_progress,
                    lid_closed
                )) {
                dlog("external Caps Lock off while lid closed -> reasserting ON");
                helper_call({{"cmd", "set_led"}, {"on", true}, {"use_shift", true}});
            } else {
                pending_off_at = now + kOffDebounceSec;
            }
        }
    }
}

struct HelperEventPayload {
    CapsomniaDaemon* daemon;
    nlohmann::json event;
};

static gboolean on_helper_event_main(gpointer data) {
    auto* p = static_cast<HelperEventPayload*>(data);
    if (p && p->daemon) {
        p->daemon->handle_hardware_event(p->event);
    }
    delete p;
    return G_SOURCE_REMOVE;
}

void CapsomniaDaemon::helper_subscriber_loop() {
    while (!stop_flag_.load()) {
        int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd >= 0) {
            struct sockaddr_un addr{};
            addr.sun_family = AF_UNIX;
            std::strncpy(addr.sun_path, helper_socket.c_str(), sizeof(addr.sun_path) - 1);
            if (connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) == 0) {
                const char* sub_req = "{\"cmd\":\"subscribe\"}\n";
                if (send(fd, sub_req, std::strlen(sub_req), MSG_NOSIGNAL) > 0) {
                    std::string buf;
                    char chunk[4096];
                    while (!stop_flag_.load()) {
                        struct pollfd pfd{fd, POLLIN, 0};
                        int pr = poll(&pfd, 1, 500);
                        if (pr == 0) continue;
                        if (pr < 0) {
                            if (errno == EINTR) continue;
                            break;
                        }
                        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
                        if (n <= 0) break;
                        buf.append(chunk, static_cast<size_t>(n));
                        size_t pos;
                        while ((pos = buf.find('\n')) != std::string::npos) {
                            std::string line = trim_str(buf.substr(0, pos));
                            buf.erase(0, pos + 1);
                            if (line.empty()) continue;
                            try {
                                auto ev = nlohmann::json::parse(line);
                                if (ev.value("event", "") == "subscribed") {
                                    std::lock_guard<std::recursive_mutex> guard(lock_);
                                    helper_connected = true;
                                    sync_hypr_xkb();
                                    helper_call({
                                        {"cmd", "set_mode"},
                                        {"dedicated", prefs.value("dedicated_caps_lock_mode", true)},
                                        {"led_on", awake_on},
                                    });
                                } else {
                                    g_idle_add(on_helper_event_main, new HelperEventPayload{this, std::move(ev)});
                                }
                            } catch (...) {}
                        }
                    }
                }
            }
            close(fd);
        }
        for (int i = 0; i < 20 && !stop_flag_.load(); ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }
}

void CapsomniaDaemon::maybe_probe_hotspot(double now) {
    if (!(awake_on && prefs.value("keep_hotspot_alive", false))) {
        hotspot_active.store(false);
        return;
    }
    if (now < next_hotspot_probe_at) return;
    next_hotspot_probe_at = now + kHotspotIntervalSec;

    std::thread([this]() {
        auto r = run_command({"ip", "-j", "route", "show", "default"}, std::nullopt, 2000);
        if (r.exit_code != 0) return;
        auto [dev, gw, src] = parse_default_route_json(r.stdout_str);
        if (!is_mobile_hotspot_route(gw, src)) {
            hotspot_active.store(false);
            return;
        }
        hotspot_active.store(true);
        run_command({"ping", "-n", "-c", "1", "-W", "1", *gw}, std::nullopt, 3000);
    }).detach();
}

bool CapsomniaDaemon::on_poll_tick() {
    std::lock_guard<std::recursive_mutex> guard(lock_);
    double now = monotonic_now();
    sync_hypr_xkb();
    sync_hypr_shortcut();

    if (pending_off_at.has_value() && now >= *pending_off_at) {
        pending_off_at.reset();
        if (awake_on) apply_awake_state(false, "hardware_led_off");
    }

    if (awake_on && timer.is_expired(now)) {
        dlog("auto-off timer expired");
        auto_off_in_progress = true;
        bool ok = apply_awake_state(false, "auto_off_timer", true);
        if (ok && !confirmed_sleep_inhibited) {
            request_system_sleep_if_closed();
        }
        auto_off_in_progress = false;
    }

    if (now >= next_verify_at || (status_error && now >= next_helper_retry_at)) {
        next_verify_at = now + kSleepVerifyIntervalSec;
        bool present = verify_inhibitor_present();
        confirmed_sleep_inhibited = present;
        auto h_res = helper_call({{"cmd", "get_state"}});
        helper_connected = h_res.value("ok", false);
        if (awake_on && (!present || !helper_connected)) {
            status_error = true;
            next_helper_retry_at = now + kHelperRetryIntervalSec;
            apply_awake_state(true, "verify_retry");
        } else if (!awake_on && (present || !helper_connected)) {
            status_error = true;
            next_helper_retry_at = now + kHelperRetryIntervalSec;
            apply_awake_state(false, "verify_retry");
        } else {
            status_error = false;
            last_error_msg.reset();
        }
    }

    auto lid_closed = test_read_lid_closed ? test_read_lid_closed() : read_lid_closed();
    sync_display_for_lid(lid_closed, now);

    bool eligible_lock = awake_on && prefs.value("lock_on_lid_open", false);
    std::optional<bool> locked_now = lid_lock_tracker.needs_lock_check(eligible_lock, lid_closed)
        ? is_hyprlock_running()
        : std::nullopt;
    if (auto act = lid_lock_tracker.update(eligible_lock, lid_closed, locked_now, wall_now());
        act.has_value() && *act == "lock") {
        dlog("lid opened while active -> locking screen with hyprlock");
        if (!spawn_detached({"hyprlock"})) {
            dlog("hyprlock failed");
        }
    }

    sync_power_save_for_lid(lid_closed, now);

    maybe_probe_hotspot(now);
    write_waybar_status(lid_closed);
    return true;
}

nlohmann::json CapsomniaDaemon::status_payload() {
    std::lock_guard<std::recursive_mutex> guard(lock_);
    double now = monotonic_now();
    auto lid_closed = test_read_lid_closed ? test_read_lid_closed() : read_lid_closed();
    auto h_res = helper_call({{"cmd", "get_state"}});
    return nlohmann::json{
        {"version", kVersion},
        {"awake_on", awake_on},
        {"sleep_inhibited", confirmed_sleep_inhibited},
        {"status_error", status_error},
        {"error_message", last_error_msg.has_value() ? nlohmann::json(*last_error_msg) : nlohmann::json(nullptr)},
        {"helper_connected", h_res.value("ok", false)},
        {"leds", h_res.value("leds", nlohmann::json::array())},
        {"any_led_on", h_res.contains("any_led_on") ? h_res["any_led_on"] : nlohmann::json(nullptr)},
        {"keyd_connected", h_res.contains("keyd_connected") ? h_res["keyd_connected"] : nlohmann::json(nullptr)},
        {"lid_closed", lid_closed.has_value() ? nlohmann::json(*lid_closed) : nlohmann::json(nullptr)},
        {"hotspot_active", hotspot_active.load()},
        {"power_save_active", did_enable_power_save},
        {"dimmed_device", dimmed_device.has_value() ? nlohmann::json(*dimmed_device) : nlohmann::json(nullptr)},
        {"timer", timer.status_dict(awake_on, now)},
        {"settings", prefs},
    };
}

nlohmann::json CapsomniaDaemon::handle_control_request(const nlohmann::json& req) {
    if (!req.is_object() || req.value("version", 0) != 1) {
        return err_response("unsupported protocol version");
    }
    if (!req.contains("arguments") || !req["arguments"].is_array() || req["arguments"].empty()) {
        return err_response("missing command");
    }
    std::vector<std::string> args;
    for (const auto& a : req["arguments"]) {
        args.push_back(a.is_string() ? a.get<std::string>() : a.dump());
    }
    const std::string& cmd = args[0];

    if (cmd == "status") return ok_response(status_payload());

    if (cmd == "doctor") {
        auto st = status_payload();
        auto inst = find_hyprland_instance();
        return ok_response({
            {"version", kVersion},
            {"daemon_pid", getpid()},
            {"control_socket", control_socket_path_file.string()},
            {"helper_socket", helper_socket},
            {"helper_connected", st["helper_connected"]},
            {"keyd_connected", st["keyd_connected"]},
            {"leds", st["leds"]},
            {"hyprland_instance", inst.has_value() ? nlohmann::json(*inst) : nlohmann::json(nullptr)},
            {"lid_closed", st["lid_closed"]},
            {"sleep_inhibited", st["sleep_inhibited"]},
            {"status_error", st["status_error"]},
            {"error_message", st["error_message"]},
        });
    }

    if (cmd == "on") {
        bool ok = apply_awake_state(true, "cli_on", true);
        auto st = status_payload();
        if (ok) return ok_response(st);
        return err_response(st["error_message"].is_string() ? st["error_message"].get<std::string>() : "failed to enable");
    }

    auto has_flag = [&](const std::string& flag) {
        return std::find(args.begin() + 1, args.end(), flag) != args.end();
    };

    if (cmd == "off") {
        bool no_sleep = has_flag("--no-sleep");
        bool ok = apply_awake_state(false, "cli_off", true);
        if (!ok) return err_response(last_error_msg.value_or("failed to disable"));
        bool sleep_req = no_sleep ? false : request_system_sleep("cli_off");
        auto st = status_payload();
        st["sleep_requested"] = sleep_req;
        return ok_response(st);
    }

    if (cmd == "toggle") {
        bool no_sleep = has_flag("--no-sleep");
        bool target;
        {
            std::lock_guard<std::recursive_mutex> guard(lock_);
            target = !awake_on;
        }
        if (target) {
            bool ok = apply_awake_state(true, "cli_toggle", true);
            auto st = status_payload();
            if (ok) return ok_response(st);
            return err_response(st["error_message"].is_string() ? st["error_message"].get<std::string>() : "failed");
        }
        bool ok = apply_awake_state(false, "cli_toggle", true);
        if (!ok) return err_response(last_error_msg.value_or("failed"));
        bool sleep_req = no_sleep ? false : request_system_sleep("cli_toggle");
        auto st = status_payload();
        st["sleep_requested"] = sleep_req;
        return ok_response(st);
    }

    if (cmd == "timer") {
        if (args.size() < 2) return err_response("missing timer subcommand");
        const std::string& sub = args[1];
        std::lock_guard<std::recursive_mutex> guard(lock_);
        double now = monotonic_now();
        if (sub == "status") return ok_response(timer.status_dict(awake_on, now));
        if (sub == "set") {
            if (args.size() < 3) return err_response("missing duration");
            int secs = 0;
            try {
                secs = parse_duration_seconds(args[2]);
            } catch (const std::exception& e) {
                return err_response(e.what());
            }
            if (!awake_on) apply_awake_state(true, "cli_timer_set", true);
            timer.set_one_shot(secs, monotonic_now());
            write_waybar_status(read_lid_closed(), true);
            return ok_response(timer.status_dict(awake_on, monotonic_now()));
        }
        if (sub == "restart") {
            if (!awake_on || !timer.restart(now)) return err_response("no active timer");
            write_waybar_status(read_lid_closed(), true);
            return ok_response(timer.status_dict(awake_on, now));
        }
        if (sub == "cancel") {
            timer.cancel();
            write_waybar_status(read_lid_closed(), true);
            return ok_response(timer.status_dict(awake_on, now));
        }
        return err_response("unknown timer subcommand: " + sub);
    }

    if (cmd == "settings") {
        if (args.size() < 2) return err_response("missing settings subcommand");
        const std::string& sub = args[1];
        std::lock_guard<std::recursive_mutex> guard(lock_);
        if (sub == "get") {
            if (args.size() >= 3) {
                std::string key = resolve_cli_key_alias(args[2]);
                if (!prefs.contains(key)) return err_response("unknown setting: " + args[2]);
                return ok_response({{key, prefs[key]}});
            }
            return ok_response(prefs);
        }
        if (sub == "set") {
            if (args.size() < 4) return err_response("usage: settings set <key> <value>");
            std::string key = resolve_cli_key_alias(args[2]);
            if (!prefs.contains(key)) return err_response("unknown setting: " + args[2]);
            const std::string& raw_val = args[3];
            nlohmann::json new_prefs = prefs;
            try {
                if (key == "auto_off_minutes") {
                    new_prefs[key] = clamp_auto_off_minutes(std::stoi(raw_val));
                } else if (key == "language" || key == "shortcut") {
                    new_prefs[key] = raw_val;
                } else {
                    new_prefs[key] = parse_bool_str(raw_val);
                }
            } catch (const std::exception& e) {
                return err_response(e.what());
            }
            prefs = save_prefs(new_prefs, config_path);
            if (key == "auto_off_minutes") {
                timer.apply_saved_default_while_on(prefs.value("auto_off_minutes", 0), monotonic_now());
            } else if (key == "dedicated_caps_lock_mode") {
                applied_xkb_dedicated.reset();
                apply_awake_state(awake_on, "settings_dedicated_mode");
            } else if (key == "shortcut") {
                sync_hypr_shortcut();
            }
            auto lid = read_lid_closed();
            sync_display_for_lid(lid);
            sync_power_save_for_lid(lid);
            write_waybar_status(lid, true);
            return ok_response(prefs);
        }
        return err_response("unknown settings subcommand: " + sub);
    }

    if (cmd == "quit") {
        g_idle_add(daemon_on_signal_idle, this);
        return ok_response({{"quitting", true}});
    }
    return err_response("unknown command: " + cmd);
}

void CapsomniaDaemon::control_server_loop() {
    std::error_code ec;
    fs::create_directories(rt_dir, ec);
    chmod(rt_dir.c_str(), 0700);
    fs::remove(control_socket_path_file, ec);

    int srv = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (srv < 0) return;
    struct sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::strncpy(addr.sun_path, control_socket_path_file.c_str(), sizeof(addr.sun_path) - 1);
    if (bind(srv, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0) {
        close(srv);
        return;
    }
    chmod(control_socket_path_file.c_str(), 0600);
    if (listen(srv, 16) != 0) {
        close(srv);
        return;
    }

    while (!stop_flag_.load()) {
        struct pollfd pfd{srv, POLLIN, 0};
        int pr = poll(&pfd, 1, 500);
        if (pr <= 0) continue;
        int conn = accept4(srv, nullptr, nullptr, SOCK_CLOEXEC);
        if (conn < 0) continue;

        struct timeval tv{2, 0};
        setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(conn, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

        nlohmann::json resp;
        try {
            std::string buf;
            char chunk[4096];
            while (buf.find('\n') == std::string::npos && buf.size() < 65536) {
                ssize_t n = recv(conn, chunk, sizeof(chunk), 0);
                if (n <= 0) break;
                buf.append(chunk, static_cast<size_t>(n));
            }
            auto nl = buf.find('\n');
            std::string line = (nl != std::string::npos) ? buf.substr(0, nl) : buf;
            resp = handle_control_request(nlohmann::json::parse(line));
        } catch (const std::exception& e) {
            resp = err_response(e.what());
        }
        std::string out = resp.dump() + "\n";
        (void)send(conn, out.data(), out.size(), MSG_NOSIGNAL);
        close(conn);
    }

    close(srv);
    fs::remove(control_socket_path_file, ec);
}

bool CapsomniaDaemon::shutdown() {
    dlog("shutting down; restoring normal sleep and display");
    stop_flag_.store(true);
    if (awake_on) {
        apply_awake_state(false, "shutdown", true);
    } else {
        release_inhibitor();
        restore_saved_brightness("shutdown");
        sync_power_save_for_lid(false);
        std::error_code ec;
        fs::remove(keep_display_marker, ec);
    }
    if (applied_shortcut.has_value() && !applied_shortcut->empty()) {
        run_hypr_eval("hl.unbind(" + nlohmann::json(*applied_shortcut).dump() + ")");
    }
    if (loop_) g_main_loop_quit(loop_);
    return false;
}

static gboolean on_poll_tick_cb(gpointer data) {
    auto* d = static_cast<CapsomniaDaemon*>(data);
    return (d && d->on_poll_tick()) ? G_SOURCE_CONTINUE : G_SOURCE_REMOVE;
}

int CapsomniaDaemon::run() {
    std::signal(SIGPIPE, SIG_IGN);
    restore_saved_brightness("startup");
    invoke_power_save_cmd(false);
    std::error_code ec;
    fs::remove(keep_display_marker, ec);

    if (!prefs.value("dedicated_caps_lock_mode", true)) {
        auto h_res = helper_call({{"cmd", "get_state"}});
        if (h_res.value("ok", false) && h_res.value("any_led_on", false)) {
            apply_awake_state(true, "startup_led_on");
        } else {
            apply_awake_state(false, "startup");
        }
    } else {
        apply_awake_state(false, "startup");
    }

    sync_hypr_shortcut();

    if (!prefs.value("did_complete_initial_setup", false)) {
        if (!spawn_detached({"capsomnia-settings", "--welcome"})) {
            dlog("failed to launch welcome guide");
        }
    }

    loop_ = g_main_loop_new(nullptr, FALSE);
    g_daemon_instance = this;
    std::signal(SIGTERM, daemon_sig_handler);
    std::signal(SIGINT, daemon_sig_handler);

    std::thread sub_thread(&CapsomniaDaemon::helper_subscriber_loop, this);
    std::thread ctl_thread(&CapsomniaDaemon::control_server_loop, this);
    g_timeout_add(kPollIntervalMs, on_poll_tick_cb, this);

    g_main_loop_run(loop_);
    stop_flag_.store(true);
    if (sub_thread.joinable()) sub_thread.join();
    if (ctl_thread.joinable()) ctl_thread.join();
    g_daemon_instance = nullptr;
    return 0;
}

} // namespace capsomnia
