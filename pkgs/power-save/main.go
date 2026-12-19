// User-space power-save mode controller and battery/AC auto-switch watcher.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

var defaultServices = []string{
	"activitywatch-watcher-wayland.service",
	"activitywatch.service",
	"whatpulse.service",
	"lan-mouse.service",
	"uniclipd.service",
	"taildrop-receive.service",
	"syncthing.service",
	"warp-taskbar.service",
	"jquake-hypr-alert.service",
	"jquake.service",
	"stalonetray-jquake.service",
}

// Extra user services paused only during extreme performance mode to free UMA
// shared VRAM/RAM and wakeups while fullscreen gaming (restored cleanly on exit).
var perfServices = append(slices.Clone(defaultServices),
	"hyprpaper.service",
	"cliphist-image.service",
	"cliphist-text.service",
	"hypridle.service",
)

type hyprOption struct {
	key        string
	restoreVal string
	saveVal    string
	isBool     bool
	isStr      bool
}

var hyprOptions = []hyprOption{
	{"animations:enabled", "1", "0", true, false},
	{"decoration:blur:enabled", "1", "0", true, false},
	{"decoration:shadow:enabled", "1", "0", true, false},
	{"decoration:inactive_opacity", "0.96", "1.0", false, false},
}

var perfHyprOptions = []hyprOption{
	{"animations:enabled", "1", "0", true, false},
	{"decoration:blur:enabled", "1", "0", true, false},
	{"decoration:shadow:enabled", "1", "0", true, false},
	{"decoration:inactive_opacity", "0.96", "1.0", false, false},
	{"render:direct_scanout", "0", "1", false, false},
	{"render:cm_enabled", "1", "0", true, false},
	{"general:allow_tearing", "0", "1", true, false},
	{"input:accel_profile", "adaptive", "flat", false, true},
}

func hyprOptionMeta(key string) (isBool, isStr bool) {
	for _, opt := range perfHyprOptions {
		if opt.key == key {
			return opt.isBool, opt.isStr
		}
	}
	return false, false
}

func formatHyprLuaValue(key, raw string) string {
	isBool, isStr := hyprOptionMeta(key)
	if isBool {
		switch strings.ToLower(strings.TrimSpace(raw)) {
		case "1", "true", "yes", "on":
			return "true"
		default:
			return "false"
		}
	}
	if isStr {
		v := strings.TrimSpace(raw)
		if v == "" || v == "[[EMPTY]]" {
			v = "adaptive"
		}
		return strconv.Quote(v)
	}
	return raw
}

// buildHyprLuaConfig builds a deterministic `hl.config({ ... })` Lua expression
// for Hyprland 0.57+ (`hyprctl eval`), which removed `hyprctl keyword`.
func buildHyprLuaConfig(values map[string]string) string {
	type node struct {
		val      string
		children map[string]*node
	}
	root := &node{children: map[string]*node{}}
	keys := make([]string, 0, len(values))
	for k := range values {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		parts := strings.Split(k, ":")
		cur := root
		for i, p := range parts {
			if cur.children == nil {
				cur.children = map[string]*node{}
			}
			child, ok := cur.children[p]
			if !ok {
				child = &node{}
				cur.children[p] = child
			}
			if i == len(parts)-1 {
				child.val = formatHyprLuaValue(k, values[k])
			}
			cur = child
		}
	}
	var render func(n *node) string
	render = func(n *node) string {
		if len(n.children) == 0 {
			return n.val
		}
		names := make([]string, 0, len(n.children))
		for name := range n.children {
			names = append(names, name)
		}
		sort.Strings(names)
		parts := make([]string, 0, len(names))
		for _, name := range names {
			parts = append(parts, fmt.Sprintf("%s = %s", name, render(n.children[name])))
		}
		return "{ " + strings.Join(parts, ", ") + " }"
	}
	return "hl.config(" + render(root) + ")"
}

type Config struct {
	CPU                 bool `json:"cpu"`
	Hyprland            bool `json:"hyprland"`
	Brightness          bool `json:"brightness"`
	BrightnessCap       int  `json:"brightness_cap"`
	Bluetooth           bool `json:"bluetooth"`
	Services            bool `json:"services"`
	PerfHyprland        bool `json:"perf_hyprland"`
	PerfServices        bool `json:"perf_services"`
	AutoOnLowBattery    bool `json:"auto_on_low_battery"`
	LowBatteryThreshold int  `json:"low_battery_threshold"`
	AutoOffOnAC         bool `json:"auto_off_on_ac"`
	ShowBarIcon         bool `json:"show_bar_icon"`
}

func defaultConfig() Config {
	return Config{
		CPU:                 true,
		Hyprland:            true,
		Brightness:          true,
		BrightnessCap:       35,
		Bluetooth:           true,
		Services:            true,
		PerfHyprland:        true,
		PerfServices:        true,
		AutoOnLowBattery:    true,
		LowBatteryThreshold: 20,
		AutoOffOnAC:         true,
		ShowBarIcon:         true,
	}
}

type Applied struct {
	CPU        bool `json:"cpu"`
	Hyprland   bool `json:"hyprland"`
	Brightness bool `json:"brightness"`
	Bluetooth  bool `json:"bluetooth"`
	Services   bool `json:"services"`
}

type State struct {
	Active                  bool              `json:"active"`
	Performance             bool              `json:"performance"`
	Reason                  string            `json:"reason"`
	AppliedAt               int64             `json:"applied_at,omitempty"`
	Applied                 Applied           `json:"applied"`
	SavedBrightness         *int              `json:"saved_brightness"`
	SavedHypr               map[string]string `json:"saved_hypr"`
	BTPoweredOff            bool              `json:"bt_powered_off"`
	PausedServices          []string          `json:"paused_services"`
	ManualDismissLowBattery bool              `json:"manual_dismiss_low_battery"`
	Error                   *string           `json:"error"`
}

func defaultState() State {
	return State{
		Active:         false,
		Reason:         "off",
		SavedHypr:      map[string]string{},
		PausedServices: []string{},
	}
}

type BatteryInfo struct {
	Present  bool   `json:"present"`
	Capacity *int   `json:"capacity"`
	Status   string `json:"status"`
	ACOnline bool   `json:"ac_online"`
}

type StatusPayload struct {
	Active          bool        `json:"active"`
	Performance     bool        `json:"performance"`
	Mode            string      `json:"mode"`
	Reason          string      `json:"reason"`
	Applied         Applied     `json:"applied"`
	PausedServices  []string    `json:"paused_services"`
	SavedBrightness *int        `json:"saved_brightness"`
	BTPoweredOff    bool        `json:"bt_powered_off"`
	Error           *string     `json:"error"`
	Config          Config      `json:"config"`
	Battery         BatteryInfo `json:"battery"`
	UpdatedAt       int64       `json:"updated_at"`
}

type cmdRunner func(argv []string, timeout time.Duration) (int, string, string)
type pathLookup func(name string) string

