package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

type acpModelInfo struct {
	ModelID     string `json:"modelId"`
	Name        string `json:"name"`
	Description string `json:"description"`
}

type acpModeInfo struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description"`
}

var acpModels = []acpModelInfo{
	{
		ModelID:     "qwen3.5:4b",
		Name:        "Qwen3.5-4B (Fast)",
		Description: "Local CPU Q4_K_M, thinking off (fast response)",
	},
	{
		ModelID:     "qwen3.5:4b-thinking",
		Name:        "Qwen3.5-4B (Thinking)",
		Description: "Local CPU Q4_K_M, reasoning enabled",
	},
	{
		ModelID:     "loyal-puli-1.5-30b",
		Name:        "Loyal Puli 1.5 30B (Vulkan iGPU)",
		Description: "Local Intel iGPU Vulkan ternary 30B, low reasoning",
	},
	{
		ModelID:     "loyal-puli-1.5-30b-thinking",
		Name:        "Loyal Puli 1.5 30B (Vulkan iGPU, Thinking)",
		Description: "Local Intel iGPU Vulkan ternary 30B, medium reasoning",
	},
}

var acpModes = []acpModeInfo{
	{
		ID:          "code",
		Name:        "Code",
		Description: "Compact workspace tools (list/read/write files, run command)",
	},
	{
		ID:          "ask",
		Name:        "Ask",
		Description: "Fast direct chat without tool schemas",
	},
}

var acpTools = []map[string]any{
	{
		"type": "function",
		"function": map[string]any{
			"name":        "list_files",
			"description": "List files under path in workspace.",
			"parameters": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path": map[string]any{"type": "string", "description": "Relative or absolute directory"},
					"glob": map[string]any{"type": "string", "description": "Optional filename filter"},
				},
			},
		},
	},
	{
		"type": "function",
		"function": map[string]any{
			"name":        "read_file",
			"description": "Read lines from a UTF-8 text file.",
			"parameters": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path":       map[string]any{"type": "string", "description": "File path"},
					"start_line": map[string]any{"type": "integer", "description": "1-based start line"},
					"max_lines":  map[string]any{"type": "integer", "description": "Max lines (default 200)"},
				},
				"required": []string{"path"},
			},
		},
	},
	{
		"type": "function",
		"function": map[string]any{
			"name":        "write_file",
			"description": "Write full content to a file.",
			"parameters": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"path":    map[string]any{"type": "string", "description": "File path"},
					"content": map[string]any{"type": "string", "description": "Full file text"},
				},
				"required": []string{"path", "content"},
			},
		},
	},
	{
		"type": "function",
		"function": map[string]any{
			"name":        "run_command",
			"description": "Run a shell command in the workspace.",
			"parameters": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"command": map[string]any{"type": "string", "description": "Bash command"},
				},
				"required": []string{"command"},
			},
		},
	},
}

var (
	reT3Instructions    = regexp.MustCompile(`(?s)<t3_code_instructions>.*?</t3_code_instructions>\s*`)
	rePullRequestLink   = regexp.MustCompile(`(?s)<pull_request_linking>.*?</pull_request_linking>\s*`)
	reRuntimeInfo       = regexp.MustCompile(`(?s)<runtime_info>.*?</runtime_info>\s*`)
	reUserRequest       = regexp.MustCompile(`(?s)^\s*<user_request>\s*(.*?)\s*</user_request>\s*$`)
	reUnsafeSessionChar = regexp.MustCompile(`[^A-Za-z0-9._-]`)
)

