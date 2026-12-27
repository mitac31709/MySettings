package main

import (
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

var testNowMs, _ = parseTimeMs("2026-11-22T12:00:00.000Z")

func makeShellThread(overrides map[string]any) map[string]any {
	m := map[string]any{
		"id":                    "thread_1",
		"projectId":             "project_1",
		"title":                 "Fix flaky checkout test",
		"providerInstanceId":    "claude",
		"modelSelection":        map[string]any{"instanceId": "claude", "model": "sonnet"},
		"status":                "running",
		"activityRunStatus":     "running",
		"activeRunId":           "run_1",
		"latestRunId":           "run_1",
		"latestRunStartedAt":    "2026-11-22T11:59:47.000Z",
		"pendingRuntimeRequest": nil,
		"latestVisibleMessage":  nil,
		"updatedAt":             "2026-11-22T11:59:55.000Z",
		"createdAt":             "2026-11-22T11:59:40.000Z",
	}
	for k, v := range overrides {
		m[k] = v
	}
	return m
}

func TestPastTense(t *testing.T) {
	if got := pastTense("Editing src/billing/invoice.ts"); got != "Edited src/billing/invoice.ts" {
		t.Fatalf("got %q", got)
	}
	if got := pastTense("Found 4 call sites"); got != "Found 4 call sites" {
		t.Fatalf("got %q", got)
	}
}

func TestRunningTurnAndPastTenseRows(t *testing.T) {
	st := createState()
	applyShellItem(st, map[string]any{
		"kind": "snapshot",
		"snapshot": map[string]any{
			"threads": []any{makeShellThread(nil)},
		},
	})
	applyThreadItem(st, map[string]any{
		"kind": "snapshot",
		"projection": map[string]any{
			"thread": map[string]any{"id": "thread_1", "title": "Fix flaky checkout test"},
			"turnItems": []any{
				map[string]any{
					"id": "a1", "type": "file_search", "title": "Reading 12 files",
					"status": "completed", "ordinal": float64(1), "runId": "run_1",
					"startedAt": "2026-11-22T11:59:48.000Z", "completedAt": "2026-11-22T11:59:50.000Z",
				},
				map[string]any{
					"id": "a2", "type": "file_change", "fileName": "src/billing/invoice.ts",
					"status": "running", "ordinal": float64(2), "runId": "run_1",
					"startedAt": "2026-11-22T11:59:50.000Z", "completedAt": nil,
				},
			},
			"checkpoints":     []any{},
			"runtimeRequests": []any{},
		},
	})

	doc := renderStatus(st, testNowMs, renderContext{Connected: true, EnvironmentID: "env_1", ServerVersion: "0.1.11"})
	if len(doc.Threads) != 1 {
		t.Fatalf("expected 1 thread, got %d", len(doc.Threads))
	}
	th := doc.Threads[0]
	if th.Phase != "running" || th.Provider != "Claude" || th.Model != "sonnet" || th.Step != 2 {
		t.Fatalf("unexpected thread header: %+v", th)
	}
	if !reflect.DeepEqual(th.Segments, []string{"done", "active"}) {
		t.Fatalf("segments: %v", th.Segments)
	}
	if th.Rows[0].Text != "Read 12 files" || th.Rows[0].State != "done" || *th.Rows[0].DurationMs != 2000 {
		t.Fatalf("row 0: %+v", th.Rows[0])
	}
	if th.Rows[1].Text != "Editing src/billing/invoice.ts" || th.Rows[1].State != "active" {
		t.Fatalf("row 1: %+v", th.Rows[1])
	}
	if *th.OpenURL != "t3code://app/env_1/thread_1" || *th.RunID != "run_1" {
		t.Fatalf("openURL/runID: %v %v", th.OpenURL, th.RunID)
	}
}

func TestApprovalPendingAndResolution(t *testing.T) {
	st := createState()
	applyShellItem(st, map[string]any{
		"kind": "thread.updated", "location": "active",
		"thread": makeShellThread(map[string]any{
			"status":                "waiting",
			"pendingRuntimeRequest": map[string]any{"id": "req_9", "kind": "command"},
			"updatedAt":             "2026-11-22T11:59:58.000Z",
		}),
	})
	applyThreadItem(st, map[string]any{
		"kind": "event",
		"event": map[string]any{
			"type": "turn-item.updated", "occurredAt": "2026-11-22T11:59:58.000Z",
			"payload": map[string]any{
				"id": "ap1", "threadId": "thread_1", "type": "approval_request",
				"requestId": "req_9", "prompt": "Run npm test", "status": "waiting",
				"ordinal": float64(3), "runId": "run_1", "startedAt": "2026-11-22T11:59:58.000Z",
			},
		},
	})
	waiting := renderStatus(st, testNowMs, renderContext{Connected: true})
	if waiting.Threads[0].Phase != "approval" || waiting.Threads[0].Approval == nil || waiting.Threads[0].Approval.RequestID != "req_9" {
		t.Fatalf("expected approval state: %+v", waiting.Threads[0])
	}
	if waiting.Threads[0].Rows[len(waiting.Threads[0].Rows)-1].State != "approval" {
		t.Fatalf("last row should be approval: %+v", waiting.Threads[0].Rows)
	}

	applyThreadItem(st, map[string]any{
		"kind": "event",
		"event": map[string]any{
			"type": "runtime-request.updated", "occurredAt": "2026-11-22T11:59:59.000Z",
			"payload": map[string]any{"id": "req_9", "threadId": "thread_1", "status": "resolved", "kind": "command"},
		},
	})
	applyShellItem(st, map[string]any{
		"kind": "thread.updated", "location": "active",
		"thread": makeShellThread(map[string]any{"pendingRuntimeRequest": nil, "status": "running", "updatedAt": "2026-11-22T11:59:59.000Z"}),
	})
	resumed := renderStatus(st, testNowMs, renderContext{Connected: true})
	if resumed.Threads[0].Phase != "running" || resumed.Threads[0].Approval != nil {
		t.Fatalf("expected resumed running: %+v", resumed.Threads[0])
	}
}

func TestDoneHoldAndHideAndHistoricalCompleted(t *testing.T) {
	st := createState()
	applyShellItem(st, map[string]any{"kind": "thread.updated", "location": "active", "thread": makeShellThread(nil)})
	renderStatus(st, testNowMs, renderContext{Connected: true})
	applyThreadItem(st, map[string]any{
		"kind": "event",
		"event": map[string]any{
			"type": "checkpoint.captured", "occurredAt": "2026-11-22T12:00:01.000Z",
			"payload": map[string]any{"threadId": "thread_1", "filesTotal": map[string]any{"count": float64(2)}},
		},
	})
	applyShellItem(st, map[string]any{
		"kind": "thread.updated", "location": "active",
		"thread": makeShellThread(map[string]any{
			"status": "completed", "activityRunStatus": nil, "activeRunId": nil,
			"pendingRuntimeRequest": nil, "updatedAt": "2026-11-22T12:00:02.000Z",
		}),
	})
	done := renderStatus(st, testNowMs+1000, renderContext{Connected: true})
	if len(done.Threads) != 1 || done.Threads[0].Phase != "done" || *done.Threads[0].FilesChanged != 2 {
		t.Fatalf("unexpected done: %+v", done.Threads)
	}
	if !regexp.MustCompile(`^Done in \d+s · 2 files changed$`).MatchString(done.Threads[0].Action) {
		t.Fatalf("unexpected action: %q", done.Threads[0].Action)
	}
	hidden := renderStatus(st, testNowMs+1000+hideAfterMs, renderContext{Connected: true})
	if len(hidden.Threads) != 0 {
		t.Fatalf("expected hidden after HIDE_AFTER_MS")
	}

	// Historical completed stays hidden
	st2 := createState()
	applyShellItem(st2, map[string]any{
		"kind": "snapshot",
		"snapshot": map[string]any{
			"threads": []any{makeShellThread(map[string]any{
				"status": "completed", "activityRunStatus": nil, "activeRunId": nil, "pendingRuntimeRequest": nil,
			})},
		},
	})
	if len(renderStatus(st2, testNowMs, renderContext{Connected: true}).Threads) != 0 {
		t.Fatalf("historical completed thread must stay hidden")
	}
}

func TestRPCAndDiscoveryAndMocks(t *testing.T) {
	raw := encodeRequest("7", shellMethod, map[string]any{"requestCompletionMarker": true})
	var req map[string]any
	_ = json.Unmarshal([]byte(raw), &req)
	if req["_tag"] != "Request" || req["tag"] != shellMethod {
		t.Fatalf("bad request: %v", req)
	}
	frames, err := decodeIncoming([]byte(`{"_tag":"Chunk","requestId":"7","values":[{"kind":"synchronized"}]}`))
	if err != nil || len(frames) != 1 || frames[0].Type != "chunk" || encodeAck(frames[0].RequestID) != `{"_tag":"Ack","requestId":"7"}` {
		t.Fatalf("bad frames: %+v err=%v", frames, err)
	}
	ap := approvalCommand("thread_1", "req_9", "decline")
	if ap["type"] != "runtime-request.respond" || ap["decision"] != "decline" {
		t.Fatalf("bad approval: %v", ap)
	}
	if !versionSupported("0.1.11") || !versionSupported("0.1.18") || !versionSupported("") || versionSupported("0.0.42") {
		t.Fatalf("versionSupported mismatch")
	}

	if loopbackOrigin("http://0.0.0.0:3773") != "http://127.0.0.1:3773" || loopbackOrigin("http://192.168.1.20:3773") != "" {
		t.Fatalf("loopbackOrigin mismatch")
	}
	if !isAlive(os.Getpid()) {
		t.Fatalf("current pid should be alive")
	}

	home := t.TempDir()
	_ = os.MkdirAll(filepath.Join(home, "userdata"), 0o755)
	_ = os.WriteFile(filepath.Join(home, "userdata", "server-runtime.json"),
		[]byte(fmt.Sprintf(`{"version":1,"pid":%d,"port":3773,"origin":"http://127.0.0.1:3773","startedAt":"2026-11-22T11:00:00.000Z","serverVersion":"0.1.11"}`, os.Getpid())),
		0o600)
	_ = os.MkdirAll(filepath.Join(home, "dev"), 0o755)
	_ = os.WriteFile(filepath.Join(home, "dev", "server-runtime.json"),
		[]byte(`{"version":1,"pid":2147483646,"port":1,"origin":"http://127.0.0.1:1","startedAt":"2026-11-22T12:00:00.000Z","serverVersion":"0.1.11"}`),
		0o600)
	found := discoverServer(map[string]string{"T3CODE_HOME": home}, home)
	if found == nil || found.HTTP != "http://127.0.0.1:3773" || found.ServerVersion != "0.1.11" {
		t.Fatalf("discoverServer: %+v", found)
	}
	u, _ := url.Parse(websocketURL(found.HTTP, "ticket value"))
	if u.Path != "/ws" || u.Query().Get("wsTicket") != "ticket value" || u.Query().Get("orchestrationProtocol") != "2" {
		t.Fatalf("bad ws url: %s", u.String())
	}

	doc, err := mockDocument("multi", testNowMs)
	if err != nil || doc.Source != "mock" || len(doc.Threads) != 2 {
		t.Fatalf("mock multi: %+v err=%v", doc, err)
	}
}

func TestWebSocketRoundTrip(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key := r.Header.Get("Sec-WebSocket-Key")
		h := sha1.Sum([]byte(key + wsGUID))
		accept := base64.StdEncoding.EncodeToString(h[:])
		hj, ok := w.(http.Hijacker)
		if !ok {
			t.Error("hijack unsupported")
			return
		}
		conn, rw, err := hj.Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n")
		_ = rw.Flush()
		// Echo one client text frame back as unmasked server text frame
		sc := &wsConn{conn: conn, br: rw.Reader}
		msg, err := sc.readMessage()
		if err != nil {
			return
		}
		resp := append([]byte{0x81, byte(len(msg))}, msg...)
		_, _ = conn.Write(resp)
	}))
	defer srv.Close()

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws"
	c, err := dialWebSocket(wsURL)
	if err != nil {
		t.Fatalf("dialWebSocket failed: %v", err)
	}
	defer c.close()

	if err := c.sendText(`{"hello":"world"}`); err != nil {
		t.Fatalf("sendText failed: %v", err)
	}
	got, err := c.readMessage()
	if err != nil || string(got) != `{"hello":"world"}` {
		t.Fatalf("readMessage got=%q err=%v", string(got), err)
	}
}

