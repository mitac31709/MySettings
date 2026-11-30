package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	statusName = "agent-run-status.json"
	sessionTTL = "30m"
)

func statusPath() string {
	root := os.Getenv("XDG_RUNTIME_DIR")
	if root == "" {
		root = filepath.Join(os.TempDir(), fmt.Sprintf("agent-run-status-%d", os.Getuid()))
	}
	return filepath.Join(root, statusName)
}

func envBin(envKey, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(envKey)); v != "" {
		return v
	}
	return fallback
}

func runCommand(argv []string, timeout time.Duration) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		detail := strings.TrimSpace(stderr.String())
		if detail == "" {
			detail = strings.TrimSpace(stdout.String())
		}
		if detail == "" {
			detail = err.Error()
		}
		return "", fmt.Errorf("%s failed: %s", strings.Join(argv[:min(3, len(argv))], " "), detail)
	}
	return stdout.String(), nil
}

type authSession struct {
	Token     string `json:"token"`
	SessionID string `json:"sessionId"`
}

func issueSession() (authSession, error) {
	out, err := runCommand([]string{
		envBin("AGENT_RUN_T3", "t3"),
		"auth", "session", "issue",
		"--json", "--ttl", sessionTTL,
		"--label", "colorshell-agent-run",
		"--subject", "colorshell",
	}, 20*time.Second)
	if err != nil {
		return authSession{}, err
	}
	var s authSession
	if err := json.Unmarshal([]byte(out), &s); err != nil {
		return authSession{}, err
	}
	if s.Token == "" || s.SessionID == "" {
		return authSession{}, errors.New("t3 auth session issue returned no token")
	}
	return s, nil
}

func revokeSession(sessionID string) {
	if sessionID == "" {
		return
	}
	if _, err := runCommand([]string{
		envBin("AGENT_RUN_T3", "t3"),
		"auth", "session", "revoke", sessionID,
	}, 10*time.Second); err != nil {
		fmt.Fprintf(os.Stderr, "agent-run-status: revoke %s: %v\n", sessionID, err)
	}
}

func websocketTicket(httpOrigin, token string) (string, error) {
	client := &http.Client{Timeout: 15 * time.Second}
	post := func(path string) (*http.Response, error) {
		req, err := http.NewRequest(http.MethodPost, httpOrigin+path, strings.NewReader("{}"))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		return client.Do(req)
	}
	resp, err := post("/api/auth/websocket-ticket/rpc")
	if err != nil {
		return "", err
	}
	if resp.StatusCode == http.StatusNotFound {
		_ = resp.Body.Close()
		resp, err = post("/api/auth/websocket-ticket")
		if err != nil {
			return "", err
		}
	}
	defer resp.Body.Close()
	bodyBytes, _ := io.ReadAll(resp.Body)
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		snippet := string(bodyBytes)
		if len(snippet) > 200 {
			snippet = snippet[:200]
		}
		return "", fmt.Errorf("websocket ticket HTTP %d: %s", resp.StatusCode, snippet)
	}
	var body struct {
		Ticket string `json:"ticket"`
	}
	if err := json.Unmarshal(bodyBytes, &body); err != nil || body.Ticket == "" {
		return "", errors.New("websocket ticket response had no ticket")
	}
	return body.Ticket, nil
}

type rpcClient struct {
	ws      *wsConn
	mu      sync.Mutex
	nextID  int
	streams map[string]func(map[string]any)
	exits   map[string]chan map[string]any
	doneCh  chan error
}

func newRPCClient(ws *wsConn) *rpcClient {
	c := &rpcClient{
		ws:      ws,
		nextID:  1,
		streams: make(map[string]func(map[string]any)),
		exits:   make(map[string]chan map[string]any),
		doneCh:  make(chan error, 1),
	}
	go c.readLoop()
	return c
}

