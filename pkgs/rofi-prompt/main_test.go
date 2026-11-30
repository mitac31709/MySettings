package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"net"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func resetHooks(t *testing.T) {
	t.Helper()
	origProbe := probeSystemdUserEnvFn
	origTTY := canOpenDevTTYFn
	origRunRofi := runRofiCmdFn
	origStartCurses := startCursesProcFn
	origResolve := resolveDisplayEnvFn
	origPw := runRofiPasswordFn
	origConfirm := runRofiConfirmFn
	origGetpass := ttyGetpassFn
	origTTYConfirm := ttyConfirmFn
	t.Cleanup(func() {
		probeSystemdUserEnvFn = origProbe
		canOpenDevTTYFn = origTTY
		runRofiCmdFn = origRunRofi
		startCursesProcFn = origStartCurses
		resolveDisplayEnvFn = origResolve
		runRofiPasswordFn = origPw
		runRofiConfirmFn = origConfirm
		ttyGetpassFn = origGetpass
		ttyConfirmFn = origTTYConfirm
	})
}

func TestAssuanRoundtripUTF8AndWhitespace(t *testing.T) {
	raw := "%E3%83%91%E3%82%B9 a+b%0A25%25 trailing "
	if got := assuanUnescape(raw); got != "パス a+b\n25% trailing " {
		t.Fatalf("got %q", got)
	}
	secret := "  lead+mid%tail \t\nline2  "
	if got := assuanUnescape(assuanEscape(secret)); got != secret {
		t.Fatalf("roundtrip mismatch: got %q, want %q", got, secret)
	}
}

func TestCleanPromptLabel(t *testing.T) {
	if got := cleanPromptLabel("Passphrase:", "Password"); got != "Passphrase" {
		t.Fatalf("got %q", got)
	}
	if got := cleanPromptLabel("_PIN： ", "Password"); got != "PIN" {
		t.Fatalf("got %q", got)
	}
	if got := cleanPromptLabel(": ", "Fallback"); got != "Fallback" {
		t.Fatalf("got %q", got)
	}
}

func TestDispatchMode(t *testing.T) {
	t.Setenv("ROFI_PROMPT_MODE", "")
	mode, rest, err := dispatchMode("/nix/store/x/bin/rofi-askpass", []string{"askpass"})
	if err != nil || mode != "askpass" || !reflect.DeepEqual(rest, []string{"askpass"}) {
		t.Fatalf("rofi-askpass: mode=%q rest=%v err=%v", mode, rest, err)
	}
	mode, rest, err = dispatchMode("rofi-prompt", []string{"pinentry"})
	if err != nil || mode != "pinentry" || len(rest) != 0 {
		t.Fatalf("arg pinentry: mode=%q rest=%v err=%v", mode, rest, err)
	}
	mode, rest, err = dispatchMode("rofi-polkit", nil)
	if err != nil || mode != "polkit" || len(rest) != 0 {
		t.Fatalf("rofi-polkit: mode=%q rest=%v err=%v", mode, rest, err)
	}
	if _, _, err := dispatchMode("rofi-prompt", nil); err == nil {
		t.Fatalf("expected error on missing mode")
	}

	t.Setenv("ROFI_PROMPT_MODE", "pinentry")
	mode, rest, err = dispatchMode("/nix/store/x/bin/rofi-prompt", []string{"x"})
	if err != nil || mode != "pinentry" || !reflect.DeepEqual(rest, []string{"x"}) {
		t.Fatalf("env mode: mode=%q rest=%v err=%v", mode, rest, err)
	}
}

