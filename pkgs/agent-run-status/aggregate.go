package main

import (
	"fmt"
	"math"
	"net/url"
	"regexp"
	"sort"
	"strings"
	"time"
)

const (
	hideAfterMs = 8000
	maxRows     = 5
	maxSegments = 12
	maxItems    = 40
)

var (
	liveStatuses = map[string]bool{
		"preparing": true,
		"queued":    true,
		"starting":  true,
		"running":   true,
		"waiting":   true,
	}
	approvalKinds = map[string]bool{
		"command":           true,
		"file-read":         true,
		"file-change":       true,
		"dynamic_tool_call": true,
		"mcp-elicitation":   true,
	}
	stepTypes = map[string]bool{
		"file_change":       true,
		"command_execution": true,
		"file_search":       true,
		"web_search":        true,
	}
	pastPatterns = []struct {
		re   *regexp.Regexp
		repl string
	}{
		{regexp.MustCompile(`(?i)^reading\b`), "Read"},
		{regexp.MustCompile(`(?i)^editing\b`), "Edited"},
		{regexp.MustCompile(`(?i)^writing\b`), "Wrote"},
		{regexp.MustCompile(`(?i)^running\b`), "Ran"},
		{regexp.MustCompile(`(?i)^searching\b`), "Searched"},
		{regexp.MustCompile(`(?i)^finding\b`), "Found"},
		{regexp.MustCompile(`(?i)^planning\b`), "Planned"},
		{regexp.MustCompile(`(?i)^checking\b`), "Checked"},
		{regexp.MustCompile(`(?i)^looking\b`), "Looked"},
		{regexp.MustCompile(`(?i)^creating\b`), "Created"},
		{regexp.MustCompile(`(?i)^updating\b`), "Updated"},
		{regexp.MustCompile(`(?i)^deleting\b`), "Deleted"},
		{regexp.MustCompile(`(?i)^applying\b`), "Applied"},
		{regexp.MustCompile(`(?i)^testing\b`), "Tested"},
		{regexp.MustCompile(`(?i)^opening\b`), "Opened"},
		{regexp.MustCompile(`(?i)^listing\b`), "Listed"},
		{regexp.MustCompile(`(?i)^analyzing\b`), "Analyzed"},
		{regexp.MustCompile(`(?i)^thinking\b`), "Thought"},
		{regexp.MustCompile(`(?i)^waiting\b`), "Waited"},
	}
)

func pastTense(summary string) string {
	text := strings.TrimSpace(summary)
	for _, p := range pastPatterns {
		if p.re.MatchString(text) {
			return p.re.ReplaceAllString(text, p.repl)
		}
	}
	return text
}

type pendingReq struct {
	ID      string
	Kind    string
	Status  string
	Summary string
}

type turnItem struct {
	ID          string
	Type        string
	Text        string
	Status      string
	Ordinal     float64
	StartedAt   string
	CompletedAt string
	RunID       string
	HasRunID    bool
	ToolSurface bool
	ToolIcon    bool
	RequestID   string
}

type threadState struct {
	ID                string
	Title             string
	Model             string
	InstanceID        string
	Status            string
	ActivityRunStatus string
	ActiveRunID       string
	LatestRunID       string
	StartedAt         string
	Pending           *pendingReq
	SettledAt         string
	Items             []turnItem
	FilesChanged      *int
	Headline          string
	UpdatedAt         string
	CreatedAt         string
	SeenActive        bool
	FinishedAtMs      *int64
	PhaseHold         string
	Removed           bool
}

type aggState struct {
	threads map[string]*threadState
}

func createState() *aggState {
	return &aggState{threads: make(map[string]*threadState)}
}

func ensureThreadState(st *aggState, id string) *threadState {
	t, ok := st.threads[id]
	if !ok {
		t = &threadState{ID: id, Status: "idle"}
		st.threads[id] = t
	}
	return t
}

func providerLabel(instanceID string) string {
	if instanceID == "" {
		return ""
	}
	key := strings.ToLower(instanceID)
	switch {
	case strings.HasPrefix(key, "claude"):
		return "Claude"
	case strings.HasPrefix(key, "cursor"):
		return "Cursor"
	case strings.HasPrefix(key, "opencode"):
		return "OpenCode"
	case strings.HasPrefix(key, "codex"):
		return "Codex"
	default:
		return instanceID
	}
}