type controller struct {
	sysPSDir   string
	configFile string
	stateFile  string
	statusFile string
	lockFile   string
	runCmd     cmdRunner
	lookPath   pathLookup
	notify     func(title, body string)
	now        func() time.Time
}

func newController() *controller {
	home, _ := os.UserHomeDir()
	cfgBase := os.Getenv("XDG_CONFIG_HOME")
	if cfgBase == "" {
		cfgBase = filepath.Join(home, ".config")
	}
	runBase := os.Getenv("XDG_RUNTIME_DIR")
	if runBase == "" {
		runBase = fmt.Sprintf("/tmp/power-save-%d", os.Getuid())
	}
	cfgDir := filepath.Join(cfgBase, "power-save")
	runDir := filepath.Join(runBase, "power-save")

	c := &controller{
		sysPSDir:   "/sys/class/power_supply",
		configFile: filepath.Join(cfgDir, "config.json"),
		stateFile:  filepath.Join(runDir, "state.json"),
		statusFile: filepath.Join(runDir, "status.json"),
		lockFile:   filepath.Join(runDir, "lock"),
		runCmd:     defaultRunCmd,
		lookPath: func(name string) string {
			p, err := exec.LookPath(name)
			if err != nil {
				return ""
			}
			return p
		},
		now: time.Now,
	}
	c.notify = c.defaultNotify
	return c
}

func defaultRunCmd(argv []string, timeout time.Duration) (int, string, string) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	outStr := strings.TrimSpace(stdout.String())
	errStr := strings.TrimSpace(stderr.String())
	if err == nil {
		return 0, outStr, errStr
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return 124, outStr, "timeout: " + strings.Join(argv, " ")
	}
	var execErr *exec.Error
	if errors.As(err, &execErr) && errors.Is(execErr.Err, exec.ErrNotFound) {
		return 127, outStr, "command not found: " + argv[0]
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		return exitErr.ExitCode(), outStr, errStr
	}
	return 1, outStr, err.Error()
}

func (c *controller) defaultNotify(title, body string) {
	notifyBin := c.lookPath("notify-send")
	if notifyBin == "" {
		return
	}
	cmd := exec.Command(notifyBin,
		"-a", "省電力モード",
		"-i", "power-profile-power-saver-symbolic",
		"-h", "string:x-canonical-private-synchronous:power-save",
		title, body,
	)
	_ = cmd.Start()
}

func encodeJSON(v any, indent bool) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if indent {
		enc.SetIndent("", "  ")
	}
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func atomicWriteJSON(path string, payload any) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := encodeJSON(payload, true)
	if err != nil {
		return err
	}
	tmp := fmt.Sprintf("%s.tmp.%d", path, os.Getpid())
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func clampInt(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

func (c *controller) loadConfig() Config {
	cfg := defaultConfig()
	raw, err := os.ReadFile(c.configFile)
	if err != nil {
		return cfg
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return cfg
	}
	if v, ok := m["cpu"].(bool); ok {
		cfg.CPU = v
	}
	if v, ok := m["hyprland"].(bool); ok {
		cfg.Hyprland = v
	}
	if v, ok := m["brightness"].(bool); ok {
		cfg.Brightness = v
	}
	if v, ok := m["brightness_cap"].(float64); ok {
		cfg.BrightnessCap = clampInt(int(v), 5, 100)
	}
	if v, ok := m["bluetooth"].(bool); ok {
		cfg.Bluetooth = v
	}
	if v, ok := m["services"].(bool); ok {
		cfg.Services = v
	}
	if v, ok := m["perf_hyprland"].(bool); ok {
		cfg.PerfHyprland = v
	}
	if v, ok := m["perf_services"].(bool); ok {
		cfg.PerfServices = v
	}
	if v, ok := m["auto_on_low_battery"].(bool); ok {
		cfg.AutoOnLowBattery = v
	}
	if v, ok := m["low_battery_threshold"].(float64); ok {
		cfg.LowBatteryThreshold = clampInt(int(v), 5, 80)
	}
	if v, ok := m["auto_off_on_ac"].(bool); ok {
		cfg.AutoOffOnAC = v
	}
	if v, ok := m["show_bar_icon"].(bool); ok {
		cfg.ShowBarIcon = v
	}
	return cfg
}

func (c *controller) saveConfig(cfg Config) {
	_ = atomicWriteJSON(c.configFile, cfg)
}

func (c *controller) loadState() State {
	st := defaultState()
	raw, err := os.ReadFile(c.stateFile)
	if err != nil {
		return st
	}
	_ = json.Unmarshal(raw, &st)
	if st.SavedHypr == nil {
		st.SavedHypr = map[string]string{}
	}
	if st.PausedServices == nil {
		st.PausedServices = []string{}
	}
	if st.Reason == "" {
		st.Reason = "off"
	}
	return st
}

func (c *controller) saveState(st State) {
	if st.SavedHypr == nil {
		st.SavedHypr = map[string]string{}
	}
	if st.PausedServices == nil {
		st.PausedServices = []string{}
	}
	_ = atomicWriteJSON(c.stateFile, st)
}

func readSysfsText(path string) (string, bool) {
	b, err := os.ReadFile(path)
	if err != nil {
		return "", false
	}
	return strings.TrimSpace(string(b)), true
}

func (c *controller) readBatteryInfo() BatteryInfo {
	info := BatteryInfo{
		Present:  false,
		Capacity: nil,
		Status:   "Unknown",
		ACOnline: false,
	}
	entries, err := os.ReadDir(c.sysPSDir)
	if err != nil {
		return info
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })

	prefBat := strings.TrimSpace(os.Getenv("POWER_SAVE_BATTERY_DEV"))
	prefAC := strings.TrimSpace(os.Getenv("POWER_SAVE_ADAPTER_DEV"))

	var bats, acs []string
	for _, ent := range entries {
		full := filepath.Join(c.sysPSDir, ent.Name())
		ptype, ok := readSysfsText(filepath.Join(full, "type"))
		if !ok {
			continue
		}
		switch ptype {
		case "Battery":
			if prefBat != "" && ent.Name() == prefBat {
				bats = append([]string{full}, bats...)
			} else {
				bats = append(bats, full)
			}
		case "Mains", "USB", "USB_PD", "USB_C":
			if prefAC != "" && ent.Name() == prefAC {
				acs = append([]string{full}, acs...)
			} else {
				acs = append(acs, full)
			}
		}
	}

	for _, ac := range acs {
		if online, ok := readSysfsText(filepath.Join(ac, "online")); ok && online == "1" {
			info.ACOnline = true
			break
		}
	}

	if len(bats) > 0 {
		bat := bats[0]
		info.Present = true
		if stS, ok := readSysfsText(filepath.Join(bat, "status")); ok && stS != "" {
			info.Status = stS
		}
		if capS, ok := readSysfsText(filepath.Join(bat, "capacity")); ok {
			if capVal, err := strconv.Atoi(capS); err == nil && capVal >= 0 {
				info.Capacity = &capVal
			}
		}
		if info.Status == "Charging" || info.Status == "Full" {
			info.ACOnline = true
		}
	}
	return info
}

