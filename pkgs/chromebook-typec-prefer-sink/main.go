// Chromebook USB-C power-role policy via Cros EC.
//
// Goals:
//   - Idle on battery: FORCE_SINK so wall chargers / power banks can attach.
//   - Phone / other UFP peripherals: source (charge the accessory).
//   - While AC is powering the laptop: other ports source so phones charge.
//
// sysfs PR_SWAP often returns EIO. Mid-connect FORCE_SINK can drop the link
// into a useless 5V/500mA ghost — use soft-reset (TOGGLE_OFF -> FORCE_*) instead.
//
// Do not re-issue idle FORCE_* when preferred_role already matches: each EC
// write can emit a typec change and udev-restart this unit in a tight loop.
package main

import (
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	ecDevPath         = "/dev/cros_ec"
	lockPath          = "/run/chromebook-typec-prefer-sink.lock"
	crosECDevIOCXCmd  = uintptr(0xC014EC00)
	ecCmdUSBPDCtrl    = 0x0101
	ecCmdPDChgOvrd    = 0x0114
	ecResSuccess      = 0
	usbPDCtrlToggleOf = 2
	usbPDCtrlForceSnk = 3
	usbPDCtrlForceSrc = 4
	usbPDCtrlMuxNoChg = 0
	usbPDCtrlSwapNone = 0
	overrideOff       = -1
	minUsefulCurrent  = 600_000
)

type ecClient interface {
	pdControl(port int, role uint8) error
	chargeOverride(port int) error
	chargeOverrideOff() error
}

type realEC struct {
	fd int
}

func (e *realEC) command(cmd, version uint32, out []byte, inSize int) ([]byte, error) {
	outSize := len(out)
	bufSize := outSize
	if inSize > bufSize {
		bufSize = inSize
	}
	data := make([]byte, 20+bufSize)
	binary.LittleEndian.PutUint32(data[0:4], version)
	binary.LittleEndian.PutUint32(data[4:8], cmd)
	binary.LittleEndian.PutUint32(data[8:12], uint32(outSize))
	binary.LittleEndian.PutUint32(data[12:16], uint32(inSize))
	binary.LittleEndian.PutUint32(data[16:20], 0)
	copy(data[20:20+outSize], out)

	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(e.fd), crosECDevIOCXCmd, uintptr(unsafe.Pointer(&data[0])))
	if errno != 0 {
		return nil, fmt.Errorf("ioctl 0x%x: %w", cmd, errno)
	}
	result := binary.LittleEndian.Uint32(data[16:20])
	if result != ecResSuccess {
		return nil, fmt.Errorf("EC cmd 0x%x v%d result=%d", cmd, version, result)
	}
	res := make([]byte, inSize)
	copy(res, data[20:20+inSize])
	return res, nil
}

func (e *realEC) pdControl(port int, role uint8) error {
	req := []byte{uint8(port), role, usbPDCtrlMuxNoChg, usbPDCtrlSwapNone}
	_, err := e.command(ecCmdUSBPDCtrl, 2, req, 48)
	return err
}

func (e *realEC) chargeOverride(port int) error {
	var req [2]byte
	binary.LittleEndian.PutUint16(req[:], uint16(int16(port)))
	_, err := e.command(ecCmdPDChgOvrd, 0, req[:], 0)
	return err
}

func (e *realEC) chargeOverrideOff() error {
	var req [2]byte
	// OVERRIDE_OFF (-1) encoded as two's-complement int16 little-endian.
	binary.LittleEndian.PutUint16(req[:], 0xFFFF)
	_, err := e.command(ecCmdPDChgOvrd, 0, req[:], 0)
	return err
}

type policy struct {
	sysRoot string
	sleep   func(time.Duration)
}

func newPolicy() *policy {
	return &policy{
		sysRoot: "/sys",
		sleep:   time.Sleep,
	}
}