func firstLine(value string) string {
	text := strings.TrimSpace(value)
	if text == "" {
		return ""
	}
	line, _, _ := strings.Cut(text, "\n")
	if len(line) > 160 {
		line = line[:160]
	}
	return line
}

func getStr(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	s, _ := m[key].(string)
	return s
}

func getMap(m map[string]any, key string) map[string]any {
	if m == nil {
		return nil
	}
	sub, _ := m[key].(map[string]any)
	return sub
}

func getSlice(m map[string]any, key string) []any {
	if m == nil {
		return nil
	}
	arr, _ := m[key].([]any)
	return arr
}

func getFloat(m map[string]any, key string) (float64, bool) {
	if m == nil {
		return 0, false
	}
	v, ok := m[key].(float64)
	if !ok || math.IsNaN(v) || math.IsInf(v, 0) {
		return 0, false
	}
	return v, true
}

func itemText(raw map[string]any) string {
	if raw == nil {
		return ""
	}
	if title := strings.TrimSpace(getStr(raw, "title")); title != "" {
		return title
	}
	switch getStr(raw, "type") {
	case "file_change":
		name := getStr(raw, "fileName")
		if name == "" {
			name = "a file"
		}
		return "Editing " + name
	case "command_execution":
		cmd := firstLine(getStr(raw, "input"))
		if cmd == "" {
			cmd = "a command"
		}
		return "Running " + cmd
	case "file_search":
		pat := getStr(raw, "pattern")
		if pat == "" {
			pat = "files"
		}
		return "Searching " + pat
	case "web_search":
		return "Searching the web"
	case "approval_request":
		p := firstLine(getStr(raw, "prompt"))
		if p == "" {
			p = firstLine(getStr(raw, "reason"))
		}
		if p == "" {
			return "Waiting for approval"
		}
		return p
	case "user_input_request":
		return "Waiting for input"
	case "error":
		msg := firstLine(getStr(getMap(raw, "failure"), "message"))
		if msg == "" {
			return "Something failed"
		}
		return msg
	default:
		return ""
	}
}

func rowKindFromItem(it turnItem) string {
	switch it.Type {
	case "approval_request", "user_input_request":
		return "approval"
	case "error":
		return "error"
	case "command_execution":
		return "command"
	case "file_change":
		return "edit"
	case "file_search", "web_search":
		return "search"
	}
	if strings.Contains(it.Type, "read") {
		return "read"
	}
	if it.ToolSurface || it.ToolIcon {
		return "tool"
	}
	return "info"
}

func countsAsStep(it turnItem) bool {
	if stepTypes[it.Type] {
		return true
	}
	k := rowKindFromItem(it)
	return k == "tool" || k == "read"
}

func isLive(t *threadState) bool {
	if t == nil || t.Removed {
		return false
	}
	if t.Pending != nil && t.Pending.Status != "resolved" {
		return true
	}
	if liveStatuses[t.Status] || liveStatuses[t.ActivityRunStatus] {
		return true
	}
	return false
}

func normalizePending(raw map[string]any) *pendingReq {
	if raw == nil {
		return nil
	}
	id := getStr(raw, "id")
	if id == "" {
		return nil
	}
	status := getStr(raw, "status")
	if status == "" {
		status = "pending"
	}
	if status != "pending" {
		return nil
	}
	return &pendingReq{
		ID:     id,
		Kind:   getStr(raw, "kind"),
		Status: status,
	}
}

func mergeShell(st *aggState, shell map[string]any) {
	id := getStr(shell, "id")
	if id == "" {
		return
	}
	t := ensureThreadState(st, id)
	if title := getStr(shell, "title"); title != "" {
		t.Title = title
	}
	if ms := getMap(shell, "modelSelection"); ms != nil {
		if m, ok := ms["model"].(string); ok {
			t.Model = m
		}
	}
	if pid, ok := shell["providerInstanceId"].(string); ok {
		t.InstanceID = pid
	}
	if status, ok := shell["status"].(string); ok {
		t.Status = status
	}
	if _, ok := shell["activityRunStatus"]; ok {
		t.ActivityRunStatus = getStr(shell, "activityRunStatus")
	}
	if _, ok := shell["activeRunId"]; ok {
		t.ActiveRunID = getStr(shell, "activeRunId")
	}
	if _, ok := shell["latestRunId"]; ok {
		t.LatestRunID = getStr(shell, "latestRunId")
	}
	if s := getStr(shell, "activityRunStartedAt"); s != "" {
		t.StartedAt = s
	} else if s := getStr(shell, "latestRunStartedAt"); s != "" {
		t.StartedAt = s
	} else if s := getStr(shell, "latestRunRequestedAt"); s != "" {
		t.StartedAt = s
	}
	if _, ok := shell["pendingRuntimeRequest"]; ok {
		t.Pending = normalizePending(getMap(shell, "pendingRuntimeRequest"))
	}
	if _, ok := shell["settledAt"]; ok {
		t.SettledAt = getStr(shell, "settledAt")
	}
	if lvm := getMap(shell, "latestVisibleMessage"); lvm != nil {
		if txt, ok := lvm["text"].(string); ok {
			t.Headline = firstLine(txt)
		}
	}
	if s := getStr(shell, "updatedAt"); s != "" {
		t.UpdatedAt = s
	}
	if s := getStr(shell, "createdAt"); s != "" {
		t.CreatedAt = s
	}
	if shell["archivedAt"] != nil && getStr(shell, "archivedAt") != "" {
		t.Removed = false
	}
}

