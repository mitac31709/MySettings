#include "capsomnia_helperd.hpp"
#include "capsomnia_core.hpp"

#include <algorithm>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <grp.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <poll.h>
#include <sstream>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>

namespace capsomnia {

namespace fs = std::filesystem;

static volatile sig_atomic_t g_helper_stop = 0;

static void helper_sig_handler(int) {
    g_helper_stop = 1;
}

static void hlog(const std::string& msg) {
    std::fprintf(stdout, "capsomnia-helperd: %s\n", msg.c_str());
    std::fflush(stdout);
}

bool FdLedWriter::write_event(uint16_t type, uint16_t code, int32_t value) {
    if (fd_ < 0) return false;
    struct input_event ev{};
    ev.type = type;
    ev.code = code;
    ev.value = value;
    ssize_t n = write(fd_, &ev, sizeof(ev));
    return n == static_cast<ssize_t>(sizeof(ev));
}

std::vector<fs::path> list_capslock_leds() {
    std::vector<fs::path> out;
    glob_t g{};
    if (glob("/sys/class/leds/*::capslock", 0, nullptr, &g) == 0) {
        for (size_t i = 0; i < g.gl_pathc; ++i) {
            fs::path p(g.gl_pathv[i]);
            std::error_code ec;
            if (fs::is_directory(p, ec)) {
                out.push_back(p);
            }
        }
        globfree(&g);
    }
    std::sort(out.begin(), out.end());
    return out;
}

std::optional<int> read_led_brightness(const fs::path& led_dir) {
    auto txt = read_text_file(led_dir / "brightness");
    if (!txt.has_value()) return std::nullopt;
    try {
        return std::stoi(*txt);
    } catch (...) {
        return std::nullopt;
    }
}

std::optional<std::string> read_led_device_name(const fs::path& led_dir) {
    auto txt = read_text_file(led_dir / "device" / "name");
    if (!txt.has_value()) return std::nullopt;
    while (!txt->empty() && (txt->back() == '\n' || txt->back() == '\r' || txt->back() == ' ')) {
        txt->pop_back();
    }
    return txt;
}

std::optional<std::string> read_active_trigger(const fs::path& led_dir) {
    auto txt = read_text_file(led_dir / "trigger");
    if (!txt.has_value()) return std::nullopt;
    std::istringstream iss(*txt);
    std::string tok;
    while (iss >> tok) {
        if (tok.size() >= 2 && tok.front() == '[' && tok.back() == ']') {
            return tok.substr(1, tok.size() - 2);
        }
    }
    return std::nullopt;
}

bool write_keyd_led(LedWriter& dev, bool led_on, bool force_pulse) {
    int32_t val = led_on ? 1 : 0;
    if (force_pulse) {
        if (!dev.write_event(EV_LED, LED_CAPSL, 1 - val)) return false;
        if (!dev.write_event(EV_SYN, SYN_REPORT, 0)) return false;
    }
    if (!dev.write_event(EV_LED, LED_CAPSL, val)) return false;
    if (!dev.write_event(EV_SYN, SYN_REPORT, 0)) return false;
    return true;
}

nlohmann::json apply_led_state(
    bool dedicated,
    bool led_on,
    LedWriter* keyd_dev,
    const std::optional<std::vector<fs::path>>& leds_override
) {
    std::vector<fs::path> leds = leds_override.has_value() ? *leds_override : list_capslock_leds();
    int updated = 0;
    std::vector<std::string> errors;
    bool used_pulse = false;
    std::string desired_trig = dedicated ? "none" : "kbd-capslock";
    int desired_int = led_on ? 1 : 0;

    std::optional<fs::path> keyd_led;
    std::vector<fs::path> phys_leds;

    for (const auto& led : leds) {
        auto dname = read_led_device_name(led);
        if (dname.has_value() && *dname == kKeydName) {
            keyd_led = led;
        } else {
            phys_leds.push_back(led);
        }
        auto cur_trig = read_active_trigger(led);
        if (!cur_trig.has_value() || *cur_trig != desired_trig) {
            if (!write_text_file(led / "trigger", desired_trig)) {
                errors.push_back(led.filename().string() + ": failed to write trigger");
                continue;
            }
        }
        updated++;
    }

    if (dedicated) {
        if (keyd_dev != nullptr) {
            std::optional<int> virtual_b = keyd_led.has_value() ? read_led_brightness(*keyd_led) : std::nullopt;
            bool phys_mismatch = false;
            for (const auto& led : phys_leds) {
                auto b = read_led_brightness(led);
                if (!b.has_value() || *b != desired_int) {
                    phys_mismatch = true;
                    break;
                }
            }
            if (!virtual_b.has_value() || *virtual_b != desired_int || phys_mismatch) {
                bool force_pulse = (virtual_b.has_value() && *virtual_b == desired_int && phys_mismatch);
                if (write_keyd_led(*keyd_dev, led_on, force_pulse)) {
                    used_pulse = force_pulse;
                } else {
                    errors.push_back("keyd_dev: write failed");
                }
            }
        }

        const auto& sysfs_targets = (keyd_dev != nullptr) ? phys_leds : leds;
        std::string desired_b = std::to_string(desired_int);
        for (const auto& led : sysfs_targets) {
            auto cur_b = read_led_brightness(led);
            if (!cur_b.has_value() || *cur_b != desired_int) {
                if (!write_text_file(led / "brightness", desired_b)) {
                    errors.push_back(led.filename().string() + ": failed to write brightness");
                }
            }
        }
    } else if (keyd_dev != nullptr && !led_on) {
        write_keyd_led(*keyd_dev, false, false);
    }

    return nlohmann::json{
        {"led_count", leds.size()},
        {"updated", updated},
        {"errors", errors},
        {"used_pulse", used_pulse},
    };
}

nlohmann::json snapshot_leds() {
    auto leds = list_capslock_leds();
    nlohmann::json items = nlohmann::json::array();
    bool any_on = false;
    for (const auto& led : leds) {
        auto b = read_led_brightness(led);
        auto t = read_active_trigger(led);
        if (b.has_value() && *b > 0) any_on = true;
        nlohmann::json item;
        item["name"] = led.filename().string();
        item["brightness"] = b.has_value() ? nlohmann::json(*b) : nlohmann::json(nullptr);
        item["trigger"] = t.has_value() ? nlohmann::json(*t) : nlohmann::json(nullptr);
        items.push_back(item);
    }
    return nlohmann::json{
        {"led_count", leds.size()},
        {"any_led_on", any_on},
        {"leds", items},
    };
}

static bool test_bit(const unsigned long* bits, int bit) {
    constexpr int bits_per_long = sizeof(unsigned long) * 8;
    return (bits[bit / bits_per_long] & (1UL << (bit % bits_per_long))) != 0;
}

static int find_keyd_keyboard(std::string* path_out) {
    glob_t g{};
    if (glob("/dev/input/event*", 0, nullptr, &g) != 0) return -1;
    int found_fd = -1;
    for (size_t i = 0; i < g.gl_pathc; ++i) {
        const char* p = g.gl_pathv[i];
        int fd = open(p, O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;
        char name[256] = {};
        if (ioctl(fd, EVIOCGNAME(sizeof(name)), name) >= 0 && std::string(name) == kKeydName) {
            unsigned long keybits[(KEY_MAX / (sizeof(unsigned long) * 8)) + 1] = {};
            if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(keybits)), keybits) >= 0) {
                if (test_bit(keybits, KEY_MACRO) || test_bit(keybits, KEY_CAPSLOCK)) {
                    found_fd = fd;
                    if (path_out) *path_out = p;
                    break;
                }
            }
        }
        close(fd);
    }
    globfree(&g);
    return found_fd;
}