func (c *rpcClient) readLoop() {
	for {
		msg, err := c.ws.readMessage()
		if err != nil {
			c.doneCh <- err
			close(c.doneCh)
			return
		}
		frames, err := decodeIncoming(msg)
		if err != nil {
			fmt.Fprintf(os.Stderr, "agent-run-status: bad rpc frame: %v\n", err)
			continue
		}
		for _, frame := range frames {
			switch frame.Type {
			case "chunk":
				_ = c.ws.sendText(encodeAck(frame.RequestID))
				c.mu.Lock()
				handler := c.streams[frame.RequestID]
				c.mu.Unlock()
				if handler != nil {
					for _, val := range frame.Values {
						handler(val)
					}
				}
			case "exit":
				c.mu.Lock()
				ch, ok := c.exits[frame.RequestID]
				delete(c.exits, frame.RequestID)
				c.mu.Unlock()
				if ok {
					ch <- frame.Exit
				}
			case "Defect", "ClientProtocolError":
				fmt.Fprintf(os.Stderr, "agent-run-status: %s\n", frame.Type)
			}
		}
	}
}

func (c *rpcClient) stream(tag string, payload any, onValue func(map[string]any)) string {
	c.mu.Lock()
	id := strconv.Itoa(c.nextID)
	c.nextID++
	c.streams[id] = onValue
	c.mu.Unlock()
	_ = c.ws.sendText(encodeRequest(id, tag, payload))
	return id
}

func (c *rpcClient) call(tag string, payload any, timeout time.Duration) error {
	ch := make(chan map[string]any, 1)
	c.mu.Lock()
	id := strconv.Itoa(c.nextID)
	c.nextID++
	c.exits[id] = ch
	c.mu.Unlock()

	if err := c.ws.sendText(encodeRequest(id, tag, payload)); err != nil {
		c.mu.Lock()
		delete(c.exits, id)
		c.mu.Unlock()
		return err
	}

	select {
	case exitObj := <-ch:
		if errStr := exitError(exitObj); errStr != "" {
			return errors.New(errStr)
		}
		return nil
	case <-time.After(timeout):
		c.mu.Lock()
		delete(c.exits, id)
		c.mu.Unlock()
		return fmt.Errorf("timed out waiting for %s", tag)
	}
}

func readStatus() *statusDoc {
	b, err := os.ReadFile(statusPath())
	if err != nil {
		return nil
	}
	var doc statusDoc
	if err := json.Unmarshal(b, &doc); err != nil {
		return nil
	}
	return &doc
}

