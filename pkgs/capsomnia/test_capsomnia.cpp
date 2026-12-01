#include "capsomnia_core.hpp"
#include "capsomnia_helperd.hpp"
#include "capsomniad.hpp"

#include <fcntl.h>
#include <linux/input.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cassert>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <tuple>
#include <vector>

namespace fs = std::filesystem;
using namespace capsomnia;

static fs::path make_temp_dir(const char* prefix) {
    std::string tmpl = std::string("/tmp/") + prefix + "XXXXXX";
    char* res = mkdtemp(tmpl.data());
    assert(res != nullptr);
    return fs::path(res);
}

static void test_parse_duration_seconds() {
    assert(parse_duration_seconds("90s") == 90);
    assert(parse_duration_seconds("30m") == 1800);
    assert(parse_duration_seconds("2h") == 7200);
    assert(parse_duration_seconds("1h30m") == 5400);
    assert(parse_duration_seconds("24h") == 86400);
    for (const char* bad : {"", "0s", "25h", "abc", "-5m", "10x"}) {
        bool threw = false;
        try {
            (void)parse_duration_seconds(bad);
        } catch (const std::invalid_argument&) {
            threw = true;
        }
        assert(threw);
    }
}

static void test_formatters() {
    assert(format_countdown(3661) == "01:01:01");
    assert(format_countdown(-5) == "00:00:00");
    assert(format_compact_duration(0) == "∞");
    assert(format_compact_duration(15) == "15m");
    assert(format_compact_duration(120) == "2h");
    assert(format_compact_duration(90) == "1h 30m");
}

static void test_auto_off_timer_one_shot_preserves_default() {
    AutoOffTimerState t;
    t.set_saved_default(60);
    t.start_for_awake_on(100.0);
    assert(std::fabs(*t.remaining_seconds(100.0) - 3600.0) < 1e-6);
    assert(!t.is_expired(3699.9));
    assert(t.is_expired(3700.0));

    t.set_one_shot(90, 200.0);
    assert(t.saved_default_minutes == 60);
    assert(t.is_one_shot);
    assert(std::fabs(*t.remaining_seconds(230.0) - 60.0) < 1e-6);

    t.apply_saved_default_while_on(120, 230.0);
    assert(t.saved_default_minutes == 120);
    assert(std::fabs(*t.remaining_seconds(230.0) - 60.0) < 1e-6);

    assert(t.restart(300.0));
    assert(std::fabs(*t.remaining_seconds(300.0) - 90.0) < 1e-6);
    t.cancel();
    assert(!t.remaining_seconds(300.0).has_value());

    t.start_for_awake_on(400.0);
    assert(std::fabs(*t.remaining_seconds(400.0) - 7200.0) < 1e-6);
}

static void test_external_off_policy() {
    assert(should_reassert_on_external_off(true, true, false, false, true));
    assert(!should_reassert_on_external_off(true, true, false, true, true));
    assert(!should_reassert_on_external_off(true, true, false, false, std::nullopt));
}

static void test_lid_open_lock_tracker() {
    LidOpenLockTracker tr;
    assert(!tr.update(true, false, false, 1.0).has_value());
    assert(!tr.update(true, true, false, 2.0).has_value());
    assert(!tr.update(true, std::nullopt, false, 3.0).has_value());
    assert(!tr.update(true, false, false, 4.0).has_value());
    assert(!tr.update(true, true, false, 5.0).has_value());
    auto res = tr.update(true, false, false, 6.0);
    assert(res.has_value() && *res == "lock");
    assert(tr.last_event.has_value() && tr.last_event->outcome == "locked");
    assert(!tr.update(true, true, true, 7.0).has_value());
    assert(!tr.update(true, false, true, 8.0).has_value());
    assert(tr.last_event->outcome == "already_locked");
}

static void test_lid_open_lock_tracker_needs_lock_check() {
    LidOpenLockTracker tr;
    assert(!tr.needs_lock_check(true, false));
    tr.update(true, false, std::nullopt, 1.0);
    assert(!tr.needs_lock_check(true, true));
    tr.update(true, true, std::nullopt, 2.0);
    assert(!tr.needs_lock_check(true, true));
    assert(!tr.needs_lock_check(false, false));
    assert(!tr.needs_lock_check(true, std::nullopt));
    assert(tr.needs_lock_check(true, false));
}

