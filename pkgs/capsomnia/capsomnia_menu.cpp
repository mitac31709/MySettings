#include "capsomnia_core.hpp"

#include <functional>
#include <string>
#include <utility>
#include <vector>

namespace {

std::string run_rofi(const std::vector<std::string>& lines, const std::string& prompt) {
    std::string input;
    for (size_t i = 0; i < lines.size(); ++i) {
        if (i > 0) input += "\n";
        input += lines[i];
    }
    auto res = capsomnia::run_command({"rofi", "-dmenu", "-i", "-p", prompt}, input, 0);
    if (res.exit_code != 0) return "";
    std::string out = res.stdout_str;
    while (!out.empty() && (out.back() == '\n' || out.back() == '\r')) out.pop_back();
    return out;
}

void notify_error(const std::string& title, const std::string& body) {
    capsomnia::run_command({"notify-send", title, body}, std::nullopt, 3000);
}

} // namespace

int main() {
    auto resp = capsomnia::send_control({"status"});
    if (!resp.value("ok", false)) {
        notify_error("Capsomnia", "Daemon error: " + resp.value("error", std::string("unknown")));
        return 1;
    }

    const auto& st = resp["result"];
    const auto& settings = st["settings"];
    std::string lang = capsomnia::resolve_language(settings.value("language", "auto"));
    bool awake = st.value("awake_on", false);
    const auto& timer = st["timer"];
    bool keep_disp = settings.value("keep_display_awake", true);
    bool lock_open = settings.value("lock_on_lid_open", false);
    bool lid_ps = settings.value("power_save_on_lid_close", true);
    int saved_mins = settings.value("auto_off_minutes", 0);

    using ActionFn = std::function<std::optional<nlohmann::json>()>;
    std::vector<std::pair<std::string, ActionFn>> actions;
    std::string prompt;

    if (lang == "ja") {
        if (awake) {
            std::string rem_txt;
            if (timer.value("active", false) && timer.contains("remaining_seconds") && timer["remaining_seconds"].is_number()) {
                rem_txt = " (残り " + capsomnia::format_countdown(timer["remaining_seconds"].get<double>()) + ")";
            }
            actions.push_back({"● 画面常時オン ON" + rem_txt + " │ OFF にする（通常動作へ）",
                []() { return capsomnia::send_control({"off", "--no-sleep"}); }});
            actions.push_back({"画面常時オン │ OFF にして今すぐスリープ",
                []() { return capsomnia::send_control({"off"}); }});
        } else {
            actions.push_back({"○ 画面常時オン OFF │ ON にする（画面維持・蓋閉じ継続）",
                []() { return capsomnia::send_control({"on"}); }});
        }

        std::string disp_label = keep_disp ? "ON" : "OFF";
        actions.push_back({"蓋閉じ中も画面セッションを維持 [" + disp_label + "] │ 切替",
            [keep_disp]() { return capsomnia::send_control({"settings", "set", "keep-display-awake", keep_disp ? "false" : "true"}); }});

        std::string lock_label = lock_open ? "ON" : "OFF";
        actions.push_back({"蓋を開けたら画面をロック [" + lock_label + "] │ 切替",
            [lock_open]() { return capsomnia::send_control({"settings", "set", "lock-on-lid-open", lock_open ? "false" : "true"}); }});

        std::string ps_label = lid_ps ? "ON" : "OFF";
        actions.push_back({"蓋閉じ中は自動で省電力モード [" + ps_label + "] │ 切替",
            [lid_ps]() { return capsomnia::send_control({"settings", "set", "power-save-on-lid-close", lid_ps ? "false" : "true"}); }});

        if (timer.value("active", false)) {
            actions.push_back({"タイマー │ 今すぐリセット (リスタート)",
                []() { return capsomnia::send_control({"timer", "restart"}); }});
            actions.push_back({"タイマー │ 一時停止/キャンセル",
                []() { return capsomnia::send_control({"timer", "cancel"}); }});
        }

        std::string mark_inf = (saved_mins == 0) ? "✓ " : "";
        actions.push_back({"既定タイマー │ " + mark_inf + "無制限 (∞)",
            []() { return capsomnia::send_control({"settings", "set", "auto-off-minutes", "0"}); }});
        for (int mins : capsomnia::kAutoOffPresets) {
            std::string mark = (saved_mins == mins) ? "✓ " : "";
            std::string lbl = capsomnia::format_compact_duration(mins);
            actions.push_back({"既定タイマー │ " + mark + lbl,
                [mins]() { return capsomnia::send_control({"settings", "set", "auto-off-minutes", std::to_string(mins)}); }});
        }

        actions.push_back({"タイマー │ カスタム時間（今回限り）…", []() -> std::optional<nlohmann::json> {
            std::string val = run_rofi({"10m", "45m", "90m", "3h", "6h", "12h"}, "今回限りのタイマー (例: 45m, 2h)");
            if (!val.empty()) {
                auto res = capsomnia::send_control({"timer", "set", val});
                if (!res.value("ok", false)) {
                    notify_error("画面常時オン", "エラー: " + res.value("error", std::string("unknown")));
                }
            }
            return std::nullopt;
        }});
        actions.push_back({"設定ウィンドウを開く…", []() -> std::optional<nlohmann::json> {
            capsomnia::spawn_detached({"capsomnia-settings"});
            return std::nullopt;
        }});
        actions.push_back({"ウェルカムガイドを開く…", []() -> std::optional<nlohmann::json> {
            capsomnia::spawn_detached({"capsomnia-settings", "--welcome"});
            return std::nullopt;
        }});
        actions.push_back({"終了（通常スリープに戻して停止）", []() -> std::optional<nlohmann::json> {
            capsomnia::run_command({"systemctl", "--user", "stop", "capsomniad.service"}, std::nullopt, 5000);
            return std::nullopt;
        }});
        prompt = "画面常時オン";
    } else {
        if (awake) {
            std::string rem_txt;
            if (timer.value("active", false) && timer.contains("remaining_seconds") && timer["remaining_seconds"].is_number()) {
                rem_txt = " (" + capsomnia::format_countdown(timer["remaining_seconds"].get<double>()) + ")";
            }
            actions.push_back({"● Keep Screen On ON" + rem_txt + " │ Turn OFF",
                []() { return capsomnia::send_control({"off", "--no-sleep"}); }});
            actions.push_back({"Keep Screen On │ Turn OFF & Sleep Now",
                []() { return capsomnia::send_control({"off"}); }});
        } else {
            actions.push_back({"○ Keep Screen On OFF │ Turn ON (keep screen & closed-lid tasks)",
                []() { return capsomnia::send_control({"on"}); }});
        }

        std::string disp_label = keep_disp ? "ON" : "OFF";
        actions.push_back({"Keep display alive while lid closed [" + disp_label + "] │ Toggle",
            [keep_disp]() { return capsomnia::send_control({"settings", "set", "keep-display-awake", keep_disp ? "false" : "true"}); }});

        std::string lock_label = lock_open ? "ON" : "OFF";
        actions.push_back({"Lock when lid opens [" + lock_label + "] │ Toggle",
            [lock_open]() { return capsomnia::send_control({"settings", "set", "lock-on-lid-open", lock_open ? "false" : "true"}); }});

        std::string ps_label = lid_ps ? "ON" : "OFF";
        actions.push_back({"Auto power-save while lid closed [" + ps_label + "] │ Toggle",
            [lid_ps]() { return capsomnia::send_control({"settings", "set", "power-save-on-lid-close", lid_ps ? "false" : "true"}); }});

        if (timer.value("active", false)) {
            actions.push_back({"Timer │ Restart countdown",
                []() { return capsomnia::send_control({"timer", "restart"}); }});
            actions.push_back({"Timer │ Cancel active timer",
                []() { return capsomnia::send_control({"timer", "cancel"}); }});
        }

        std::string mark_inf = (saved_mins == 0) ? "✓ " : "";
        actions.push_back({"Default timer │ " + mark_inf + "Off (∞)",
            []() { return capsomnia::send_control({"settings", "set", "auto-off-minutes", "0"}); }});
        for (int mins : capsomnia::kAutoOffPresets) {
            std::string mark = (saved_mins == mins) ? "✓ " : "";
            std::string lbl = capsomnia::format_compact_duration(mins);
            actions.push_back({"Default timer │ " + mark + lbl,
                [mins]() { return capsomnia::send_control({"settings", "set", "auto-off-minutes", std::to_string(mins)}); }});
        }

        actions.push_back({"Timer │ Custom one-shot duration…", []() -> std::optional<nlohmann::json> {
            std::string val = run_rofi({"10m", "45m", "90m", "3h", "6h", "12h"}, "One-shot timer (e.g. 45m, 2h)");
            if (!val.empty()) {
                auto res = capsomnia::send_control({"timer", "set", val});
                if (!res.value("ok", false)) {
                    notify_error("Capsomnia", "Error: " + res.value("error", std::string("unknown")));
                }
            }
            return std::nullopt;
        }});
        actions.push_back({"Open Settings…", []() -> std::optional<nlohmann::json> {
            capsomnia::spawn_detached({"capsomnia-settings"});
            return std::nullopt;
        }});
        actions.push_back({"Show Welcome Guide…", []() -> std::optional<nlohmann::json> {
            capsomnia::spawn_detached({"capsomnia-settings", "--welcome"});
            return std::nullopt;
        }});
        actions.push_back({"Quit Capsomnia (restore normal sleep)", []() -> std::optional<nlohmann::json> {
            capsomnia::run_command({"systemctl", "--user", "stop", "capsomniad.service"}, std::nullopt, 5000);
            return std::nullopt;
        }});
        prompt = "Capsomnia";
    }

    std::vector<std::string> labels;
    labels.reserve(actions.size());
    for (const auto& [lbl, _] : actions) labels.push_back(lbl);

    std::string choice = run_rofi(labels, prompt);
    if (choice.empty()) return 0;

    for (const auto& [lbl, fn] : actions) {
        if (lbl == choice) {
            auto res = fn();
            if (res.has_value() && !res->value("ok", false)) {
                notify_error("Capsomnia", "Error: " + res->value("error", std::string("unknown")));
                return 1;
            }
            return 0;
        }
    }
    return 0;
}