bool inject_capslock_toggle(bool use_shift, std::string* err_out) {
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        if (err_out) *err_out = std::strerror(errno);
        return false;
    }
    auto emit = [fd](uint16_t type, uint16_t code, int32_t value) {
        struct input_event ev{};
        ev.type = type;
        ev.code = code;
        ev.value = value;
        if (write(fd, &ev, sizeof(ev)) < 0) {}
    };

    if (ioctl(fd, UI_SET_EVBIT, EV_KEY) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, KEY_LEFTSHIFT) < 0 ||
        ioctl(fd, UI_SET_KEYBIT, KEY_CAPSLOCK) < 0) {
        if (err_out) *err_out = std::strerror(errno);
        close(fd);
        return false;
    }

    struct uinput_setup usetup{};
    usetup.id.bustype = BUS_USB;
    usetup.id.vendor = kUinputVendor;
    usetup.id.product = kUinputProduct;
    std::strncpy(usetup.name, "capsomnia-virtual-toggle", UINPUT_MAX_NAME_SIZE - 1);

    if (ioctl(fd, UI_DEV_SETUP, &usetup) < 0 || ioctl(fd, UI_DEV_CREATE) < 0) {
        if (err_out) *err_out = std::strerror(errno);
        close(fd);
        return false;
    }

    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    if (use_shift) {
        emit(EV_KEY, KEY_LEFTSHIFT, 1);
        emit(EV_SYN, SYN_REPORT, 0);
    }
    emit(EV_KEY, KEY_CAPSLOCK, 1);
    emit(EV_SYN, SYN_REPORT, 0);
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    emit(EV_KEY, KEY_CAPSLOCK, 0);
    emit(EV_SYN, SYN_REPORT, 0);
    if (use_shift) {
        emit(EV_KEY, KEY_LEFTSHIFT, 0);
        emit(EV_SYN, SYN_REPORT, 0);
    }

    ioctl(fd, UI_DEV_DESTROY);
    close(fd);
    return true;
}