static void test_hotspot_and_lid_parsers() {
    assert(is_mobile_hotspot_route("172.20.10.1", "172.20.10.2"));
    assert(is_mobile_hotspot_route("192.168.43.1", "192.168.43.99"));
    assert(!is_mobile_hotspot_route("192.168.1.1", "192.168.1.22"));
    assert(!is_mobile_hotspot_route("172.20.10.1", "192.168.1.22"));

    auto [dev, gw, src] = parse_default_route_json(
        R"([{"dev":"wlp1s0","gateway":"172.20.10.1","prefsrc":"172.20.10.2","metric":600}])"
    );
    assert(dev == "wlp1s0" && gw == "172.20.10.1" && src == "172.20.10.2");
    assert(parse_lid_state_text("state:      closed\n") == true);
    assert(parse_lid_state_text("state:      open\n") == false);
    assert(!parse_lid_state_text("unknown").has_value());
}

static void test_prefs_and_helpers() {
    assert(parse_bool_str("true") == true);
    assert(parse_bool_str("off") == false);
    assert(resolve_language("auto", "ja_JP.UTF-8") == "ja");
    assert(resolve_language("auto", "en_US.UTF-8") == "en");

    fs::path tmp = make_temp_dir("capsomnia-prefs-");
    fs::path p = tmp / "settings.json";
    auto saved = save_prefs({{"auto-off-minutes", 9999}, {"keep-display-awake", true}}, p);
    assert(saved["auto_off_minutes"] == 1440);
    assert(saved["keep_display_awake"] == true);
    auto loaded = load_prefs(p);
    assert(loaded == saved);
    fs::remove_all(tmp);

    auto norm = normalize_prefs({{"language", "invalid"}});
    assert(norm["language"] == "auto");
}

static void test_hyprctl_argv_and_shortcut_normalization() {
    auto a1 = build_hyprctl_argv("sig123", {"-j", "monitors", "all"});
    assert((a1 == std::vector<std::string>{"hyprctl", "-i", "sig123", "-j", "monitors", "all"}));
    assert(normalize_hyprland_shortcut("Mod4+Mod1+c") == "SUPER + ALT + C");
    assert(normalize_hyprland_shortcut("SUPER + ALT + C") == "SUPER + ALT + C");
    assert(normalize_hyprland_shortcut("Ctrl+Shift+F9") == "CTRL + SHIFT + F9");
    assert(normalize_hyprland_shortcut("  ") == "");
    assert(build_dpms_lua("eDP-1", "off") == R"(hl.dsp.dpms({ action = "off", monitor = "eDP-1" }))");
}

static void test_inhibitor_release_closes_fd() {
    int pipefd[2];
    assert(pipe(pipefd) == 0);
    CapsomniaDaemon daemon;
    daemon.test_acquire_inhibitor_fd = [&]() -> std::optional<int> { return pipefd[1]; };
    assert(daemon.acquire_inhibitor());
    assert(daemon.inhibit_fd.has_value() && *daemon.inhibit_fd == pipefd[1]);
    assert(daemon.release_inhibitor());
    assert(!daemon.inhibit_fd.has_value());
    char b = 0;
    assert(read(pipefd[0], &b, 1) == 0);
    close(pipefd[0]);
}

static void test_sleep_request_skips_when_logind_preparing() {
    CapsomniaDaemon daemon;
    int helper_calls = 0;
    daemon.test_read_lid_closed = []() { return std::optional<bool>(true); };
    daemon.test_helper_call = [&](const nlohmann::json&, double) {
        helper_calls++;
        return nlohmann::json{{"ok", true}};
    };
    daemon.test_is_sleep_preparing = []() { return true; };
    assert(daemon.request_system_sleep_if_closed());
    assert(helper_calls == 0);

    daemon.test_is_sleep_preparing = []() { return false; };
    assert(daemon.request_system_sleep_if_closed());
    assert(helper_calls == 1);
}

