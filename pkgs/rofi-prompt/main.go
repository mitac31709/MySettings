// Unified Rofi password and confirmation prompt helper for Askpass, Pinentry, and Polkit.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
	"unsafe"
)

const (
	accentColor      = "#33c5c5"
	urgentColor      = "#e06c75"
	dimColor         = "#6b7785"
	polkitCancelLine = "{\"action\": \"cancel\"}\n"
	assuanCanceled   = "ERR 83886179 Operation cancelled <pinentry>"
	assuanUnknownCmd = "ERR 275 Unknown IPC command"
)

var mnemonicRe = regexp.MustCompile(`_(.)`)

// Runtime hooks overridden in unit tests.
var (
	probeSystemdUserEnvFn = probeSystemdUserEnv
	canOpenDevTTYFn       = canOpenDevTTY
	runRofiCmdFn          = runRofiCmd
	startCursesProcFn     = startCursesProc
	resolveDisplayEnvFn   = resolveDisplayEnv
	runRofiPasswordFn     = runRofiPassword
	runRofiConfirmFn      = runRofiConfirm
	ttyGetpassFn          = ttyGetpass
	ttyConfirmFn          = ttyConfirm
)

func defaultThemePath() string {
	if envTheme := os.Getenv("ROFI_PROMPT_THEME"); envTheme != "" {
		return envTheme
	}
	exe, err := os.Executable()
	if err == nil {
		return filepath.Join(filepath.Dir(exe), "password.rasi")
	}
	return "password.rasi"
}

func isHexDigit(c byte) bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

func hexVal(c byte) byte {
	switch {
	case c >= '0' && c <= '9':
		return c - '0'
	case c >= 'a' && c <= 'f':
		return c - 'a' + 10
	default:
		return c - 'A' + 10
	}
}

// assuanUnescape decodes Assuan percent-escaped UTF-8 strings (%0A, %25, multi-byte %XX).
func assuanUnescape(value string) string {
	buf := make([]byte, 0, len(value))
	for i := 0; i < len(value); {
		if value[i] == '%' && i+2 < len(value) && isHexDigit(value[i+1]) && isHexDigit(value[i+2]) {
			buf = append(buf, (hexVal(value[i+1])<<4)|hexVal(value[i+2]))
			i += 3
			continue
		}
		buf = append(buf, value[i])
		i++
	}
	if utf8.Valid(buf) {
		return string(buf)
	}
	return strings.ToValidUTF8(string(buf), "\uFFFD")
}

// assuanEscape encodes Assuan response data without trimming whitespace.
func assuanEscape(value string) string {
	r := strings.NewReplacer("%", "%25", "\r", "%0D", "\n", "%0A")
	return r.Replace(value)
}

func stripMnemonic(label string) string {
	return mnemonicRe.ReplaceAllString(label, "$1")
}

func cleanPromptLabel(label, fallback string) string {
	cleaned := strings.TrimSpace(stripMnemonic(label))
	cleaned = strings.TrimRight(cleaned, ":：")
	cleaned = strings.TrimSpace(cleaned)
	if cleaned == "" {
		return fallback
	}
	return cleaned
}

func pangoEscape(s string) string {
	r := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;")
	return r.Replace(s)
}

func currentEnvMap() map[string]string {
	env := make(map[string]string)
	for _, kv := range os.Environ() {
		if k, v, ok := strings.Cut(kv, "="); ok {
			env[k] = v
		}
	}
	return env
}

func envMapToSlice(env map[string]string) []string {
	out := make([]string, 0, len(env))
	for k, v := range env {
		out = append(out, k+"="+v)
	}
	return out
}

func isTTY(fd uintptr) bool {
	var termios syscall.Termios
	_, _, errno := syscall.Syscall6(syscall.SYS_IOCTL, fd, syscall.TCGETS, uintptr(unsafe.Pointer(&termios)), 0, 0, 0)
	return errno == 0
}

