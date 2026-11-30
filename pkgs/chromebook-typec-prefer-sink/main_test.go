package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

type mockEC struct {
	pdCalls       [][2]int
	overrideCalls []int
	overrideOff   int
}

func (m *mockEC) pdControl(port int, role uint8) error {
	m.pdCalls = append(m.pdCalls, [2]int{port, int(role)})
	return nil
}
func (m *mockEC) chargeOverride(port int) error {
	m.overrideCalls = append(m.overrideCalls, port)
	return nil
}
func (m *mockEC) chargeOverrideOff() error {
	m.overrideOff++
	return nil
}

func writeSys(t *testing.T, root, rel, content string) {
	t.Helper()
	full := filepath.Join(root, rel)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(content+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestDesiredRoleCases(t *testing.T) {
	sys := t.TempDir()
	writeSys(t, sys, "class/typec/port0/power_role", "[source] sink")
	writeSys(t, sys, "class/typec/port0/preferred_role", "sink")
	writeSys(t, sys, "class/typec/port1/power_role", "[source] sink")
	writeSys(t, sys, "class/typec/port1/preferred_role", "sink")

	p := &policy{sysRoot: sys, sleep: func(time.Duration) {}}

	// Idle on battery -> sink
	if got := p.desiredRole(0); got != "sink" {
		t.Fatalf("idle battery: got %q, want sink", got)
	}

	// Phone (UFP) on port0 -> source
	writeSys(t, sys, "class/typec/port0-partner/type", "ufp")
	if got := p.desiredRole(0); got != "source" {
		t.Fatalf("phone partner: got %q, want source", got)
	}

	// Power bank (psd) on port1 -> sink
	writeSys(t, sys, "class/typec/port1-partner/type", "psd")
	if got := p.desiredRole(1); got != "sink" {
		t.Fatalf("power bank partner: got %q, want sink", got)
	}

	// AC charging on port1 -> port1 leave, port0 source
	writeSys(t, sys, "class/typec/port1/power_role", "source [sink]")
	writeSys(t, sys, "class/power_supply/CROS_USBPD_CHARGER1/online", "1")
	writeSys(t, sys, "class/power_supply/CROS_USBPD_CHARGER1/status", "Charging")
	if got := p.desiredRole(1); got != "leave" {
		t.Fatalf("AC input port: got %q, want leave", got)
	}
	if got := p.desiredRole(0); got != "source" {
		t.Fatalf("other port while on AC: got %q, want source", got)
	}
}

func TestIdleSkipWhenPreferredRoleMatches(t *testing.T) {
	sys := t.TempDir()
	writeSys(t, sys, "class/typec/port0/power_role", "[sink] source")
	writeSys(t, sys, "class/typec/port0/preferred_role", "sink")

	p := &policy{sysRoot: sys, sleep: func(time.Duration) {}}
	ec := &mockEC{}
	ok, err := p.handlePort(ec, 0, time.Millisecond, 1)
	if err != nil || !ok {
		t.Fatalf("handlePort failed: ok=%v err=%v", ok, err)
	}
	if len(ec.pdCalls) != 0 {
		t.Fatalf("expected no-op when preferred_role already matches, got %v", ec.pdCalls)
	}
}