HelperServer::HelperServer(std::string socket_path, std::string socket_group)
    : socket_path_(std::move(socket_path)), socket_group_(std::move(socket_group)) {}

HelperServer::~HelperServer() {
    close_keyd();
    for (int fd : subscribers_) close(fd);
    subscribers_.clear();
    if (server_fd_ >= 0) close(server_fd_);
}

LedWriter* HelperServer::active_keyd_writer() {
    if (test_keyd_writer != nullptr) return test_keyd_writer;
    return keyd_writer_.get();
}

void HelperServer::close_keyd() {
    keyd_writer_.reset();
    if (keyd_fd_ >= 0) {
        close(keyd_fd_);
        keyd_fd_ = -1;
    }
    keyd_path_.clear();
}

bool HelperServer::setup_socket() {
    std::error_code ec;
    fs::create_directories(socket_path_.parent_path(), ec);
    chmod(socket_path_.parent_path().c_str(), 0755);
    fs::remove(socket_path_, ec);

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        hlog(std::string("socket failed: ") + std::strerror(errno));
        return false;
    }
    struct sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::strncpy(addr.sun_path, socket_path_.c_str(), sizeof(addr.sun_path) - 1);
    if (bind(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0 || listen(fd, 16) != 0) {
        hlog(std::string("bind/listen failed: ") + std::strerror(errno));
        close(fd);
        return false;
    }
    if (struct group* gr = getgrnam(socket_group_.c_str()); gr != nullptr) {
        if (chown(socket_path_.c_str(), 0, gr->gr_gid) != 0) {}
    } else {
        hlog("group '" + socket_group_ + "' not found; keeping default group");
    }
    chmod(socket_path_.c_str(), 0660);
    server_fd_ = fd;
    return true;
}

nlohmann::json HelperServer::sync_leds() {
    auto res = apply_led_state(dedicated, led_on, active_keyd_writer());
    if (res.value("used_pulse", false)) {
        ignore_led_echo_until = monotonic_now() + kLedPulseEchoGuardSec;
    }
    return res;
}

void HelperServer::ensure_keyd(double now) {
    if (keyd_fd_ >= 0 || now < next_keyd_probe_) return;
    next_keyd_probe_ = now + kReopenIntervalSec;
    std::string p;
    int fd = find_keyd_keyboard(&p);
    if (fd >= 0) {
        hlog("watching " + p + " (" + std::string(kKeydName) + ")");
        keyd_fd_ = fd;
        keyd_path_ = p;
        keyd_writer_ = std::make_unique<FdLedWriter>(fd);
        if (dedicated) {
            sync_leds();
        }
    }
}

void HelperServer::send_json(int fd, const nlohmann::json& payload) {
    std::string raw = payload.dump() + "\n";
    (void)send(fd, raw.data(), raw.size(), MSG_NOSIGNAL);
}

void HelperServer::broadcast_event(const nlohmann::json& payload) {
    if (test_broadcast_hook) {
        test_broadcast_hook(payload);
        return;
    }
    std::string raw = payload.dump() + "\n";
    std::vector<int> alive;
    for (int sub : subscribers_) {
        ssize_t n = send(sub, raw.data(), raw.size(), MSG_NOSIGNAL);
        if (n == static_cast<ssize_t>(raw.size())) {
            alive.push_back(sub);
        } else {
            close(sub);
        }
    }
    subscribers_ = std::move(alive);
}