func (c *controller) applyCPU(enable bool) (bool, string) {
	unit := "power-save-cpu-off.service"
	if enable {
		unit = "power-save-cpu-on.service"
	}
	rc, _, errOut := c.runCmd([]string{"systemctl", "start", "--no-block", unit}, 5*time.Second)
	if rc != 0 {
		if errOut == "" {
			errOut = fmt.Sprintf("rc=%d", rc)
		}
		return false, fmt.Sprintf("CPU切替失敗 (%s): %s", unit, errOut)
	}
	return true, ""
}

func (c *controller) applyPerformance(enable bool) (bool, string) {
	unit := "power-save-cpu-off.service"
	if enable {
		unit = "power-perf-cpu-on.service"
	}
	rc, _, errOut := c.runCmd([]string{"systemctl", "start", "--no-block", unit}, 5*time.Second)
	if rc != 0 {
		if errOut == "" {
			errOut = fmt.Sprintf("rc=%d", rc)
		}
		return false, fmt.Sprintf("パフォーマンス切替失敗 (%s): %s", unit, errOut)
	}
	return true, ""
}

func (c *controller) hyprGetOption(opt string) (string, bool) {
	if c.lookPath("hyprctl") == "" || os.Getenv("HYPRLAND_INSTANCE_SIGNATURE") == "" {
		return "", false
	}
	rc, out, _ := c.runCmd([]string{"hyprctl", "-j", "getoption", opt}, 3*time.Second)
	if rc != 0 || out == "" {
		return "", false
	}
	var data map[string]any
	if err := json.Unmarshal([]byte(out), &data); err != nil {
		return "", false
	}
	if bv, ok := data["bool"].(bool); ok {
		if bv {
			return "1", true
		}
		return "0", true
	}
	if iv, ok := data["int"].(float64); ok {
		return strconv.Itoa(int(iv)), true
	}
	if fv, ok := data["float"].(float64); ok {
		return fmt.Sprintf("%.2f", fv), true
	}
	if sv, ok := data["str"].(string); ok {
		if sv == "" || sv == "[[EMPTY]]" {
			return "", false
		}
		return sv, true
	}
	return "", false
}

func (c *controller) applyHyprland(enable bool, st *State) (bool, string) {
	return c.applyHyprlandOptions(enable, hyprOptions, st)
}

func (c *controller) applyHyprlandOptions(enable bool, opts []hyprOption, st *State) (bool, string) {
	if c.lookPath("hyprctl") == "" || os.Getenv("HYPRLAND_INSTANCE_SIGNATURE") == "" {
		return false, ""
	}
	target := make(map[string]string, len(opts))
	if enable {
		saved := make(map[string]string, len(opts))
		for _, opt := range opts {
			if cur, ok := c.hyprGetOption(opt.key); ok {
				saved[opt.key] = cur
			} else {
				saved[opt.key] = opt.restoreVal
			}
			target[opt.key] = opt.saveVal
		}
		st.SavedHypr = saved
	} else {
		seen := make(map[string]bool, len(opts))
		for _, opt := range opts {
			seen[opt.key] = true
			val := opt.restoreVal
			if sv := st.SavedHypr[opt.key]; sv != "" {
				val = sv
			}
			target[opt.key] = val
		}
		// Restore any extra keys saved under a different profile (e.g. perfHyprOptions).
		for k, sv := range st.SavedHypr {
			if !seen[k] && sv != "" {
				target[k] = sv
			}
		}
		st.SavedHypr = map[string]string{}
	}
	luaExpr := buildHyprLuaConfig(target)
	rc, out, errOut := c.runCmd([]string{"hyprctl", "eval", luaExpr}, 5*time.Second)
	if rc != 0 || strings.Contains(out, "error:") || strings.Contains(out, "unknown request") {
		msg := strings.TrimSpace(errOut)
		if msg == "" {
			msg = strings.TrimSpace(out)
		}
		if msg == "" {
			msg = fmt.Sprintf("rc=%d", rc)
		}
		return false, "Hyprland設定失敗: " + msg
	}
	return true, ""
}

func (c *controller) applyBrightness(enable bool, capPct int, st *State) (bool, string) {
	bctl := c.lookPath("brightnessctl")
	if bctl == "" {
		return false, ""
	}
	if enable {
		rc1, curS, _ := c.runCmd([]string{bctl, "get"}, 3*time.Second)
		rc2, maxS, _ := c.runCmd([]string{bctl, "max"}, 3*time.Second)
		curVal, err1 := strconv.Atoi(curS)
		maxVal, err2 := strconv.Atoi(maxS)
		if rc1 != 0 || rc2 != 0 || err1 != nil || err2 != nil || curVal < 0 || maxVal < 0 {
			return false, ""
		}
		if maxVal < 1 {
			maxVal = 1
		}
		targetVal := int(math.Round(float64(maxVal) * float64(capPct) / 100.0))
		if targetVal < 1 {
			targetVal = 1
		}
		if curVal > targetVal {
			saved := curVal
			st.SavedBrightness = &saved
			rc, _, errOut := c.runCmd([]string{bctl, "set", strconv.Itoa(targetVal)}, 3*time.Second)
			if rc != 0 {
				st.SavedBrightness = nil
				if errOut == "" {
					errOut = fmt.Sprintf("rc=%d", rc)
				}
				return false, "輝度変更失敗: " + errOut
			}
			return true, ""
		}
		st.SavedBrightness = nil
		return true, ""
	}

	saved := st.SavedBrightness
	st.SavedBrightness = nil
	if saved != nil && *saved > 0 {
		rc, _, errOut := c.runCmd([]string{bctl, "set", strconv.Itoa(*saved)}, 3*time.Second)
		if rc != 0 {
			if errOut == "" {
				errOut = fmt.Sprintf("rc=%d", rc)
			}
			return false, "輝度復帰失敗: " + errOut
		}
	}
	return true, ""
}

func (c *controller) applyBluetooth(enable bool, st *State) (bool, string) {
	bt := c.lookPath("bluetoothctl")
	if bt == "" {
		return false, ""
	}
	if enable {
		rc, out, _ := c.runCmd([]string{bt, "show"}, 4*time.Second)
		if rc != 0 || !strings.Contains(out, "Powered: yes") {
			st.BTPoweredOff = false
			return false, ""
		}
		rcC, outC, _ := c.runCmd([]string{bt, "devices", "Connected"}, 4*time.Second)
		if rcC == 0 {
			for _, line := range strings.Split(outC, "\n") {
				if strings.HasPrefix(strings.TrimSpace(line), "Device ") {
					st.BTPoweredOff = false
					return false, ""
				}
			}
		}
		rcOff, _, errOut := c.runCmd([]string{bt, "power", "off"}, 5*time.Second)
		if rcOff != 0 {
			if errOut == "" {
				errOut = fmt.Sprintf("rc=%d", rcOff)
			}
			return false, "Bluetooth停止失敗: " + errOut
		}
		st.BTPoweredOff = true
		return true, ""
	}

	wasOff := st.BTPoweredOff
	st.BTPoweredOff = false
	if wasOff {
		rcOn, _, errOut := c.runCmd([]string{bt, "power", "on"}, 5*time.Second)
		if rcOn != 0 {
			if errOut == "" {
				errOut = fmt.Sprintf("rc=%d", rcOn)
			}
			return false, "Bluetooth復帰失敗: " + errOut
		}
	}
	return true, ""
}