func (p *policy) readText(relParts ...string) string {
	full := filepath.Join(append([]string{p.sysRoot}, relParts...)...)
	b, err := os.ReadFile(full)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

func (p *policy) pathExists(relParts ...string) bool {
	full := filepath.Join(append([]string{p.sysRoot}, relParts...)...)
	_, err := os.Stat(full)
	return err == nil
}

func (p *policy) powerRole(port int) string {
	return p.readText("class", "typec", fmt.Sprintf("port%d", port), "power_role")
}

func (p *policy) preferredRole(port int) string {
	return p.readText("class", "typec", fmt.Sprintf("port%d", port), "preferred_role")
}

func (p *policy) hasPartner(port int) bool {
	return p.pathExists("class", "typec", fmt.Sprintf("port%d-partner", port))
}

func isSourcing(role string) bool {
	return strings.HasPrefix(role, "[source]")
}

func (p *policy) chargerSnapshot(port int) map[string]string {
	base := filepath.Join(p.sysRoot, "class", "power_supply", fmt.Sprintf("CROS_USBPD_CHARGER%d", port))
	snap := make(map[string]string)
	for _, k := range []string{"online", "status", "voltage_now", "current_max", "usb_type"} {
		full := filepath.Join(base, k)
		if b, err := os.ReadFile(full); err == nil {
			snap[k] = strings.TrimSpace(string(b))
		}
	}
	return snap
}

func formatSnapshot(snap map[string]string) string {
	keys := make([]string, 0, len(snap))
	for k := range snap {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, fmt.Sprintf("%s=%s", k, snap[k]))
	}
	return "{" + strings.Join(parts, ", ") + "}"
}

func parseIntOrZero(s string) (int, error) {
	if s == "" {
		return 0, nil
	}
	return strconv.Atoi(s)
}

func (p *policy) chargerUseful(port int) bool {
	snap := p.chargerSnapshot(port)
	online, err1 := parseIntOrZero(snap["online"])
	currentMax, err2 := parseIntOrZero(snap["current_max"])
	voltage, err3 := parseIntOrZero(snap["voltage_now"])
	if err1 != nil || err2 != nil || err3 != nil {
		return false
	}
	if online != 1 {
		return false
	}
	status := strings.ToLower(snap["status"])
	if strings.Contains(status, "charging") || status == "full" {
		return true
	}
	if currentMax >= minUsefulCurrent {
		return true
	}
	return voltage >= 4_500_000
}

func (p *policy) listTypecPorts() []int {
	matches, err := filepath.Glob(filepath.Join(p.sysRoot, "class", "typec", "port[0-9]*"))
	if err != nil {
		return nil
	}
	var ports []int
	for _, m := range matches {
		name := filepath.Base(m)
		if strings.Contains(name, "-") {
			continue
		}
		if num, err := strconv.Atoi(strings.TrimPrefix(name, "port")); err == nil {
			ports = append(ports, num)
		}
	}
	sort.Ints(ports)
	return ports
}

func (p *policy) systemOnAC() bool {
	if p.readText("class", "power_supply", "AC", "online") == "1" {
		return true
	}
	for _, port := range p.listTypecPorts() {
		if p.chargerUseful(port) {
			return true
		}
	}
	return false
}

func (p *policy) isACInputPort(port int) bool {
	return p.chargerUseful(port) && !isSourcing(p.powerRole(port))
}

func (p *policy) partnerSourceCaps(port int) []string {
	base := filepath.Join(p.sysRoot, "class", "typec", fmt.Sprintf("port%d-partner", port), "pd0", "source-capabilities")
	info, err := os.Stat(base)
	if err != nil || !info.IsDir() {
		return nil
	}
	fixed, _ := filepath.Glob(filepath.Join(base, "*:fixed_supply"))
	prog, _ := filepath.Glob(filepath.Join(base, "*:programmable_supply"))
	return append(fixed, prog...)
}

func (p *policy) partnerType(port int) string {
	return p.readText("class", "typec", fmt.Sprintf("port%d-partner", port), "type")
}

func (p *policy) isLikelyPowerBank(port int) bool {
	if !p.hasPartner(port) {
		return false
	}
	if p.partnerType(port) == "psd" {
		return true
	}
	if p.isACInputPort(port) {
		return false
	}
	return len(p.partnerSourceCaps(port)) > 0
}

func (p *policy) isLikelyWallCharger(port int) bool {
	if !p.hasPartner(port) || p.isACInputPort(port) {
		return false
	}
	ptype := p.partnerType(port)
	supportsPD := p.readText("class", "typec", fmt.Sprintf("port%d-partner", port), "supports_usb_power_delivery")
	if ptype == "not_ufp" && supportsPD != "yes" {
		return true
	}
	snap := p.chargerSnapshot(port)
	voltage, err1 := parseIntOrZero(snap["voltage_now"])
	currentMax, err2 := parseIntOrZero(snap["current_max"])
	online, err3 := parseIntOrZero(snap["online"])
	if err1 != nil || err2 != nil || err3 != nil {
		return false
	}
	return online == 0 &&
		isSourcing(p.powerRole(port)) &&
		ptype != "ufp" &&
		voltage >= 4_500_000 &&
		currentMax >= minUsefulCurrent
}