static void merge_json_into(nlohmann::json& dst, const nlohmann::json& src) {
    if (!src.is_object()) return;
    for (auto it = src.begin(); it != src.end(); ++it) {
        dst[it.key()] = it.value();
    }
}

void HelperServer::handle_command(int conn_fd, const std::string& line) {
    nlohmann::json req;
    try {
        req = nlohmann::json::parse(line);
    } catch (...) {
        send_json(conn_fd, {{"ok", false}, {"error", "invalid json"}});
        close(conn_fd);
        return;
    }
    if (!req.is_object()) {
        send_json(conn_fd, {{"ok", false}, {"error", "invalid request"}});
        close(conn_fd);
        return;
    }
    std::string cmd = req.value("cmd", "");
    if (cmd == "subscribe") {
        subscribers_.push_back(conn_fd);
        auto snap = snapshot_leds();
        last_observed_any_led = snap.value("any_led_on", false);
        nlohmann::json resp = {
            {"ok", true},
            {"event", "subscribed"},
            {"dedicated", dedicated},
            {"led_on", led_on},
        };
        merge_json_into(resp, snap);
        send_json(conn_fd, resp);
        return;
    }

    if (cmd == "set_mode") {
        dedicated = req.value("dedicated", true);
        led_on = req.value("led_on", false);
        auto res = sync_leds();
        auto snap = snapshot_leds();
        last_observed_any_led = snap.value("any_led_on", false);
        nlohmann::json resp = {{"ok", res["errors"].empty()}};
        merge_json_into(resp, res);
        merge_json_into(resp, snap);
        send_json(conn_fd, resp);
    } else if (cmd == "set_led") {
        bool target = req.value("on", false);
        bool use_shift = req.value("use_shift", true);
        led_on = target;
        if (dedicated) {
            auto res = sync_leds();
            auto snap = snapshot_leds();
            nlohmann::json resp = {{"ok", res["errors"].empty()}};
            merge_json_into(resp, res);
            merge_json_into(resp, snap);
            send_json(conn_fd, resp);
        } else {
            auto snap = snapshot_leds();
            if (snap.value("any_led_on", false) != target) {
                std::string err;
                if (!inject_capslock_toggle(use_shift, &err)) {
                    send_json(conn_fd, {{"ok", false}, {"error", "uinput failed: " + err}});
                    close(conn_fd);
                    return;
                }
            }
            nlohmann::json resp = {{"ok", true}};
            merge_json_into(resp, snapshot_leds());
            send_json(conn_fd, resp);
        }
    } else if (cmd == "get_state") {
        auto snap = snapshot_leds();
        nlohmann::json resp = {
            {"ok", true},
            {"dedicated", dedicated},
            {"led_on", led_on},
            {"keyd_connected", keyd_fd_ >= 0},
        };
        merge_json_into(resp, snap);
        send_json(conn_fd, resp);
    } else if (cmd == "suspend") {
        hlog("executing systemctl suspend");
        auto pr = run_command({"systemctl", "suspend"}, std::nullopt, 10000);
        send_json(conn_fd, {{"ok", pr.exit_code == 0}, {"returncode", pr.exit_code}});
    } else {
        send_json(conn_fd, {{"ok", false}, {"error", "unknown command: '" + cmd + "'"}});
    }
    close(conn_fd);
}

void HelperServer::poll_leds(double now) {
    if (now < next_led_sync_) return;
    next_led_sync_ = now + kLedSyncIntervalSec;
    if (dedicated) {
        sync_leds();
        return;
    }
    auto snap = snapshot_leds();
    bool any_on = snap.value("any_led_on", false);
    if (!last_observed_any_led.has_value()) {
        last_observed_any_led = any_on;
    } else if (any_on != *last_observed_any_led) {
        last_observed_any_led = any_on;
        broadcast_event({{"event", "led_changed"}, {"on", any_on}});
    }
}