// parseActiveStates strips blank separator lines emitted by `systemctl show`
// when querying multiple units at once.
func parseActiveStates(out string) []string {
	var states []string
	for _, line := range strings.Split(out, "\n") {
		s := strings.TrimSpace(line)
		if s != "" {
			states = append(states, s)
		}
	}
	return states
}

func (c *controller) applyServices(enable bool, st *State) (bool, string) {
	return c.applyServicesList(enable, defaultServices, st)
}

func (c *controller) applyServicesList(enable bool, units []string, st *State) (bool, string) {
	if enable {
		args := append([]string{"systemctl", "--user", "show", "-p", "ActiveState", "--value"}, units...)
		rc, out, _ := c.runCmd(args, 3*time.Second)
		if rc != 0 {
			st.PausedServices = []string{}
			return false, ""
		}
		states := parseActiveStates(out)
		activeUnits := []string{}
		for i, unit := range units {
			if i >= len(states) {
				break
			}
			state := states[i]
			if state == "active" || state == "activating" {
				activeUnits = append(activeUnits, unit)
			}
		}
		if len(activeUnits) > 0 {
			stopArgs := append([]string{"systemctl", "--user", "stop", "--no-block"}, activeUnits...)
			rcStop, _, errOut := c.runCmd(stopArgs, 4*time.Second)
			if rcStop != 0 {
				st.PausedServices = []string{}
				if errOut == "" {
					errOut = fmt.Sprintf("rc=%d", rcStop)
				}
				return false, "裏方サービス停止失敗: " + errOut
			}
		}
		st.PausedServices = activeUnits
		return true, ""
	}

	paused := slices.Clone(st.PausedServices)
	st.PausedServices = []string{}
	if len(paused) > 0 {
		slices.Reverse(paused)
		startArgs := append([]string{"systemctl", "--user", "start", "--no-block"}, paused...)
		c.runCmd(startArgs, 4*time.Second)
	}
	return true, ""
}

// reapStragglerServices catches units that started shortly after turnOn
// (e.g. login-time dependency chains like jquake / warp-taskbar).
func (c *controller) reapStragglerServices(st *State) bool {
	units := defaultServices
	if st.Performance && !st.Active {
		units = perfServices
	}
	args := append([]string{"systemctl", "--user", "show", "-p", "ActiveState", "--value"}, units...)
	rc, out, _ := c.runCmd(args, 3*time.Second)
	if rc != 0 {
		return false
	}
	states := parseActiveStates(out)
	extra := []string{}
	for i, unit := range units {
		if i >= len(states) {
			break
		}
		state := states[i]
		if (state == "active" || state == "activating") && !slices.Contains(st.PausedServices, unit) {
			extra = append(extra, unit)
		}
	}
	if len(extra) == 0 {
		return false
	}
	stopArgs := append([]string{"systemctl", "--user", "stop", "--no-block"}, extra...)
	if rcStop, _, _ := c.runCmd(stopArgs, 4*time.Second); rcStop != 0 {
		return false
	}
	pausedSet := map[string]bool{}
	for _, u := range st.PausedServices {
		pausedSet[u] = true
	}
	for _, u := range extra {
		pausedSet[u] = true
	}
	ordered := make([]string, 0, len(pausedSet))
	for _, u := range units {
		if pausedSet[u] {
			ordered = append(ordered, u)
		}
	}
	st.PausedServices = ordered
	return true
}

func (c *controller) buildStatus(cfg Config, st State) StatusPayload {
	mode := "normal"
	if st.Active {
		mode = "power-save"
	} else if st.Performance {
		mode = "performance"
	}
	reason := st.Reason
	if reason == "" {
		if st.Active {
			reason = "manual"
		} else if st.Performance {
			reason = "performance"
		} else {
			reason = "off"
		}
	}
	paused := st.PausedServices
	if paused == nil {
		paused = []string{}
	}
	return StatusPayload{
		Active:          st.Active,
		Performance:     st.Performance,
		Mode:            mode,
		Reason:          reason,
		Applied:         st.Applied,
		PausedServices:  paused,
		SavedBrightness: st.SavedBrightness,
		BTPoweredOff:    st.BTPoweredOff,
		Error:           st.Error,
		Config:          cfg,
		Battery:         c.readBatteryInfo(),
		UpdatedAt:       c.now().Unix(),
	}
}

func (c *controller) writeStatus(cfg Config, st State) StatusPayload {
	payload := c.buildStatus(cfg, st)
	_ = atomicWriteJSON(c.statusFile, payload)
	return payload
}

func (c *controller) turnOn(reason string, notify bool) StatusPayload {
	cfg := c.loadConfig()
	st := c.loadState()
	if st.Active {
		return c.writeStatus(cfg, st)
	}
	if st.Performance {
		c.turnOff("manual", false)
		st = c.loadState()
	}

	var errs []string
	var applied Applied

	if cfg.Hyprland {
		ok, errStr := c.applyHyprland(true, &st)
		applied.Hyprland = ok
		if errStr != "" {
			errs = append(errs, errStr)
		}
	}
	if cfg.Brightness && reason != "lid-closed" {
		ok, errStr := c.applyBrightness(true, cfg.BrightnessCap, &st)
		applied.Brightness = ok
		if errStr != "" {
			errs = append(errs, errStr)
		}
	}
	if cfg.CPU {
		ok, errStr := c.applyCPU(true)
		applied.CPU = ok
		if errStr != "" {
			errs = append(errs, errStr)
		}
	}
	if cfg.Services {
		ok, errStr := c.applyServices(true, &st)
		applied.Services = ok
		if errStr != "" {
			errs = append(errs, errStr)
		}
	}
	if cfg.Bluetooth {
		ok, errStr := c.applyBluetooth(true, &st)
		applied.Bluetooth = ok
		if errStr != "" {
			errs = append(errs, errStr)
		}
	}

	st.Active = true
	st.Performance = false
	st.Reason = reason
	st.AppliedAt = c.now().Unix()
	st.Applied = applied
	st.ManualDismissLowBattery = false
	if len(errs) > 0 {
		joined := strings.Join(errs, " / ")
		st.Error = &joined
	} else {
		st.Error = nil
	}
	c.saveState(st)
	payload := c.writeStatus(cfg, st)

	if notify {
		var parts []string
		if applied.CPU {
			parts = append(parts, "CPU省電力")
		}
		if applied.Hyprland {
			parts = append(parts, "描画軽量化")
		}
		if applied.Brightness && st.SavedBrightness != nil {
			parts = append(parts, fmt.Sprintf("輝度%d%%", cfg.BrightnessCap))
		}
		if applied.Bluetooth && st.BTPoweredOff {
			parts = append(parts, "BTオフ")
		}
		if applied.Services && len(st.PausedServices) > 0 {
			parts = append(parts, fmt.Sprintf("裏方%d件停止", len(st.PausedServices)))
		}
		detail := "有効化しました"
		if len(parts) > 0 {
			detail = strings.Join(parts, "・")
		}
		title := "省電力モード ON"
		switch reason {
		case "low-battery":
			title = "省電力モード ON（バッテリー低下）"
		case "lid-closed":
			title = "省電力モード ON（蓋閉じ連動）"
		}
		c.notify(title, detail)
	}
	return payload
}

