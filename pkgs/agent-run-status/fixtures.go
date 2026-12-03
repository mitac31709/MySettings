package main

import "fmt"

var mockNames = []string{"running", "approval", "done", "multi"}

func i64Ptr(v int64) *int64 { return &v }
func intPtr(v int) *int     { return &v }

func mockBase(nowMs int64, threads []statusThread) statusDoc {
	return statusDoc{
		Source:        "mock",
		UpdatedAt:     isoMs(nowMs),
		Connected:     false,
		ServerVersion: strPtrOrNil("0.1.11"),
		Detail:        nil,
		Threads:       threads,
	}
}

func mockRunningThread(nowMs int64, id string) statusThread {
	return statusThread{
		ID:           id,
		Title:        "Fix flaky checkout test",
		Project:      "billing-app",
		Branch:       "main",
		Summary:      "Fix intermittent timeout in checkout invoice test and clean up retry logic",
		Status:       "実行中",
		StatusDetail: "[2/3] Patching invoice retry timeout in src/billing/invoice.ts",
		Phase:        "running",
		Provider:     "Claude",
		Model:        "Sonnet 5.5",
		Action:       "Editing src/billing/invoice.ts",
		ActionKind:   "edit",
		Step:         3,
		Segments:     []string{"done", "done", "active"},
		StartedAt:    strPtrOrNil(isoMs(nowMs - 5000)),
		RunID:        strPtrOrNil(id + "_run"),
		OpenURL:      strPtrOrNil("t3code://app/env_mock/" + id),
		UpdatedAt:    strPtrOrNil(isoMs(nowMs)),
		Rows: []statusRow{
			{Kind: "read", Text: "Read 12 files", DurationMs: i64Ptr(1900), State: "done"},
			{Kind: "search", Text: "Found 4 call sites", DurationMs: i64Ptr(1500), State: "done"},
			{Kind: "edit", Text: "Editing src/billing/invoice.ts", DurationMs: i64Ptr(1000), State: "active"},
		},
	}
}

func mockApprovalThread(nowMs int64, id string) statusThread {
	return statusThread{
		ID:           id,
		Title:        "Apply billing patch",
		Project:      "billing-app",
		Branch:       "fix/billing",
		Summary:      "Apply invoice retry fix and verify with full test suite",
		Status:       "承認待ち",
		StatusDetail: "Run npm test",
		Phase:        "approval",
		Provider:     "Cursor",
		Model:        "composer-2.5",
		Action:       "Run npm test",
		ActionKind:   "approval",
		Step:         2,
		Segments:     []string{"done", "active"},
		StartedAt:    strPtrOrNil(isoMs(nowMs - 42000)),
		Approval:     &statusApproval{RequestID: "approval_mock", Summary: "Run npm test"},
		RunID:        strPtrOrNil(id + "_run"),
		OpenURL:      strPtrOrNil("t3code://app/env_mock/" + id),
		UpdatedAt:    strPtrOrNil(isoMs(nowMs)),
		Rows: []statusRow{
			{Kind: "edit", Text: "Edited src/billing/invoice.ts", DurationMs: i64Ptr(2400), State: "done"},
			{Kind: "approval", Text: "Run npm test", DurationMs: i64Ptr(800), State: "approval"},
		},
	}
}

func mockDoneThread(nowMs int64, id string) statusThread {
	return statusThread{
		ID:           id,
		Title:        "Fix flaky checkout test",
		Project:      "billing-app",
		Branch:       "main",
		Summary:      "Fix intermittent timeout in checkout invoice test and clean up retry logic",
		Status:       "完了",
		StatusDetail: "Updated retry backoff and verified all checkout tests pass",
		Phase:        "done",
		Provider:     "Claude",
		Model:        "Sonnet 5.5",
		Action:       "Done in 13s · 6 files changed",
		ActionKind:   "done",
		Step:         3,
		Segments:     []string{"done", "done", "done"},
		StartedAt:    strPtrOrNil(isoMs(nowMs - 13000)),
		FinishedAt:   strPtrOrNil(isoMs(nowMs - 500)),
		FilesChanged: intPtr(6),
		RunID:        strPtrOrNil(id + "_run"),
		OpenURL:      strPtrOrNil("t3code://app/env_mock/" + id),
		UpdatedAt:    strPtrOrNil(isoMs(nowMs)),
		Rows: []statusRow{
			{Kind: "read", Text: "Read 12 files", DurationMs: i64Ptr(1900), State: "done"},
			{Kind: "search", Text: "Found 4 call sites", DurationMs: i64Ptr(1500), State: "done"},
			{Kind: "edit", Text: "Edited src/billing/invoice.ts", DurationMs: i64Ptr(3200), State: "done"},
		},
	}
}

func mockDocument(name string, nowMs int64) (statusDoc, error) {
	switch name {
	case "running":
		return mockBase(nowMs, []statusThread{mockRunningThread(nowMs, "thread_mock_run")}), nil
	case "approval":
		return mockBase(nowMs, []statusThread{mockApprovalThread(nowMs, "thread_mock_approval")}), nil
	case "done":
		return mockBase(nowMs, []statusThread{mockDoneThread(nowMs, "thread_mock_done")}), nil
	case "multi":
		return mockBase(nowMs, []statusThread{
			mockApprovalThread(nowMs, "thread_mock_b"),
			mockRunningThread(nowMs-20000, "thread_mock_a"),
		}), nil
	default:
		return statusDoc{}, fmt.Errorf("unknown mock %q (running, approval, done, multi)", name)
	}
}