void HelperServer::handle_keyd_event(const SimpleInputEvent& ev, double now) {
    if (ev.type == EV_KEY && (ev.code == KEY_MACRO || ev.code == KEY_CAPSLOCK) && ev.value == 1) {
        if (dedicated) {
            broadcast_event({{"event", "capslock_key_down"}, {"ts", wall_now()}});
        } else if (ev.code == KEY_MACRO && now >= ignore_macro_until) {
            ignore_macro_until = now + kMacroInjectGuardSec;
            if (test_inject_toggle_hook) {
                test_inject_toggle_hook(true);
            } else {
                std::string err;
                if (!inject_capslock_toggle(true, &err)) {
                    hlog("uinput fallback toggle failed: " + err);
                }
            }
        }
    } else if (ev.type == EV_LED && ev.code == LED_CAPSL) {
        bool observed = (ev.value != 0);
        if (dedicated) {
            LedWriter* writer = active_keyd_writer();
            if (writer != nullptr && now >= ignore_led_echo_until && observed != led_on) {
                if (now >= reassert_window_reset) {
                    reassert_window_reset = now + 1.0;
                    reassert_count = 0;
                }
                if (reassert_count < kMaxReassertsPerSec) {
                    reassert_count++;
                    if (!write_keyd_led(*writer, led_on, false)) {
                        hlog("immediate LED reassert failed");
                    }
                }
            }
        } else if (!last_observed_any_led.has_value() || *last_observed_any_led != observed) {
            last_observed_any_led = observed;
            broadcast_event({{"event", "led_changed"}, {"on", observed}});
        }
    }
}

int HelperServer::run() {
    if (!setup_socket()) return 1;
    g_helper_stop = 0;
    std::signal(SIGTERM, helper_sig_handler);
    std::signal(SIGINT, helper_sig_handler);
    std::signal(SIGPIPE, SIG_IGN);

    hlog("listening on " + socket_path_.string());
    while (running_ && !g_helper_stop) {
        double now = monotonic_now();
        ensure_keyd(now);
        poll_leds(now);

        struct pollfd pfds[2];
        int nfds = 0;
        int srv_idx = nfds;
        pfds[nfds++] = {server_fd_, POLLIN, 0};
        int keyd_idx = -1;
        if (keyd_fd_ >= 0) {
            keyd_idx = nfds;
            pfds[nfds++] = {keyd_fd_, POLLIN, 0};
        }

        int pr = poll(pfds, nfds, 250);
        if (pr < 0) {
            if (errno == EINTR) continue;
            close_keyd();
            continue;
        }
        if (pr == 0) continue;

        if (pfds[srv_idx].revents & POLLIN) {
            int conn = accept4(server_fd_, nullptr, nullptr, SOCK_CLOEXEC);
            if (conn >= 0) {
                struct timeval tv{2, 0};
                setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                char buf[4096];
                ssize_t n = recv(conn, buf, sizeof(buf), 0);
                if (n <= 0) {
                    close(conn);
                } else {
                    std::string data(buf, static_cast<size_t>(n));
                    auto nl = data.find('\n');
                    std::string line = (nl != std::string::npos) ? data.substr(0, nl) : data;
                    struct timeval no_tv{0, 0};
                    setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &no_tv, sizeof(no_tv));
                    handle_command(conn, line);
                }
            }
        }

        if (keyd_idx >= 0 && (pfds[keyd_idx].revents & (POLLIN | POLLERR | POLLHUP))) {
            double ev_now = monotonic_now();
            struct input_event evs[64];
            bool ok = true;
            while (true) {
                ssize_t n = read(keyd_fd_, evs, sizeof(evs));
                if (n > 0) {
                    size_t count = static_cast<size_t>(n) / sizeof(struct input_event);
                    for (size_t i = 0; i < count; ++i) {
                        handle_keyd_event({evs[i].type, evs[i].code, evs[i].value}, ev_now);
                    }
                } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                    break;
                } else {
                    hlog(std::string("keyd device read error: ") + std::strerror(errno));
                    ok = false;
                    break;
                }
            }
            if (!ok) close_keyd();
        }
    }

    hlog("shutting down; restoring kbd-capslock LED trigger");
    apply_led_state(false, false, active_keyd_writer());
    for (int sub : subscribers_) close(sub);
    subscribers_.clear();
    close_keyd();
    if (server_fd_ >= 0) {
        close(server_fd_);
        server_fd_ = -1;
    }
    std::error_code ec;
    fs::remove(socket_path_, ec);
    return 0;
}

} // namespace capsomnia