func (c *controller) turnOff(reason string, notify bool) StatusPayload {
	cfg := c.loadConfig()
	st := c.loadState()
	if !st.Active && !st.Performance {
		return c.writeStatus(cfg, st)
	}
	if reason == "lid-open" && st.Reason != "lid-closed" {
		return c.writeStatus(cfg, st)
	}
	if reason == "gamemode" && st.Reason != "gamemode" {
		// GameMode releasing its PPD hold on game exit can reset governor/EPP;
		// re-assert performance hardware tuning when manual perf mode stays active.
		if st.Performance && !st.Active {
			c.applyPerformance(true)
		}
		return c.writeStatus(cfg, st)
	}

	wasPerf := st.Performance && !st.Active
	var errs []string
	applied := st.Applied

	if st.Active {
		if applied.Hyprland {
			if _, errStr := c.applyHyprland(false, &st); errStr != "" {
				errs = append(errs, errStr)
			}
		}
		if applied.Brightness {
			if _, errStr := c.applyBrightness(false, cfg.BrightnessCap, &st); errStr != "" {
				errs = append(errs, errStr)
			}
		}
		if applied.CPU {
			if _, errStr := c.applyCPU(false); errStr != "" {
				errs = append(errs, errStr)
			}
		}
		if applied.Services {
			if _, errStr := c.applyServices(false, &st); errStr != "" {
				errs = append(errs, errStr)
			}
		}
		if applied.Bluetooth {
			if _, errStr := c.applyBluetooth(false, &st); errStr != "" {
				errs = append(errs, errStr)
			}
		}
	} else if st.Performance {
		if applied.Hyprland {
			if _, errStr := c.applyHyprlandOptions(false, perfHyprOptions, &st); errStr != "" {
				errs = append(errs, errStr)
			}
		}
		if _, errStr := c.applyPerformance(false); errStr != "" {
			errs = append(errs, errStr)
		}
		if applied.Services {
			if _, errStr := c.applyServices(false, &st); errStr != "" {
				errs = append(errs, errStr)
			}
		}
	}

	bat := c.readBatteryInfo()
	st.Active = false
	st.Performance = false
	st.Reason = "off"
	st.Applied = Applied{}
	if !wasPerf && reason == "manual" && bat.Present && !bat.ACOnline && bat.Capacity != nil && *bat.Capacity <= cfg.LowBatteryThreshold {
		st.ManualDismissLowBattery = true
	} else if reason == "ac" {
		st.ManualDismissLowBattery = false
	}

	if len(errs) > 0 {
		joined := strings.Join(errs, " / ")
		st.Error = &joined
	} else {
		st.Error = nil
	}
	c.saveState(st)
	payload := c.writeStatus(cfg, st)

	if notify {
		title := "省電力モード OFF"
		if wasPerf {
			title = "パフォーマンスモード OFF"
			if reason == "gamemode" {
				title = "パフォーマンスモード OFF（ゲーム終了）"
			}
		} else {
			switch reason {
			case "ac":
				title = "省電力モード OFF（AC接続）"
			case "lid-open":
				title = "省電力モード OFF（蓋開き復帰）"
			}
		}
		c.notify(title, "通常モードに復帰しました")
	}
	return payload
}

func (c *controller) turnPerfOn(notify bool) StatusPayload {
	return c.turnPerfOnWithReason("performance", notify)
}

func (c *controller) turnPerfOnWithReason(reason string, notify bool) StatusPayload {
	if reason == "" {
		reason = "performance"
	}
	cfg := c.loadConfig()
	st := c.loadState()
	if st.Performance && !st.Active {
		return c.writeStatus(cfg, st)
	}
	if st.Active {
		c.turnOff("manual", false)
		st = c.loadState()
	}

	var errs []string
	var applied Applied

	okCPU, errCPU := c.applyPerformance(true)
	applied.CPU = okCPU
	if errCPU != "" {
		errs = append(errs, errCPU)
	}
	if cfg.PerfHyprland {
		okH, errH := c.applyHyprlandOptions(true, perfHyprOptions, &st)
		applied.Hyprland = okH
		if errH != "" {
			errs = append(errs, errH)
		}
	}
	if cfg.PerfServices {
		okS, errS := c.applyServicesList(true, perfServices, &st)
		applied.Services = okS
		if errS != "" {
			errs = append(errs, errS)
		}
	}

	perfActive := applied.CPU || applied.Hyprland || applied.Services
	st.Active = false
	st.Performance = perfActive
	if perfActive {
		st.Reason = reason
	} else {
		st.Reason = "off"
	}
	st.AppliedAt = c.now().Unix()
	st.Applied = applied
	if len(errs) > 0 {
		joined := strings.Join(errs, " / ")
		st.Error = &joined
	} else {
		st.Error = nil
	}
	c.saveState(st)
	payload := c.writeStatus(cfg, st)

	if notify && perfActive {
		var parts []string
		if applied.CPU {
			parts = append(parts, "CPU/iGPU/カーネル最大性能")
		}
		if applied.Hyprland {
			parts = append(parts, "描画軽量化+DirectScanout")
		}
		if applied.Services && len(st.PausedServices) > 0 {
			parts = append(parts, fmt.Sprintf("裏方%d件停止", len(st.PausedServices)))
		}
		detail := "最大性能に設定しました"
		if len(parts) > 0 {
			detail = strings.Join(parts, "・")
		}
		title := "パフォーマンスモード ON"
		if reason == "gamemode" {
			title = "パフォーマンスモード ON（ゲーム連動）"
		}
		c.notify(title, detail)
	}
	return payload
}

func parseBool(raw string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "1", "true", "yes", "on":
		return true, nil
	case "0", "false", "no", "off":
		return false, nil
	default:
		return false, fmt.Errorf("invalid boolean: %s", raw)
	}
}