func TestSummaryStatusDetailAndDynamicTools(t *testing.T) {
	st := createState()
	applyShellItem(st, map[string]any{
		"kind": "snapshot",
		"snapshot": map[string]any{
			"projects": []any{
				map[string]any{
					"id":            "project_1",
					"title":         "MySettings",
					"workspaceRoot": "/home/mitac/MySettings",
				},
			},
			"threads": []any{makeShellThread(map[string]any{
				"title":              "AI状況カードに作業概要と現状を表示",
				"branch":             "main",
				"providerInstanceId": "antigravity",
				"modelSelection":     map[string]any{"instanceId": "antigravity", "model": "gemini-4-neon"},
			})},
		},
	})
	applyThreadItem(st, map[string]any{
		"kind": "snapshot",
		"projection": map[string]any{
			"thread": map[string]any{"id": "thread_1"},
			"messages": []any{
				map[string]any{
					"id": "m1", "threadId": "thread_1", "role": "user",
					"text": "AIの状況のカードに、作業の概要と現状も表示するようにしたい。",
				},
			},
			"turnItems": []any{
				map[string]any{
					"id": "r1", "type": "reasoning", "runId": "run_1", "ordinal": float64(1),
					"text": "Inspecting aggregate.go and Colorshell card layout.",
				},
				map[string]any{
					"id": "t1", "type": "dynamic_tool", "runId": "run_1", "ordinal": float64(2),
					"toolName": "Read", "title": "Read /home/mitac/MySettings/pkgs/agent-run-status/aggregate.go",
					"status": "completed", "startedAt": "2026-11-22T11:59:48.000Z", "completedAt": "2026-11-22T11:59:49.000Z",
				},
				map[string]any{
					"id": "t2", "type": "command_execution", "runId": "run_1", "ordinal": float64(3),
					"title": "Ran command", "input": "$ go test -v ./...",
					"status": "completed", "startedAt": "2026-11-22T11:59:49.000Z", "completedAt": "2026-11-22T11:59:50.000Z",
				},
				map[string]any{
					"id": "t3", "type": "dynamic_tool", "runId": "run_1", "ordinal": float64(4),
					"toolName": "t3-code.t3_thread_read", "title": nil,
					"input":  map[string]any{"toolSummary": "Read current thread activity fields"},
					"status": "running", "startedAt": "2026-11-22T11:59:51.000Z",
				},
			},
			"plans":           []any{},
			"checkpoints":     []any{},
			"runtimeRequests": []any{},
		},
	})

	doc := renderStatus(st, testNowMs, renderContext{Connected: true, EnvironmentID: "env_1", ServerVersion: "0.1.11"})
	if len(doc.Threads) != 1 {
		t.Fatalf("expected 1 thread, got %d", len(doc.Threads))
	}
	th := doc.Threads[0]
	if th.Provider != "Antigravity" || th.Project != "MySettings" || th.Branch != "main" {
		t.Fatalf("metadata mismatch: %+v", th)
	}
	if th.Summary != "AIの状況のカードに、作業の概要と現状も表示するようにしたい。" {
		t.Fatalf("unexpected summary: %q", th.Summary)
	}
	if th.Status != "実行中" {
		t.Fatalf("unexpected status: %q", th.Status)
	}
	if th.StatusDetail != "Inspecting aggregate.go and Colorshell card layout." {
		t.Fatalf("unexpected statusDetail: %q", th.StatusDetail)
	}
	if len(th.Rows) != 3 {
		t.Fatalf("expected 3 rows, got %d: %+v", len(th.Rows), th.Rows)
	}
	if th.Rows[0].Kind != "read" || th.Rows[0].Text != "Read pkgs/agent-run-status/aggregate.go" {
		t.Fatalf("row 0 mismatch: %+v", th.Rows[0])
	}
	if th.Rows[1].Kind != "command" || th.Rows[1].Text != "Ran go test -v ./..." {
		t.Fatalf("row 1 mismatch: %+v", th.Rows[1])
	}
	if th.Rows[2].Text != "Read current thread activity fields" || th.Rows[2].State != "active" {
		t.Fatalf("row 2 mismatch: %+v", th.Rows[2])
	}

	// Todo list takes precedence for StatusDetail while running
	applyThreadItem(st, map[string]any{
		"kind": "event",
		"event": map[string]any{
			"type": "turn-item.updated", "occurredAt": "2026-11-22T11:59:56.000Z",
			"payload": map[string]any{
				"id": "todo1", "threadId": "thread_1", "runId": "run_1", "type": "todo_list",
				"steps": []any{
					map[string]any{"id": "s1", "text": "Bridge data", "status": "completed"},
					map[string]any{"id": "s2", "text": "Colorshell UI を更新", "status": "running"},
					map[string]any{"id": "s3", "text": "Verify", "status": "pending"},
				},
			},
		},
	})
	withTodo := renderStatus(st, testNowMs, renderContext{Connected: true})
	if withTodo.Threads[0].StatusDetail != "[2/3] Colorshell UI を更新" {
		t.Fatalf("expected todo statusDetail, got %q", withTodo.Threads[0].StatusDetail)
	}

	// Goal objective overrides user prompt for Summary
	applyShellItem(st, map[string]any{
		"kind": "thread.updated", "location": "active",
		"thread": makeShellThread(map[string]any{
			"goal": map[string]any{"objective": "Ship card overview and live status", "status": "active"},
		}),
	})
	withGoal := renderStatus(st, testNowMs, renderContext{Connected: true})
	if withGoal.Threads[0].Summary != "Ship card overview and live status" {
		t.Fatalf("expected goal objective summary, got %q", withGoal.Threads[0].Summary)
	}
}

func TestTruncateRunesUTF8Safe(t *testing.T) {
	in := strings.Repeat("あ", 50)
	got := truncateRunes(in, 10)
	if len([]rune(got)) != 10 || !strings.HasSuffix(got, "…") {
		t.Fatalf("bad rune truncation: %q (len=%d)", got, len([]rune(got)))
	}
}