func isTruthy(v any) bool {
	if v == nil {
		return false
	}
	switch x := v.(type) {
	case bool:
		return x
	case string:
		return x != ""
	case float64:
		return x != 0
	default:
		return true
	}
}

func upsertItem(t *threadState, raw map[string]any) {
	text := itemText(raw)
	id := getStr(raw, "id")
	if id == "" || text == "" {
		return
	}
	ord, ok := getFloat(raw, "ordinal")
	if !ok {
		ord = float64(len(t.Items))
	}
	runID, hasRunID := raw["runId"].(string)
	it := turnItem{
		ID:          id,
		Type:        getStr(raw, "type"),
		Text:        text,
		Status:      getStr(raw, "status"),
		Ordinal:     ord,
		StartedAt:   getStr(raw, "startedAt"),
		CompletedAt: getStr(raw, "completedAt"),
		RunID:       runID,
		HasRunID:    hasRunID,
		ToolSurface: isTruthy(raw["toolSurface"]),
		ToolIcon:    isTruthy(raw["toolIcon"]),
		RequestID:   getStr(raw, "requestId"),
	}
	found := false
	for i := range t.Items {
		if t.Items[i].ID == it.ID {
			t.Items[i] = it
			found = true
			break
		}
	}
	if !found {
		t.Items = append(t.Items, it)
	}
	sort.SliceStable(t.Items, func(i, j int) bool {
		return t.Items[i].Ordinal < t.Items[j].Ordinal
	})
	if len(t.Items) > maxItems {
		t.Items = t.Items[len(t.Items)-maxItems:]
	}
	if it.Type == "approval_request" && it.RequestID != "" && it.Status != "completed" {
		t.Pending = &pendingReq{
			ID:      it.RequestID,
			Kind:    "command",
			Status:  "pending",
			Summary: it.Text,
		}
	}
}

func rememberFiles(t *threadState, payload map[string]any) {
	if payload == nil {
		return
	}
	if ft := getMap(payload, "filesTotal"); ft != nil {
		if c, ok := getFloat(ft, "count"); ok {
			v := int(c)
			t.FilesChanged = &v
			return
		}
	}
	if files := getSlice(payload, "files"); files != nil {
		v := len(files)
		t.FilesChanged = &v
	}
}

func applyShellItem(st *aggState, item map[string]any) {
	if item == nil {
		return
	}
	switch getStr(item, "kind") {
	case "snapshot":
		snap := getMap(item, "snapshot")
		if snap == nil {
			return
		}
		ids := make(map[string]bool)
		var all []any
		all = append(all, getSlice(snap, "threads")...)
		all = append(all, getSlice(snap, "archivedThreads")...)
		for _, raw := range all {
			shell, ok := raw.(map[string]any)
			if !ok {
				continue
			}
			id := getStr(shell, "id")
			if id == "" {
				continue
			}
			ids[id] = true
			mergeShell(st, shell)
			if t := st.threads[id]; t != nil {
				t.Removed = false
			}
		}
		for id, t := range st.threads {
			if !ids[id] {
				t.Removed = true
			}
		}
	case "thread.updated":
		th := getMap(item, "thread")
		if th == nil {
			return
		}
		mergeShell(st, th)
		if t := st.threads[getStr(th, "id")]; t != nil && getStr(item, "location") != "archive" {
			t.Removed = false
		}
	case "thread.removed":
		if tid := getStr(item, "threadId"); tid != "" {
			if t := st.threads[tid]; t != nil {
				t.Removed = true
			}
		}
	}
}