func (c *controller) setConfigKey(key, rawValue string) (StatusPayload, error) {
	norm := strings.ReplaceAll(key, "-", "_")
	cfg := c.loadConfig()
	st := c.loadState()

	switch norm {
	case "cpu", "hyprland", "brightness", "bluetooth", "services",
		"perf_hyprland", "perf_services",
		"auto_on_low_battery", "auto_off_on_ac", "show_bar_icon":
		val, err := parseBool(rawValue)
		if err != nil {
			return StatusPayload{}, err
		}
		var oldVal bool
		switch norm {
		case "cpu":
			oldVal, cfg.CPU = cfg.CPU, val
		case "hyprland":
			oldVal, cfg.Hyprland = cfg.Hyprland, val
		case "brightness":
			oldVal, cfg.Brightness = cfg.Brightness, val
		case "bluetooth":
			oldVal, cfg.Bluetooth = cfg.Bluetooth, val
		case "services":
			oldVal, cfg.Services = cfg.Services, val
		case "perf_hyprland":
			oldVal, cfg.PerfHyprland = cfg.PerfHyprland, val
		case "perf_services":
			oldVal, cfg.PerfServices = cfg.PerfServices, val
		case "auto_on_low_battery":
			oldVal, cfg.AutoOnLowBattery = cfg.AutoOnLowBattery, val
		case "auto_off_on_ac":
			oldVal, cfg.AutoOffOnAC = cfg.AutoOffOnAC, val
		case "show_bar_icon":
			oldVal, cfg.ShowBarIcon = cfg.ShowBarIcon, val
		}
		c.saveConfig(cfg)

		if st.Active && val != oldVal {
			var errStr string
			switch norm {
			case "cpu":
				ok, e := c.applyCPU(val)
				errStr = e
				st.Applied.CPU = val && ok
			case "hyprland":
				ok, e := c.applyHyprland(val, &st)
				errStr = e
				st.Applied.Hyprland = val && ok
			case "brightness":
				if st.Reason != "lid-closed" {
					ok, e := c.applyBrightness(val, cfg.BrightnessCap, &st)
					errStr = e
					st.Applied.Brightness = val && ok
				}
			case "bluetooth":
				ok, e := c.applyBluetooth(val, &st)
				errStr = e
				st.Applied.Bluetooth = val && ok
			case "services":
				ok, e := c.applyServices(val, &st)
				errStr = e
				st.Applied.Services = val && ok
			}
			if errStr != "" {
				st.Error = &errStr
			} else {
				st.Error = nil
			}
			c.saveState(st)
		} else if st.Performance && val != oldVal {
			var errStr string
			switch norm {
			case "perf_hyprland":
				ok, e := c.applyHyprlandOptions(val, perfHyprOptions, &st)
				errStr = e
				st.Applied.Hyprland = val && ok
			case "perf_services":
				ok, e := c.applyServicesList(val, perfServices, &st)
				errStr = e
				st.Applied.Services = val && ok
			}
			if errStr != "" {
				st.Error = &errStr
			} else {
				st.Error = nil
			}
			c.saveState(st)
		}

	case "brightness_cap", "low_battery_threshold":
		v, err := strconv.Atoi(strings.TrimSpace(rawValue))
		if err != nil {
			return StatusPayload{}, fmt.Errorf("invalid integer for %s: %w", key, err)
		}
		if norm == "brightness_cap" {
			cfg.BrightnessCap = clampInt(v, 5, 100)
			c.saveConfig(cfg)
			if st.Active && st.Reason != "lid-closed" && cfg.Brightness {
				if bctl := c.lookPath("brightnessctl"); bctl != "" {
					rc1, curS, _ := c.runCmd([]string{bctl, "get"}, 3*time.Second)
					rc2, maxS, _ := c.runCmd([]string{bctl, "max"}, 3*time.Second)
					curVal, err1 := strconv.Atoi(curS)
					maxVal, err2 := strconv.Atoi(maxS)
					if rc1 == 0 && rc2 == 0 && err1 == nil && err2 == nil {
						if maxVal < 1 {
							maxVal = 1
						}
						if st.SavedBrightness == nil {
							saved := curVal
							st.SavedBrightness = &saved
						}
						targetVal := int(math.Round(float64(maxVal) * float64(cfg.BrightnessCap) / 100.0))
						if targetVal < 1 {
							targetVal = 1
						}
						c.runCmd([]string{bctl, "set", strconv.Itoa(targetVal)}, 3*time.Second)
						st.Applied.Brightness = true
						c.saveState(st)
					}
				}
			}
		} else {
			cfg.LowBatteryThreshold = clampInt(v, 5, 80)
			c.saveConfig(cfg)
		}

	default:
		return StatusPayload{}, fmt.Errorf("unknown config key: %s", key)
	}

	return c.writeStatus(cfg, st), nil
}

func (c *controller) withLock(fn func() error) error {
	if err := os.MkdirAll(filepath.Dir(c.lockFile), 0o755); err != nil {
		return err
	}
	f, err := os.OpenFile(c.lockFile, os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	defer syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
	return fn()
}

func (c *controller) watchTick(prevAC *bool) {
	cfg := c.loadConfig()
	st := c.loadState()
	bat := c.readBatteryInfo()

	acNow := bat.ACOnline
	discharging := bat.Present && !acNow

	if st.ManualDismissLowBattery {
		if acNow || (bat.Capacity != nil && *bat.Capacity > cfg.LowBatteryThreshold+5) {
			st.ManualDismissLowBattery = false
			c.saveState(st)
		}
	}

	if cfg.AutoOffOnAC && prevAC != nil && !*prevAC && acNow && st.Active {
		c.turnOff("ac", true)
		return
	}

	if cfg.AutoOnLowBattery && discharging && bat.Capacity != nil &&
		*bat.Capacity <= cfg.LowBatteryThreshold && !st.Active && !st.ManualDismissLowBattery {
		c.turnOn("low-battery", true)
		return
	}

	if (st.Active || st.Performance) && st.Applied.Services && st.AppliedAt > 0 && c.now().Unix()-st.AppliedAt <= 30 {
		if c.reapStragglerServices(&st) {
			c.saveState(st)
		}
	}

	c.writeStatus(cfg, st)
}

func (c *controller) watchLoop(interval time.Duration) int {
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	var prevAC *bool
	runOnce := func() {
		if err := c.withLock(func() error {
			acNow := c.readBatteryInfo().ACOnline
			c.watchTick(prevAC)
			v := acNow
			prevAC = &v
			return nil
		}); err != nil {
			fmt.Fprintf(os.Stderr, "power-save watch error: %v\n", err)
		}
	}

	runOnce()
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-sigCh:
			return 0
		case <-ticker.C:
			runOnce()
		}
	}
}