func randomHex(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func stripT3PromptWrappers(text string) string {
	cleaned := reT3Instructions.ReplaceAllString(text, "")
	cleaned = rePullRequestLink.ReplaceAllString(cleaned, "")
	cleaned = reRuntimeInfo.ReplaceAllString(cleaned, "")
	if m := reUserRequest.FindStringSubmatch(cleaned); len(m) == 2 {
		cleaned = m[1]
	}
	return strings.TrimSpace(cleaned)
}

func extractACPPromptText(blocks []any) string {
	var parts []string
	for _, raw := range blocks {
		block, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		btype, _ := block["type"].(string)
		switch btype {
		case "text":
			if txt := stripT3PromptWrappers(asString(block["text"])); txt != "" {
				parts = append(parts, txt)
			}
		case "resource":
			res, _ := block["resource"].(map[string]any)
			uri := asString(res["uri"])
			if body, ok := res["text"].(string); ok {
				parts = append(parts, fmt.Sprintf("[Resource: %s]\n%s", uri, body))
			} else if uri != "" {
				parts = append(parts, fmt.Sprintf("[Resource: %s]", uri))
			}
		case "resource_link":
			uri := asString(block["uri"])
			name := asString(block["name"])
			label := uri
			if name != "" && uri != "" {
				label = fmt.Sprintf("%s (%s)", name, uri)
			} else if name != "" {
				label = name
			}
			if label != "" {
				parts = append(parts, fmt.Sprintf("[Resource: %s]", label))
			}
		}
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

func asString(v any) string {
	if v == nil {
		return ""
	}
	if s, ok := v.(string); ok {
		return s
	}
	return fmt.Sprintf("%v", v)
}

func asInt(v any, fallback int) int {
	switch x := v.(type) {
	case float64:
		return int(x)
	case int:
		return x
	case json.Number:
		if n, err := x.Int64(); err == nil {
			return int(n)
		}
	}
	return fallback
}

func acpSessionFile(cacheDir, sessionID string) (string, error) {
	dir := filepath.Join(cacheDir, "acp-sessions")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	safe := reUnsafeSessionChar.ReplaceAllString(sessionID, "_")
	if len(safe) > 120 {
		safe = safe[:120]
	}
	if safe == "" {
		safe = "default"
	}
	return filepath.Join(dir, safe+".json"), nil
}

type acpSessionDisk struct {
	SessionID string        `json:"session_id"`
	Cwd       string        `json:"cwd"`
	ModelID   string        `json:"model_id"`
	ModeID    string        `json:"mode_id"`
	Messages  []chatMessage `json:"messages"`
}

type acpSession struct {
	sessionID          string
	cwd                string
	modelID            string
	modeID             string
	messages           []chatMessage
	alwaysAllowedTools map[string]bool

	turnMu   sync.Mutex
	cancelMu sync.Mutex
	cancelFn context.CancelFunc
	canceled bool
}

func newACPSession(sessionID, cwd string) *acpSession {
	return &acpSession{
		sessionID:          sessionID,
		cwd:                cwd,
		modelID:            defaultModelAlias,
		modeID:             "code",
		alwaysAllowedTools: make(map[string]bool),
	}
}

func (s *acpSession) startTurn() context.Context {
	s.cancelMu.Lock()
	defer s.cancelMu.Unlock()
	ctx, cancel := context.WithCancel(context.Background())
	s.cancelFn = cancel
	s.canceled = false
	return ctx
}

func (s *acpSession) endTurn() {
	s.cancelMu.Lock()
	defer s.cancelMu.Unlock()
	if s.cancelFn != nil {
		s.cancelFn()
		s.cancelFn = nil
	}
}

func (s *acpSession) cancel() {
	s.cancelMu.Lock()
	defer s.cancelMu.Unlock()
	s.canceled = true
	if s.cancelFn != nil {
		s.cancelFn()
	}
}

func (s *acpSession) isCanceled() bool {
	s.cancelMu.Lock()
	defer s.cancelMu.Unlock()
	return s.canceled
}

func (s *acpSession) modelState() map[string]any {
	return map[string]any{
		"currentModelId":  s.modelID,
		"availableModels": acpModels,
	}
}

func (s *acpSession) modeState() map[string]any {
	return map[string]any{
		"currentModeId":  s.modeID,
		"availableModes": acpModes,
	}
}

func (s *acpSession) reasoningFlag() string {
	if strings.HasSuffix(s.modelID, "-thinking") {
		return "on"
	}
	return "off"
}

func (s *acpSession) save(cacheDir string) {
	path, err := acpSessionFile(cacheDir, s.sessionID)
	if err != nil {
		return
	}
	msgs := s.messages
	if msgs == nil {
		msgs = []chatMessage{}
	}
	b, err := json.Marshal(acpSessionDisk{
		SessionID: s.sessionID,
		Cwd:       s.cwd,
		ModelID:   s.modelID,
		ModeID:    s.modeID,
		Messages:  msgs,
	})
	if err != nil {
		return
	}
	b = append(b, '\n')
	_ = atomicWriteFile(path, b, 0o644)
}

func normalizeACPModelID(id string) (string, bool) {
	switch id {
	case "loyal-puli-30b":
		return puliModelID, true
	case "loyal-puli-30b-thinking":
		return puliModelID + "-thinking", true
	}
	for _, m := range acpModels {
		if m.ModelID == id {
			return id, true
		}
	}
	return "", false
}

func isValidACPModel(id string) bool {
	_, ok := normalizeACPModelID(id)
	return ok
}

func isValidACPMode(id string) bool {
	for _, m := range acpModes {
		if m.ID == id {
			return true
		}
	}
	return false
}

func loadACPSession(cacheDir, sessionID, cwd string) *acpSession {
	path, err := acpSessionFile(cacheDir, sessionID)
	if err == nil {
		if b, rerr := os.ReadFile(path); rerr == nil {
			var d acpSessionDisk
			if json.Unmarshal(b, &d) == nil {
				s := newACPSession(sessionID, cwd)
				if d.Cwd != "" {
					s.cwd = d.Cwd
				}
				if migrated, ok := normalizeACPModelID(d.ModelID); ok {
					s.modelID = migrated
				}
				if isValidACPMode(d.ModeID) {
					s.modeID = d.ModeID
				}
				s.messages = d.Messages
				return s
			}
		}
	}
	return newACPSession(sessionID, cwd)
}

func trimMessagesForCtx(messages []chatMessage, ctxSize, maxTokens int) []chatMessage {
	reserve := maxTokens
	if ctxSize/3 < reserve {
		reserve = ctxSize / 3
	}
	budgetChars := int(float64(ctxSize-reserve-640) * 3.2)
	if budgetChars < 2048 {
		budgetChars = 2048
	}
	var kept []chatMessage
	used := 0
	for i := len(messages) - 1; i >= 0; i-- {
		b, _ := json.Marshal(messages[i])
		contentLen := len([]rune(string(b)))
		if len(kept) > 0 && used+contentLen > budgetChars {
			break
		}
		kept = append(kept, messages[i])
		used += contentLen
	}
	for i, j := 0, len(kept)-1; i < j; i, j = i+1, j-1 {
		kept[i], kept[j] = kept[j], kept[i]
	}
	for len(kept) > 0 && kept[0].Role == "tool" {
		kept = kept[1:]
	}
	return kept
}

func resolveACPPath(cwd, rawPath string) string {
	p := expandUser(rawPath)
	if !filepath.IsAbs(p) {
		p = filepath.Join(cwd, p)
	}
	if abs, err := filepath.Abs(p); err == nil {
		if eval, err2 := filepath.EvalSymlinks(abs); err2 == nil {
			return eval
		}
		return abs
	}
	return filepath.Clean(p)
}

func acpTextBlock(text string) []map[string]any {
	return []map[string]any{
		{
			"type": "content",
			"content": map[string]any{
				"type": "text",
				"text": text,
			},
		},
	}
}

func acpExecTool(name string, argsObj map[string]any, cwd string) (bool, string, []map[string]any) {
	switch name {
	case "list_files":
		relOrAbs := asString(argsObj["path"])
		if relOrAbs == "" {
			relOrAbs = "."
		}
		globPat := strings.TrimSpace(asString(argsObj["glob"]))
		target := resolveACPPath(cwd, relOrAbs)
		st, err := os.Stat(target)
		if err != nil {
			msg := fmt.Sprintf("Path does not exist: %s", target)
			return false, msg, acpTextBlock(msg)
		}
		if !st.IsDir() {
			return true, target, acpTextBlock(target)
		}
		ignoreDirs := map[string]bool{
			".git": true, "node_modules": true, ".direnv": true,
			"__pycache__": true, ".venv": true, "dist": true, "target": true,
		}
		var results []string
		errStop := errors.New("limit")
		_ = filepath.WalkDir(target, func(p string, d fs.DirEntry, werr error) error {
			if werr != nil {
				return nil
			}
			if d.IsDir() {
				if p != target && ignoreDirs[d.Name()] {
					return filepath.SkipDir
				}
				return nil
			}
			rel, rerr := filepath.Rel(target, p)
			if rerr != nil {
				rel = p
			}
			if globPat != "" && !strings.Contains(rel, globPat) {
				matched, _ := filepath.Match(globPat, d.Name())
				matchedRel, _ := filepath.Match(globPat, rel)
				if !matched && !matchedRel {
					return nil
				}
			}
			results = append(results, rel)
			if len(results) >= 200 {
				return errStop
			}
			return nil
		})
		text := "(empty)"
		if len(results) > 0 {
			text = strings.Join(results, "\n")
			if len(results) >= 200 {
				text += "\n... (truncated at 200 files)"
			}
		}
		return true, text, acpTextBlock(text)

	case "read_file":
		rawPath, ok := argsObj["path"]
		if !ok || asString(rawPath) == "" {
			msg := "Tool error (read_file): missing path"
			return false, msg, acpTextBlock(msg)
		}
		target := resolveACPPath(cwd, asString(rawPath))
		st, err := os.Stat(target)
		if err != nil || st.IsDir() {
			msg := fmt.Sprintf("File not found: %s", target)
			return false, msg, acpTextBlock(msg)
		}
		startLine := asInt(argsObj["start_line"], 1)
		if startLine < 1 {
			startLine = 1
		}
		maxLines := asInt(argsObj["max_lines"], 200)
		if maxLines < 1 {
			maxLines = 1
		}
		if maxLines > 400 {
			maxLines = 400
		}
		b, err := os.ReadFile(target)
		if err != nil {
			msg := fmt.Sprintf("Tool error (read_file): %v", err)
			return false, msg, acpTextBlock(msg)
		}
		allLines := strings.Split(strings.ReplaceAll(string(b), "\r\n", "\n"), "\n")
		if len(allLines) > 0 && allLines[len(allLines)-1] == "" && strings.HasSuffix(string(b), "\n") {
			allLines = allLines[:len(allLines)-1]
		}
		startIdx := startLine - 1
		if startIdx > len(allLines) {
			startIdx = len(allLines)
		}
		endIdx := startIdx + maxLines
		if endIdx > len(allLines) {
			endIdx = len(allLines)
		}
		var lines []string
		for idx, line := range allLines[startIdx:endIdx] {
			lines = append(lines, fmt.Sprintf("%d: %s", startLine+idx, line))
		}
		numbered := strings.Join(lines, "\n")
		if len(numbered) > 16384 {
			numbered = numbered[:16384] + "\n... (truncated)"
		}
		if numbered == "" {
			numbered = "(empty)"
		}
		return true, numbered, acpTextBlock(numbered)

	case "write_file":
		rawPath, ok := argsObj["path"]
		if !ok || asString(rawPath) == "" {
			msg := "Tool error (write_file): missing path"
			return false, msg, acpTextBlock(msg)
		}
		target := resolveACPPath(cwd, asString(rawPath))
		newText := asString(argsObj["content"])
		var oldText *string
		if st, err := os.Stat(target); err == nil && !st.IsDir() {
			if rawOld, rerr := os.ReadFile(target); rerr == nil && len(rawOld) <= 65536 {
				s := string(rawOld)
				oldText = &s
			}
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			msg := fmt.Sprintf("Tool error (write_file): %v", err)
			return false, msg, acpTextBlock(msg)
		}
		if err := os.WriteFile(target, []byte(newText), 0o644); err != nil {
			msg := fmt.Sprintf("Tool error (write_file): %v", err)
			return false, msg, acpTextBlock(msg)
		}
		msg := fmt.Sprintf("Wrote %d chars to %s", len([]rune(newText)), target)
		if len(newText) <= 65536 {
			diffBlock := map[string]any{
				"type":    "diff",
				"path":    target,
				"newText": newText,
			}
			if oldText != nil {
				diffBlock["oldText"] = *oldText
			}
			return true, msg, []map[string]any{diffBlock}
		}
		return true, msg, acpTextBlock(msg)

	case "run_command":
		command := asString(argsObj["command"])
		if command == "" {
			msg := "Tool error (run_command): missing command"
			return false, msg, acpTextBlock(msg)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "bash", "-lc", command)
		if st, err := os.Stat(cwd); err == nil && st.IsDir() {
			cmd.Dir = cwd
		}
		var stdoutBuf, stderrBuf bytes.Buffer
		cmd.Stdout = &stdoutBuf
		cmd.Stderr = &stderrBuf
		err := cmd.Run()
		code := 0
		if err != nil {
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) {
				code = exitErr.ExitCode()
			} else {
				msg := fmt.Sprintf("Tool error (run_command): %v", err)
				return false, msg, acpTextBlock(msg)
			}
		}
		combined := stdoutBuf.String()
		if stderrBuf.Len() > 0 {
			if combined != "" && !strings.HasSuffix(combined, "\n") {
				combined += "\n"
			}
			combined += stderrBuf.String()
		}
		if len(combined) > 12288 {
			combined = combined[:12288] + "\n... (output truncated)"
		}
		text := strings.TrimSpace(fmt.Sprintf("exit=%d\n%s", code, combined))
		return code == 0, text, acpTextBlock(text)

	default:
		msg := fmt.Sprintf("Unknown tool: %s", name)
		return false, msg, acpTextBlock(msg)
	}
}

type acpServer struct {
	cfg           serverConfig
	acpMaxTokens  int
	cacheDir      string
	rpcIn         io.Reader
	rpcOut        io.Writer
	writeMu       sync.Mutex
	sessionsMu    sync.Mutex
	sessions      map[string]*acpSession
	pendingMu     sync.Mutex
	pending       map[string]chan map[string]any
	nextReqID     int
}

func newACPServer(cfg serverConfig, acpMaxTokens int, in io.Reader, out io.Writer) (*acpServer, error) {
	cacheDir, err := getCacheDir()
	if err != nil {
		return nil, err
	}
	return &acpServer{
		cfg:          cfg,
		acpMaxTokens: acpMaxTokens,
		cacheDir:     cacheDir,
		rpcIn:        in,
		rpcOut:       out,
		sessions:     make(map[string]*acpSession),
		pending:      make(map[string]chan map[string]any),
		nextReqID:    1,
	}, nil
}

func (a *acpServer) sendRaw(payload map[string]any) {
	b, err := json.Marshal(payload)
	if err != nil {
		return
	}
	b = append(b, '\n')
	a.writeMu.Lock()
	defer a.writeMu.Unlock()
	_, _ = a.rpcOut.Write(b)
}

func (a *acpServer) sendResult(reqID any, result any) {
	a.sendRaw(map[string]any{"jsonrpc": "2.0", "id": reqID, "result": result})
}

func (a *acpServer) sendError(reqID any, code int, message string, data any) {
	errObj := map[string]any{"code": code, "message": message}
	if data != nil {
		errObj["data"] = data
	}
	a.sendRaw(map[string]any{"jsonrpc": "2.0", "id": reqID, "error": errObj})
}

func (a *acpServer) notify(method string, params map[string]any) {
	a.sendRaw(map[string]any{"jsonrpc": "2.0", "method": method, "params": params})
}

func (a *acpServer) sessionUpdate(sessionID string, update map[string]any) {
	a.notify("session/update", map[string]any{"sessionId": sessionID, "update": update})
}

func (a *acpServer) requestClient(ctx context.Context, method string, params map[string]any, timeout time.Duration) map[string]any {
	a.pendingMu.Lock()
	reqID := fmt.Sprintf("local-llm-%d", a.nextReqID)
	a.nextReqID++
	ch := make(chan map[string]any, 1)
	a.pending[reqID] = ch
	a.pendingMu.Unlock()

	defer func() {
		a.pendingMu.Lock()
		delete(a.pending, reqID)
		a.pendingMu.Unlock()
	}()

	a.sendRaw(map[string]any{"jsonrpc": "2.0", "id": reqID, "method": method, "params": params})

	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case resp := <-ch:
		return resp
	case <-ctx.Done():
		return nil
	case <-timer.C:
		return nil
	}
}

func (a *acpServer) getSession(sessionID string) *acpSession {
	a.sessionsMu.Lock()
	defer a.sessionsMu.Unlock()
	return a.sessions[sessionID]
}

func (a *acpServer) setModelOnSession(s *acpSession, modelID string) bool {
	migrated, ok := normalizeACPModelID(modelID)
	if !ok {
		return false
	}
	s.modelID = migrated
	s.save(a.cacheDir)
	return true
}

func (a *acpServer) setModeOnSession(s *acpSession, modeID string) bool {
	aliases := map[string]string{
		"code":      "code",
		"default":   "code",
		"ask":       "ask",
		"chat":      "ask",
		"plan":      "ask",
		"read-only": "ask",
	}
	mapped, ok := aliases[modeID]
	if !ok {
		return false
	}
	s.modeID = mapped
	s.save(a.cacheDir)
	a.sessionUpdate(s.sessionID, map[string]any{
		"sessionUpdate": "current_mode_update",
		"currentModeId": mapped,
	})
	return true
}

func (a *acpServer) streamCompletion(ctx context.Context, s *acpSession, port int, messages []chatMessage, tools []map[string]any) (bool, string, []openAIToolCall, error) {
	touchLastUsed(a.cacheDir)
	temp := 0.7
	if len(tools) > 0 {
		temp = 0.6
	}
	payload := map[string]any{
		"model":       normalizeModel(s.modelID),
		"messages":    messages,
		"temperature": temp,
		"max_tokens":  a.acpMaxTokens,
		"stream":      true,
	}
	if len(tools) > 0 {
		payload["tools"] = tools
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return false, "", nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, serverURL(port, "/v1/chat/completions"), bytes.NewReader(body))
	if err != nil {
		return false, "", nil, err
	}
	req.Header.Set("Content-Type", "application/json")

	client := &http.Client{Timeout: 600 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() != nil || s.isCanceled() {
			return true, "", nil, nil
		}
		return false, "", nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return false, "", nil, fmt.Errorf("HTTP %s: %s", resp.Status, strings.TrimSpace(string(errBody)))
	}

	var textParts strings.Builder
	tcAcc := make(map[int]*openAIToolCall)
	canceled := false

	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for scanner.Scan() {
		if ctx.Err() != nil || s.isCanceled() {
			canceled = true
			break
		}
		line := strings.TrimSpace(scanner.Text())
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		dataStr := strings.TrimSpace(line[5:])
		if dataStr == "[DONE]" {
			break
		}
		var evt sseChunk
		if err := json.Unmarshal([]byte(dataStr), &evt); err != nil || len(evt.Choices) == 0 {
			continue
		}
		delta := evt.Choices[0].Delta
		if delta.ReasoningContent != "" {
			a.sessionUpdate(s.sessionID, map[string]any{
				"sessionUpdate": "agent_thought_chunk",
				"content":       map[string]any{"type": "text", "text": delta.ReasoningContent},
			})
		}
		if delta.Content != "" {
			textParts.WriteString(delta.Content)
			a.sessionUpdate(s.sessionID, map[string]any{
				"sessionUpdate": "agent_message_chunk",
				"content":       map[string]any{"type": "text", "text": delta.Content},
			})
		}
		for _, tc := range delta.ToolCalls {
			entry, ok := tcAcc[tc.Index]
			if !ok {
				id := tc.ID
				if id == "" {
					id = "call_" + randomHex(6)
				}
				entry = &openAIToolCall{ID: id, Type: "function"}
				tcAcc[tc.Index] = entry
			}
			if tc.ID != "" {
				entry.ID = tc.ID
			}
			entry.Function.Name += tc.Function.Name
			entry.Function.Arguments += tc.Function.Arguments
		}
	}
	if err := scanner.Err(); err != nil {
		if ctx.Err() != nil || s.isCanceled() {
			canceled = true
		} else {
			return false, "", nil, err
		}
	}

	touchLastUsed(a.cacheDir)
	keys := make([]int, 0, len(tcAcc))
	for k := range tcAcc {
		keys = append(keys, k)
	}
	sort.Ints(keys)
	ordered := make([]openAIToolCall, 0, len(keys))
	for _, k := range keys {
		ordered = append(ordered, *tcAcc[k])
	}
	return canceled, textParts.String(), ordered, nil
}

func (a *acpServer) requestToolPermission(ctx context.Context, s *acpSession, toolCallID, toolName, title, kind string, rawInput map[string]any) bool {
	if s.alwaysAllowedTools[toolName] {
		return true
	}
	resp := a.requestClient(ctx, "session/request_permission", map[string]any{
		"sessionId": s.sessionID,
		"toolCall": map[string]any{
			"toolCallId": toolCallID,
			"title":      title,
			"kind":       kind,
			"status":     "pending",
			"rawInput":   rawInput,
		},
		"options": []map[string]any{
			{"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
			{"optionId": "allow_always", "name": "Always allow in session", "kind": "allow_always"},
			{"optionId": "reject_once", "name": "Reject", "kind": "reject_once"},
		},
	}, 300*time.Second)
	if resp == nil {
		return false
	}
	if _, hasErr := resp["error"]; hasErr {
		return false
	}
	resMap, _ := resp["result"].(map[string]any)
	outcome, _ := resMap["outcome"].(map[string]any)
	if asString(outcome["outcome"]) != "selected" {
		return false
	}
	optID := asString(outcome["optionId"])
	if optID == "allow_always" {
		s.alwaysAllowedTools[toolName] = true
		return true
	}
	return optID == "allow_once"
}

func (a *acpServer) runPrompt(reqID any, params map[string]any) {
	sessionID := asString(params["sessionId"])
	s := a.getSession(sessionID)
	if s == nil {
		a.sendError(reqID, -32602, fmt.Sprintf("Unknown sessionId: %s", sessionID), nil)
		return
	}
	blocks, ok := params["prompt"].([]any)
	if !ok {
		if params["prompt"] == nil {
			blocks = nil
		} else {
			a.sendError(reqID, -32602, "prompt must be a list", nil)
			return
		}
	}
	userText := extractACPPromptText(blocks)
	if userText == "" {
		a.sendResult(reqID, map[string]any{"stopReason": "end_turn"})
		return
	}

	s.turnMu.Lock()
	defer s.turnMu.Unlock()

	ctx := s.startTurn()
	defer s.endTurn()

	fields := strings.Fields(userText)
	cmdWord := ""
	if len(fields) > 0 {
		cmdWord = strings.ToLower(fields[0])
	}
	switch cmdWord {
	case "/clear":
		s.messages = nil
		s.save(a.cacheDir)
		a.sessionUpdate(s.sessionID, map[string]any{
			"sessionUpdate": "agent_message_chunk",
			"content":       map[string]any{"type": "text", "text": "Session history cleared."},
		})
		a.sendResult(reqID, map[string]any{"stopReason": "end_turn"})
		return
	case "/stop":
		stopServer(a.cfg.port, true)
		a.sessionUpdate(s.sessionID, map[string]any{
			"sessionUpdate": "agent_message_chunk",
			"content":       map[string]any{"type": "text", "text": "Stopped local llama-server (model RAM freed)."},
		})
		a.sendResult(reqID, map[string]any{"stopReason": "end_turn"})
		return
	case "/status":
		activePort, activeBackend := resolveActiveBackend(a.cfg)
		info := readPidFile(a.cacheDir)
		healthy := isServerHealthy(activePort, 600*time.Millisecond)
		var msg string
		if activeBackend == "phone" && healthy {
			msg = fmt.Sprintf("Model: %s | Mode: %s | Backend: phone (127.0.0.1:%d, 0 MiB PC RAM)", s.modelID, s.modeID, activePort)
		} else if info != nil && healthy {
			rssStr := "n/a"
			if rss, ok := readRssMiB(info.LlamaPID); ok && rss > 0 {
				rssStr = fmt.Sprintf("%.1f MiB", rss)
			}
			msg = fmt.Sprintf("Model: %s | Mode: %s | Backend: local (RSS %s)", s.modelID, s.modeID, rssStr)
		} else {
			msg = fmt.Sprintf("Model: %s | Mode: %s | Backend: %s (stopped, 0 MiB PC RAM)", s.modelID, s.modeID, activeBackend)
		}
		a.sessionUpdate(s.sessionID, map[string]any{
			"sessionUpdate": "agent_message_chunk",
			"content":       map[string]any{"type": "text", "text": msg},
		})
		a.sendResult(reqID, map[string]any{"stopReason": "end_turn"})
		return
	}

	ensureCfg := a.cfg
	ensureCfg.model = normalizeModel(s.modelID)
	ensureCfg.reasoning = s.reasoningFlag()
	ensureCfg.quiet = true
	activePort, _, err := ensureActiveServer(ensureCfg)
	if err != nil {
		a.sendError(reqID, -32603, fmt.Sprintf("Failed to start local server (%s): %v", ensureCfg.model, err), nil)
		return
	}
	if s.isCanceled() {
		a.sendResult(reqID, map[string]any{"stopReason": "cancelled"})
		return
	}

	var sysPrompt string
	var tools []map[string]any
	if s.modeID == "code" {
		sysPrompt = fmt.Sprintf("You are a concise coding assistant running locally in %s. Use tools when inspecting or modifying files. Keep replies focused.", s.cwd)
		tools = acpTools
	} else {
		sysPrompt = "You are a concise, helpful AI assistant. Keep answers accurate and brief."
	}

	turnMessages := append(append([]chatMessage{}, s.messages...), chatMessage{Role: "user", Content: userText})
	kindMap := map[string]string{
		"list_files":  "search",
		"read_file":   "read",
		"write_file":  "edit",
		"run_command": "execute",
	}

	canceled := false
	maxSteps := 1
	if len(tools) > 0 {
		maxSteps = 8
	}

	for step := 0; step < maxSteps; step++ {
		trimmed := trimMessagesForCtx(turnMessages, a.cfg.ctxSize, a.acpMaxTokens)
		reqMessages := make([]chatMessage, 0, len(trimmed)+1)
		reqMessages = append(reqMessages, chatMessage{Role: "system", Content: sysPrompt})
		reqMessages = append(reqMessages, trimmed...)

		var textOut string
		var toolCalls []openAIToolCall
		var err error
		canceled, textOut, toolCalls, err = a.streamCompletion(ctx, s, activePort, reqMessages, tools)
		if err != nil {
			a.sendError(reqID, -32603, fmt.Sprintf("Inference error: %v", err), nil)
			return
		}
		if canceled {
			break
		}
		if len(toolCalls) == 0 {
			turnMessages = append(turnMessages, chatMessage{Role: "assistant", Content: textOut})
			break
		}

		turnMessages = append(turnMessages, chatMessage{
			Role:      "assistant",
			Content:   textOut,
			ToolCalls: toolCalls,
		})

		for _, tc := range toolCalls {
			if s.isCanceled() {
				canceled = true
				break
			}
			tcID := tc.ID
			if tcID == "" {
				tcID = "call_" + randomHex(6)
			}
			tName := tc.Function.Name
			argsObj := make(map[string]any)
			if strings.TrimSpace(tc.Function.Arguments) != "" {
				_ = json.Unmarshal([]byte(tc.Function.Arguments), &argsObj)
			}
			tKind := kindMap[tName]
			if tKind == "" {
				tKind = "other"
			}
			title := tName
			switch tName {
			case "list_files":
				p := asString(argsObj["path"])
				if p == "" {
					p = "."
				}
				title = "List " + p
			case "read_file":
				title = "Read " + asString(argsObj["path"])
			case "write_file":
				title = "Write " + asString(argsObj["path"])
			case "run_command":
				c := asString(argsObj["command"])
				if len(c) > 60 {
					c = c[:60]
				}
				title = "Run: " + c
			default:
				if title == "" {
					title = "tool"
				}
			}

			needsPerm := tName == "write_file" || tName == "run_command"
			initStatus := "in_progress"
			if needsPerm {
				initStatus = "pending"
			}
			a.sessionUpdate(s.sessionID, map[string]any{
				"sessionUpdate": "tool_call",
				"toolCallId":    tcID,
				"title":         title,
				"kind":          tKind,
				"status":        initStatus,
				"rawInput":      argsObj,
			})

			if needsPerm {
				approved := a.requestToolPermission(ctx, s, tcID, tName, title, tKind, argsObj)
				if s.isCanceled() {
					canceled = true
					a.sessionUpdate(s.sessionID, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    tcID,
						"status":        "failed",
						"rawOutput":     map[string]any{"error": "Cancelled"},
					})
					break
				}
				if !approved {
					denyMsg := "Permission denied by user."
					a.sessionUpdate(s.sessionID, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    tcID,
						"status":        "failed",
						"content":       acpTextBlock(denyMsg),
						"rawOutput":     map[string]any{"error": denyMsg},
					})
					turnMessages = append(turnMessages, chatMessage{
						Role:       "tool",
						ToolCallID: tcID,
						Content:    denyMsg,
					})
					continue
				}
				a.sessionUpdate(s.sessionID, map[string]any{
					"sessionUpdate": "tool_call_update",
					"toolCallId":    tcID,
					"status":        "in_progress",
				})
			}

			ok, outText, blocksOut := acpExecTool(tName, argsObj, s.cwd)
			stStr := "failed"
			if ok {
				stStr = "completed"
			}
			a.sessionUpdate(s.sessionID, map[string]any{
				"sessionUpdate": "tool_call_update",
				"toolCallId":    tcID,
				"status":        stStr,
				"content":       blocksOut,
				"rawOutput":     map[string]any{"output": outText},
			})
			turnMessages = append(turnMessages, chatMessage{
				Role:       "tool",
				ToolCallID: tcID,
				Content:    outText,
			})
		}
		if canceled {
			break
		}
	}

	if canceled {
		a.sendResult(reqID, map[string]any{"stopReason": "cancelled"})
		return
	}
	if len(turnMessages) > 40 {
		turnMessages = turnMessages[len(turnMessages)-40:]
	}
	s.messages = turnMessages
	s.save(a.cacheDir)
	a.sendResult(reqID, map[string]any{"stopReason": "end_turn"})
}

