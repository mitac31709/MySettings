package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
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
