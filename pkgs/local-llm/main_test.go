package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestStripT3PromptWrappers(t *testing.T) {
	in := "<t3_code_instructions>rules</t3_code_instructions>\n<user_request>\nhello world\n</user_request><runtime_info>info</runtime_info>"
	got := stripT3PromptWrappers(in)
	if got != "hello world" {
		t.Fatalf("got %q, want %q", got, "hello world")
	}
}

func TestTrimMessagesForCtx(t *testing.T) {
	msgs := []chatMessage{
		{Role: "user", Content: strings.Repeat("a", 2000)},
		{Role: "assistant", Content: strings.Repeat("b", 2000)},
		{Role: "tool", ToolCallID: "c1", Content: "result"},
		{Role: "user", Content: "latest"},
	}
	trimmed := trimMessagesForCtx(msgs, 1024, 256)
	if len(trimmed) == 0 {
		t.Fatal("expected at least one message")
	}
	if trimmed[0].Role == "tool" {
		t.Fatal("trimmed slice must not start with orphaned tool message")
	}
	if trimmed[len(trimmed)-1].Content != "latest" {
		t.Fatalf("last message = %q, want latest", trimmed[len(trimmed)-1].Content)
	}
}

func TestParseArgsImplicitAsk(t *testing.T) {
	opts, err := parseArgs([]string{"hello", "world"}, true)
	if err != nil {
		t.Fatalf("parseArgs error: %v", err)
	}
	if opts.command != "ask" || strings.Join(opts.promptArgs, " ") != "hello world" {
		t.Fatalf("got cmd=%q args=%v", opts.command, opts.promptArgs)
	}

	optsPipe, err := parseArgs(nil, false)
	if err != nil || optsPipe.command != "ask" {
		t.Fatalf("expected implicit ask on non-tty stdin, got cmd=%q err=%v", optsPipe.command, err)
	}
}

func TestACPInitializeAndSessionFlow(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("LOCAL_LLM_CACHE_DIR", tmp)

	inBuf := strings.NewReader(
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}` + "\n" +
			`{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"` + tmp + `"}}` + "\n",
	)
	var outBuf bytes.Buffer
	srv, err := newACPServer(serverConfig{port: 18922, ctxSize: 8192}, 2048, inBuf, &outBuf)
	if err != nil {
		t.Fatalf("newACPServer: %v", err)
	}
	if code := srv.serve(); code != 0 {
		t.Fatalf("serve exit=%d", code)
	}
	lines := strings.Split(strings.TrimSpace(outBuf.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("expected 2 responses, got %d: %s", len(lines), outBuf.String())
	}
	var initResp map[string]any
	if err := json.Unmarshal([]byte(lines[0]), &initResp); err != nil {
		t.Fatalf("decode initResp: %v", err)
	}
	res := initResp["result"].(map[string]any)
	if int(res["protocolVersion"].(float64)) != 1 {
		t.Fatalf("protocolVersion = %v", res["protocolVersion"])
	}
	var newResp map[string]any
	if err := json.Unmarshal([]byte(lines[1]), &newResp); err != nil {
		t.Fatalf("decode newResp: %v", err)
	}
	sid := newResp["result"].(map[string]any)["sessionId"].(string)
	if sid == "" {
		t.Fatal("empty sessionId")
	}
	if _, err := os.Stat(filepath.Join(tmp, "acp-sessions", sid+".json")); err != nil {
		t.Fatalf("session file not persisted: %v", err)
	}
}

func TestACPWorkspaceTools(t *testing.T) {
	tmp := t.TempDir()
	ok, _, blocks := acpExecTool("write_file", map[string]any{"path": "sub/hello.txt", "content": "line1\nline2\n"}, tmp)
	if !ok || len(blocks) != 1 || blocks[0]["type"] != "diff" {
		t.Fatalf("write_file failed: ok=%v blocks=%v", ok, blocks)
	}
	ok, out, _ := acpExecTool("read_file", map[string]any{"path": "sub/hello.txt", "start_line": 2, "max_lines": 10}, tmp)
	if !ok || out != "2: line2" {
		t.Fatalf("read_file got ok=%v out=%q", ok, out)
	}
	ok, out, _ = acpExecTool("list_files", map[string]any{"path": "."}, tmp)
	if !ok || !strings.Contains(out, filepath.Join("sub", "hello.txt")) {
		t.Fatalf("list_files got ok=%v out=%q", ok, out)
	}
}

func TestResolveActiveBackend(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"status":"ok"}`))
			return
		}
		http.NotFound(w, r)
	}))
	defer ts.Close()

	u, err := url.Parse(ts.URL)
	if err != nil {
		t.Fatalf("parse url: %v", err)
	}
	phonePort, err := strconv.Atoi(u.Port())
	if err != nil {
		t.Fatalf("parse port: %v", err)
	}

	// auto prefers healthy phone backend
	gotPort, gotBackend := resolveActiveBackend(serverConfig{port: 18922, phonePort: phonePort, backend: "auto"})
	if gotPort != phonePort || gotBackend != "phone" {
		t.Fatalf("auto with healthy phone: got (%d, %q), want (%d, %q)", gotPort, gotBackend, phonePort, "phone")
	}

	// explicit --port stays local even in auto mode
	gotPort, gotBackend = resolveActiveBackend(serverConfig{port: 19999, phonePort: phonePort, backend: "auto", portExplicit: true})
	if gotPort != 19999 || gotBackend != "local" {
		t.Fatalf("auto with explicit port: got (%d, %q), want (19999, local)", gotPort, gotBackend)
	}

	// explicit --backend=local ignores healthy phone
	gotPort, gotBackend = resolveActiveBackend(serverConfig{port: 18922, phonePort: phonePort, backend: "local"})
	if gotPort != 18922 || gotBackend != "local" {
		t.Fatalf("local backend: got (%d, %q), want (18922, local)", gotPort, gotBackend)
	}

	// auto falls back to local when phone is offline
	ts.Close()
	gotPort, gotBackend = resolveActiveBackend(serverConfig{port: 18922, phonePort: phonePort, backend: "auto"})
	if gotPort != 18922 || gotBackend != "local" {
		t.Fatalf("auto with offline phone: got (%d, %q), want (18922, local)", gotPort, gotBackend)
	}
}