func (a *acpServer) handleRequest(reqID any, method string, params map[string]any) {
	switch method {
	case "initialize":
		a.sendResult(reqID, map[string]any{
			"protocolVersion": 1,
			"agentInfo": map[string]any{
				"name":    "local-llm",
				"title":   "Local LLM (Qwen3.5-4B)",
				"version": acpVersion,
			},
			"agentCapabilities": map[string]any{
				"loadSession": true,
				"promptCapabilities": map[string]any{
					"image":           false,
					"audio":           false,
					"embeddedContext": true,
				},
			},
			"authMethods": []any{},
		})
	case "session/new":
		cwd := asString(params["cwd"])
		if cwd == "" {
			cwd, _ = os.Getwd()
		}
		sessionID := randomHex(16)
		s := newACPSession(sessionID, cwd)
		a.sessionsMu.Lock()
		a.sessions[sessionID] = s
		a.sessionsMu.Unlock()
		s.save(a.cacheDir)
		a.sendResult(reqID, map[string]any{
			"sessionId": sessionID,
			"models":    s.modelState(),
			"modes":     s.modeState(),
		})
	case "session/load":
		sessionID := asString(params["sessionId"])
		if sessionID == "" {
			a.sendError(reqID, -32602, "sessionId is required", nil)
			return
		}
		cwd := asString(params["cwd"])
		if cwd == "" {
			cwd, _ = os.Getwd()
		}
		s := loadACPSession(a.cacheDir, sessionID, cwd)
		a.sessionsMu.Lock()
		a.sessions[sessionID] = s
		a.sessionsMu.Unlock()
		s.save(a.cacheDir)
		a.sendResult(reqID, map[string]any{
			"models": s.modelState(),
			"modes":  s.modeState(),
		})
	case "session/set_model":
		sessionID := asString(params["sessionId"])
		modelID := asString(params["modelId"])
		s := a.getSession(sessionID)
		if s == nil {
			a.sendError(reqID, -32602, fmt.Sprintf("Unknown sessionId: %s", sessionID), nil)
			return
		}
		if !a.setModelOnSession(s, modelID) {
			a.sendError(reqID, -32602, fmt.Sprintf("Unsupported modelId: %s", modelID), nil)
			return
		}
		a.sendResult(reqID, map[string]any{})
	case "session/set_mode":
		sessionID := asString(params["sessionId"])
		modeID := asString(params["modeId"])
		s := a.getSession(sessionID)
		if s == nil {
			a.sendError(reqID, -32602, fmt.Sprintf("Unknown sessionId: %s", sessionID), nil)
			return
		}
		if !a.setModeOnSession(s, modeID) {
			a.sendError(reqID, -32602, fmt.Sprintf("Unsupported modeId: %s", modeID), nil)
			return
		}
		a.sendResult(reqID, map[string]any{})
	case "session/set_config_option":
		sessionID := asString(params["sessionId"])
		configID := asString(params["configId"])
		val := asString(params["value"])
		s := a.getSession(sessionID)
		if s == nil {
			a.sendError(reqID, -32602, fmt.Sprintf("Unknown sessionId: %s", sessionID), nil)
			return
		}
		switch configID {
		case "model":
			if !a.setModelOnSession(s, val) {
				a.sendError(reqID, -32602, fmt.Sprintf("Unsupported model: %s", val), nil)
				return
			}
			a.sendResult(reqID, map[string]any{"configOptions": []any{}})
		case "mode":
			if !a.setModeOnSession(s, val) {
				a.sendError(reqID, -32602, fmt.Sprintf("Unsupported mode: %s", val), nil)
				return
			}
			a.sendResult(reqID, map[string]any{"configOptions": []any{}})
		default:
			a.sendError(reqID, -32602, fmt.Sprintf("Unsupported configId: %s", configID), nil)
		}
	case "session/close":
		sessionID := asString(params["sessionId"])
		a.sessionsMu.Lock()
		s := a.sessions[sessionID]
		delete(a.sessions, sessionID)
		a.sessionsMu.Unlock()
		if s != nil {
			s.cancel()
		}
		a.sendResult(reqID, map[string]any{})
	case "session/prompt":
		go a.runPrompt(reqID, params)
	default:
		a.sendError(reqID, -32601, fmt.Sprintf("Method not found: %s", method), nil)
	}
}