static void test_sync_keep_display_marker_and_dpms_backoff() {
    fs::path tmp = make_temp_dir("capsomnia-daemon-");
    CapsomniaDaemon daemon;
    daemon.rt_dir = tmp;
    daemon.keep_display_marker = tmp / "keep-display-awake";
    daemon.state_dir = tmp / "state";
    daemon.brightness_backup_path = daemon.state_dir / "brightness.json";
    daemon.prefs["keep_display_awake"] = false;

    daemon.awake_on = true;
    daemon.sync_keep_display_marker();
    assert(fs::exists(daemon.keep_display_marker));

    struct timespec ts[2] = {{1000000000, 0}, {1000000000, 0}};
    assert(utimensat(AT_FDCWD, daemon.keep_display_marker.c_str(), ts, 0) == 0);
    struct stat st1{}, st2{};
    assert(stat(daemon.keep_display_marker.c_str(), &st1) == 0);
    daemon.sync_keep_display_marker();
    assert(stat(daemon.keep_display_marker.c_str(), &st2) == 0);
    assert(st1.st_mtim.tv_sec == st2.st_mtim.tv_sec && st1.st_mtim.tv_nsec == st2.st_mtim.tv_nsec);

    int dpms_calls = 0;
    daemon.test_get_builtin_output_name = []() { return std::optional<std::string>("eDP-1"); };
    daemon.test_set_output_dpms = [&](const std::string&, const std::string&) {
        dpms_calls++;
        return std::make_pair(false, std::string("err"));
    };
    daemon.sync_display_for_lid(true, 100.0);
    daemon.sync_display_for_lid(true, 100.25);
    daemon.sync_display_for_lid(true, 104.9);
    assert(dpms_calls == 1);
    daemon.sync_display_for_lid(true, 105.0);
    assert(dpms_calls == 2);
    daemon.sync_display_for_lid(false, 105.5);
    daemon.sync_display_for_lid(true, 105.6);
    assert(dpms_calls == 3);

    daemon.awake_on = false;
    daemon.sync_keep_display_marker();
    assert(!fs::exists(daemon.keep_display_marker));
    fs::remove_all(tmp);
}

static void test_sync_power_save_for_lid() {
    CapsomniaDaemon daemon;
    std::vector<bool> calls;
    bool succeed = true;
    daemon.test_set_power_save = [&](bool enable) {
        calls.push_back(enable);
        return succeed;
    };

    // Default pref is true; awake_on=false -> no-op
    assert(daemon.prefs.value("power_save_on_lid_close", false) == true);
    daemon.awake_on = false;
    daemon.sync_power_save_for_lid(true, 100.0);
    assert(calls.empty());
    assert(!daemon.did_enable_power_save);

    // awake_on=true + lid closed -> enables once
    daemon.awake_on = true;
    daemon.sync_power_save_for_lid(true, 101.0);
    daemon.sync_power_save_for_lid(true, 102.0);
    assert(calls.size() == 1 && calls[0] == true);
    assert(daemon.did_enable_power_save);

    // lid opens -> disables once
    daemon.sync_power_save_for_lid(false, 103.0);
    daemon.sync_power_save_for_lid(false, 104.0);
    assert(calls.size() == 2 && calls[1] == false);
    assert(!daemon.did_enable_power_save);

    // failure respects retry cooldown
    succeed = false;
    daemon.sync_power_save_for_lid(true, 200.0);
    daemon.sync_power_save_for_lid(true, 201.0);
    assert(calls.size() == 3);
    assert(!daemon.did_enable_power_save);
    succeed = true;
    daemon.sync_power_save_for_lid(true, 205.0);
    assert(calls.size() == 4 && calls[3] == true);
    assert(daemon.did_enable_power_save);

    // disabling setting while lid closed turns power-save off
    daemon.prefs["power_save_on_lid_close"] = false;
    daemon.sync_power_save_for_lid(true, 206.0);
    assert(calls.size() == 5 && calls[4] == false);
    assert(!daemon.did_enable_power_save);
}

class FakeLedWriter : public LedWriter {
public:
    std::vector<std::tuple<uint16_t, uint16_t, int32_t>> writes;
    bool write_event(uint16_t type, uint16_t code, int32_t value) override {
        writes.emplace_back(type, code, value);
        return true;
    }
};

static fs::path make_led_dir(const fs::path& root, const std::string& name, const std::string& dev_name, int brightness, const std::string& trigger) {
    fs::path led = root / name;
    fs::create_directories(led / "device");
    write_text_file(led / "device" / "name", dev_name + "\n");
    write_text_file(led / "brightness", std::to_string(brightness) + "\n");
    write_text_file(led / "trigger", "none [" + trigger + "] kbd-scrolllock\n");
    return led;
}

