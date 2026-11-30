// Power-button chords across separate Linux evdev input devices (Power Button + keyd).
//
//   power short press       -> suspend
//   power long press        -> poweroff (~2.5s; EC may still hard-cut later)
//   power + Back / F1       -> force-logout (loginctl terminate-user)
//   power + Refresh / F2    -> reboot (systemctl reboot)
//
// Chord order does not matter: Back/F1 or Refresh/F2 may be pressed before or
// after Power. On Power release, a short grace window still accepts Back/F1 or
// Refresh/F2 before suspend.
package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	powerName          = "Power Button"
	keydName           = "keyd virtual keyboard"
	longPressDur       = 2500 * time.Millisecond
	openRetryDur       = 1000 * time.Millisecond
	suspendCooldownDur = 3000 * time.Millisecond
	chordGraceDur      = 400 * time.Millisecond
	comboDebounceDur   = 500 * time.Millisecond

	// Linux UAPI input constants (linux/input-event-codes.h & linux/input.h on 64-bit).
	evKey      uint16 = 0x01
	keyF1      uint16 = 59
	keyF2      uint16 = 60
	keyPower   uint16 = 116
	keyBack    uint16 = 158
	keyRefresh uint16 = 173

	eviocGrab    uintptr = 0x40044590 // _IOW('E', 0x90, int)
	eviocGName   uintptr = 0x81004506 // _IOR('E', 0x06, 256)
	eviocGBitKey uintptr = 0x80604521 // _IOR('E', 0x21, 96) covers keycodes 0..767
)

type inputEvent struct {
	Sec   int64
	Usec  int64
	Type  uint16
	Code  uint16
	Value int32
}

type evdevDevice struct {
	path string
	name string
	file *os.File
}

func (d *evdevDevice) close() {
	if d.file != nil {
		_ = d.file.Close()
	}
}

func (d *evdevDevice) grab() error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, d.file.Fd(), eviocGrab, 1)
	if errno != 0 {
		return errno
	}
	return nil
}

func logMsg(format string, args ...any) {
	fmt.Printf("power-chords: "+format+"\n", args...)
}

func listInputDevicePaths() []string {
	matches, err := filepath.Glob("/dev/input/event*")
	if err != nil {
		return nil
	}
	sort.Strings(matches)
	return matches
}

func probeDevice(path string) (*evdevDevice, [96]byte, error) {
	var keyBits [96]byte
	f, err := os.OpenFile(path, os.O_RDONLY, 0)
	if err != nil {
		return nil, keyBits, err
	}
	var nameBuf [256]byte
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), eviocGName, uintptr(unsafe.Pointer(&nameBuf[0])))
	if errno != 0 {
		_ = f.Close()
		return nil, keyBits, errno
	}
	nameBytes := nameBuf[:]
	if nul := bytes.IndexByte(nameBytes, 0); nul >= 0 {
		nameBytes = nameBytes[:nul]
	}
	_, _, errno = syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), eviocGBitKey, uintptr(unsafe.Pointer(&keyBits[0])))
	if errno != 0 {
		_ = f.Close()
		return nil, keyBits, errno
	}
	return &evdevDevice{path: path, name: string(nameBytes), file: f}, keyBits, nil
}

func hasKeyBit(bits [96]byte, code uint16) bool {
	idx := int(code) / 8
	if idx >= len(bits) {
		return false
	}
	return (bits[idx] & (1 << (code % 8))) != 0
}

func findPowerDevices() []*evdevDevice {
	var found []*evdevDevice
	for _, p := range listInputDevicePaths() {
		dev, bits, err := probeDevice(p)
		if err != nil {
			continue
		}
		if dev.name == powerName && hasKeyBit(bits, keyPower) {
			found = append(found, dev)
		} else {
			dev.close()
		}
	}
	return found
}

func findKeydDevice() *evdevDevice {
	for _, p := range listInputDevicePaths() {
		dev, bits, err := probeDevice(p)
		if err != nil {
			continue
		}
		if dev.name == keydName && hasKeyBit(bits, keyF1) {
			return dev
		}
		dev.close()
	}
	return nil
}

func waitPowerDevices() []*evdevDevice {
	for {
		devs := findPowerDevices()
		if len(devs) > 0 {
			return devs
		}
		logMsg("waiting for input device %q", powerName)
		time.Sleep(openRetryDur)
	}
}