func writeStatus(doc statusDoc, replaceMock bool) error {
	path := statusPath()
	if !replaceMock {
		if cur := readStatus(); cur != nil && cur.Source == "mock" && doc.Source != "mock" {
			return nil
		}
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(doc); err != nil {
		return err
	}
	tmp := fmt.Sprintf("%s.%d.tmp", path, os.Getpid())
	if err := os.WriteFile(tmp, buf.Bytes(), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func withServer(fn func(rpc *rpcClient) error) error {
	runtime := discoverServer(nil, "")
	if runtime == nil {
		return errors.New("T3 Code server is not running ($T3CODE_HOME/userdata/server-runtime.json)")
	}
	if !versionSupported(runtime.ServerVersion) {
		return fmt.Errorf("T3 Code %s is not the pinned RPC (expected %s). Update the bridge before using it.",
			runtime.ServerVersion, supportedT3Version)
	}
	sess, err := issueSession()
	if err != nil {
		return err
	}
	defer revokeSession(sess.SessionID)

	ticket, err := websocketTicket(runtime.HTTP, sess.Token)
	if err != nil {
		return err
	}
	ws, err := dialWebSocket(websocketURL(runtime.HTTP, ticket))
	if err != nil {
		return err
	}
	defer ws.close()

	rpc := newRPCClient(ws)
	return fn(rpc)
}

func dispatchStored(threadID string, build func(statusThread) (map[string]any, error)) error {
	doc := readStatus()
	if doc == nil {
		return fmt.Errorf("thread %s is not in %s", threadID, statusPath())
	}
	var found *statusThread
	for i := range doc.Threads {
		if doc.Threads[i].ID == threadID {
			found = &doc.Threads[i]
			break
		}
	}
	if found == nil {
		return fmt.Errorf("thread %s is not in %s", threadID, statusPath())
	}
	command, err := build(*found)
	if err != nil {
		return err
	}
	return withServer(func(rpc *rpcClient) error {
		return rpc.call(dispatchMethod, command, 15*time.Second)
	})
}

func spawnDetached(argv []string) {
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "agent-run-status: %s: %v\n", argv[0], err)
	}
}

func openThread(threadID string) {
	doc := readStatus()
	if doc != nil {
		for _, t := range doc.Threads {
			if t.ID == threadID && t.OpenURL != nil && *t.OpenURL != "" {
				spawnDetached([]string{envBin("AGENT_RUN_XDG_OPEN", "xdg-open"), *t.OpenURL})
				return
			}
		}
	}
	spawnDetached([]string{envBin("AGENT_RUN_T3_DESKTOP", "t3code-desktop")})
}

func writeIdle(detail, serverVersion string) {
	cur := readStatus()
	if cur != nil && cur.Source == "mock" {
		return
	}
	curDetail := ""
	if cur != nil && cur.Detail != nil {
		curDetail = *cur.Detail
	}
	curVer := ""
	if cur != nil && cur.ServerVersion != nil {
		curVer = *cur.ServerVersion
	}
	if cur != nil && cur.Source == "t3" && !cur.Connected && curDetail == detail && curVer == serverVersion && len(cur.Threads) == 0 {
		return
	}
	_ = writeStatus(statusDoc{
		Source:        "t3",
		UpdatedAt:     isoMs(time.Now().UnixMilli()),
		Connected:     false,
		ServerVersion: strPtrOrNil(serverVersion),
		Detail:        strPtrOrNil(detail),
		Threads:       []statusThread{},
	}, false)
}

func runDaemonSession(stopCh <-chan struct{}) error {
	runtime := discoverServer(nil, "")
	if runtime == nil {
		writeIdle("T3 Code server is not running", "")
		return errors.New("T3 Code server is not running")
	}
	if !versionSupported(runtime.ServerVersion) {
		writeIdle(
			fmt.Sprintf("RPC mismatch: server %s, bridge expects %s", runtime.ServerVersion, supportedT3Version),
			runtime.ServerVersion,
		)
		return fmt.Errorf("refusing T3 Code %s; bridge expects %s", runtime.ServerVersion, supportedT3Version)
	}

	sess, err := issueSession()
	if err != nil {
		return err
	}
	defer revokeSession(sess.SessionID)

	envID := readEnvironmentID(runtime)
	ticket, err := websocketTicket(runtime.HTTP, sess.Token)
	if err != nil {
		return err
	}
	ws, err := dialWebSocket(websocketURL(runtime.HTTP, ticket))
	if err != nil {
		return err
	}
	defer ws.close()

	rpc := newRPCClient(ws)
	state := createState()
	var stateMu sync.Mutex
	subscriptions := make(map[string]string)
	publishCh := make(chan struct{}, 1)

	triggerPublish := func() {
		select {
		case publishCh <- struct{}{}:
		default:
		}
	}

	ensureSub := func(threadID string) {
		if threadID == "" {
			return
		}
		if _, ok := subscriptions[threadID]; ok {
			return
		}
		id := rpc.stream(threadMethod, map[string]any{
			"threadId":                threadID,
			"requestCompletionMarker": true,
		}, func(item map[string]any) {
			stateMu.Lock()
			applyThreadItem(state, item)
			stateMu.Unlock()
			triggerPublish()
		})
		subscriptions[threadID] = id
	}

	rpc.stream(shellMethod, map[string]any{"requestCompletionMarker": true}, func(item map[string]any) {
		stateMu.Lock()
		applyShellItem(state, item)
		for _, t := range state.threads {
			if isLive(t) || (t.SeenActive && t.FinishedAtMs == nil) {
				ensureSub(t.ID)
			}
		}
		stateMu.Unlock()
		triggerPublish()
	})

	serverVer := runtime.ServerVersion
	if serverVer == "" {
		serverVer = supportedT3Version
	}

	publishDone := make(chan struct{})
	go func() {
		defer close(publishDone)
		var debounce *time.Timer
		var debounceCh <-chan time.Time
		for {
			select {
			case <-publishCh:
				if debounce == nil {
					debounce = time.NewTimer(40 * time.Millisecond)
					debounceCh = debounce.C
				}
			case <-debounceCh:
				debounce = nil
				debounceCh = nil
				stateMu.Lock()
				doc := renderStatus(state, time.Now().UnixMilli(), renderContext{
					Connected:     true,
					ServerVersion: serverVer,
					EnvironmentID: envID,
					Source:        "t3",
				})
				stateMu.Unlock()
				if err := writeStatus(doc, true); err != nil {
					fmt.Fprintf(os.Stderr, "agent-run-status: write status: %v\n", err)
				}
			case <-rpc.doneCh:
				if debounce != nil {
					debounce.Stop()
				}
				return
			case <-stopCh:
				if debounce != nil {
					debounce.Stop()
				}
				return
			}
		}
	}()

	select {
	case <-stopCh:
		ws.close()
		<-publishDone
		return nil
	case err := <-rpc.doneCh:
		<-publishDone
		if err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		return nil
	}
}

func runDaemon() {
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	stopCh := make(chan struct{})
	go func() {
		<-sigCh
		close(stopCh)
	}()

	for {
		select {
		case <-stopCh:
			goto done
		default:
		}
		if err := runDaemonSession(stopCh); err != nil {
			select {
			case <-stopCh:
				goto done
			default:
				fmt.Fprintf(os.Stderr, "agent-run-status: %v\n", err)
			}
		}
		select {
		case <-stopCh:
			goto done
		case <-time.After(2 * time.Second):
		}
	}

done:
	if cur := readStatus(); cur == nil || cur.Source != "mock" {
		_ = writeStatus(statusDoc{
			Source:    "t3",
			UpdatedAt: isoMs(time.Now().UnixMilli()),
			Connected: false,
			Threads:   []statusThread{},
		}, true)
	}
}

func runMock(name string) error {
	if name == "clear" {
		_ = os.Remove(statusPath())
		fmt.Printf("cleared %s\n", statusPath())
		return nil
	}
	doc, err := mockDocument(name, time.Now().UnixMilli())
	if err != nil {
		return err
	}
	if err := writeStatus(doc, true); err != nil {
		return err
	}
	fmt.Printf("wrote %d mock thread(s) to %s\n", len(doc.Threads), statusPath())
	fmt.Println("Stop the bridge first if it is connected to T3, or the next event replaces this file:")
	fmt.Println("  systemctl --user stop agent-run-status")
	return nil
}

func printUsage() {
	fmt.Printf(`agent-run-status — T3 Code run card bridge for Colorshell

  daemon
  mock <%s|clear>
  approve <thread>
  deny <thread>
  stop <thread>
  open <thread>
  status

Status file: %s
Speaks t3code %s orchestration RPC (protocol %s) only.
`, strings.Join(mockNames, "|"), statusPath(), supportedT3Version, orchestrationProtocol)
}

func main() {
	var command, arg string
	if len(os.Args) > 1 {
		command = os.Args[1]
	}
	if len(os.Args) > 2 {
		arg = os.Args[2]
	}

	var err error
	switch {
	case command == "daemon":
		runDaemon()
	case command == "mock":
		err = runMock(arg)
	case command == "approve" && arg != "":
		err = dispatchStored(arg, func(t statusThread) (map[string]any, error) {
			if t.Approval == nil || t.Approval.RequestID == "" {
				return nil, fmt.Errorf("%s has no pending approval", arg)
			}
			return approvalCommand(t.ID, t.Approval.RequestID, "accept"), nil
		})
	case command == "deny" && arg != "":
		err = dispatchStored(arg, func(t statusThread) (map[string]any, error) {
			if t.Approval == nil || t.Approval.RequestID == "" {
				return nil, fmt.Errorf("%s has no pending approval", arg)
			}
			return approvalCommand(t.ID, t.Approval.RequestID, "decline"), nil
		})
	case command == "stop" && arg != "":
		err = dispatchStored(arg, func(t statusThread) (map[string]any, error) {
			if t.RunID == nil || *t.RunID == "" {
				return nil, fmt.Errorf("%s has no active run", arg)
			}
			return interruptCommand(t.ID, *t.RunID), nil
		})
	case command == "open" && arg != "":
		openThread(arg)
	case command == "status":
		doc := readStatus()
		var out any = map[string]any{"threads": []any{}}
		if doc != nil {
			out = doc
		}
		b, _ := json.MarshalIndent(out, "", "  ")
		fmt.Println(string(b))
	default:
		printUsage()
		if command != "" {
			os.Exit(1)
		}
	}

	if err != nil {
		fmt.Fprintf(os.Stderr, "agent-run-status: %v\n", err)
		os.Exit(1)
	}
}