func probeSystemdUserEnv() map[string]string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "systemctl", "--user", "show-environment").Output()
	if err != nil {
		return map[string]string{}
	}
	res := make(map[string]string)
	for _, line := range strings.Split(string(out), "\n") {
		if k, v, ok := strings.Cut(line, "="); ok {
			res[k] = v
		}
	}
	return res
}

func waylandSocketReachable(env map[string]string) bool {
	wd := env["WAYLAND_DISPLAY"]
	if wd == "" {
		return false
	}
	sockPath := wd
	if !filepath.IsAbs(wd) {
		runtimeDir := env["XDG_RUNTIME_DIR"]
		if runtimeDir == "" {
			runtimeDir = fmt.Sprintf("/run/user/%d", os.Getuid())
		}
		sockPath = filepath.Join(runtimeDir, wd)
	}
	info, err := os.Stat(sockPath)
	if err != nil {
		return false
	}
	return info.Mode()&os.ModeSocket != 0
}

func x11DisplayReachable(env map[string]string) bool {
	disp := env["DISPLAY"]
	if disp == "" || disp == "fake" {
		return false
	}
	if strings.HasPrefix(disp, ":") {
		num, _, _ := strings.Cut(disp[1:], ".")
		if num != "" {
			if _, err := strconv.Atoi(num); err == nil {
				_, statErr := os.Stat("/tmp/.X11-unix/X" + num)
				return statErr == nil
			}
		}
	}
	return strings.Contains(disp, ":")
}

func hasGraphicalDisplay(env map[string]string) bool {
	if waylandSocketReachable(env) {
		return true
	}
	return x11DisplayReachable(env)
}

func canOpenDevTTY() bool {
	f, err := os.Open("/dev/tty")
	if err != nil {
		return false
	}
	_ = f.Close()
	return true
}

func resolveDisplayEnv(baseEnv map[string]string, extraDisplay string, hasControllingTTY *bool) (map[string]string, bool) {
	env := make(map[string]string)
	if baseEnv == nil {
		env = currentEnvMap()
	} else {
		for k, v := range baseEnv {
			env[k] = v
		}
	}
	if env["DISPLAY"] == "fake" {
		delete(env, "DISPLAY")
	}
	if extraDisplay != "" && extraDisplay != "fake" && env["DISPLAY"] == "" {
		env["DISPLAY"] = extraDisplay
	}
	if env["XDG_RUNTIME_DIR"] == "" {
		defaultRuntime := fmt.Sprintf("/run/user/%d", os.Getuid())
		if info, err := os.Stat(defaultRuntime); err == nil && info.IsDir() {
			env["XDG_RUNTIME_DIR"] = defaultRuntime
		}
	}

	if hasGraphicalDisplay(env) {
		return env, true
	}

	tty := false
	if hasControllingTTY != nil {
		tty = *hasControllingTTY
	} else {
		tty = isTTY(os.Stdin.Fd()) || env["SSH_TTY"] != "" || env["SSH_CONNECTION"] != ""
	}
	if tty {
		return env, false
	}

	userEnv := probeSystemdUserEnvFn()
	for _, key := range []string{
		"WAYLAND_DISPLAY",
		"DISPLAY",
		"XDG_RUNTIME_DIR",
		"DBUS_SESSION_BUS_ADDRESS",
		"XAUTHORITY",
	} {
		val := userEnv[key]
		if key == "DISPLAY" && val == "fake" {
			continue
		}
		if env[key] == "" && val != "" {
			env[key] = val
		}
	}
	return env, hasGraphicalDisplay(env)
}

func buildMarkupMessage(title, message, errMsg, detail string) string {
	var parts []string
	if t := strings.TrimSpace(title); t != "" {
		parts = append(parts, fmt.Sprintf(`<span weight="bold" foreground="%s">%s</span>`, accentColor, pangoEscape(t)))
	}
	if m := strings.TrimSpace(message); m != "" {
		parts = append(parts, pangoEscape(m))
	}
	if d := strings.TrimSpace(detail); d != "" {
		parts = append(parts, fmt.Sprintf(`<span size="small" foreground="%s">%s</span>`, dimColor, pangoEscape(d)))
	}
	if e := strings.TrimSpace(errMsg); e != "" {
		parts = append(parts, fmt.Sprintf(`<span weight="bold" foreground="%s">%s</span>`, urgentColor, pangoEscape(e)))
	}
	return strings.Join(parts, "\n")
}