func applyThreadItem(st *aggState, item map[string]any) {
	if item == nil {
		return
	}
	switch getStr(item, "kind") {
	case "snapshot":
		proj := getMap(item, "projection")
		if proj == nil {
			return
		}
		meta := getMap(proj, "thread")
		id := getStr(meta, "id")
		if id == "" {
			return
		}
		mergeShell(st, meta)
		t := ensureThreadState(st, id)
		t.Items = nil
		for _, raw := range getSlice(proj, "turnItems") {
			if m, ok := raw.(map[string]any); ok {
				upsertItem(t, m)
			}
		}
		checkpoints := getSlice(proj, "checkpoints")
		for i := len(checkpoints) - 1; i >= 0; i-- {
			if cp, ok := checkpoints[i].(map[string]any); ok && getMap(cp, "filesTotal") != nil {
				rememberFiles(t, cp)
				break
			}
		}
		reqs := getSlice(proj, "runtimeRequests")
		for i := len(reqs) - 1; i >= 0; i-- {
			if req, ok := reqs[i].(map[string]any); ok && getStr(req, "status") == "pending" {
				t.Pending = normalizePending(req)
				break
			}
		}
	case "event":
		ev := getMap(item, "event")
		if ev == nil {
			return
		}
		payload := getMap(ev, "payload")
		tid := getStr(payload, "threadId")
		if tid == "" {
			return
		}
		t := ensureThreadState(st, tid)
		switch getStr(ev, "type") {
		case "turn-item.updated":
			upsertItem(t, payload)
		case "runtime-request.updated":
			if getStr(payload, "status") == "pending" {
				t.Pending = normalizePending(payload)
			} else if t.Pending != nil && t.Pending.ID == getStr(payload, "id") {
				t.Pending = nil
			}
		case "checkpoint.captured":
			rememberFiles(t, payload)
		case "run.updated":
			status := getStr(payload, "status")
			pid := getStr(payload, "id")
			if status != "" && (pid == t.ActiveRunID || pid == t.LatestRunID) {
				t.Status = status
			}
		}
		if occ := getStr(ev, "occurredAt"); occ != "" {
			t.UpdatedAt = occ
		}
	}
}

func observe(st *aggState, nowMs int64) {
	for _, t := range st.threads {
		if isLive(t) {
			t.SeenActive = true
			t.FinishedAtMs = nil
			t.PhaseHold = ""
			continue
		}
		if t.SeenActive && t.FinishedAtMs == nil {
			f := nowMs
			t.FinishedAtMs = &f
			if t.Status == "failed" {
				t.PhaseHold = "error"
			} else {
				t.PhaseHold = "done"
			}
		}
	}
}

func runItems(t *threadState) []turnItem {
	runID := t.ActiveRunID
	if runID == "" {
		runID = t.LatestRunID
	}
	if runID == "" {
		return t.Items
	}
	var scoped []turnItem
	for _, it := range t.Items {
		if !it.HasRunID || it.RunID == runID {
			scoped = append(scoped, it)
		}
	}
	if len(scoped) > 0 {
		return scoped
	}
	return t.Items
}

func parseTimeMs(s string) (int64, bool) {
	if s == "" {
		return 0, false
	}
	if tm, err := time.Parse(time.RFC3339Nano, s); err == nil {
		return tm.UnixMilli(), true
	}
	if tm, err := time.Parse(time.RFC3339, s); err == nil {
		return tm.UnixMilli(), true
	}
	return 0, false
}

func isoMs(ms int64) string {
	return time.UnixMilli(ms).UTC().Format("2006-01-02T15:04:05.000Z")
}

func itemDurationMs(it turnItem, next *turnItem, nowMs int64, live bool) *int64 {
	start, ok := parseTimeMs(it.StartedAt)
	if !ok {
		return nil
	}
	if it.CompletedAt != "" {
		if end, ok := parseTimeMs(it.CompletedAt); ok && end >= start {
			d := end - start
			return &d
		}
	}
	if next != nil && next.StartedAt != "" {
		if end, ok := parseTimeMs(next.StartedAt); ok && end >= start {
			d := end - start
			return &d
		}
	}
	if live {
		d := nowMs - start
		if d < 0 {
			d = 0
		}
		return &d
	}
	return nil
}

