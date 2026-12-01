#pragma once

#include "capsomnia_core.hpp"

#include <gio/gio.h>
#include <glib.h>

#include <atomic>
#include <filesystem>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace capsomnia {

inline constexpr int kPollIntervalMs = 250;
inline constexpr double kSleepVerifyIntervalSec = 10.0;
inline constexpr double kHelperRetryIntervalSec = 5.0;
inline constexpr double kDpmsRetryCooldownSec = 5.0;
inline constexpr double kPowerSaveRetryCooldownSec = 5.0;
inline constexpr double kHotspotIntervalSec = 60.0;
inline constexpr double kOffDebounceSec = 0.35;
inline constexpr double kUserBypassExternalGuardSec = 3.0;

std::string normalize_hyprland_shortcut(const std::string& shortcut);
std::optional<std::string> find_hyprland_instance();
std::vector<std::string> build_hyprctl_argv(const std::string& instance, const std::vector<std::string>& args);
std::pair<bool, std::string> run_hyprctl(const std::vector<std::string>& args, int timeout_ms = 2000);
std::pair<bool, std::string> run_hypr_eval(const std::string& lua_code, int timeout_ms = 2000);
std::string build_dpms_lua(const std::string& out_name, const std::string& state);
std::pair<bool, std::string> set_output_dpms(const std::string& out_name, const std::string& state);
std::optional<std::string> get_builtin_output_name();
std::optional<bool> read_lid_closed();
std::optional<bool> is_hyprlock_running();

struct BacklightInfo {
    std::string device;
    int raw = 0;
    int max_raw = 0;
};
std::optional<BacklightInfo> read_backlight_info();
bool set_backlight_raw(const std::string& device, int raw);

class CapsomniaDaemon {
public:
    CapsomniaDaemon();
    ~CapsomniaDaemon();

    int run();
    bool shutdown();

    // Exposed methods for unit tests
    nlohmann::json helper_call(const nlohmann::json& payload, double timeout_sec = 2.0);
    bool acquire_inhibitor();
    bool release_inhibitor();
    bool verify_inhibitor_present();
    bool is_sleep_preparing();
    bool request_system_sleep(const std::string& reason);
    bool request_system_sleep_if_closed();
    void sync_hypr_xkb();
    void sync_hypr_shortcut();
    void save_brightness_backup(const std::string& device, int raw);
    void restore_saved_brightness(const std::string& reason);
    void sync_keep_display_marker();
    void sync_display_for_lid(std::optional<bool> lid_closed, std::optional<double> now_override = std::nullopt);
    void sync_power_save_for_lid(std::optional<bool> lid_closed, std::optional<double> now_override = std::nullopt);
    bool apply_awake_state(bool target_on, const std::string& reason, bool is_user_action = false);
    void write_waybar_status(std::optional<bool> lid_closed, bool force_signal = false);
    void handle_hardware_event(const nlohmann::json& event);
    void maybe_probe_hotspot(double now);
    bool on_poll_tick();
    nlohmann::json status_payload();
    nlohmann::json handle_control_request(const nlohmann::json& req);

    // State & injectable hooks for testing
    std::string helper_socket;
    std::filesystem::path rt_dir;
    std::filesystem::path state_dir;
    std::filesystem::path config_path;
    std::filesystem::path control_socket_path_file;
    std::filesystem::path waybar_json_path;
    std::filesystem::path keep_display_marker;
    std::filesystem::path brightness_backup_path;

    nlohmann::json prefs;
    AutoOffTimerState timer;
    LidOpenLockTracker lid_lock_tracker;

    bool awake_on = false;
    bool confirmed_sleep_inhibited = false;
    bool helper_connected = false;
    bool status_error = false;
    std::optional<std::string> last_error_msg;
    std::optional<int> inhibit_fd;

    bool did_power_off_builtin_display = false;
    double next_dpms_retry_at = 0.0;
    bool did_enable_power_save = false;
    double next_power_save_retry_at = 0.0;
    std::optional<std::string> dimmed_device;
    std::optional<bool> applied_xkb_dedicated;
    std::optional<std::string> applied_shortcut;

    double user_action_bypass_until = 0.0;
    std::optional<double> pending_off_at;
    bool auto_off_in_progress = false;
    double next_verify_at = 0.0;
    double next_helper_retry_at = 0.0;
    double next_hotspot_probe_at = 0.0;
    std::atomic<bool> hotspot_active{false};

    std::optional<std::string> last_waybar_payload;
    std::optional<int> last_waybar_tick_sec;

    // Test hooks
    std::function<nlohmann::json(const nlohmann::json&, double)> test_helper_call;
    std::function<std::optional<bool>()> test_read_lid_closed;
    std::function<bool()> test_is_sleep_preparing;
    std::function<std::optional<std::string>()> test_get_builtin_output_name;
    std::function<std::pair<bool, std::string>(const std::string&, const std::string&)> test_set_output_dpms;
    std::function<bool(bool)> test_set_power_save;
    std::function<std::optional<int>()> test_acquire_inhibitor_fd;

private:
    GDBusConnection* bus_ = nullptr;
    GMainLoop* loop_ = nullptr;
    std::recursive_mutex lock_;
    std::atomic<bool> stop_flag_{false};

    bool ensure_bus();
    void helper_subscriber_loop();
    void control_server_loop();
};

} // namespace capsomnia