func buildRofiCmd(env map[string]string, prompt, mesg, errMsg, themePath string) []string {
	rofiBin := os.Getenv("ROFI_BIN")
	if rofiBin == "" {
		rofiBin = "rofi"
	}
	resolvedTheme := themePath
	if resolvedTheme == "" {
		resolvedTheme = defaultThemePath()
	}
	cmd := []string{
		rofiBin,
		"-dmenu",
		"-no-show-icons",
		"-i",
		"-theme", resolvedTheme,
		"-p", prompt,
	}
	if env["WAYLAND_DISPLAY"] != "" {
		cmd = append(cmd, "-wayland-layer", "top", "-global-kb")
	}
	if mesg != "" {
		cmd = append(cmd, "-markup", "-mesg", mesg)
	} else {
		cmd = append(cmd, "-theme-str", "message { enabled: false; }")
	}
	if strings.TrimSpace(errMsg) != "" {
		cmd = append(cmd, "-theme-str",
			fmt.Sprintf("window { border-color: %s; } inputbar { border-color: %s; }", urgentColor, urgentColor))
	}
	return cmd
}

func runRofiCmd(cmdArgs []string, input string, env map[string]string) (int, string) {
	cmd := exec.Command(cmdArgs[0], cmdArgs[1:]...)
	cmd.Stdin = strings.NewReader(input)
	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = io.Discard
	if env != nil {
		cmd.Env = envMapToSlice(env)
	}
	err := cmd.Run()
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return exitErr.ExitCode(), stdout.String()
		}
		return 1, stdout.String()
	}
	return 0, stdout.String()
}

type passwordOpts struct {
	title     string
	message   string
	prompt    string
	errMsg    string
	detail    string
	env       map[string]string
	themePath string
}

func runRofiPassword(opts passwordOpts) (string, bool) {
	runEnv := opts.env
	if runEnv == nil {
		runEnv = currentEnvMap()
	}
	prompt := opts.prompt
	if prompt == "" {
		prompt = "Password"
	}
	mesg := buildMarkupMessage(opts.title, opts.message, opts.errMsg, opts.detail)
	cmd := buildRofiCmd(runEnv, prompt, mesg, opts.errMsg, opts.themePath)
	cmd = append(cmd, "-password", "-no-imdkit")
	rc, out := runRofiCmdFn(cmd, "", runEnv)
	if rc != 0 {
		return "", false
	}
	// Strip only the trailing newline appended by dmenu, preserving leading/trailing spaces.
	return strings.TrimSuffix(out, "\n"), true
}

type confirmOpts struct {
	title       string
	message     string
	okLabel     string
	cancelLabel string
	errMsg      string
	oneButton   bool
	env         map[string]string
	themePath   string
}

func runRofiConfirm(opts confirmOpts) bool {
	runEnv := opts.env
	if runEnv == nil {
		runEnv = currentEnvMap()
	}
	mesg := buildMarkupMessage(opts.title, opts.message, opts.errMsg, "")
	cmd := buildRofiCmd(runEnv, "", mesg, opts.errMsg, opts.themePath)
	lines := 2
	if opts.oneButton {
		lines = 1
	}
	cmd = append(cmd,
		"-no-custom",
		"-no-fixed-num-lines",
		"-format", "i",
		"-theme-str", fmt.Sprintf("inputbar { enabled: false; } listview { enabled: true; lines: %d; }", lines),
	)
	okText := stripMnemonic(opts.okLabel)
	if okText == "" {
		okText = "OK"
	}
	cancelText := stripMnemonic(opts.cancelLabel)
	if cancelText == "" {
		cancelText = "Cancel"
	}
	choices := okText + "\n" + cancelText + "\n"
	if opts.oneButton {
		choices = okText + "\n"
	}
	rc, out := runRofiCmdFn(cmd, choices, runEnv)
	return rc == 0 && strings.TrimSpace(out) == "0"
}