func TestResolveDisplayEnvIgnoresFakeAndProbesSystemd(t *testing.T) {
	resetHooks(t)
	tmp := t.TempDir()
	sockPath := filepath.Join(tmp, "wayland-1")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	probeSystemdUserEnvFn = func() map[string]string {
		return map[string]string{
			"WAYLAND_DISPLAY": "wayland-1",
			"XDG_RUNTIME_DIR": tmp,
			"DISPLAY":         "fake",
		}
	}
	f := false
	env, gui := resolveDisplayEnv(map[string]string{"DISPLAY": "fake", "XDG_RUNTIME_DIR": tmp}, "", &f)
	if !gui || env["WAYLAND_DISPLAY"] != "wayland-1" {
		t.Fatalf("expected wayland GUI, got gui=%v env=%v", gui, env)
	}
	if _, exists := env["DISPLAY"]; exists {
		t.Fatalf("fake DISPLAY should have been dropped: %v", env)
	}
}

func TestSSHTTYDoesNotProbeSystemd(t *testing.T) {
	resetHooks(t)
	probed := false
	probeSystemdUserEnvFn = func() map[string]string {
		probed = true
		return map[string]string{"WAYLAND_DISPLAY": "wayland-1"}
	}
	tr := true
	env, gui := resolveDisplayEnv(map[string]string{"SSH_TTY": "/dev/pts/2"}, "", &tr)
	if probed || gui || env["WAYLAND_DISPLAY"] != "" {
		t.Fatalf("unexpected probe=%v gui=%v env=%v", probed, gui, env)
	}
}

func TestBuildRofiCmdWaylandAndX11(t *testing.T) {
	cmdX11 := buildRofiCmd(map[string]string{"DISPLAY": ":0"}, "PIN", "", "bad", "/tmp/t.rasi")
	if slices.Contains(cmdX11, "-wayland-layer") || slices.Contains(cmdX11, "-global-kb") {
		t.Fatalf("unexpected wayland flags on X11: %v", cmdX11)
	}
	if !strings.Contains(strings.Join(cmdX11, " "), urgentColor) {
		t.Fatalf("expected urgent border color in %v", cmdX11)
	}

	cmdWL := buildRofiCmd(map[string]string{"WAYLAND_DISPLAY": "wayland-1"}, "PIN", "hi", "", "/tmp/t.rasi")
	idx := slices.Index(cmdWL, "-wayland-layer")
	if idx < 0 || idx+1 >= len(cmdWL) || cmdWL[idx+1] != "top" || !slices.Contains(cmdWL, "-global-kb") {
		t.Fatalf("expected top layer + global-kb on Wayland: %v", cmdWL)
	}
}

func TestRunRofiPasswordDisablesIME(t *testing.T) {
	resetHooks(t)
	var gotCmd []string
	runRofiCmdFn = func(cmd []string, _ string, _ map[string]string) (int, string) {
		gotCmd = cmd
		return 0, "s3cr3t\n"
	}
	secret, ok := runRofiPassword(passwordOpts{
		title:   "Auth",
		message: "Enter password",
		env:     map[string]string{"WAYLAND_DISPLAY": "wayland-1"},
	})
	if !ok || secret != "s3cr3t" {
		t.Fatalf("got secret=%q ok=%v", secret, ok)
	}
	if !slices.Contains(gotCmd, "-password") || !slices.Contains(gotCmd, "-no-imdkit") {
		t.Fatalf("expected -password and -no-imdkit in %v", gotCmd)
	}
}

func TestPinentryGetPinPreservesSpacesAndClearsError(t *testing.T) {
	resetHooks(t)
	s := newPinentrySession()
	s.displayEnvFn = func() (map[string]string, bool) {
		return map[string]string{"WAYLAND_DISPLAY": "wayland-1"}, true
	}

	var calls []passwordOpts
	answers := []string{"  sp ace  ", "next"}
	runRofiPasswordFn = func(opts passwordOpts) (string, bool) {
		calls = append(calls, opts)
		ans := answers[len(calls)-1]
		return ans, true
	}

	s.handleLine("SETTITLE Bitwarden")
	s.handleLine("SETDESC Unlock%0Avault")
	s.handleLine("SETPROMPT Master%20Password:")
	s.handleLine("SETERROR Wrong%20pass")

	r1, keep := s.handleLine("GETPIN")
	if !keep || !reflect.DeepEqual(r1, []string{"D   sp ace  ", "OK"}) {
		t.Fatalf("first GETPIN: %v keep=%v", r1, keep)
	}
	if calls[0].errMsg != "Wrong pass" || calls[0].message != "Unlock\nvault" || calls[0].prompt != "Master Password" {
		t.Fatalf("unexpected opts[0]: %+v", calls[0])
	}

	r2, _ := s.handleLine("GETPIN")
	if !reflect.DeepEqual(r2, []string{"D next", "OK"}) || calls[1].errMsg != "" {
		t.Fatalf("second GETPIN: %v opts=%+v", r2, calls[1])
	}
}