func formatHuman(p StatusPayload) string {
	state := "OFF"
	if p.Active {
		state = "ON"
	} else if p.Performance {
		state = "PERFORMANCE"
	}
	batStr := "N/A"
	if p.Battery.Capacity != nil {
		batStr = fmt.Sprintf("%d%% (%s)", *p.Battery.Capacity, p.Battery.Status)
	}
	lines := []string{fmt.Sprintf("power-save: %s (mode=%s, reason=%s, battery=%s)", state, p.Mode, p.Reason, batStr)}
	if p.Active || p.Performance {
		var parts []string
		if p.Applied.CPU {
			parts = append(parts, "cpu")
		}
		if p.Applied.Hyprland {
			parts = append(parts, "hyprland")
		}
		if p.Applied.Brightness {
			parts = append(parts, "brightness")
		}
		if p.Applied.Bluetooth {
			parts = append(parts, "bluetooth")
		}
		if p.Applied.Services {
			parts = append(parts, "services")
		}
		if len(parts) == 0 {
			lines = append(lines, "  applied: none")
		} else {
			lines = append(lines, "  applied: "+strings.Join(parts, ", "))
		}
		if len(p.PausedServices) > 0 {
			lines = append(lines, "  paused:  "+strings.Join(p.PausedServices, ", "))
		}
	}
	if p.Error != nil && *p.Error != "" {
		lines = append(lines, "  error:   "+*p.Error)
	}
	return strings.Join(lines, "\n")
}

var gamingDefaultEnv = [][2]string{
	{"MESA_SHADER_CACHE_MAX_SIZE", "12G"},
	{"MESA_VK_ENABLE_SUBMIT_THREAD", "0"},
	{"MESA_VK_WSI_PRESENT_MODE", "immediate"},
	{"DXVK_STATE_CACHE", "1"},
	{"DXVK_ASYNC", "1"},
	{"DXVK_GPLASYNCCACHE", "1"},
	{"DXVK_ENABLE_NVAPI", "0"},
	{"PROTON_DISABLE_NVAPI", "1"},
	{"PROTON_ENABLE_NVAPI", "0"},
	{"WINE_HDR_COLORSPACE_LAYER", "0"},
	{"STAGING_SHARED_MEMORY", "1"},
	{"WINE_FULLSCREEN_FSR", "1"},
	{"WINE_FULLSCREEN_FSR_STRENGTH", "2"},
	{"vblank_mode", "0"},
}

type runOptions struct {
	fsr        string // "", "off", "720p", "540p", or "WxH"
	fps        int
	mangohud   bool
	noGameMode bool
	noPerf     bool
	notify     bool
	cmd        []string
}

func parseRunOptions(args []string) (runOptions, error) {
	opts := runOptions{notify: true}
	i := 0
	for i < len(args) {
		a := args[i]
		if a == "--" {
			i++
			break
		}
		if !strings.HasPrefix(a, "-") {
			break
		}
		switch {
		case a == "--no-notify":
			opts.notify = false
		case a == "--no-gamemode":
			opts.noGameMode = true
		case a == "--no-perf":
			opts.noPerf = true
		case a == "--mangohud":
			opts.mangohud = true
		case a == "--fsr" && i+1 < len(args):
			i++
			opts.fsr = strings.ToLower(strings.TrimSpace(args[i]))
		case strings.HasPrefix(a, "--fsr="):
			opts.fsr = strings.ToLower(strings.TrimSpace(strings.TrimPrefix(a, "--fsr=")))
		case a == "--fps" && i+1 < len(args):
			i++
			n, err := strconv.Atoi(strings.TrimSpace(args[i]))
			if err != nil || n <= 0 {
				return opts, fmt.Errorf("invalid --fps value: %s", args[i])
			}
			opts.fps = n
		case strings.HasPrefix(a, "--fps="):
			raw := strings.TrimSpace(strings.TrimPrefix(a, "--fps="))
			n, err := strconv.Atoi(raw)
			if err != nil || n <= 0 {
				return opts, fmt.Errorf("invalid --fps value: %s", raw)
			}
			opts.fps = n
		default:
			return opts, fmt.Errorf("unknown run flag: %s", a)
		}
		i++
	}
	opts.cmd = args[i:]
	if len(opts.cmd) == 0 {
		return opts, errors.New("usage: power-save run [--fsr 720p|540p|WxH|off] [--fps N] [--mangohud] [--no-gamemode] [--no-perf] [--] <command> [args...]")
	}
	return opts, nil
}

func resolveFSRDims(spec string) (int, int, bool, error) {
	switch spec {
	case "", "off", "none", "0":
		return 0, 0, false, nil
	case "720p", "720":
		return 1280, 720, true, nil
	case "540p", "540":
		return 960, 540, true, nil
	case "600p", "600":
		return 1066, 600, true, nil
	case "480p", "480":
		return 854, 480, true, nil
	default:
		parts := strings.Split(spec, "x")
		if len(parts) != 2 {
			return 0, 0, false, fmt.Errorf("invalid --fsr preset (use 720p, 540p, off, or WxH): %s", spec)
		}
		w, err1 := strconv.Atoi(parts[0])
		h, err2 := strconv.Atoi(parts[1])
		if err1 != nil || err2 != nil || w < 320 || h < 200 {
			return 0, 0, false, fmt.Errorf("invalid --fsr dimensions: %s", spec)
		}
		return w, h, true, nil
	}
}

func (c *controller) buildRunCommand(opts runOptions) ([]string, error) {
	w, h, useFSR, err := resolveFSRDims(opts.fsr)
	if err != nil {
		return nil, err
	}

	var prefix []string
	if useFSR {
		if gs := c.lookPath("gamescope"); gs != "" {
			prefix = append(prefix, gs,
				"-w", strconv.Itoa(w),
				"-h", strconv.Itoa(h),
				"-W", "1920",
				"-H", "1080",
				"-F", "fsr",
				"--fsr-sharpness", "2",
				"-f",
			)
			if opts.fps > 0 {
				prefix = append(prefix, "-r", strconv.Itoa(opts.fps))
			}
			prefix = append(prefix, "--")
		}
	}
	if !opts.noGameMode {
		if gm := c.lookPath("gamemoderun"); gm != "" {
			prefix = append(prefix, gm)
		}
	}
	if opts.mangohud {
		if mh := c.lookPath("mangohud"); mh != "" {
			prefix = append(prefix, mh)
		}
	}
	return append(prefix, opts.cmd...), nil
}

func buildGamingEnv(base []string) []string {
	existing := make(map[string]bool, len(base))
	for _, kv := range base {
		if idx := strings.IndexByte(kv, '='); idx > 0 {
			existing[kv[:idx]] = true
		}
	}
	out := slices.Clone(base)
	for _, pair := range gamingDefaultEnv {
		if !existing[pair[0]] {
			out = append(out, pair[0]+"="+pair[1])
		}
	}
	return out
}