func readPasswordFromTTY(f *os.File, promptText string) (string, bool) {
	fd := f.Fd()
	var oldState syscall.Termios
	_, _, errno := syscall.Syscall6(syscall.SYS_IOCTL, fd, syscall.TCGETS, uintptr(unsafe.Pointer(&oldState)), 0, 0, 0)
	if errno != 0 {
		return "", false
	}
	newState := oldState
	newState.Lflag &^= syscall.ECHO
	_, _, errno = syscall.Syscall6(syscall.SYS_IOCTL, fd, syscall.TCSETS, uintptr(unsafe.Pointer(&newState)), 0, 0, 0)
	if errno != 0 {
		return "", false
	}
	defer func() {
		_, _, _ = syscall.Syscall6(syscall.SYS_IOCTL, fd, syscall.TCSETS, uintptr(unsafe.Pointer(&oldState)), 0, 0, 0)
		_, _ = f.WriteString("\n")
	}()

	_, _ = f.WriteString(promptText + ": ")
	reader := bufio.NewReader(f)
	line, err := reader.ReadString('\n')
	if err != nil && len(line) == 0 {
		return "", false
	}
	return strings.TrimRight(line, "\r\n"), true
}

func ttyGetpass(promptText string) (string, bool) {
	if tty, err := os.OpenFile("/dev/tty", os.O_RDWR, 0); err == nil {
		defer tty.Close()
		return readPasswordFromTTY(tty, promptText)
	}
	if isTTY(os.Stdin.Fd()) {
		return readPasswordFromTTY(os.Stdin, promptText)
	}
	return "", false
}

func ttyConfirm(promptText string, oneButton bool) bool {
	suffix := " [y/N] "
	if oneButton {
		suffix = " [Press Enter] "
	}
	tty, err := os.OpenFile("/dev/tty", os.O_RDWR, 0)
	if err != nil {
		return false
	}
	defer tty.Close()
	_, _ = tty.WriteString(promptText + suffix)
	reader := bufio.NewReader(tty)
	answer, err := reader.ReadString('\n')
	if err != nil && len(answer) == 0 {
		return false
	}
	if oneButton {
		return true
	}
	ans := strings.ToLower(strings.TrimSpace(answer))
	return ans == "y" || ans == "yes"
}

type askpassArgs struct {
	title   string
	prompt  string
	confirm bool
	message []string
}

func parseAskpassArgs(argv []string) (askpassArgs, error) {
	out := askpassArgs{prompt: "Password"}
	parsingFlags := true
	for i := 0; i < len(argv); i++ {
		a := argv[i]
		if parsingFlags {
			switch {
			case a == "--":
				parsingFlags = false
				continue
			case a == "--confirm":
				out.confirm = true
				continue
			case a == "--title" && i+1 < len(argv):
				i++
				out.title = argv[i]
				continue
			case strings.HasPrefix(a, "--title="):
				out.title = strings.TrimPrefix(a, "--title=")
				continue
			case a == "--prompt" && i+1 < len(argv):
				i++
				out.prompt = argv[i]
				continue
			case strings.HasPrefix(a, "--prompt="):
				out.prompt = strings.TrimPrefix(a, "--prompt=")
				continue
			case a == "-h" || a == "--help":
				fmt.Println("Usage: rofi-askpass [--title TITLE] [--prompt PROMPT] [--confirm] [message...]")
				os.Exit(0)
			}
		}
		out.message = append(out.message, a)
	}
	return out, nil
}