static void test_helper_led_and_keyd_events() {
    FakeLedWriter dev;
    assert(write_keyd_led(dev, true, false));
    assert(dev.writes.size() == 2);
    assert((dev.writes[0] == std::make_tuple<uint16_t, uint16_t, int32_t>(EV_LED, LED_CAPSL, 1)));
    assert((dev.writes[1] == std::make_tuple<uint16_t, uint16_t, int32_t>(EV_SYN, SYN_REPORT, 0)));

    dev.writes.clear();
    assert(write_keyd_led(dev, true, true));
    assert(dev.writes.size() == 4);
    assert((dev.writes[0] == std::make_tuple<uint16_t, uint16_t, int32_t>(EV_LED, LED_CAPSL, 0)));
    assert((dev.writes[2] == std::make_tuple<uint16_t, uint16_t, int32_t>(EV_LED, LED_CAPSL, 1)));

    fs::path tmp = make_temp_dir("capsomnia-leds-");
    fs::path phys = make_led_dir(tmp, "input0::capslock", "AT Translated Set 2 keyboard", 0, "kbd-capslock");
    fs::path virt = make_led_dir(tmp, "input23::capslock", kKeydName, 0, "kbd-capslock");
    dev.writes.clear();

    auto res = apply_led_state(true, true, &dev, std::vector<fs::path>{phys, virt});
    assert(res["errors"].empty());
    assert(!res.value("used_pulse", true));
    assert(*read_text_file(phys / "trigger") == "none");
    assert(*read_text_file(virt / "trigger") == "none");
    assert(dev.writes.size() == 2);

    dev.writes.clear();
    write_text_file(virt / "brightness", "1\n");
    write_text_file(phys / "brightness", "0\n");
    write_text_file(phys / "trigger", "[none]\n");
    write_text_file(virt / "trigger", "[none]\n");
    res = apply_led_state(true, true, &dev, std::vector<fs::path>{phys, virt});
    assert(res.value("used_pulse", false));
    assert(dev.writes.size() == 4);

    dev.writes.clear();
    write_text_file(phys / "brightness", "1\n");
    res = apply_led_state(true, true, &dev, std::vector<fs::path>{phys, virt});
    assert(!res.value("used_pulse", true));
    assert(dev.writes.empty());

    res = apply_led_state(false, false, &dev, std::vector<fs::path>{phys, virt});
    assert(*read_text_file(phys / "trigger") == "kbd-capslock");
    assert(*read_text_file(virt / "trigger") == "kbd-capslock");
    assert(dev.writes.size() == 2);
    fs::remove_all(tmp);

    // Test HelperServer::handle_keyd_event
    HelperServer srv("/tmp/unused.sock", "wheel");
    dev.writes.clear();
    srv.test_keyd_writer = &dev;
    srv.dedicated = true;
    srv.led_on = true;
    int broadcasts = 0;
    srv.test_broadcast_hook = [&](const nlohmann::json&) { broadcasts++; };
    int toggles = 0;
    srv.test_inject_toggle_hook = [&](bool) { toggles++; return true; };

    srv.handle_keyd_event({EV_KEY, KEY_MACRO, 1}, 10.0);
    srv.handle_keyd_event({EV_KEY, KEY_CAPSLOCK, 1}, 10.1);
    assert(broadcasts == 2);

    srv.handle_keyd_event({EV_LED, LED_CAPSL, 0}, 10.2);
    assert(dev.writes.size() == 2);

    dev.writes.clear();
    srv.handle_keyd_event({EV_LED, LED_CAPSL, 1}, 10.3);
    assert(dev.writes.empty());

    srv.ignore_led_echo_until = 11.0;
    srv.handle_keyd_event({EV_LED, LED_CAPSL, 0}, 10.5);
    assert(dev.writes.empty());

    srv.dedicated = false;
    srv.handle_keyd_event({EV_KEY, KEY_MACRO, 1}, 20.0);
    srv.handle_keyd_event({EV_KEY, KEY_MACRO, 1}, 20.1);
    srv.handle_keyd_event({EV_KEY, KEY_MACRO, 1}, 20.5);
    assert(toggles == 2);
}

int main() {
    test_parse_duration_seconds();
    test_formatters();
    test_auto_off_timer_one_shot_preserves_default();
    test_external_off_policy();
    test_lid_open_lock_tracker();
    test_lid_open_lock_tracker_needs_lock_check();
    test_hotspot_and_lid_parsers();
    test_prefs_and_helpers();
    test_hyprctl_argv_and_shortcut_normalization();
    test_inhibitor_release_closes_fd();
    test_sleep_request_skips_when_logind_preparing();
    test_sync_keep_display_marker_and_dpms_backoff();
    test_sync_power_save_for_lid();
    test_helper_led_and_keyd_events();
    std::cout << "All capsomnia C++ tests passed.\n";
    return 0;
}