func TestPinentryRepeatRetryAndCancel(t *testing.T) {
	resetHooks(t)
	s := newPinentrySession()
	s.displayEnvFn = func() (map[string]string, bool) {
		return map[string]string{"DISPLAY": ":0"}, true
	}
	s.handleLine("SETREPEAT Confirm:")
	s.handleLine("SETREPEATERROR Mismatch!")

	var calls []passwordOpts
	answers := []string{"abc", "xyz", "same", "same"}
	runRofiPasswordFn = func(opts passwordOpts) (string, bool) {
		calls = append(calls, opts)
		return answers[len(calls)-1], true
	}
	replies, _ := s.handleLine("GETPIN")
	if !reflect.DeepEqual(replies, []string{"S PIN_REPEATED", "D same", "OK"}) {
		t.Fatalf("repeat replies: %v", replies)
	}
	if len(calls) != 4 || calls[2].errMsg != "Mismatch!" {
		t.Fatalf("expected 4 calls with repeat_error on 3rd, got %+v", calls)
	}

	runRofiPasswordFn = func(passwordOpts) (string, bool) { return "", false }
	replies, _ = s.handleLine("GETPIN")
	if !reflect.DeepEqual(replies, []string{assuanCanceled}) {
		t.Fatalf("cancel replies: %v", replies)
	}
}

type fakeCurses struct {
	inBuf  bytes.Buffer
	outRdr *bufio.Reader
	isUp   bool
}

type nopWriteCloser struct{ io.Writer }

func (nopWriteCloser) Close() error { return nil }

func (f *fakeCurses) stdin() io.WriteCloser { return nopWriteCloser{&f.inBuf} }
func (f *fakeCurses) stdout() *bufio.Reader { return f.outRdr }
func (f *fakeCurses) alive() bool           { return f.isUp }
func (f *fakeCurses) close()                { f.isUp = false }

func TestPinentryCursesFallbackReplaysHistory(t *testing.T) {
	resetHooks(t)
	s := newPinentrySession()
	s.displayEnvFn = func() (map[string]string, bool) { return map[string]string{}, false }

	fc := &fakeCurses{
		outRdr: bufio.NewReader(strings.NewReader("OK Pleased to meet you\nOK\nOK\nD ttypin\nOK\nOK bye\n")),
		isUp:   true,
	}
	startCursesProcFn = func(string) (cursesProxy, error) { return fc, nil }

	s.handleLine("OPTION ttyname=/dev/pts/4")
	s.handleLine("SETDESC CLI unlock")
	r1, keep1 := s.handleLine("GETPIN")
	if !keep1 || !reflect.DeepEqual(r1, []string{"D ttypin", "OK"}) {
		t.Fatalf("curses GETPIN: %v keep=%v", r1, keep1)
	}
	r2, keep2 := s.handleLine("BYE")
	if keep2 || !reflect.DeepEqual(r2, []string{"OK bye"}) {
		t.Fatalf("curses BYE: %v keep=%v", r2, keep2)
	}
	sent := strings.Split(strings.TrimSpace(fc.inBuf.String()), "\n")
	want := []string{"OPTION ttyname=/dev/pts/4", "SETDESC CLI unlock", "GETPIN", "BYE"}
	if !reflect.DeepEqual(sent, want) {
		t.Fatalf("sent %v, want %v", sent, want)
	}
}