func cmdAskpass(argv []string, stdout io.Writer) int {
	args, err := parseAskpassArgs(argv)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	sshMode := strings.ToLower(os.Getenv("SSH_ASKPASS_PROMPT"))
	message := strings.TrimSpace(strings.Join(args.message, " "))
	isConfirm := args.confirm || sshMode == "confirm"
	isInfo := sshMode == "none"

	env, gui := resolveDisplayEnvFn(nil, "", nil)

	if isInfo {
		if gui {
			title := args.title
			if title == "" {
				title = "Notice"
			}
			msg := message
			if msg == "" {
				msg = "Continue?"
			}
			if runRofiConfirmFn(confirmOpts{title: title, message: msg, okLabel: "OK", oneButton: true, env: env}) {
				return 0
			}
			return 1
		}
		msg := message
		if msg == "" {
			msg = "Notice"
		}
		if ttyConfirmFn(msg, true) {
			return 0
		}
		return 1
	}

	if isConfirm {
		if gui {
			title := args.title
			if title == "" {
				title = "Confirm"
			}
			msg := message
			if msg == "" {
				msg = "Are you sure?"
			}
			if runRofiConfirmFn(confirmOpts{title: title, message: msg, okLabel: "Yes", cancelLabel: "No", env: env}) {
				return 0
			}
			return 1
		}
		msg := message
		if msg == "" {
			msg = "Confirm"
		}
		if ttyConfirmFn(msg, false) {
			return 0
		}
		return 1
	}

	var secret string
	var ok bool
	if gui {
		msg := message
		if msg == "" {
			msg = "Enter password"
		}
		secret, ok = runRofiPasswordFn(passwordOpts{
			title:   args.title,
			message: msg,
			prompt:  cleanPromptLabel(args.prompt, "Password"),
			env:     env,
		})
	} else {
		p := message
		if p == "" {
			p = args.title
		}
		if p == "" {
			p = args.prompt
		}
		if p == "" {
			p = "Password"
		}
		secret, ok = ttyGetpassFn(p)
	}
	if !ok {
		return 1
	}
	_, _ = io.WriteString(stdout, secret+"\n")
	return 0
}

type cursesProxy interface {
	stdin() io.WriteCloser
	stdout() *bufio.Reader
	alive() bool
	close()
}

type realCursesProxy struct {
	cmd    *exec.Cmd
	in     io.WriteCloser
	out    *bufio.Reader
	doneCh chan struct{}
}

func startCursesProc(bin string) (cursesProxy, error) {
	cmd := exec.Command(bin)
	inPipe, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	outPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = inPipe.Close()
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	done := make(chan struct{})
	go func() {
		_ = cmd.Wait()
		close(done)
	}()
	return &realCursesProxy{
		cmd:    cmd,
		in:     inPipe,
		out:    bufio.NewReader(outPipe),
		doneCh: done,
	}, nil
}

func (p *realCursesProxy) stdin() io.WriteCloser { return p.in }
func (p *realCursesProxy) stdout() *bufio.Reader { return p.out }
func (p *realCursesProxy) alive() bool {
	select {
	case <-p.doneCh:
		return false
	default:
		return true
	}
}
func (p *realCursesProxy) close() {
	if p.in != nil {
		_, _ = io.WriteString(p.in, "BYE\n")
		_ = p.in.Close()
	}
	select {
	case <-p.doneCh:
	case <-time.After(2 * time.Second):
		if p.cmd.Process != nil {
			_ = p.cmd.Process.Kill()
		}
		<-p.doneCh
	}
}

type pinentrySession struct {
	desc         string
	prompt       string
	title        string
	errMsg       string
	okLabel      string
	cancelLabel  string
	notokLabel   string
	repeatPrompt *string
	repeatError  string
	options      map[string]string
	history      []string
	curses       cursesProxy
	displayEnvFn func() (map[string]string, bool)
}

func newPinentrySession() *pinentrySession {
	s := &pinentrySession{
		prompt:      "PIN",
		okLabel:     "OK",
		cancelLabel: "Cancel",
		repeatError: "Passphrases do not match",
		options:     make(map[string]string),
	}
	s.displayEnvFn = func() (map[string]string, bool) {
		return resolveDisplayEnvFn(nil, s.options["display"], nil)
	}
	return s
}

func (s *pinentrySession) reset() {
	s.desc = ""
	s.prompt = "PIN"
	s.title = ""
	s.errMsg = ""
	s.okLabel = "OK"
	s.cancelLabel = "Cancel"
	s.notokLabel = ""
	s.repeatPrompt = nil
	s.repeatError = "Passphrases do not match"
}

