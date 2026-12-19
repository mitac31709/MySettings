package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newTestController(t *testing.T, runner cmdRunner) *controller {
	t.Helper()
	tmp := t.TempDir()
	return &controller{
		sysPSDir:   filepath.Join(tmp, "power_supply"),
		configFile: filepath.Join(tmp, "config.json"),
		stateFile:  filepath.Join(tmp, "state.json"),
		statusFile: filepath.Join(tmp, "status.json"),
		lockFile:   filepath.Join(tmp, "lock"),
		runCmd:     runner,
		lookPath: func(name string) string {
			return "/bin/" + name
		},
		notify: func(string, string) {},
		now:    func() time.Time { return time.Unix(1700000000, 0) },
	}
}

func writePS(t *testing.T, root, dev, key, val string) {
	t.Helper()
	full := filepath.Join(root, dev, key)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(val+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestTurnOnAndOffRestoresState(t *testing.T) {
	var cmds [][]string
	c := newTestController(t, func(argv []string, _ time.Duration) (int, string, string) {
		cmds = append(cmds, argv)
		switch {
		case len(argv) >= 2 && strings.HasSuffix(argv[0], "brightnessctl") && argv[1] == "get":
			return 0, "800", ""
		case len(argv) >= 2 && strings.HasSuffix(argv[0], "brightnessctl") && argv[1] == "max":
			return 0, "1000", ""
		case len(argv) >= 2 && strings.HasSuffix(argv[0], "bluetoothctl") && argv[1] == "show":
			return 0, "Controller xx\n\tPowered: yes", ""
		case len(argv) >= 2 && strings.HasSuffix(argv[0], "bluetoothctl") && argv[1] == "devices":
			return 0, "", ""
		case len(argv) >= 3 && argv[0] == "systemctl" && argv[2] == "show":
			// Match real `systemctl show` output which inserts a blank line between units.
			return 0, strings.Join([]string{
				"active", "inactive", "active", "inactive", "inactive",
				"inactive", "inactive", "inactive", "inactive", "inactive", "inactive",
			}, "\n\n"), ""
		default:
			return 0, "", ""
		}
	})
	t.Setenv("HYPRLAND_INSTANCE_SIGNATURE", "")

	on := c.turnOn("manual", false)
	if !on.Active || !on.Applied.CPU || !on.Applied.Brightness || !on.Applied.Bluetooth || !on.Applied.Services {
		t.Fatalf("unexpected on payload: %+v", on)
	}
	if on.SavedBrightness == nil || *on.SavedBrightness != 800 {
		t.Fatalf("expected saved brightness 800, got %v", on.SavedBrightness)
	}
	if len(on.PausedServices) != 2 {
		t.Fatalf("expected 2 paused services, got %v", on.PausedServices)
	}

	off := c.turnOff("manual", false)
	if off.Active || off.Reason != "off" || off.SavedBrightness != nil || off.BTPoweredOff {
		t.Fatalf("unexpected off payload: %+v", off)
	}
	// Verify brightness restored to 800 and services restarted in reverse order
	sawRestoreBright := false
	sawReverseStart := false
	for _, cmd := range cmds {
		if len(cmd) == 3 && strings.HasSuffix(cmd[0], "brightnessctl") && cmd[1] == "set" && cmd[2] == "800" {
			sawRestoreBright = true
		}
		if len(cmd) == 6 && cmd[0] == "systemctl" && cmd[2] == "start" &&
			cmd[4] == "whatpulse.service" && cmd[5] == "activitywatch-watcher-wayland.service" {
			sawReverseStart = true
		}
	}
	if !sawRestoreBright || !sawReverseStart {
		t.Fatalf("missing restore commands: bright=%v reverseStart=%v cmds=%v", sawRestoreBright, sawReverseStart, cmds)
	}
}

func TestWatchAutoLowBatteryAndManualDismiss(t *testing.T) {
	c := newTestController(t, func([]string, time.Duration) (int, string, string) {
		return 0, "", ""
	})
	t.Setenv("HYPRLAND_INSTANCE_SIGNATURE", "")

	writePS(t, c.sysPSDir, "BAT0", "type", "Battery")
	writePS(t, c.sysPSDir, "BAT0", "capacity", "15")
	writePS(t, c.sysPSDir, "BAT0", "status", "Discharging")

	// Low battery triggers auto ON
	c.watchTick(nil)
	if !c.loadState().Active || c.loadState().Reason != "low-battery" {
		t.Fatalf("expected auto ON on low battery, got %+v", c.loadState())
	}

	// Manual OFF while still low sets manual_dismiss_low_battery
	c.turnOff("manual", false)
	if !c.loadState().ManualDismissLowBattery {
		t.Fatalf("expected manual_dismiss_low_battery=true")
	}

	// Subsequent watch tick does not immediately re-enable
	acFalse := false
	c.watchTick(&acFalse)
	if c.loadState().Active {
		t.Fatalf("should stay OFF after manual dismiss")
	}

	// Plugging in AC clears dismissal and auto-turns OFF when active
	writePS(t, c.sysPSDir, "AC", "type", "Mains")
	writePS(t, c.sysPSDir, "AC", "online", "1")
	c.turnOn("manual", false)
	c.watchTick(&acFalse)
	if c.loadState().Active {
		t.Fatalf("expected auto OFF on AC plug-in")
	}
}

func TestLidClosedPowerSaveSkipsBrightnessAndPreservesManual(t *testing.T) {
	sawBrightness := false
	c := newTestController(t, func(argv []string, _ time.Duration) (int, string, string) {
		if len(argv) > 0 && strings.HasSuffix(argv[0], "brightnessctl") {
			sawBrightness = true
		}
		return 0, "", ""
	})
	t.Setenv("HYPRLAND_INSTANCE_SIGNATURE", "")

	// Lid-closed ON applies CPU/services/etc. but skips brightness (managed by Capsomnia)
	on := c.turnOn("lid-closed", false)
	if !on.Active || on.Reason != "lid-closed" {
		t.Fatalf("expected active lid-closed, got %+v", on)
	}
	if on.Applied.Brightness || sawBrightness {
		t.Fatalf("lid-closed power-save must not touch brightness")
	}

	// Lid-open OFF turns off lid-closed power-save
	off := c.turnOff("lid-open", false)
	if off.Active || off.Reason != "off" {
		t.Fatalf("expected OFF on lid-open, got %+v", off)
	}

	// Lid-open OFF must NOT turn off manually enabled power-save
	c.turnOn("manual", false)
	stillOn := c.turnOff("lid-open", false)
	if !stillOn.Active || stillOn.Reason != "manual" {
		t.Fatalf("expected manual power-save to stay ON on lid-open, got %+v", stillOn)
	}
}

func TestWatchReapsLateStartingServicesWithinGraceWindow(t *testing.T) {
	now := time.Unix(1700000000, 0)
	showCalls := 0
	var stopped [][]string
	c := newTestController(t, func(argv []string, _ time.Duration) (int, string, string) {
		switch {
		case len(argv) >= 3 && argv[0] == "systemctl" && argv[2] == "show":
			showCalls++
			if showCalls == 1 {
				// First call during turnOn: only index 0 active (jquake/warp-taskbar not yet started)
				return 0, strings.Join([]string{
					"active", "inactive", "inactive", "inactive", "inactive",
					"inactive", "inactive", "inactive", "inactive", "inactive", "inactive",
				}, "\n\n"), ""
			}
			// Second call 10s later: warp-taskbar (idx 7) and jquake (idx 9) came up
			return 0, strings.Join([]string{
				"inactive", "inactive", "inactive", "inactive", "inactive",
				"inactive", "inactive", "active", "inactive", "active", "inactive",
			}, "\n\n"), ""
		case len(argv) >= 3 && argv[0] == "systemctl" && argv[2] == "stop":
			stopped = append(stopped, append([]string(nil), argv...))
			return 0, "", ""
		default:
			return 0, "", ""
		}
	})
	c.now = func() time.Time { return now }
	t.Setenv("HYPRLAND_INSTANCE_SIGNATURE", "")

	c.turnOn("lid-closed", false)
	now = now.Add(10 * time.Second)
	c.watchTick(nil)

	st := c.loadState()
	if len(st.PausedServices) != 3 {
		t.Fatalf("expected 3 paused services after reap, got %v (stopped=%v)", st.PausedServices, stopped)
	}
	if st.PausedServices[1] != "warp-taskbar.service" || st.PausedServices[2] != "jquake.service" {
		t.Fatalf("unexpected paused service order: %v", st.PausedServices)
	}
}

func TestPerformanceModeTransitions(t *testing.T) {
	var startedUnits []string
	c := newTestController(t, func(argv []string, _ time.Duration) (int, string, string) {
		if len(argv) >= 4 && argv[0] == "systemctl" && argv[1] == "start" {
			startedUnits = append(startedUnits, argv[len(argv)-1])
		}
		return 0, "", ""
	})
	t.Setenv("HYPRLAND_INSTANCE_SIGNATURE", "")

	// Enable performance mode from normal
	p := c.turnPerfOn(false)
	if !p.Performance || p.Active || p.Mode != "performance" {
		t.Fatalf("expected performance mode, got %+v", p)
	}
	if len(startedUnits) == 0 || startedUnits[len(startedUnits)-1] != "power-perf-cpu-on.service" {
		t.Fatalf("expected power-perf-cpu-on.service to start, got %v", startedUnits)
	}

	// Switching to power-save clears performance
	eco := c.turnOn("manual", false)
	if !eco.Active || eco.Performance || eco.Mode != "power-save" {
		t.Fatalf("expected power-save mode, got %+v", eco)
	}

	// Switching from power-save directly to performance turns off power-save then starts perf
	p2 := c.turnPerfOn(false)
	if !p2.Performance || p2.Active || p2.Mode != "performance" {
		t.Fatalf("expected performance mode after eco, got %+v", p2)
	}

	// Returning to normal turns off performance via power-save-cpu-off.service
	off := c.turnOff("manual", false)
	if off.Active || off.Performance || off.Mode != "normal" {
		t.Fatalf("expected normal mode, got %+v", off)
	}
	if startedUnits[len(startedUnits)-1] != "power-save-cpu-off.service" {
		t.Fatalf("expected power-save-cpu-off.service on exit, got %v", startedUnits)
	}
}

func TestPerformanceModeAppliesAndRestoresHyprlandAndServices(t *testing.T) {
	var hyprBatches []string
	var stoppedServices []string
	var startedServices []string
	c := newTestController(t, func(argv []string, _ time.Duration) (int, string, string) {
		switch {
		case len(argv) >= 3 && argv[0] == "hyprctl" && argv[1] == "-j" && argv[2] == "getoption":
			switch argv[3] {
			case "animations:enabled", "decoration:blur:enabled", "decoration:shadow:enabled":
				return 0, `{"bool": true}`, ""
			case "decoration:inactive_opacity":
				return 0, `{"float": 0.96}`, ""
			case "render:direct_scanout":
				return 0, `{"int": 0}`, ""
			case "render:cm_enabled":
				return 0, `{"bool": true}`, ""
			case "general:allow_tearing":
				return 0, `{"bool": false}`, ""
			case "input:accel_profile":
				return 0, `{"str": "[[EMPTY]]"}`, ""
			}
			return 0, "", ""
		case len(argv) >= 3 && argv[0] == "hyprctl" && argv[1] == "eval":
			hyprBatches = append(hyprBatches, argv[2])
			return 0, "ok", ""
		case len(argv) >= 3 && argv[0] == "systemctl" && argv[1] == "--user" && argv[2] == "show":
			return 0, strings.Join([]string{
				"active", "inactive", "inactive", "inactive", "inactive",
				"inactive", "inactive", "active", "inactive", "active", "inactive",
				"active", "inactive", "inactive", "inactive",
			}, "\n\n"), ""
		case len(argv) >= 4 && argv[0] == "systemctl" && argv[1] == "--user" && argv[2] == "stop":
			stoppedServices = append(stoppedServices, argv[4:]...)
			return 0, "", ""
		case len(argv) >= 4 && argv[0] == "systemctl" && argv[1] == "--user" && argv[2] == "start":
			startedServices = append(startedServices, argv[4:]...)
			return 0, "", ""
		default:
			return 0, "", ""
		}
	})
	t.Setenv("HYPRLAND_INSTANCE_SIGNATURE", "test-sig")

	p := c.turnPerfOn(false)
	if !p.Performance || !p.Applied.CPU || !p.Applied.Hyprland || !p.Applied.Services {
		t.Fatalf("expected cpu+hyprland+services applied in perf mode, got %+v", p)
	}
	if len(p.PausedServices) != 4 {
		t.Fatalf("expected 4 paused services in perf mode, got %v", p.PausedServices)
	}
	if len(hyprBatches) != 1 || !strings.Contains(hyprBatches[0], "direct_scanout = 1") ||
		!strings.Contains(hyprBatches[0], "cm_enabled = false") ||
		!strings.Contains(hyprBatches[0], "allow_tearing = true") ||
		!strings.Contains(hyprBatches[0], `accel_profile = "flat"`) ||
		!strings.Contains(hyprBatches[0], "blur = { enabled = false }") {
		t.Fatalf("unexpected perf hypr eval: %v", hyprBatches)
	}

	off := c.turnOff("manual", false)
	if off.Performance || len(off.PausedServices) != 0 {
		t.Fatalf("expected clean restore from perf mode, got %+v", off)
	}
	if len(hyprBatches) != 2 || !strings.Contains(hyprBatches[1], "direct_scanout = 0") ||
		!strings.Contains(hyprBatches[1], "cm_enabled = true") ||
		!strings.Contains(hyprBatches[1], "allow_tearing = false") ||
		!strings.Contains(hyprBatches[1], `accel_profile = "adaptive"`) ||
		!strings.Contains(hyprBatches[1], "blur = { enabled = true }") {
		t.Fatalf("unexpected restore hypr eval: %v", hyprBatches)
	}
	if len(stoppedServices) != 4 || len(startedServices) != 4 || startedServices[0] != "hyprpaper.service" {
		t.Fatalf("expected reverse service restore, stopped=%v started=%v", stoppedServices, startedServices)
	}
}

func TestGameModePerfAutoHookAndManualPreservation(t *testing.T) {
	var startedUnits []string
	c := newTestController(t, func(argv []string, _ time.Duration) (int, string, string) {
		if len(argv) >= 4 && argv[0] == "systemctl" && argv[1] == "start" {
			startedUnits = append(startedUnits, argv[len(argv)-1])
		}
		return 0, "", ""
	})
	t.Setenv("HYPRLAND_INSTANCE_SIGNATURE", "")

	// GameMode start enables perf mode with reason=gamemode
	on := c.turnPerfOnWithReason("gamemode", false)
	if !on.Performance || on.Reason != "gamemode" {
		t.Fatalf("expected gamemode perf ON, got %+v", on)
	}

	// GameMode end restores normal mode when reason=gamemode
	off := c.turnOff("gamemode", false)
	if off.Performance || off.Reason != "off" {
		t.Fatalf("expected gamemode perf OFF, got %+v", off)
	}
	if startedUnits[len(startedUnits)-1] != "power-save-cpu-off.service" {
		t.Fatalf("expected power-save-cpu-off.service, got %v", startedUnits)
	}

	// Manual perf mode must NOT be turned off by gamemode end, and re-asserts perf CPU unit
	c.turnPerfOn(false)
	startedUnits = nil
	stillOn := c.turnOff("gamemode", false)
	if !stillOn.Performance || stillOn.Reason != "performance" {
		t.Fatalf("expected manual perf mode preserved on gamemode end, got %+v", stillOn)
	}
	if len(startedUnits) != 1 || startedUnits[0] != "power-perf-cpu-on.service" {
		t.Fatalf("expected power-perf-cpu-on.service re-asserted, got %v", startedUnits)
	}
}

func TestRunGameCommandAndEnvBuilder(t *testing.T) {
	c := newTestController(t, func([]string, time.Duration) (int, string, string) {
		return 0, "", ""
	})
	opts, err := parseRunOptions([]string{"--fsr", "720p", "--fps", "45", "--mangohud", "--", "heroic", "--foo"})
	if err != nil {
		t.Fatalf("parseRunOptions failed: %v", err)
	}
	argv, err := c.buildRunCommand(opts)
	if err != nil {
		t.Fatalf("buildRunCommand failed: %v", err)
	}
	joined := strings.Join(argv, " ")
	for _, want := range []string{"/bin/gamescope -w 1280 -h 720 -W 1920 -H 1080 -F fsr --fsr-sharpness 2 -f -r 45 --", "/bin/gamemoderun", "/bin/mangohud", "heroic --foo"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("expected %q in %q", want, joined)
		}
	}

	env := buildGamingEnv([]string{"DXVK_ASYNC=0", "PATH=/usr/bin"})
	if !strings.Contains(strings.Join(env, "\n"), "DXVK_ASYNC=0") {
		t.Fatalf("existing env var should be preserved")
	}
	if strings.Contains(strings.Join(env, "\n"), "DXVK_ASYNC=1") {
		t.Fatalf("existing env var must not be duplicated")
	}
	if !strings.Contains(strings.Join(env, "\n"), "MESA_SHADER_CACHE_MAX_SIZE=12G") {
		t.Fatalf("missing default gaming env var in %v", env)
	}
}
