#include "capsomnia_core.hpp"

#include <cstdio>
#include <iostream>
#include <string>
#include <unistd.h>
#include <vector>

namespace {

void print_help() {
    std::cout
        << "cpsm " << capsomnia::kVersion << " — Capsomnia CLI\n\n"
        << "Usage:\n"
        << "  cpsm [--json] <command> [args...]\n\n"
        << "Commands:\n"
        << "  status                    Show awake, lid, LED, inhibitor, and timer state\n"
        << "  doctor                    Show daemon, helper, keyd, Hyprland, and LED diagnostics\n"
        << "  on                        Enable keep-awake mode\n"
        << "  off [--no-sleep]          Disable keep-awake mode (requests sleep unless --no-sleep)\n"
        << "  toggle [--no-sleep]       Toggle keep-awake mode (off requests sleep unless --no-sleep)\n"
        << "  timer set <duration>      Enable keep-awake and set one-shot timer (e.g. 90s, 30m, 2h)\n"
        << "  timer status              Show active timer state\n"
        << "  timer restart             Restart active timer countdown\n"
        << "  timer cancel              Cancel active timer without turning awake off\n"
        << "  settings get [key]        Read all settings or one setting\n"
        << "  settings set <key> <val>  Update a saved setting\n"
        << "  menu                      Open Rofi quick menu\n"
        << "  ui                        Open GTK4 Settings window\n"
        << "  welcome                   Open Welcome Guide window\n"
        << "  version                   Show version\n"
        << "  help                      Show this help\n";
}

std::string format_bool_py(bool v) { return v ? "True" : "False"; }

std::string format_human(const std::string& cmd, const nlohmann::json& result) {
    if (cmd == "status" && result.is_object()) {
        std::string state = result.value("status_error", false)
            ? "ERROR"
            : (result.value("awake_on", false) ? "ON" : "OFF");
        std::string lid = "unknown";
        if (result.contains("lid_closed") && result["lid_closed"].is_boolean()) {
            lid = result["lid_closed"].get<bool>() ? "closed" : "open";
        }
        std::string t_str = "none";
        if (result.contains("timer") && result["timer"].is_object()) {
            const auto& t = result["timer"];
            if (t.value("active", false) && t.contains("remaining_seconds") && t["remaining_seconds"].is_number()) {
                t_str = capsomnia::format_countdown(t["remaining_seconds"].get<double>());
            }
        }
        bool keep_disp = false;
        if (result.contains("settings") && result["settings"].is_object()) {
            keep_disp = result["settings"].value("keep_display_awake", false);
        }
        return "Capsomnia: " + state + "\n"
             + "Sleep inhibited: " + format_bool_py(result.value("sleep_inhibited", false)) + "\n"
             + "Lid: " + lid + "\n"
             + "Timer: " + t_str + "\n"
             + "Keep display awake: " + format_bool_py(keep_disp);
    }
    return result.dump(2);
}

} // namespace

int main(int argc, char** argv) {
    bool as_json = false;
    std::vector<std::string> filtered;
    for (int i = 1; i < argc; ++i) {
        std::string a(argv[i]);
        if (a == "--json") {
            as_json = true;
        } else {
            filtered.push_back(a);
        }
    }

    if (filtered.empty() || filtered[0] == "help" || filtered[0] == "--help" || filtered[0] == "-h") {
        print_help();
        return 0;
    }

    if (filtered[0] == "version" || filtered[0] == "--version" || filtered[0] == "-v") {
        if (as_json) {
            std::cout << nlohmann::json{{"ok", true}, {"result", {{"version", capsomnia::kVersion}}}}.dump() << "\n";
        } else {
            std::cout << "cpsm " << capsomnia::kVersion << "\n";
        }
        return 0;
    }

    if (filtered[0] == "waybar") {
        auto wf = capsomnia::runtime_dir() / "waybar.json";
        if (auto txt = capsomnia::read_text_file(wf); txt.has_value()) {
            std::cout << *txt;
        } else {
            std::cout << R"({"text":"<span color='#6b7785'>●</span>","class":"off","tooltip":"Capsomnia: starting"})" << "\n";
        }
        return 0;
    }

    if (filtered[0] == "menu") {
        execlp("capsomnia-menu", "capsomnia-menu", static_cast<char*>(nullptr));
        return 127;
    }
    if (filtered[0] == "ui") {
        execlp("capsomnia-settings", "capsomnia-settings", static_cast<char*>(nullptr));
        return 127;
    }
    if (filtered[0] == "welcome") {
        execlp("capsomnia-settings", "capsomnia-settings", "--welcome", static_cast<char*>(nullptr));
        return 127;
    }

    auto resp = capsomnia::send_control(filtered);
    if (as_json) {
        std::cout << resp.dump() << "\n";
    } else if (resp.value("ok", false)) {
        std::cout << format_human(filtered[0], resp.value("result", nlohmann::json{})) << "\n";
    } else {
        std::cerr << "error: " << resp.value("error", std::string("unknown")) << "\n";
    }
    return resp.value("ok", false) ? 0 : 1;
}