func (a *acpServer) handleNotification(method string, params map[string]any) {
	if method == "session/cancel" {
		if s := a.getSession(asString(params["sessionId"])); s != nil {
			s.cancel()
		}
	}
}

func (a *acpServer) serve() int {
	scanner := bufio.NewScanner(a.rpcIn)
	scanner.Buffer(make([]byte, 0, 64*1024), 16*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var msg map[string]any
		if err := json.Unmarshal([]byte(line), &msg); err != nil {
			continue
		}
		if methodRaw, hasMethod := msg["method"]; hasMethod {
			method := asString(methodRaw)
			params, _ := msg["params"].(map[string]any)
			if params == nil {
				params = map[string]any{}
			}
			if reqID, hasID := msg["id"]; hasID && reqID != nil {
				a.handleRequest(reqID, method, params)
			} else {
				a.handleNotification(method, params)
			}
		} else if reqID, hasID := msg["id"]; hasID && reqID != nil {
			key := asString(reqID)
			a.pendingMu.Lock()
			ch := a.pending[key]
			a.pendingMu.Unlock()
			if ch != nil {
				box := map[string]any{}
				if errVal, ok := msg["error"]; ok {
					box["error"] = errVal
				} else {
					box["result"] = msg["result"]
				}
				select {
				case ch <- box:
				default:
				}
			}
		}
	}

	a.sessionsMu.Lock()
	for _, s := range a.sessions {
		s.cancel()
	}
	a.sessionsMu.Unlock()
	return 0
}