func (c *controller) runGame(args []string) int {
	opts, err := parseRunOptions(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "power-save: %v\n", err)
		return 2
	}
	argv, err := c.buildRunCommand(opts)
	if err != nil {
		fmt.Fprintf(os.Stderr, "power-save: %v\n", err)
		return 2
	}

	prevMode := "normal"
	switchedPerf := false
	if !opts.noPerf {
		if err := c.withLock(func() error {
			st := c.loadState()
			if st.Active {
				prevMode = "power-save"
			} else if st.Performance {
				prevMode = "performance"
			}
			if !st.Performance {
				c.turnPerfOn(opts.notify)
				switchedPerf = true
			}
			return nil
		}); err != nil {
			fmt.Fprintf(os.Stderr, "power-save: failed to enable performance mode: %v\n", err)
		}
	}

	restoreMode := func() {
		if !switchedPerf {
			return
		}
		_ = c.withLock(func() error {
			switch prevMode {
			case "power-save":
				c.turnOn("manual", opts.notify)
			default:
				c.turnOff("manual", opts.notify)
			}
			return nil
		})
	}
	defer restoreMode()

	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Env = buildGamingEnv(os.Environ())

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)

	if err := cmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "power-save: failed to start %s: %v\n", argv[0], err)
		return 127
	}

	doneCh := make(chan error, 1)
	go func() {
		doneCh <- cmd.Wait()
	}()

	var waitErr error
	select {
	case waitErr = <-doneCh:
	case sig := <-sigCh:
		if cmd.Process != nil {
			_ = cmd.Process.Signal(sig)
		}
		waitErr = <-doneCh
	}

	if waitErr == nil {
		return 0
	}
	var exitErr *exec.ExitError
	if errors.As(waitErr, &exitErr) {
		return exitErr.ExitCode()
	}
	return 1
}

func main() {
	args := os.Args[1:]
	jsonOut := false
	var rest []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--json" {
			jsonOut = true
			continue
		}
		if a == "run" && len(rest) == 0 {
			rest = append(rest, args[i:]...)
			break
		}
		rest = append(rest, a)
	}

	cmd := "status"
	if len(rest) > 0 {
		cmd = rest[0]
		rest = rest[1:]
	}

	c := newController()

	switch cmd {
	case "-h", "--help", "help":
		fmt.Println("Usage: power-save [--json] {on|off|toggle|perf [on|off|toggle]|mode <normal|power-save|performance>|run [--fsr 720p|540p|WxH|off] [--fps N] [--mangohud] [--] <cmd...>|status|config set <k> <v>|watch}")
		return
	case "run":
		os.Exit(c.runGame(rest))
	case "watch":
		interval := 15 * time.Second
		for i := 0; i < len(rest); i++ {
			if rest[i] == "--interval" && i+1 < len(rest) {
				i++
				if sec, err := strconv.ParseFloat(rest[i], 64); err == nil && sec > 0 {
					interval = time.Duration(sec * float64(time.Second))
				}
			} else if strings.HasPrefix(rest[i], "--interval=") {
				if sec, err := strconv.ParseFloat(strings.TrimPrefix(rest[i], "--interval="), 64); err == nil && sec > 0 {
					interval = time.Duration(sec * float64(time.Second))
				}
			}
		}
		os.Exit(c.watchLoop(interval))
	}

	var payload StatusPayload
	err := c.withLock(func() error {
		switch cmd {
		case "on":
			reason := "manual"
			notify := true
			for i := 0; i < len(rest); i++ {
				switch {
				case rest[i] == "--no-notify":
					notify = false
				case rest[i] == "--reason" && i+1 < len(rest):
					i++
					reason = rest[i]
				case strings.HasPrefix(rest[i], "--reason="):
					reason = strings.TrimPrefix(rest[i], "--reason=")
				}
			}
			if reason != "manual" && reason != "low-battery" && reason != "lid-closed" {
				return fmt.Errorf("invalid --reason: %s", reason)
			}
			payload = c.turnOn(reason, notify)
		case "off":
			reason := "manual"
			notify := true
			for i := 0; i < len(rest); i++ {
				switch {
				case rest[i] == "--no-notify":
					notify = false
				case rest[i] == "--reason" && i+1 < len(rest):
					i++
					reason = rest[i]
				case strings.HasPrefix(rest[i], "--reason="):
					reason = strings.TrimPrefix(rest[i], "--reason=")
				}
			}
			if reason != "manual" && reason != "ac" && reason != "lid-open" && reason != "gamemode" {
				return fmt.Errorf("invalid --reason: %s", reason)
			}
			payload = c.turnOff(reason, notify)
		case "toggle":
			notify := !slices.Contains(rest, "--no-notify")
			st := c.loadState()
			if st.Active || st.Performance {
				payload = c.turnOff("manual", notify)
			} else {
				payload = c.turnOn("manual", notify)
			}
		case "perf", "performance":
			notify := true
			reason := ""
			sub := "on"
			subSet := false
			for i := 0; i < len(rest); i++ {
				switch {
				case rest[i] == "--no-notify":
					notify = false
				case rest[i] == "--reason" && i+1 < len(rest):
					i++
					reason = rest[i]
				case strings.HasPrefix(rest[i], "--reason="):
					reason = strings.TrimPrefix(rest[i], "--reason=")
				case !subSet:
					sub = rest[i]
					subSet = true
				}
			}
			if reason != "" && reason != "performance" && reason != "manual" && reason != "gamemode" {
				return fmt.Errorf("invalid --reason: %s", reason)
			}
			switch sub {
			case "on":
				onReason := reason
				if onReason == "" || onReason == "manual" {
					onReason = "performance"
				}
				payload = c.turnPerfOnWithReason(onReason, notify)
			case "off":
				offReason := reason
				if offReason == "" || offReason == "performance" {
					offReason = "manual"
				}
				if c.loadState().Performance {
					payload = c.turnOff(offReason, notify)
				} else {
					payload = c.writeStatus(c.loadConfig(), c.loadState())
				}
			case "toggle":
				if c.loadState().Performance {
					payload = c.turnOff("manual", notify)
				} else {
					payload = c.turnPerfOn(notify)
				}
			default:
				return fmt.Errorf("usage: power-save perf [on|off|toggle] [--reason gamemode]")
			}
		case "mode":
			notify := !slices.Contains(rest, "--no-notify")
			target := ""
			for _, a := range rest {
				if a != "--no-notify" {
					target = a
					break
				}
			}
			switch target {
			case "normal", "balanced", "off":
				payload = c.turnOff("manual", notify)
			case "power-save", "eco":
				payload = c.turnOn("manual", notify)
			case "performance", "perf":
				payload = c.turnPerfOn(notify)
			default:
				return fmt.Errorf("usage: power-save mode <normal|power-save|performance>")
			}
		case "config":
			if len(rest) != 3 || rest[0] != "set" {
				return errors.New("usage: power-save config set <key> <value>")
			}
			var setErr error
			payload, setErr = c.setConfigKey(rest[1], rest[2])
			return setErr
		case "status":
			payload = c.writeStatus(c.loadConfig(), c.loadState())
		default:
			return fmt.Errorf("unknown subcommand: %s", cmd)
		}
		return nil
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "power-save: %v\n", err)
		os.Exit(1)
	}

	if jsonOut {
		b, err := encodeJSON(payload, false)
		if err != nil {
			fmt.Fprintf(os.Stderr, "power-save: %v\n", err)
			os.Exit(1)
		}
		os.Stdout.Write(b)
	} else {
		fmt.Println(formatHuman(payload))
	}
}