func (s *pinentrySession) closeCurses() {
	if s.curses != nil {
		s.curses.close()
		s.curses = nil
	}
}

func readAssuanReply(r *bufio.Reader) []string {
	var lines []string
	for {
		raw, err := r.ReadString('\n')
		if len(raw) > 0 {
			stripped := strings.TrimRight(raw, "\r\n")
			lines = append(lines, stripped)
			if strings.HasPrefix(stripped, "OK") || strings.HasPrefix(stripped, "ERR ") {
				break
			}
		}
		if err != nil {
			break
		}
	}
	return lines
}

func (s *pinentrySession) ensureCursesProxy() bool {
	if s.curses != nil && s.curses.alive() {
		return true
	}
	cursesBin := os.Getenv("PINENTRY_CURSES_BIN")
	if cursesBin == "" {
		cursesBin = "pinentry-curses"
	}
	if s.options["ttyname"] == "" && !canOpenDevTTYFn() {
		return false
	}
	proc, err := startCursesProcFn(cursesBin)
	if err != nil {
		return false
	}
	greeting, err := proc.stdout().ReadString('\n')
	if err != nil || !strings.HasPrefix(greeting, "OK") {
		proc.close()
		return false
	}
	for _, line := range s.history {
		_, _ = io.WriteString(proc.stdin(), line+"\n")
		readAssuanReply(proc.stdout())
	}
	s.curses = proc
	return true
}

func (s *pinentrySession) forwardToCurses(rawLine string) []string {
	if !s.ensureCursesProxy() {
		return []string{assuanCanceled}
	}
	_, _ = io.WriteString(s.curses.stdin(), rawLine+"\n")
	return readAssuanReply(s.curses.stdout())
}

func (s *pinentrySession) handleGetPin(rawLine string) []string {
	env, gui := s.displayEnvFn()
	if !gui {
		return s.forwardToCurses(rawLine)
	}
	pendingError := s.errMsg
	s.errMsg = ""
	title := s.title
	if title == "" {
		title = "Pinentry"
	}
	message := s.desc
	prompt := cleanPromptLabel(s.prompt, "PIN")

	for {
		pin, ok := runRofiPasswordFn(passwordOpts{
			title:   title,
			message: message,
			prompt:  prompt,
			errMsg:  pendingError,
			env:     env,
		})
		pendingError = ""
		if !ok {
			return []string{assuanCanceled}
		}
		if s.repeatPrompt == nil {
			if pin == "" {
				return []string{"OK"}
			}
			return []string{"D " + assuanEscape(pin), "OK"}
		}
		repeatPin, ok := runRofiPasswordFn(passwordOpts{
			title:   title,
			message: message,
			prompt:  cleanPromptLabel(*s.repeatPrompt, "Repeat"),
			env:     env,
		})
		if !ok {
			return []string{assuanCanceled}
		}
		if pin == repeatPin {
			if pin == "" {
				return []string{"S PIN_REPEATED", "OK"}
			}
			return []string{"S PIN_REPEATED", "D " + assuanEscape(pin), "OK"}
		}
		pendingError = s.repeatError
	}
}

func (s *pinentrySession) handleConfirm(rawLine string, oneButton bool) []string {
	env, gui := s.displayEnvFn()
	if !gui {
		return s.forwardToCurses(rawLine)
	}
	pendingError := s.errMsg
	s.errMsg = ""
	title := s.title
	if title == "" {
		if oneButton {
			title = "Notice"
		} else {
			title = "Confirm"
		}
	}
	ok := runRofiConfirmFn(confirmOpts{
		title:       title,
		message:     s.desc,
		okLabel:     s.okLabel,
		cancelLabel: s.cancelLabel,
		errMsg:      pendingError,
		oneButton:   oneButton,
		env:         env,
	})
	if ok {
		return []string{"OK"}
	}
	return []string{assuanCanceled}
}

