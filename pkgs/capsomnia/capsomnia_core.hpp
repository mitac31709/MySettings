#pragma once

#include <nlohmann/json.hpp>

#include <filesystem>
#include <optional>
#include <string>
#include <tuple>
#include <vector>

namespace capsomnia {

inline constexpr const char* kVersion = "4.3.5-nixos.1";
inline constexpr int kAutoOffPresets[] = {15, 30, 60, 120, 240, 480};
inline constexpr int kMinCustomMinutes = 1;
inline constexpr int kMaxCustomMinutes = 24 * 60;
inline constexpr const char* kDefaultShortcut = "SUPER + ALT + C";

double monotonic_now();
double wall_now();

int clamp_auto_off_minutes(int minutes);
nlohmann::json default_prefs();
std::string resolve_cli_key_alias(const std::string& key);
nlohmann::json normalize_prefs(const nlohmann::json& raw);

std::string resolve_language(const std::string& pref_lang, const std::optional<std::string>& env_lang = std::nullopt);
bool parse_bool_str(const std::string& value);
int parse_duration_seconds(const std::string& spec);
std::string format_countdown(double remaining_sec);
std::string format_compact_duration(int minutes);

class AutoOffTimerState {
public:
    int saved_default_minutes = 0;
    std::optional<int> active_duration_seconds;
    bool is_one_shot = false;
    std::optional<double> deadline_monotonic;

    void set_saved_default(int minutes);
    void start_for_awake_on(double now);
    void set_one_shot(int seconds, double now);
    void apply_saved_default_while_on(int minutes, double now);
    bool restart(double now);
    void cancel();
    void clear();
    std::optional<double> remaining_seconds(double now) const;
    bool is_expired(double now) const;
    nlohmann::json status_dict(bool awake_on, double now) const;
};

bool should_reassert_on_external_off(
    bool preference_enabled,
    bool sleep_prevention_active,
    bool recent_user_action,
    bool auto_off_in_progress,
    std::optional<bool> clamshell_closed
);

struct LidOpenLockEvent {
    double opened_at = 0.0;
    std::string outcome; // locked | already_locked | unavailable | state_unavailable
};

class LidOpenLockTracker {
public:
    std::optional<LidOpenLockEvent> last_event;

    bool needs_lock_check(bool eligible, std::optional<bool> clamshell_closed) const;
    std::optional<std::string> update(
        bool eligible,
        std::optional<bool> clamshell_closed,
        std::optional<bool> is_locked,
        double now
    );

private:
    std::optional<bool> last_closed_;
};

bool is_mobile_hotspot_route(const std::optional<std::string>& gateway, const std::optional<std::string>& src_ip);
std::tuple<std::optional<std::string>, std::optional<std::string>, std::optional<std::string>>
parse_default_route_json(const std::string& raw_json);
std::optional<bool> parse_lid_state_text(const std::string& text);

std::filesystem::path xdg_config_path();
std::filesystem::path xdg_state_dir();
std::filesystem::path runtime_dir();

nlohmann::json load_prefs(const std::optional<std::filesystem::path>& path = std::nullopt);
nlohmann::json save_prefs(const nlohmann::json& prefs, const std::optional<std::filesystem::path>& path = std::nullopt);

std::string tr(const std::string& lang, const std::string& key);

nlohmann::json ok_response(const nlohmann::json& result);
nlohmann::json err_response(const std::string& message);

struct CommandResult {
    int exit_code = -1;
    std::string stdout_str;
    std::string stderr_str;
    bool started = false;
};

CommandResult run_command(
    const std::vector<std::string>& argv,
    const std::optional<std::string>& stdin_data = std::nullopt,
    int timeout_ms = 5000
);
bool spawn_detached(const std::vector<std::string>& argv);

std::string control_socket_path();
bool ensure_daemon_running();
nlohmann::json send_control(const std::vector<std::string>& args, bool auto_start = true);

std::optional<std::string> read_text_file(const std::filesystem::path& path);
bool write_text_file(const std::filesystem::path& path, const std::string& content);

} // namespace capsomnia
