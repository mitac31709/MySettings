package main

import (
	"reflect"
	"testing"
	"time"
)

func TestShortPressSuspendsAfterGrace(t *testing.T) {
	var ran [][]string
	m := newChordMachine("mitac", func(cmd []string) { ran = append(ran, cmd) })
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

	m.handleEvent(0, true, keyPower, 1, t0)
	m.handleEvent(0, true, keyPower, 0, t0.Add(100*time.Millisecond))
	m.tick(t0.Add(300 * time.Millisecond))
	if len(ran) != 0 {
		t.Fatalf("suspended before grace window elapsed: %v", ran)
	}
	m.tick(t0.Add(500 * time.Millisecond))
	want := [][]string{{"systemctl", "suspend"}}
	if !reflect.DeepEqual(ran, want) {
		t.Fatalf("got %v, want %v", ran, want)
	}
}

func TestLongPressPoweroff(t *testing.T) {
	var ran [][]string
	m := newChordMachine("mitac", func(cmd []string) { ran = append(ran, cmd) })
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

	m.handleEvent(0, true, keyPower, 1, t0)
	m.tick(t0.Add(2400 * time.Millisecond))
	if len(ran) != 0 {
		t.Fatalf("powered off too early: %v", ran)
	}
	m.tick(t0.Add(2500 * time.Millisecond))
	want := [][]string{{"systemctl", "poweroff"}}
	if !reflect.DeepEqual(ran, want) {
		t.Fatalf("got %v, want %v", ran, want)
	}
	// Release after poweroff must not also schedule suspend.
	m.handleEvent(0, true, keyPower, 0, t0.Add(2600*time.Millisecond))
	m.tick(t0.Add(4000 * time.Millisecond))
	if !reflect.DeepEqual(ran, want) {
		t.Fatalf("unexpected extra action after long press: %v", ran)
	}
}

func TestChordOrdersAndGraceWindow(t *testing.T) {
	// 1. Back held before Power -> logout
	var ran [][]string
	m := newChordMachine("mitac", func(cmd []string) { ran = append(ran, cmd) })
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	m.handleEvent(1, false, keyBack, 1, t0)
	m.handleEvent(0, true, keyPower, 1, t0.Add(50*time.Millisecond))
	m.handleEvent(0, true, keyPower, 0, t0.Add(150*time.Millisecond))
	m.tick(t0.Add(1 * time.Second))
	if !reflect.DeepEqual(ran, [][]string{{"loginctl", "terminate-user", "mitac"}}) {
		t.Fatalf("back-then-power got %v", ran)
	}

	// 2. Power released, then F2 during grace window -> reboot (cancels suspend)
	ran = nil
	m = newChordMachine("mitac", func(cmd []string) { ran = append(ran, cmd) })
	m.handleEvent(0, true, keyPower, 1, t0)
	m.handleEvent(0, true, keyPower, 0, t0.Add(80*time.Millisecond))
	m.handleEvent(1, false, keyF2, 1, t0.Add(250*time.Millisecond))
	m.tick(t0.Add(1 * time.Second))
	if !reflect.DeepEqual(ran, [][]string{{"systemctl", "reboot"}}) {
		t.Fatalf("grace F2 got %v", ran)
	}
}

func TestSuspendCooldownAndComboDebounce(t *testing.T) {
	var ran [][]string
	m := newChordMachine("mitac", func(cmd []string) { ran = append(ran, cmd) })
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

	// Trigger suspend
	m.handleEvent(0, true, keyPower, 1, t0)
	m.handleEvent(0, true, keyPower, 0, t0.Add(50*time.Millisecond))
	m.tick(t0.Add(500 * time.Millisecond))
	// Second press within 3s cooldown must be ignored
	m.handleEvent(0, true, keyPower, 1, t0.Add(1000*time.Millisecond))
	m.handleEvent(0, true, keyPower, 0, t0.Add(1100*time.Millisecond))
	m.tick(t0.Add(2000 * time.Millisecond))
	if len(ran) != 1 {
		t.Fatalf("expected cooldown to block second suspend, got %v", ran)
	}
}