func (p *policy) softReset(ec ecClient, port int, role uint8, settle time.Duration) error {
	name := "FORCE_SOURCE"
	if role == usbPDCtrlForceSnk {
		name = "FORCE_SINK"
	}
	fmt.Printf("port%d: soft-reset TOGGLE_OFF → %s\n", port, name)
	if err := ec.chargeOverrideOff(); err != nil {
		fmt.Fprintf(os.Stderr, "port%d: override off: %v\n", port, err)
	}
	if err := ec.pdControl(port, usbPDCtrlToggleOf); err != nil {
		return err
	}
	wait := settle
	if wait < 800*time.Millisecond {
		wait = 800 * time.Millisecond
	}
	p.sleep(wait)
	return ec.pdControl(port, role)
}

func (p *policy) setIdleRole(ec ecClient, port int, role uint8) error {
	name, want := "FORCE_SOURCE", "source"
	if role == usbPDCtrlForceSnk {
		name, want = "FORCE_SINK", "sink"
	}
	if p.preferredRole(port) == want && !p.hasPartner(port) {
		fmt.Printf("port%d: idle already %s\n", port, want)
		return nil
	}
	fmt.Printf("port%d: idle %s\n", port, name)
	return ec.pdControl(port, role)
}

func orQuestion(s string) string {
	if s == "" {
		return "?"
	}
	return s
}

func (p *policy) waitSinkCharge(ec ecClient, port int, settle time.Duration, retries int) (bool, error) {
	for i := 0; i < retries; i++ {
		p.sleep(settle)
		role := p.powerRole(port)
		partner := p.hasPartner(port)
		snap := p.chargerSnapshot(port)
		fmt.Printf("port%d: sink-wait %d/%d role=%s partner=%v charger=%s\n",
			port, i+1, retries, orQuestion(role), partner, formatSnapshot(snap))
		if partner && !isSourcing(role) && p.chargerUseful(port) {
			if err := ec.chargeOverride(port); err != nil {
				fmt.Fprintf(os.Stderr, "port%d: chargeoverride: %v\n", port, err)
			} else {
				fmt.Printf("port%d: chargeoverride %d\n", port, port)
			}
			p.sleep(500 * time.Millisecond)
			if p.chargerUseful(port) {
				return true, nil
			}
		}
		if partner && isSourcing(role) {
			if err := p.softReset(ec, port, usbPDCtrlForceSnk, settle); err != nil {
				return false, err
			}
		}
	}
	return p.chargerUseful(port), nil
}

func (p *policy) waitSource(port int, settle time.Duration, retries int) bool {
	for i := 0; i < retries; i++ {
		p.sleep(settle)
		role := p.powerRole(port)
		partner := p.hasPartner(port)
		fmt.Printf("port%d: source-wait %d/%d role=%s partner=%v\n",
			port, i+1, retries, orQuestion(role), partner)
		if partner && isSourcing(role) {
			return true
		}
		if !partner {
			return true
		}
	}
	return isSourcing(p.powerRole(port))
}

func (p *policy) ensureSink(ec ecClient, port int, settle time.Duration, retries int) (bool, error) {
	role := p.powerRole(port)
	if p.hasPartner(port) && !isSourcing(role) && p.chargerUseful(port) {
		if err := ec.chargeOverride(port); err != nil {
			fmt.Fprintf(os.Stderr, "port%d: chargeoverride: %v\n", port, err)
		}
		fmt.Printf("port%d: already sinking with useful charge\n", port)
		return true, nil
	}
	if p.hasPartner(port) {
		if err := p.softReset(ec, port, usbPDCtrlForceSnk, settle); err != nil {
			return false, err
		}
		return p.waitSinkCharge(ec, port, settle, retries)
	}
	if err := p.setIdleRole(ec, port, usbPDCtrlForceSnk); err != nil {
		return false, err
	}
	return true, nil
}

func (p *policy) ensureSource(ec ecClient, port int, settle time.Duration, retries int) (bool, error) {
	role := p.powerRole(port)
	if p.hasPartner(port) && isSourcing(role) {
		fmt.Printf("port%d: already sourcing\n", port)
		return true, nil
	}
	if p.hasPartner(port) {
		if err := p.softReset(ec, port, usbPDCtrlForceSrc, settle); err != nil {
			return false, err
		}
		return p.waitSource(port, settle, retries), nil
	}
	if err := p.setIdleRole(ec, port, usbPDCtrlForceSrc); err != nil {
		return false, err
	}
	return true, nil
}