func waitKeydDevice() *evdevDevice {
	for {
		if dev := findKeydDevice(); dev != nil {
			return dev
		}
		logMsg("waiting for input device %q", keydName)
		time.Sleep(openRetryDur)
	}
}

type actionRunner func(args []string)

type chordMachine struct {
	user                 string
	run                  actionRunner
	powerHeld            map[int]bool
	powerDownAt          *time.Time
	comboUsed            bool
	lastComboAt          time.Time
	hasLastCombo         bool
	backHeld             bool
	refreshHeld          bool
	suspendCooldownUntil time.Time
	pendingSuspendUntil  *time.Time
}

func newChordMachine(user string, run actionRunner) *chordMachine {
	return &chordMachine{
		user:      user,
		run:       run,
		powerHeld: make(map[int]bool),
	}
}

func isBackCode(code uint16) bool    { return code == keyBack || code == keyF1 }
func isRefreshCode(code uint16) bool { return code == keyRefresh || code == keyF2 }

func (m *chordMachine) triggerLogout(now time.Time) {
	m.comboUsed = true
	m.lastComboAt = now
	m.hasLastCombo = true
	m.pendingSuspendUntil = nil
	m.run([]string{"loginctl", "terminate-user", m.user})
}

func (m *chordMachine) triggerReboot(now time.Time) {
	m.comboUsed = true
	m.lastComboAt = now
	m.hasLastCombo = true
	m.pendingSuspendUntil = nil
	m.run([]string{"systemctl", "reboot"})
}

func (m *chordMachine) maybeChordFromHeld(now time.Time) {
	if m.comboUsed || m.powerDownAt == nil {
		return
	}
	if m.backHeld {
		logMsg("chord: power while Back/F1 held → logout")
		m.triggerLogout(now)
	} else if m.refreshHeld {
		logMsg("chord: power while Refresh/F2 held → reboot")
		m.triggerReboot(now)
	}
}

func (m *chordMachine) armPendingSuspend(now time.Time) {
	if now.Before(m.suspendCooldownUntil) {
		m.pendingSuspendUntil = nil
		return
	}
	t := now.Add(chordGraceDur)
	m.pendingSuspendUntil = &t
}

func (m *chordMachine) nextDeadline() (time.Time, bool) {
	var earliest time.Time
	has := false
	if m.pendingSuspendUntil != nil && !m.comboUsed {
		earliest = *m.pendingSuspendUntil
		has = true
	}
	if m.powerDownAt != nil && !m.comboUsed {
		d := m.powerDownAt.Add(longPressDur)
		if !has || d.Before(earliest) {
			earliest = d
			has = true
		}
	}
	return earliest, has
}

func (m *chordMachine) tick(now time.Time) {
	if m.pendingSuspendUntil != nil && !now.Before(*m.pendingSuspendUntil) && !m.comboUsed {
		m.pendingSuspendUntil = nil
		if !now.Before(m.suspendCooldownUntil) {
			m.run([]string{"systemctl", "suspend"})
			m.suspendCooldownUntil = now.Add(suspendCooldownDur)
			clear(m.powerHeld)
			m.powerDownAt = nil
			m.backHeld = false
			m.refreshHeld = false
			m.comboUsed = false
		}
	}

	if m.powerDownAt != nil && !m.comboUsed && now.Sub(*m.powerDownAt) >= longPressDur {
		m.comboUsed = true
		m.lastComboAt = now
		m.hasLastCombo = true
		m.pendingSuspendUntil = nil
		m.run([]string{"systemctl", "poweroff"})
		m.powerDownAt = nil
		clear(m.powerHeld)
	}
}

