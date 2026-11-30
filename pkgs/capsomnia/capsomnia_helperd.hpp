#pragma once

#include <nlohmann/json.hpp>

#include <cstdint>
#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <vector>

namespace capsomnia {

inline constexpr const char* kKeydName = "keyd virtual keyboard";
inline constexpr const char* kDefaultHelperSocketPath = "/run/capsomnia/helper.sock";
inline constexpr double kReopenIntervalSec = 1.0;
inline constexpr double kLedSyncIntervalSec = 1.5;
inline constexpr double kLedPulseEchoGuardSec = 0.12;
inline constexpr double kMacroInjectGuardSec = 0.3;
inline constexpr int kMaxReassertsPerSec = 10;
inline constexpr uint16_t kUinputVendor = 0x1209;
inline constexpr uint16_t kUinputProduct = 0xCA95;

struct SimpleInputEvent {
    uint16_t type = 0;
    uint16_t code = 0;
    int32_t value = 0;
};

class LedWriter {
public:
    virtual ~LedWriter() = default;
    virtual bool write_event(uint16_t type, uint16_t code, int32_t value) = 0;
};

class FdLedWriter : public LedWriter {
public:
    explicit FdLedWriter(int fd) : fd_(fd) {}
    bool write_event(uint16_t type, uint16_t code, int32_t value) override;
    int fd() const { return fd_; }

private:
    int fd_ = -1;
};

std::vector<std::filesystem::path> list_capslock_leds();
std::optional<int> read_led_brightness(const std::filesystem::path& led_dir);
std::optional<std::string> read_led_device_name(const std::filesystem::path& led_dir);
std::optional<std::string> read_active_trigger(const std::filesystem::path& led_dir);

bool write_keyd_led(LedWriter& dev, bool led_on, bool force_pulse = false);

nlohmann::json apply_led_state(
    bool dedicated,
    bool led_on,
    LedWriter* keyd_dev = nullptr,
    const std::optional<std::vector<std::filesystem::path>>& leds_override = std::nullopt
);

nlohmann::json snapshot_leds();
bool inject_capslock_toggle(bool use_shift = true, std::string* err_out = nullptr);

class HelperServer {
public:
    HelperServer(std::string socket_path, std::string socket_group);
    ~HelperServer();

    int run();
    void handle_keyd_event(const SimpleInputEvent& ev, double now);

    // Public state & hooks for unit tests
    bool dedicated = true;
    bool led_on = false;
    std::optional<bool> last_observed_any_led;
    double ignore_led_echo_until = 0.0;
    double ignore_macro_until = 0.0;
    double reassert_window_reset = 0.0;
    int reassert_count = 0;
    LedWriter* test_keyd_writer = nullptr;
    std::function<void(const nlohmann::json&)> test_broadcast_hook;
    std::function<bool(bool)> test_inject_toggle_hook;

private:
    std::filesystem::path socket_path_;
    std::string socket_group_;
    bool running_ = true;
    int keyd_fd_ = -1;
    std::string keyd_path_;
    std::unique_ptr<FdLedWriter> keyd_writer_;
    double next_keyd_probe_ = 0.0;
    double next_led_sync_ = 0.0;
    int server_fd_ = -1;
    std::vector<int> subscribers_;

    LedWriter* active_keyd_writer();
    bool setup_socket();
    nlohmann::json sync_leds();
    void ensure_keyd(double now);
    void broadcast_event(const nlohmann::json& payload);
    void send_json(int fd, const nlohmann::json& payload);
    void handle_command(int conn_fd, const std::string& line);
    void poll_leds(double now);
    void close_keyd();
};

} // namespace capsomnia