func TestNormalizeModelAndPuliBackendRouting(t *testing.T) {
	for _, raw := range []string{"puli", "loyal-puli-1.5-30b", "loyal-puli-1.5-30b-thinking", "LoyalAI/Loyal-Puli-1.5-30B", "loyal-puli-30b", "loyal-puli-30b-thinking", "LoyalAI/Loyal-Puli-30B"} {
		if got := normalizeModel(raw); got != puliModelID {
			t.Fatalf("normalizeModel(%q) = %q, want %q", raw, got, puliModelID)
		}
	}
	for raw, want := range map[string]string{"loyal-puli-30b": puliModelID, "loyal-puli-30b-thinking": puliModelID + "-thinking"} {
		if got, ok := normalizeACPModelID(raw); !ok || got != want {
			t.Fatalf("normalizeACPModelID(%q) = (%q, %v), want (%q, true)", raw, got, ok, want)
		}
	}

	opts, err := parseArgs([]string{"-m", "puli", "bench"}, true)
	if err != nil {
		t.Fatalf("parseArgs -m puli bench: %v", err)
	}
	if opts.command != "bench" || opts.cfg.model != puliModelID {
		t.Fatalf("got cmd=%q model=%q", opts.command, opts.cfg.model)
	}

	// Puli model stays on local Vulkan iGPU even when phone server is healthy in auto mode.
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			_, _ = w.Write([]byte(`{"status":"ok"}`))
			return
		}
		http.NotFound(w, r)
	}))
	defer ts.Close()
	u, _ := url.Parse(ts.URL)
	phonePort, _ := strconv.Atoi(u.Port())

	gotPort, gotBackend := resolveActiveBackend(serverConfig{port: 18922, phonePort: phonePort, backend: "auto", model: puliModelID})
	if gotPort != 18922 || gotBackend != "local" {
		t.Fatalf("puli in auto mode: got (%d, %q), want (18922, local)", gotPort, gotBackend)
	}
}