func (m *chordMachine) handleEvent(sourceID int, isPowerDev bool, code uint16, value int32, now time.Time) {
	// 1=down 0=up 2=repeat(hold)
	if value == 2 {
		return
	}
	if isPowerDev && code == keyPower {
		if value == 1 {
			wasDown := len(m.powerHeld) > 0
			m.powerHeld[sourceID] = true
			if !wasDown {
				if m.hasLastCombo && now.Sub(m.lastComboAt) < comboDebounceDur {
					return
				}
				t := now
				m.powerDownAt = &t
				m.comboUsed = false
				m.pendingSuspendUntil = nil
				m.maybeChordFromHeld(now)
			}
		} else if value == 0 {
			delete(m.powerHeld, sourceID)
			if len(m.powerHeld) == 0 {
				if m.powerDownAt != nil && !m.comboUsed {
					m.armPendingSuspend(now)
				}
				m.powerDownAt = nil
				if m.comboUsed {
					m.pendingSuspendUntil = nil
				} else {
					m.comboUsed = false
				}
			}
		}
		return
	}

	if !isPowerDev {
		powerOrGrace := m.powerDownAt != nil || m.pendingSuspendUntil != nil
		if value == 1 && powerOrGrace && !m.comboUsed && !isBackCode(code) && !isRefreshCode(code) {
			logMsg("key while power/grace: code=%d", code)
		}
		if isBackCode(code) {
			if value == 1 {
				m.backHeld = true
				if powerOrGrace && !m.comboUsed {
					logMsg("chord: Back/F1 while power/grace → logout")
					m.triggerLogout(now)
				}
			} else {
				m.backHeld = false
			}
		} else if isRefreshCode(code) {
			if value == 1 {
				m.refreshHeld = true
				if powerOrGrace && !m.comboUsed {
					logMsg("chord: Refresh/F2 while power/grace → reboot")
					m.triggerReboot(now)
				}
			} else {
				m.refreshHeld = false
			}
		}
	}
}

type devMsg struct {
	sourceID   int
	isPowerDev bool
	code       uint16
	value      int32
	err        error
	devName    string
}

func readDeviceLoop(sourceID int, isPowerDev bool, dev *evdevDevice, out chan<- devMsg) {
	var raw [24]byte
	for {
		_, err := io.ReadFull(dev.file, raw[:])
		if err != nil {
			out <- devMsg{sourceID: sourceID, isPowerDev: isPowerDev, err: err, devName: dev.name}
			return
		}
		evType := binary.LittleEndian.Uint16(raw[16:18])
		if evType != evKey {
			continue
		}
		evCode := binary.LittleEndian.Uint16(raw[18:20])
		evVal := int32(binary.LittleEndian.Uint32(raw[20:24]))
		out <- devMsg{
			sourceID:   sourceID,
			isPowerDev: isPowerDev,
			code:       evCode,
			value:      evVal,
		}
	}
}

func runExec(cmd []string) {
	logMsg("exec: %s", strings.Join(cmd, " "))
	c := exec.Command(cmd[0], cmd[1:]...)
	c.Stdout = os.Stdout
	c.Stderr = os.Stderr
	_ = c.Run()
}

func main() {
	user := strings.TrimSpace(os.Getenv("POWER_CHORDS_USER"))
	if user == "" {
		logMsg("POWER_CHORDS_USER is unset")
		os.Exit(1)
	}

	powerDevs := waitPowerDevices()
	keyd := waitKeydDevice()
	closeAll := func() {
		for _, d := range powerDevs {
			d.close()
		}
		keyd.close()
	}
	defer closeAll()

	for _, d := range powerDevs {
		if err := d.grab(); err != nil {
			logMsg("grab %s (%s) failed: %v", d.path, d.name, err)
			os.Exit(1)
		}
	}

	descs := make([]string, len(powerDevs))
	for i, d := range powerDevs {
		descs[i] = fmt.Sprintf("%s (%s)", d.path, d.name)
	}
	logMsg("watching %s + %s (%s) for user %s; back=[%d %d] refresh=[%d %d] grace=%v",
		strings.Join(descs, ", "), keyd.path, keyd.name, user,
		keyF1, keyBack, keyF2, keyRefresh, chordGraceDur)

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	evCh := make(chan devMsg, 64)
	for i, d := range powerDevs {
		go readDeviceLoop(i, true, d, evCh)
	}
	go readDeviceLoop(len(powerDevs), false, keyd, evCh)

	m := newChordMachine(user, runExec)

	var timer *time.Timer
	var timerCh <-chan time.Time
	resetTimer := func() {
		if timer != nil {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer = nil
			timerCh = nil
		}
		if deadline, ok := m.nextDeadline(); ok {
			d := time.Until(deadline)
			if d < 0 {
				d = 0
			}
			timer = time.NewTimer(d)
			timerCh = timer.C
		}
	}

	for {
		resetTimer()
		select {
		case <-sigCh:
			return
		case <-timerCh:
			m.tick(time.Now())
		case msg := <-evCh:
			if msg.err != nil {
				logMsg("read error on %s: %v", msg.devName, msg.err)
				os.Exit(1)
			}
			now := time.Now()
			m.tick(now)
			m.handleEvent(msg.sourceID, msg.isPowerDev, msg.code, msg.value, now)
			m.tick(now)
		}
	}
}