func (s *pinentrySession) handleGetInfo(arg string) []string {
	switch strings.ToLower(strings.TrimSpace(arg)) {
	case "pid":
		return []string{fmt.Sprintf("D %d", os.Getpid()), "OK"}
	case "version":
		return []string{"D 1.0.0", "OK"}
	case "flavor":
		return []string{"D rofi", "OK"}
	case "ttyinfo":
		orDash := func(k string) string {
			if v := s.options[k]; v != "" {
				return v
			}
			return "-"
		}
		return []string{fmt.Sprintf("D %s %s %s", orDash("ttyname"), orDash("ttytype"), orDash("display")), "OK"}
	default:
		return []string{assuanUnknownCmd}
	}
}

func (s *pinentrySession) parseOption(arg string) {
	text := strings.TrimSpace(arg)
	var key, val string
	if k, v, ok := strings.Cut(text, "="); ok {
		key, val = k, v
	} else if k, v, ok := strings.Cut(text, " "); ok {
		key, val = k, v
	} else {
		key, val = text, "1"
	}
	s.options[strings.ToLower(strings.TrimSpace(key))] = assuanUnescape(strings.TrimSpace(val))
}

func (s *pinentrySession) handleLine(rawLine string) ([]string, bool) {
	stripped := strings.TrimSpace(rawLine)
	if stripped == "" || strings.HasPrefix(stripped, "#") {
		return nil, true
	}

	if s.curses != nil && s.curses.alive() {
		replies := s.forwardToCurses(rawLine)
		if strings.ToUpper(stripped) == "BYE" {
			return replies, false
		}
		return replies, true
	}

	cmd, rest, _ := strings.Cut(stripped, " ")
	cmdUpper := strings.ToUpper(cmd)

	switch cmdUpper {
	case "NOP":
		return []string{"OK"}, true
	case "BYE":
		return []string{"OK closing connection"}, false
	case "RESET":
		s.reset()
		s.history = append(s.history, "RESET")
		return []string{"OK"}, true
	case "GETINFO":
		return s.handleGetInfo(rest), true
	case "OPTION":
		s.parseOption(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETDESC":
		s.desc = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETPROMPT":
		s.prompt = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETTITLE":
		s.title = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETERROR":
		s.errMsg = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETOK":
		s.okLabel = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETCANCEL":
		s.cancelLabel = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETNOTOK":
		s.notokLabel = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETREPEATERROR":
		s.repeatError = assuanUnescape(rest)
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETREPEAT":
		rp := "Repeat"
		if strings.TrimSpace(rest) != "" {
			rp = assuanUnescape(rest)
		}
		s.repeatPrompt = &rp
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "SETKEYINFO", "SETQUALITYBAR", "SETQUALITYBAR_TT", "SETTIMEOUT":
		s.history = append(s.history, rawLine)
		return []string{"OK"}, true
	case "GETPIN":
		return s.handleGetPin(rawLine), true
	case "CONFIRM":
		oneBtn := false
		for _, tok := range strings.Fields(rest) {
			if tok == "--one-button" {
				oneBtn = true
				break
			}
		}
		return s.handleConfirm(rawLine, oneBtn), true
	case "MESSAGE":
		return s.handleConfirm(rawLine, true), true
	default:
		return []string{assuanUnknownCmd}, true
	}
}

func cmdPinentry(stdin io.Reader, stdout io.Writer) int {
	session := newPinentrySession()
	defer session.closeCurses()

	writeLines := func(lines []string) error {
		for _, l := range lines {
			if _, err := io.WriteString(stdout, l+"\n"); err != nil {
				return err
			}
		}
		return nil
	}

	if err := writeLines([]string{"OK Pleased to meet you"}); err != nil {
		return 0
	}
	reader := bufio.NewReader(stdin)
	for {
		raw, err := reader.ReadString('\n')
		if len(raw) == 0 && err != nil {
			break
		}
		line := strings.TrimRight(raw, "\r\n")
		replies, keepRunning := session.handleLine(line)
		if len(replies) > 0 {
			if writeLines(replies) != nil {
				break
			}
		}
		if !keepRunning || err != nil {
			break
		}
	}
	return 0
}

func strField(m map[string]any, key string) string {
	v, ok := m[key]
	if !ok || v == nil {
		return ""
	}
	if s, ok := v.(string); ok {
		return s
	}
	return fmt.Sprint(v)
}

func formatPolkitPromptFields(msg map[string]any) (title, message, detail, prompt string) {
	actionInfo, _ := msg["polkit action"].(map[string]any)
	title = strField(actionInfo, "description")
	if title == "" {
		title = "Authentication Required"
	}
	message = strField(msg, "message")
	if message == "" {
		message = strField(actionInfo, "message")
	}
	if actionID := strField(actionInfo, "id"); actionID != "" {
		detail = "Action: " + actionID
	}
	rawPrompt := strField(msg, "prompt")
	if rawPrompt == "" {
		rawPrompt = "Password"
	}
	prompt = cleanPromptLabel(rawPrompt, "Password")
	return title, message, detail, prompt
}

func cmdPolkit(stdin io.Reader, stdout io.Writer, installSignals bool) int {
	cancelledSent := false
	sendCancel := func() {
		if cancelledSent {
			return
		}
		cancelledSent = true
		_, _ = io.WriteString(stdout, polkitCancelLine)
	}

	if installSignals {
		sigCh := make(chan os.Signal, 2)
		signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
		go func() {
			<-sigCh
			sendCancel()
			os.Exit(0)
		}()
	}

	lastError := ""
	scanner := bufio.NewScanner(stdin)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)

	for scanner.Scan() {
		stripped := strings.TrimSpace(scanner.Text())
		if stripped == "" {
			continue
		}
		var msg map[string]any
		if err := json.Unmarshal([]byte(stripped), &msg); err != nil || msg == nil {
			continue
		}

		switch strField(msg, "action") {
		case "request password":
			env, gui := resolveDisplayEnvFn(nil, "", nil)
			if !gui {
				sendCancel()
				return 1
			}
			title, message, detail, prompt := formatPolkitPromptFields(msg)
			password, ok := runRofiPasswordFn(passwordOpts{
				title:   title,
				message: message,
				prompt:  prompt,
				errMsg:  lastError,
				detail:  detail,
				env:     env,
			})
			lastError = ""
			if !ok {
				sendCancel()
				return 0
			}
			resp, err := json.Marshal(map[string]string{
				"action":   "authenticate",
				"password": password,
			})
			if err != nil {
				return 1
			}
			if _, err := stdout.Write(append(resp, '\n')); err != nil {
				return 0
			}
		case "authorization response":
			if auth, ok := msg["authorized"].(bool); ok && auth {
				return 0
			}
			lastError = "Authentication failed. Try again."
		}
	}
	return 0
}

func dispatchMode(argv0 string, argv []string) (string, []string, error) {
	switch os.Getenv("ROFI_PROMPT_MODE") {
	case "askpass", "pinentry", "polkit":
		return os.Getenv("ROFI_PROMPT_MODE"), argv, nil
	}
	switch filepath.Base(argv0) {
	case "rofi-askpass":
		return "askpass", argv, nil
	case "rofi-pinentry":
		return "pinentry", argv, nil
	case "rofi-polkit":
		return "polkit", argv, nil
	}
	if len(argv) > 0 {
		switch argv[0] {
		case "askpass", "pinentry", "polkit":
			return argv[0], argv[1:], nil
		}
	}
	return "", nil, errors.New("Usage: rofi-prompt {askpass|pinentry|polkit} [args...] (or invoke via rofi-askpass / rofi-pinentry / rofi-polkit)")
}

func main() {
	mode, rest, err := dispatchMode(os.Args[0], os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	switch mode {
	case "askpass":
		os.Exit(cmdAskpass(rest, os.Stdout))
	case "pinentry":
		os.Exit(cmdPinentry(os.Stdin, os.Stdout))
	default:
		os.Exit(cmdPolkit(os.Stdin, os.Stdout, true))
	}
}