func doneHeadline(startedAt string, finishedAtMs *int64, filesChanged *int) string {
	end := time.Now().UnixMilli()
	if finishedAtMs != nil {
		end = *finishedAtMs
	}
	head := "Done"
	if start, ok := parseTimeMs(startedAt); ok && end >= start {
		sec := int64(math.Round(float64(end-start) / 1000.0))
		if sec < 1 {
			sec = 1
		}
		if sec < 60 {
			head = fmt.Sprintf("Done in %ds", sec)
		} else {
			head = fmt.Sprintf("Done in %dm %ds", sec/60, sec%60)
		}
	}
	if filesChanged == nil {
		return head
	}
	noun := "files"
	if *filesChanged == 1 {
		noun = "file"
	}
	return fmt.Sprintf("%s · %d %s changed", head, *filesChanged, noun)
}

type statusRow struct {
	Kind       string `json:"kind"`
	Text       string `json:"text"`
	DurationMs *int64 `json:"durationMs"`
	State      string `json:"state"`
}

type statusApproval struct {
	RequestID string `json:"requestId"`
	Summary   string `json:"summary"`
}

type statusThread struct {
	ID           string          `json:"id"`
	Title        string          `json:"title"`
	Phase        string          `json:"phase"`
	Provider     string          `json:"provider"`
	Model        string          `json:"model"`
	Action       string          `json:"action"`
	ActionKind   string          `json:"actionKind"`
	Step         int             `json:"step"`
	Segments     []string        `json:"segments"`
	StartedAt    *string         `json:"startedAt"`
	FinishedAt   *string         `json:"finishedAt"`
	FilesChanged *int            `json:"filesChanged"`
	Approval     *statusApproval `json:"approval"`
	RunID        *string         `json:"runId"`
	OpenURL      *string         `json:"openUrl"`
	UpdatedAt    *string         `json:"updatedAt"`
	Rows         []statusRow     `json:"rows"`
}

type statusDoc struct {
	Source        string         `json:"source"`
	UpdatedAt     string         `json:"updatedAt"`
	Connected     bool           `json:"connected"`
	ServerVersion *string        `json:"serverVersion"`
	Detail        *string        `json:"detail"`
	Threads       []statusThread `json:"threads"`
}

func strPtrOrNil(s string) *string {
	if s == "" {
		return nil
	}
	v := s
	return &v
}