func (p *policy) desiredRole(port int) string {
	onAC := p.systemOnAC()
	partner := p.hasPartner(port)
	role := p.powerRole(port)

	if p.isACInputPort(port) {
		return "leave"
	}
	if partner && role != "" && !isSourcing(role) {
		return "leave"
	}
	if onAC {
		return "source"
	}
	if !partner {
		return "sink"
	}
	if p.isLikelyPowerBank(port) || p.isLikelyWallCharger(port) {
		return "sink"
	}
	return "source"
}

func (p *policy) handlePort(ec ecClient, port int, settle time.Duration, retries int) (bool, error) {
	role := p.powerRole(port)
	want := p.desiredRole(port)
	partner := p.hasPartner(port)
	bank := partner && p.isLikelyPowerBank(port)
	wall := partner && p.isLikelyWallCharger(port)
	fmt.Printf("port%d: role=%s partner=%v bank=%v wall=%v on_ac=%v want=%s charger=%s\n",
		port, orQuestion(role), partner, bank, wall, p.systemOnAC(), want, formatSnapshot(p.chargerSnapshot(port)))
	switch want {
	case "leave":
		fmt.Printf("port%d: leave (already sinking / AC)\n", port)
		return true, nil
	case "sink":
		return p.ensureSink(ec, port, settle, retries)
	default:
		return p.ensureSource(ec, port, settle, retries)
	}
}

type intSliceFlag []int

func (f *intSliceFlag) String() string { return fmt.Sprint([]int(*f)) }
func (f *intSliceFlag) Set(s string) error {
	v, err := strconv.Atoi(s)
	if err != nil {
		return err
	}
	*f = append(*f, v)
	return nil
}

func main() {
	var portsFlag intSliceFlag
	flag.Var(&portsFlag, "port", "USB-C port index (repeatable)")
	settleSec := flag.Float64("settle", 1.0, "Settle duration in seconds")
	retries := flag.Int("retries", 8, "Retry count")
	boot := flag.Bool("boot", false, "Boot/idle policy only (no long waits)")
	forceAllSink := flag.Bool("force-all-sink", false, "Compat alias for --boot")
	flag.Parse()

	if *forceAllSink {
		*boot = true
	}

	ecFile, err := os.OpenFile(ecDevPath, os.O_RDWR, 0)
	if err != nil {
		fmt.Fprintf(os.Stderr, "cannot access %s (need root): %v\n", ecDevPath, err)
		os.Exit(1)
	}
	defer ecFile.Close()

	lockFile, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		fmt.Fprintf(os.Stderr, "cannot open lock %s: %v\n", lockPath, err)
		os.Exit(1)
	}
	defer lockFile.Close()

	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		if errors.Is(err, syscall.EWOULDBLOCK) {
			fmt.Println("another instance holds the lock; exit")
			os.Exit(0)
		}
		fmt.Fprintf(os.Stderr, "flock failed: %v\n", err)
		os.Exit(1)
	}
	defer syscall.Flock(int(lockFile.Fd()), syscall.LOCK_UN)

	settle := time.Duration(*settleSec * float64(time.Second))
	maxRetries := *retries
	if *boot {
		settle = 200 * time.Millisecond
		maxRetries = 1
	}

	p := newPolicy()
	ec := &realEC{fd: int(ecFile.Fd())}

	ports := []int(portsFlag)
	if len(ports) == 0 {
		ports = p.listTypecPorts()
	}
	if len(ports) == 0 {
		fmt.Println("no typec ports")
		os.Exit(0)
	}

	if !p.systemOnAC() {
		anyUseful := false
		for _, port := range ports {
			if p.chargerUseful(port) {
				anyUseful = true
				break
			}
		}
		if !anyUseful {
			if err := ec.chargeOverrideOff(); err != nil {
				fmt.Fprintf(os.Stderr, "override off: %v\n", err)
			}
		}
	}

	if !*boot {
		anyPartner := false
		for _, port := range ports {
			if p.hasPartner(port) {
				anyPartner = true
				break
			}
		}
		if anyPartner {
			wait := settle
			if wait < 800*time.Millisecond {
				wait = 800 * time.Millisecond
			}
			p.sleep(wait)
		}
	}

	anyOK := false
	for _, port := range ports {
		ok, err := p.handlePort(ec, port, settle, maxRetries)
		if err != nil {
			fmt.Fprintf(os.Stderr, "port%d: %v\n", port, err)
			os.Exit(1)
		}
		if ok {
			anyOK = true
		}
	}
	if !anyOK {
		os.Exit(2)
	}
}