func TestAskpassPasswordAndConfirm(t *testing.T) {
	resetHooks(t)
	resolveDisplayEnvFn = func(map[string]string, string, *bool) (map[string]string, bool) {
		return map[string]string{"WAYLAND_DISPLAY": "wayland-1"}, true
	}
	var gotTitle string
	runRofiPasswordFn = func(opts passwordOpts) (string, bool) {
		gotTitle = opts.title
		return " s3cr3t ", true
	}
	t.Setenv("SSH_ASKPASS_PROMPT", "")
	var out bytes.Buffer
	rc := cmdAskpass([]string{"--title", "SSH パスワード", "user@host"}, &out)
	if rc != 0 || out.String() != " s3cr3t \n" || gotTitle != "SSH パスワード" {
		t.Fatalf("askpass password: rc=%d out=%q title=%q", rc, out.String(), gotTitle)
	}

	t.Setenv("SSH_ASKPASS_PROMPT", "confirm")
	idx := 0
	results := []bool{true, false}
	runRofiConfirmFn = func(confirmOpts) bool {
		r := results[idx]
		idx++
		return r
	}
	if cmdAskpass([]string{"Accept host key?"}, &out) != 0 {
		t.Fatalf("expected confirm 0")
	}
	if cmdAskpass([]string{"Accept host key?"}, &out) != 1 {
		t.Fatalf("expected confirm 1")
	}
}

func TestPolkitRetryAndCancel(t *testing.T) {
	resetHooks(t)
	resolveDisplayEnvFn = func(map[string]string, string, *bool) (map[string]string, bool) {
		return map[string]string{"WAYLAND_DISPLAY": "wayland-1"}, true
	}

	var calls []passwordOpts
	answers := []string{"wrong", `p"w\d`}
	runRofiPasswordFn = func(opts passwordOpts) (string, bool) {
		calls = append(calls, opts)
		return answers[len(calls)-1], true
	}

	req1 := `{"action":"request password","prompt":"Password:","message":"Run /bin/sh","polkit action":{"id":"org.freedesktop.policykit.exec","description":"Run privileged command"}}`
	failResp := `{"action":"authorization response","authorized":false}`
	req2 := `{"action":"request password","prompt":"Password:","message":"Retry","polkit action":null}`
	okResp := `{"action":"authorization response","authorized":true}`

	var out bytes.Buffer
	rc := cmdPolkit(strings.NewReader(req1+"\n"+failResp+"\n"+req2+"\n"+okResp+"\n"), &out, false)
	if rc != 0 {
		t.Fatalf("polkit rc=%d", rc)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("expected 2 lines, got %v", lines)
	}
	var m1, m2 map[string]string
	_ = json.Unmarshal([]byte(lines[0]), &m1)
	_ = json.Unmarshal([]byte(lines[1]), &m2)
	if m1["password"] != "wrong" || m2["password"] != `p"w\d` {
		t.Fatalf("unexpected auth messages: %v %v", m1, m2)
	}
	if calls[0].errMsg != "" || !strings.Contains(calls[1].errMsg, "Authentication failed") || calls[1].title != "Authentication Required" {
		t.Fatalf("unexpected polkit opts: %+v", calls)
	}

	// Cancel case
	runRofiPasswordFn = func(passwordOpts) (string, bool) { return "", false }
	out.Reset()
	rc = cmdPolkit(strings.NewReader(`{"action":"request password","prompt":"Password:","message":"Auth"}`+"\n"), &out, false)
	if rc != 0 {
		t.Fatalf("cancel rc=%d", rc)
	}
	var cm map[string]string
	_ = json.Unmarshal(out.Bytes(), &cm)
	if cm["action"] != "cancel" {
		t.Fatalf("expected cancel, got %q", out.String())
	}
}