func presentThread(t *threadState, nowMs int64, environmentID string) statusThread {
	live := isLive(t)
	pending := t.Pending
	waiting := live && pending != nil
	approval := waiting && approvalKinds[pending.Kind]

	phase := "done"
	switch {
	case waiting:
		phase = "approval"
	case live:
		phase = "running"
	case t.PhaseHold == "error":
		phase = "error"
	}

	var items []turnItem
	for _, it := range runItems(t) {
		if countsAsStep(it) {
			items = append(items, it)
		}
	}
	var last *turnItem
	if len(items) > 0 {
		last = &items[len(items)-1]
	}
	currentIsStep := last != nil && (last.Status == "running" || last.Status == "waiting" || last.Status == "pending")
	completed := len(items)
	active := false
	if phase == "running" || phase == "approval" {
		active = true
		if currentIsStep && completed > 0 {
			completed--
		}
	}

	segments := []string{}
	if phase == "done" || phase == "error" {
		filled := len(items)
		if filled < 1 {
			filled = 1
		}
		for i := 0; i < filled; i++ {
			segments = append(segments, "done")
		}
	} else {
		for i := 0; i < completed; i++ {
			segments = append(segments, "done")
		}
		if active {
			segments = append(segments, "active")
		}
	}
	if len(segments) > maxSegments {
		segments = segments[len(segments)-maxSegments:]
	}

	tailStart := 0
	if len(items) > maxRows {
		tailStart = len(items) - maxRows
	}
	tail := items[tailStart:]
	rows := make([]statusRow, 0, len(tail)+1)
	hasApprovalRow := false
	for idx, it := range tail {
		abs := tailStart + idx
		current := live && abs == len(items)-1
		kind := rowKindFromItem(it)
		highlighted := current && phase == "approval"
		var nextIt *turnItem
		if abs+1 < len(items) {
			nextIt = &items[abs+1]
		}
		rowText := pastTense(it.Text)
		if current || highlighted {
			rowText = it.Text
		}
		rowState := "done"
		if highlighted {
			rowState = "approval"
			hasApprovalRow = true
		} else if current {
			rowState = "active"
		}
		rows = append(rows, statusRow{
			Kind:       kind,
			Text:       rowText,
			DurationMs: itemDurationMs(it, nextIt, nowMs, current),
			State:      rowState,
		})
	}
	if phase == "approval" && pending != nil && !hasApprovalRow {
		txt := pending.Summary
		if txt == "" {
			if approval {
				txt = "Waiting for approval"
			} else {
				txt = "Waiting for input"
			}
		}
		rows = append(rows, statusRow{Kind: "approval", Text: txt, State: "approval"})
		if len(rows) > maxRows {
			rows = rows[1:]
		}
	}

	action := "Working"
	switch {
	case last != nil && last.Text != "":
		action = last.Text
	case t.Headline != "":
		action = t.Headline
	case t.Title != "":
		action = t.Title
	}
	actionKind := "info"
	if last != nil {
		actionKind = rowKindFromItem(*last)
	}

	switch phase {
	case "approval":
		if pending.Summary != "" {
			action = pending.Summary
		} else if last != nil && last.Text != "" {
			action = last.Text
		} else if approval {
			action = "Waiting for approval"
		} else {
			action = "Waiting for input"
		}
		actionKind = "approval"
	case "error":
		if last != nil && last.Text != "" {
			action = last.Text
		} else if t.Headline != "" {
			action = t.Headline
		} else {
			action = "Stopped"
		}
		actionKind = "error"
	case "done":
		action = doneHeadline(t.StartedAt, t.FinishedAtMs, t.FilesChanged)
		actionKind = "done"
	}

	step := len(items)
	if phase == "done" || phase == "error" {
		if step < 1 {
			step = 1
		}
	} else if active && step < 1 {
		step = 1
	}

	started := t.StartedAt
	if started == "" {
		started = t.CreatedAt
	}
	var finishedPtr *string
	if t.FinishedAtMs != nil {
		s := isoMs(*t.FinishedAtMs)
		finishedPtr = &s
	}
	var approvalPtr *statusApproval
	if approval {
		approvalPtr = &statusApproval{RequestID: pending.ID, Summary: action}
	}
	runID := t.ActiveRunID
	if runID == "" {
		runID = t.LatestRunID
	}
	var openURLPtr *string
	if environmentID != "" {
		u := fmt.Sprintf("t3code://app/%s/%s", url.PathEscape(environmentID), url.PathEscape(t.ID))
		openURLPtr = &u
	}

	return statusThread{
		ID:           t.ID,
		Title:        t.Title,
		Phase:        phase,
		Provider:     providerLabel(t.InstanceID),
		Model:        t.Model,
		Action:       action,
		ActionKind:   actionKind,
		Step:         step,
		Segments:     segments,
		StartedAt:    strPtrOrNil(started),
		FinishedAt:   finishedPtr,
		FilesChanged: t.FilesChanged,
		Approval:     approvalPtr,
		RunID:        strPtrOrNil(runID),
		OpenURL:      openURLPtr,
		UpdatedAt:    strPtrOrNil(t.UpdatedAt),
		Rows:         rows,
	}
}

func showing(t *threadState, nowMs int64) bool {
	if isLive(t) {
		return true
	}
	if !t.SeenActive || t.FinishedAtMs == nil {
		return false
	}
	return nowMs-*t.FinishedAtMs < hideAfterMs
}

func projectThreads(st *aggState, nowMs int64, environmentID string) []statusThread {
	threads := []statusThread{}
	for _, t := range st.threads {
		if !showing(t, nowMs) {
			continue
		}
		threads = append(threads, presentThread(t, nowMs, environmentID))
	}
	sort.Slice(threads, func(i, j int) bool {
		a, b := "", ""
		if threads[i].UpdatedAt != nil {
			a = *threads[i].UpdatedAt
		}
		if threads[j].UpdatedAt != nil {
			b = *threads[j].UpdatedAt
		}
		return a > b
	})
	return threads
}

type renderContext struct {
	Source        string
	Connected     bool
	ServerVersion string
	Detail        string
	EnvironmentID string
}

func renderStatus(st *aggState, nowMs int64, ctx renderContext) statusDoc {
	observe(st, nowMs)
	src := ctx.Source
	if src == "" {
		src = "t3"
	}
	return statusDoc{
		Source:        src,
		UpdatedAt:     isoMs(nowMs),
		Connected:     ctx.Connected,
		ServerVersion: strPtrOrNil(ctx.ServerVersion),
		Detail:        strPtrOrNil(ctx.Detail),
		Threads:       projectThreads(st, nowMs, ctx.EnvironmentID),
	}
}
