package transcripts

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func writeJSONL(t *testing.T, path string, records []map[string]any) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", path, err)
	}
	var sb strings.Builder
	for _, rec := range records {
		b, err := json.Marshal(rec)
		if err != nil {
			t.Fatalf("marshal jsonl: %v", err)
		}
		sb.Write(b)
		sb.WriteByte('\n')
	}
	if err := os.WriteFile(path, []byte(sb.String()), 0o644); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func appendJSONL(t *testing.T, path string, records []map[string]any) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY|os.O_CREATE, 0o644)
	if err != nil {
		t.Fatalf("open %s: %v", path, err)
	}
	defer f.Close()
	for _, rec := range records {
		b, err := json.Marshal(rec)
		if err != nil {
			t.Fatalf("marshal jsonl: %v", err)
		}
		if _, err := f.Write(append(b, '\n')); err != nil {
			t.Fatalf("append %s: %v", path, err)
		}
	}
}

func TestNormalizeCLIKind(t *testing.T) {
	cases := map[string]string{
		"agy":                    "agy",
		"antigravity":            "agy",
		"antigravity-cli":        "agy",
		"/usr/local/bin/agy":     "agy",
		"CLAUDE":                 "claude",
		"claude-code":            "claude",
		"openai-codex":           "codex",
		"pi-coding-agent":        "pi",
		"gemini-cli":             "gemini",
		"opencode":               "opencode",
		"unknown-agent-xyz":      "",
		"":                       "",
		"   ":                    "",
		"/opt/homebrew/bin/pi-2": "pi",
	}
	for in, want := range cases {
		if got := NormalizeCLIKind(in); got != want {
			t.Errorf("NormalizeCLIKind(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestAgyTranscriptLifecycleAndFullHydration(t *testing.T) {
	home := t.TempDir()
	cid := "conv-agy-001"
	logDir := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs")
	compact := filepath.Join(logDir, "transcript.jsonl")
	full := filepath.Join(logDir, "transcript_full.jsonl")

	initial := []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "이전 질문"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "이전 답변"},
	}
	writeJSONL(t, compact, initial)
	writeJSONL(t, full, initial)

	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)
	if cur.CLI != "agy" || cur.Path != compact || cur.LineCount != 2 || cur.Offset <= 0 {
		t.Fatalf("unexpected initial cursor: %+v", cur)
	}

	// Mid-turn: user prompt + update_steps + GENERIC tool ack
	mid := []map[string]any{
		{"step_index": 3, "type": "USER_INPUT", "content": "<USER_REQUEST>\n[peers-bridge · CEO] 표 만들어줘\n</USER_REQUEST>"},
		{
			"step_index": 4,
			"type":       "PLANNER_RESPONSE",
			"thinking":   "내부 생각...",
			"tool_calls": []any{
				map[string]any{
					"name": "update_steps",
					"arguments": map[string]any{
						"steps": []any{
							map[string]any{"title": "데이터 수집", "status": "done"},
							map[string]any{"title": "마크다운 표 생성", "status": "in_progress"},
							map[string]any{"title": "검증", "status": "pending"},
						},
					},
				},
			},
		},
		{"step_index": 5, "type": "GENERIC", "content": "OK"},
	}
	appendJSONL(t, compact, mid)
	appendJSONL(t, full, mid)

	stMid := tracker.Poll(cur, "[peers-bridge · CEO] 표 만들어줘")
	if !stMid.Found || !stMid.IsWorking || stMid.FinalReply != "" || stMid.LocalUserInput {
		t.Fatalf("unexpected mid state: %+v", stMid)
	}
	if !strings.Contains(stMid.LiveStatus, "1/3단계") || !strings.Contains(stMid.LiveStatus, "마크다운 표 생성") {
		t.Fatalf("unexpected LiveStatus: %q", stMid.LiveStatus)
	}

	// Final PLANNER_RESPONSE truncated in compact, full (>70KB) in transcript_full.jsonl
	longPadding := strings.Repeat("가", 25000)
	fullMD := "**결과 요약**\n\n| 항목 | 상태 |\n|---|---|\n| AGY | 완료 |\n\n" + longPadding
	appendJSONL(t, compact, []map[string]any{
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "**결과 요약**...", "truncated_fields": []any{"content"}},
	})
	appendJSONL(t, full, []map[string]any{
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": fullMD},
	})

	stDone := tracker.Poll(cur, "[peers-bridge · CEO] 표 만들어줘")
	if !stDone.Found || stDone.IsWorking || stDone.LocalUserInput {
		t.Fatalf("unexpected done state: %+v", stDone)
	}
	if stDone.FinalReply != fullMD {
		t.Fatalf("hydrated reply mismatch: got len=%d, want len=%d", len(stDone.FinalReply), len(fullMD))
	}
	if stDone.FinalEventID != "agy:6" {
		t.Fatalf("FinalEventID = %q, want agy:6", stDone.FinalEventID)
	}

	// AdvanceCursor past turn and ensure subsequent poll sees no new reply
	nextCur := tracker.AdvanceCursor(cur, stDone)
	if nextCur.LineCount != 6 {
		t.Fatalf("advanced LineCount = %d, want 6", nextCur.LineCount)
	}
	stAfter := tracker.Poll(nextCur, "")
	if !stAfter.Found || stAfter.IsWorking || stAfter.FinalReply != "" {
		t.Fatalf("expected idle after AdvanceCursor, got: %+v", stAfter)
	}
}

func TestAgyDiscoveryByCWDRecentAndLateMarker(t *testing.T) {
	home := t.TempDir()
	projDir := filepath.Join(home, "repo", "alpha")
	if err := os.MkdirAll(projDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// Older dir matching CWD, newer dir for different project
	oldTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-old", ".system_generated", "logs", "transcript.jsonl")
	newTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-new", ".system_generated", "logs", "transcript.jsonl")
	writeJSONL(t, oldTx, []map[string]any{
		{"step_index": 1, "type": "SYSTEM_MESSAGE", "content": "Command Working Directory: " + projDir},
	})
	writeJSONL(t, newTx, []map[string]any{
		{"step_index": 1, "type": "SYSTEM_MESSAGE", "content": "Command Working Directory: /other/dir"},
	})
	oldTime := time.Now().Add(-10 * time.Minute)
	_ = os.Chtimes(oldTx, oldTime, oldTime)

	tracker := &Tracker{HomeDir: home}

	// CWD match finds cid-old even though cid-new is newer
	curCWD := tracker.SnapshotCursor("agy", projDir, "")
	if curCWD.Path != oldTx {
		t.Fatalf("expected CWD match %q, got %q", oldTx, curCWD.Path)
	}

	// Without CWD or CID, explicit agy falls back to most recent brain dir
	curRecent := tracker.SnapshotCursor("agy", "", "")
	if curRecent.Path != newTx {
		t.Fatalf("expected recent fallback %q, got %q", newTx, curRecent.Path)
	}

	// Transcript created AFTER SnapshotCursor resolved dynamically via promptMarker
	lateCID := "cid-late"
	curLate := tracker.SnapshotCursor("agy", "", "")
	curLate.Path = "" // simulate not yet found at snapshot time
	lateTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", lateCID, ".system_generated", "logs", "transcript.jsonl")
	writeJSONL(t, lateTx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "[peers-bridge · CEO] 늦게 생성된 세션"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "늦게 생성된 답변입니다."},
	})
	stLate := tracker.Poll(curLate, "[peers-bridge · CEO] 늦게 생성된 세션")
	if !stLate.Found || stLate.FinalReply != "늦게 생성된 답변입니다." || stLate.NextCursor.Path != lateTx {
		t.Fatalf("unexpected late poll state: %+v", stLate)
	}
}

func TestAgyPromptMarker96RuneNeedleAndLocalUserInputGuard(t *testing.T) {
	home := t.TempDir()
	cid := "conv-guard"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")

	longPrompt := "[peers-bridge · CEO] " + strings.Repeat("긴질문텍스트", 25) + " END_TAIL"
	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "초기 로컬 질문"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "초기 로컬 답변"},
	})

	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)

	// Local prompt followed by our peers-bridge turn (long prompt > 96 runes)
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 3, "type": "USER_INPUT", "content": "중간 로컬 질문"},
		{"step_index": 4, "type": "PLANNER_RESPONSE", "content": "중간 로컬 답변"},
		{"step_index": 5, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + longPrompt + "\n</USER_REQUEST>"},
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "피어 전용 정상 답변"},
	})

	// Pass full prompt (>96 runes); needle trims to 96 runes and matches cleanly
	stPeer := tracker.Poll(cur, longPrompt+"\n추가 줄")
	if !stPeer.Found || stPeer.LocalUserInput || stPeer.FinalReply != "피어 전용 정상 답변" {
		t.Fatalf("expected peer reply without local leak flag, got: %+v", stPeer)
	}

	// Now advance cursor; local operator types directly in terminal
	curAfterPeer := tracker.AdvanceCursor(cur, stPeer)
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 7, "type": "USER_INPUT", "content": "<USER_REQUEST>\n로컬 터미널에서 직접 입력한 질문\n</USER_REQUEST>"},
		{"step_index": 8, "type": "PLANNER_RESPONSE", "content": "로컬 답변 (절대 외부 유출 금지)"},
	})

	// Follow-up poll (empty marker) MUST flag LocalUserInput=true and suppress FinalReply
	stLocalFollowup := tracker.Poll(curAfterPeer, "")
	if !stLocalFollowup.Found || !stLocalFollowup.LocalUserInput {
		t.Fatalf("expected LocalUserInput=true on local turn, got: %+v", stLocalFollowup)
	}
	if stLocalFollowup.FinalReply != "" {
		t.Fatalf("local reply leaked into FinalReply: %q", stLocalFollowup.FinalReply)
	}

	// Active-turn poll with promptMarker hijacked by a subsequent local USER_INPUT
	stHijacked := tracker.Poll(cur, longPrompt)
	if !stHijacked.Found || !stHijacked.LocalUserInput || stHijacked.FinalReply != "" {
		t.Fatalf("expected hijacked turn to flag LocalUserInput and suppress reply, got: %+v", stHijacked)
	}

	// Late cursor capture (cursor taken after USER_INPUT already written) + JSON-string tool_calls arguments
	lateTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "conv-late-cur", ".system_generated", "logs", "transcript.jsonl")
	writeJSONL(t, lateTx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "[peers-bridge · CEO] late cursor check"},
	})
	lateCur := tracker.SnapshotCursor("agy", "", "conv-late-cur") // LineCount == 1 (already past USER_INPUT)
	appendJSONL(t, lateTx, []map[string]any{
		{
			"step_index": 2,
			"type":       "PLANNER_RESPONSE",
			"tool_calls": []any{
				map[string]any{
					"name":      "update_steps",
					"arguments": `{"steps":[{"title":"빌드","status":"done"},{"title":"배포","status":"in_progress"}]}`,
				},
			},
		},
	})
	stLateMid := tracker.Poll(lateCur, "[peers-bridge · CEO] late cursor check")
	if !stLateMid.Found || !stLateMid.IsWorking || !strings.Contains(stLateMid.LiveStatus, "1/2단계 · 배포") {
		t.Fatalf("unexpected late-cursor mid state: %+v", stLateMid)
	}
	appendJSONL(t, lateTx, []map[string]any{
		{"step_index": 3, "type": "PLANNER_RESPONSE", "content": "late cursor ok"},
	})
	stLateDone := tracker.Poll(lateCur, "[peers-bridge · CEO] late cursor check")
	if !stLateDone.Found || stLateDone.IsWorking || stLateDone.FinalReply != "late cursor ok" {
		t.Fatalf("unexpected late-cursor done state: %+v", stLateDone)
	}
}

func TestOtherCLIs_ClaudeCodexPiGeminiAndMissingGraceful(t *testing.T) {
	home := t.TempDir()
	projDir := filepath.Join(home, "work", "demo-app")
	if err := os.MkdirAll(projDir, 0o755); err != nil {
		t.Fatal(err)
	}
	tracker := &Tracker{HomeDir: home}

	// 1) Claude Code
	claudeEnc := encodeClaudeCWD(projDir)
	claudeFile := filepath.Join(home, ".claude", "projects", claudeEnc, "sess-cl-1.jsonl")
	writeJSONL(t, claudeFile, []map[string]any{{"type": "session-owner", "sessionId": "sess-cl-1"}})
	cCur := tracker.SnapshotCursor("claude", projDir, "sess-cl-1")
	appendJSONL(t, claudeFile, []map[string]any{
		{"type": "user", "message": map[string]any{"role": "user", "content": "[peers-bridge · CEO] 클로드 확인"}},
		{
			"type": "assistant", "uuid": "a1", "isSidechain": false,
			"message": map[string]any{
				"role": "assistant", "stop_reason": "tool_use",
				"content": []any{
					map[string]any{"type": "thinking", "thinking": "생각 중"},
					map[string]any{"type": "tool_use", "name": "Bash", "input": map[string]any{"description": "Run pytest"}},
				},
			},
		},
	})
	stClMid := tracker.Poll(cCur, "[peers-bridge · CEO] 클로드 확인")
	if !stClMid.Found || !stClMid.IsWorking || stClMid.FinalReply != "" || !strings.Contains(stClMid.LiveStatus, "Bash") {
		t.Fatalf("unexpected claude mid state: %+v", stClMid)
	}
	appendJSONL(t, claudeFile, []map[string]any{
		// Sidechain must be ignored
		{
			"type": "assistant", "uuid": "side1", "isSidechain": true,
			"message": map[string]any{"role": "assistant", "stop_reason": "end_turn", "content": []any{map[string]any{"type": "text", "text": "사이드체인 무시"}}},
		},
		{
			"type": "assistant", "uuid": "a2", "isSidechain": false,
			"message": map[string]any{
				"role": "assistant", "stop_reason": "end_turn",
				"content": []any{
					map[string]any{"type": "thinking", "thinking": "내부 사고 제외"},
					map[string]any{"type": "text", "text": "클로드 최종 답변입니다."},
				},
			},
		},
	})
	stClDone := tracker.Poll(cCur, "[peers-bridge · CEO] 클로드 확인")
	if !stClDone.Found || stClDone.IsWorking || stClDone.FinalReply != "클로드 최종 답변입니다." {
		t.Fatalf("unexpected claude done state: %+v", stClDone)
	}

	// 2) OpenAI Codex
	codexFile := filepath.Join(home, ".codex", "sessions", "2026", "12", "09", "rollout-2026-12-09-cx1.jsonl")
	writeJSONL(t, codexFile, []map[string]any{
		{"type": "session_meta", "payload": map[string]any{"id": "cx1", "cwd": projDir}},
	})
	cxCur := tracker.SnapshotCursor("codex", projDir, "")
	appendJSONL(t, codexFile, []map[string]any{
		{"type": "event_msg", "payload": map[string]any{"type": "user_message", "message": "[peers-bridge · CEO] 코덱스 확인"}},
		{"type": "event_msg", "payload": map[string]any{"type": "task_started", "turn_id": "t1"}},
		{"type": "response_item", "payload": map[string]any{"type": "function_call", "name": "shell_command"}},
	})
	stCxMid := tracker.Poll(cxCur, "[peers-bridge · CEO] 코덱스 확인")
	if !stCxMid.Found || !stCxMid.IsWorking || !strings.Contains(stCxMid.LiveStatus, "shell_command") {
		t.Fatalf("unexpected codex mid state: %+v", stCxMid)
	}
	appendJSONL(t, codexFile, []map[string]any{
		{"type": "event_msg", "payload": map[string]any{"type": "task_complete", "turn_id": "t1", "last_agent_message": "코덱스 **최종** 결과입니다."}},
	})
	stCxDone := tracker.Poll(cxCur, "[peers-bridge · CEO] 코덱스 확인")
	if !stCxDone.Found || stCxDone.IsWorking || stCxDone.FinalReply != "코덱스 **최종** 결과입니다." {
		t.Fatalf("unexpected codex done state: %+v", stCxDone)
	}

	// 3) Pi Coding Agent
	piDir := filepath.Join(home, ".pi", "agent", "sessions", encodePiCWDDir(projDir))
	piFile := filepath.Join(piDir, "2026-12-09T01-00-00Z_pi1.jsonl")
	writeJSONL(t, piFile, []map[string]any{{"type": "session", "id": "pi1", "cwd": projDir}})
	piCur := tracker.SnapshotCursor("pi", projDir, "")
	appendJSONL(t, piFile, []map[string]any{
		{"type": "message", "id": "u1", "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "text", "text": "[peers-bridge · CEO] 파이 확인"}}}},
		{
			"type": "message", "id": "m1",
			"message": map[string]any{
				"role": "assistant", "stopReason": "toolUse",
				"content": []any{
					map[string]any{"type": "thinking", "thinking": "hidden"},
					map[string]any{"type": "text", "text": "중간 멘트"},
					map[string]any{"type": "toolCall", "name": "bash"},
				},
			},
		},
	})
	stPiMid := tracker.Poll(piCur, "[peers-bridge · CEO] 파이 확인")
	if !stPiMid.Found || !stPiMid.IsWorking || stPiMid.FinalReply != "" || !strings.Contains(stPiMid.LiveStatus, "bash") {
		t.Fatalf("unexpected pi mid state: %+v", stPiMid)
	}
	appendJSONL(t, piFile, []map[string]any{
		{"type": "message", "id": "tr1", "message": map[string]any{"role": "toolResult", "toolName": "bash", "content": []any{map[string]any{"type": "text", "text": "ok"}}}},
		{
			"type": "message", "id": "m2",
			"message": map[string]any{
				"role": "assistant", "stopReason": "stop",
				"content": []any{
					map[string]any{"type": "thinking", "thinking": "생각 제외"},
					map[string]any{"type": "text", "text": "파이 최종 답변 완료!"},
				},
			},
		},
	})
	stPiDone := tracker.Poll(piCur, "[peers-bridge · CEO] 파이 확인")
	if !stPiDone.Found || stPiDone.IsWorking || stPiDone.FinalReply != "파이 최종 답변 완료!" {
		t.Fatalf("unexpected pi done state: %+v", stPiDone)
	}

	// 4) Gemini CLI
	gemFile := filepath.Join(home, ".gemini", "tmp", "demo-app", "chats", "session-2026-12-09-g1.json")
	if err := os.MkdirAll(filepath.Dir(gemFile), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(gemFile, []byte(`{"sessionId":"g1","messages":[{"type":"info","content":"ready"}]}`), 0o644); err != nil {
		t.Fatal(err)
	}
	gCur := tracker.SnapshotCursor("gemini", projDir, "g1")
	if gCur.MessageCount != 1 {
		t.Fatalf("gemini MessageCount = %d, want 1", gCur.MessageCount)
	}
	gemDoneJSON, _ := json.Marshal(map[string]any{
		"sessionId": "g1",
		"messages": []any{
			map[string]any{"type": "info", "content": "ready"},
			map[string]any{"id": "u1", "type": "user", "content": "[peers-bridge · CEO] 제미나이 확인"},
			map[string]any{"id": "g1", "type": "gemini", "thoughts": []any{"내부 사고"}, "content": "제미나이 최종 답변입니다."},
		},
	})
	if err := os.WriteFile(gemFile, gemDoneJSON, 0o644); err != nil {
		t.Fatal(err)
	}
	stGem := tracker.Poll(gCur, "[peers-bridge · CEO] 제미나이 확인")
	if !stGem.Found || stGem.IsWorking || stGem.FinalReply != "제미나이 최종 답변입니다." {
		t.Fatalf("unexpected gemini state: %+v", stGem)
	}

	// 5) Missing directories / malformed JSON / unsupported opencode -> graceful Found: false
	emptyTracker := &Tracker{HomeDir: t.TempDir()}
	for _, cli := range []string{"agy", "claude", "codex", "pi", "gemini", "opencode", ""} {
		c := emptyTracker.SnapshotCursor(cli, "/nonexistent/path", "missing-id")
		st := emptyTracker.Poll(c, "[peers-bridge · CEO] ping")
		if st.Found {
			t.Errorf("cli=%q expected Found=false on empty home, got %+v", cli, st)
		}
	}

	// Malformed JSONL & truncated JSON do not panic
	malformedTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-bad", ".system_generated", "logs", "transcript.jsonl")
	if err := os.MkdirAll(filepath.Dir(malformedTx), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(malformedTx, []byte("{broken json\n[]\n{\"type\":\"PLANNER_RESPONSE\",\"content\":\"recovered\"}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stBad := tracker.Poll(Cursor{CLI: "agy", Path: malformedTx}, "")
	if !stBad.Found || stBad.FinalReply != "recovered" {
		t.Fatalf("expected graceful recovery on malformed JSONL, got %+v", stBad)
	}
}

func TestExtractRefinedHcReply_WithEchoedPromptMarker(t *testing.T) {
	before := `────────────────────────────────────────────────────────────
> 이전 질문 알려줘

▸ Thought for 12s, 410 tokens

  이전 답변입니다.
  • 항목 A

────────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────────
? for shortcuts                                     auto · Gemini 4 Neon · xhigh
`
	after := `────────────────────────────────────────────────────────────
> 이전 질문 알려줘

▸ Thought for 12s, 410 tokens

  이전 답변입니다.
  • 항목 A

────────────────────────────────────────────────────────────
> [peers-bridge · CEO] 현재 배포 상태 확인해줘

○ Thought for 4s, 210 tokens

● Ran (pytest tests/ -q) (ctrl+o to expand)

● Read (src/deploy.py) (ctrl+o to expand)
  ⎿ 42 lines read

▸ Thought for 11s, 530 tokens

  현재 배포 상태는 모두 정상입니다.

  • 테스트: 42개 전부 통과
  • API 서버: 200 OK
  ---
  > 참고: 다음 릴리스는 내일 예정입니다.

────────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────────
? for shortcuts                                     auto · Gemini 4 Neon · xhigh
`
	got := ExtractRefinedHcReply(before, after, "[peers-bridge · CEO] 현재 배포 상태 확인해줘")
	want := "현재 배포 상태는 모두 정상입니다.\n\n" +
		"• 테스트: 42개 전부 통과\n" +
		"• API 서버: 200 OK\n" +
		"---\n" +
		"> 참고: 다음 릴리스는 내일 예정입니다."
	if got != want {
		t.Fatalf("ExtractRefinedHcReply mismatch:\ngot:\n%q\nwant:\n%q", got, want)
	}
}

func TestExtractRefinedHcReply_FallbackToBeforeAfterDiffWhenMarkerEmptyOrAbsent(t *testing.T) {
	// Critical regression case from r2_regression_test.go: non-echoed prompt>
	before := "prompt>"
	after := "prompt>\nold reply\nnew answer"

	if got := ExtractRefinedHcReply(before, after, ""); got != "old reply\nnew answer" {
		t.Fatalf("empty marker diff fallback got %q, want %q", got, "old reply\nnew answer")
	}
	if got := ExtractRefinedHcReply(before, after, "[peers-bridge · human] continue"); got != "old reply\nnew answer" {
		t.Fatalf("absent marker diff fallback got %q, want %q", got, "old reply\nnew answer")
	}
	if got := ExtractRefinedHcReply("before", "before\nanswer", "[peers-bridge · CEO] hi"); got != "answer" {
		t.Fatalf("simple before/after fallback got %q, want %q", got, "answer")
	}
	if got := ExtractRefinedHcReply(before, before, "[peers-bridge · CEO]"); got != "" {
		t.Fatalf("unchanged screen expected empty string, got %q", got)
	}

	// Marker appeared in BEFORE turn only, not echoed in new AFTER delta -> must NOT leak old turn
	beforeWithOldMarker := "> [peers-bridge · CEO] old\n\n  오래된 답변입니다.\n────────────\n>\n? for shortcuts\n"
	afterOnlyNewDelta := "> [peers-bridge · CEO] old\n\n  오래된 답변입니다.\n\n  추가 후속 응답입니다.\n────────────\n>\n? for shortcuts\n"
	if got := ExtractRefinedHcReply(beforeWithOldMarker, afterOnlyNewDelta, "[peers-bridge · CEO]"); got != "추가 후속 응답입니다." {
		t.Fatalf("old marker in before leaked history: got %q", got)
	}

	// Realistic TUI without marker (wrapped tool call + footer)
	tuiBefore := "  첫 번째 턴 완료.\n\n────────────────────────────────────────────────────\n>\n────────────────────────────────────────────────────\n? for shortcuts\n"
	tuiAfter := "  첫 번째 턴 완료.\n\n────────────────────────────────────────────────────\n> 빌드 로그 확인해줘\n\n● Ran (npm run build\n  --workspace=app) (ctrl+o to expand)\n\n○ Thought for 6s, 180 tokens\n\n  빌드 에러 없이 완료되었습니다.\n  1. 타입 체크 통과\n  2. 번들 생성 완료\n\n────────────────────────────────────────────────────\n>\n────────────────────────────────────────────────────\n? for shortcuts\n"
	wantTUI := "빌드 에러 없이 완료되었습니다.\n1. 타입 체크 통과\n2. 번들 생성 완료"
	if got := ExtractRefinedHcReply(tuiBefore, tuiAfter, ""); got != wantTUI {
		t.Fatalf("TUI diff fallback got %q, want %q", got, wantTUI)
	}

	// Terminal resize / line reflow fallback without marker
	reflowBefore := "  이전 턴의 아주 긴 요약 문장이 한 줄로 출력되었습니다.\n────────────\n>\n? for shortcuts\n"
	reflowAfter := "  이전 턴의 아주 긴 요약 문장이\n  한 줄로 출력되었습니다.\n\n  새롭게 도착한 답변입니다.\n────────────\n>\n? for shortcuts\n"
	if got := ExtractRefinedHcReply(reflowBefore, reflowAfter, ""); got != "새롭게 도착한 답변입니다." {
		t.Fatalf("reflow diff fallback got %q", got)
	}

	// Duplicate prompt picks newest turn
	dupBefore := "\x1b[90m────────────────────────────\x1b[0m\n> [peers-bridge · CEO] 상태\n\n  구버전 응답입니다.\n"
	dupAfter := dupBefore + "\n\x1b[90m────────────────────────────\x1b[0m\n> [peers-bridge · CEO] 상태\n\n\x1b[2m▸ Thought for 2s, 90 tokens\x1b[0m\n\n  최신 상태: 정상 동작 중\n\n────────────────────────────\n>\n? for shortcuts\n"
	if got := ExtractRefinedHcReply(dupBefore, dupAfter, "[peers-bridge · CEO] 상태"); got != "최신 상태: 정상 동작 중" {
		t.Fatalf("duplicate prompt got %q", got)
	}
}

func TestRefine_ANSI_Footer_Chrome_SkipPrompt_AndSteps(t *testing.T) {
	// StripANSI
	ansiIn := "\x1b[90m────\x1b[0m\r\n\x1b]0;window title\x07hello \x1b[32mworld\x1b[0m\r"
	if got := StripANSI(ansiIn); got != "────\nhello world\n" {
		t.Fatalf("StripANSI got %q", got)
	}

	// StripTUIFooter
	screenWithFooter := "답변 본문\n────────────────────────\n>\n────────────────────────\n● [11:31:51] bg build running\n? for shortcuts   auto · Gemini\n"
	if got := StripTUIFooter(screenWithFooter); got != "답변 본문" {
		t.Fatalf("StripTUIFooter got %q, want %q", got, "답변 본문")
	}

	// StripTUIChrome: spinners, box-drawing, <hc> system noise, step checklist, intermediate prose isolation
	noisy := `  먼저 코드를 확인하겠습니다.
╭──────────────────────╮
│                      │
╰──────────────────────╯
<hc>status: working</hc>
[hc] synced terminal state
● Explored 1 file (main.go)
… 12 more actions (5 reads, 7 commands) …
⡿  0/4 steps · Reading file...
     ○ Step 1
     ○ Step 2
⠋ Working...

  | 항목 | 상태 |
  |---|---|
  | Go | 완료 |
`
	clean := StripTUIChrome(noisy)
	if strings.Contains(clean, "먼저 코드를 확인") || strings.Contains(clean, "<hc>") || strings.Contains(clean, "Explored") || strings.Contains(clean, "Step 1") || strings.Contains(clean, "╭") {
		t.Fatalf("StripTUIChrome leaked chrome: %q", clean)
	}
	wantTable := "| 항목 | 상태 |\n|---|---|\n| Go | 완료 |"
	if clean != wantTable {
		t.Fatalf("StripTUIChrome table mismatch:\ngot:\n%q\nwant:\n%q", clean, wantTable)
	}

	// Trailing completed checklist after final prose MUST preserve final prose
	trailingSteps := "  확인 완료했습니다. 모든 테스트가 통과했습니다.\n\n✓  4/4 steps\n     ✓ Inspect code\n     ✓ Run tests\n"
	if got := StripTUIChrome(trailingSteps); got != "확인 완료했습니다. 모든 테스트가 통과했습니다." {
		t.Fatalf("trailing steps ate answer: got %q", got)
	}

	// SkipEchoedPrompt
	echoed := "> [peers-bridge · CEO] 이 파일 봐줘\n  첨부파일:\n  - /tmp/a.log (a.log)\n\n  로그 분석 결과 정상입니다."
	marker := "[peers-bridge · CEO] 이 파일 봐줘\n첨부파일:\n- /tmp/a.log (a.log)"
	if got := strings.TrimSpace(SkipEchoedPrompt(echoed, marker)); got != "로그 분석 결과 정상입니다." {
		t.Fatalf("SkipEchoedPrompt got %q", got)
	}
	if got := SkipEchoedPrompt("plain reply\nline 2", "[peers-bridge · CEO]"); got != "plain reply\nline 2" {
		t.Fatalf("SkipEchoedPrompt altered non-prompt text: %q", got)
	}
}

func TestScreenHasForegroundActivityAndExtractHcLiveStatus(t *testing.T) {
	workingScreen := "> [peers-bridge · CEO] 배포해줘\n\n⡿  1/3 steps · Running tests\n     ✓ Build\n     ● Run race suite\n────────────────────\n>\n? for shortcuts\n"
	if !ScreenHasForegroundActivity(workingScreen) {
		t.Fatal("expected foreground activity for active step checklist")
	}
	live := ExtractHcLiveStatus(workingScreen)
	if !strings.Contains(live, "1/3 steps") || !strings.Contains(live, "Run race suite") {
		t.Fatalf("unexpected live status: %q", live)
	}

	doneWithBgFooter := "> [peers-bridge · CEO] 확인해줘\n\n  작업 완료했습니다.\n────────────────────\n>\n● [12:00:00] deploy-watch running\n? for shortcuts\n"
	if ScreenHasForegroundActivity(doneWithBgFooter) {
		t.Fatal("background task footer below prompt must not report foreground activity")
	}
	bgLive := ExtractHcLiveStatus(doneWithBgFooter)
	if !strings.Contains(bgLive, "백그라운드 작업") || !strings.Contains(bgLive, "deploy-watch running") {
		t.Fatalf("unexpected bg live status: %q", bgLive)
	}

	doneChecklist := "> [peers-bridge · CEO] 확인\n\n  완료!\n✓  2/2 steps\n     ✓ A\n     ✓ B\n"
	if ScreenHasForegroundActivity(doneChecklist) {
		t.Fatal("completed ✓ checklist must not report foreground activity")
	}
}

func TestConcurrencyRaceSafety(t *testing.T) {
	if def := NewTracker(); def == nil {
		t.Fatal("NewTracker returned nil")
	}

	home := t.TempDir()
	cid := "conv-race"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")
	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "[peers-bridge · CEO] race test"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "initial answer"},
	})

	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)

	var wg sync.WaitGroup
	// Concurrent writer appending transcript events while readers poll
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 3; i < 20; i++ {
			appendJSONL(t, tx, []map[string]any{
				{"step_index": i, "type": "PLANNER_RESPONSE", "content": "streaming update"},
			})
		}
	}()

	for g := 0; g < 16; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 25; i++ {
				st := tracker.Poll(cur, "[peers-bridge · CEO] race test")
				_ = tracker.AdvanceCursor(cur, st)
				_ = tracker.SnapshotCursor("agy", "", cid)
				_ = ExtractRefinedHcReply("prompt>", "prompt>\nold\nnew", "[peers-bridge · CEO]")
				_ = StripANSI("\x1b[31mhi\x1b[0m")
				_ = StripTUIFooter("ok\n────────\n>\n? for shortcuts\n")
				_ = StripTUIChrome("⠋ Working...\n  done\n")
				_ = SkipEchoedPrompt("> [peers-bridge · CEO] hi\n\nanswer", "[peers-bridge · CEO] hi")
				_ = ScreenHasForegroundActivity("⠋ Working...\n")
				_ = ExtractHcLiveStatus("⠋ Working...\n")
			}
		}()
	}
	wg.Wait()
}

func TestTrackerPollReprobesByPromptMarkerWhenLockedPathMismatchesCWD(t *testing.T) {
	home := t.TempDir()
	dgateDir := filepath.Join(home, "work", "dgate")
	peersDir := filepath.Join(home, "work", "peers_bridge")
	if err := os.MkdirAll(dgateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(peersDir, 0o755); err != nil {
		t.Fatal(err)
	}

	staleTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-dgate", ".system_generated", "logs", "transcript.jsonl")
	realTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-peers", ".system_generated", "logs", "transcript.jsonl")
	marker := "[peers-bridge · CEO] reprobe transcript marker"
	writeJSONL(t, staleTx, []map[string]any{
		{"step_index": 1, "type": "SYSTEM_MESSAGE", "content": "Command Working Directory: " + dgateDir},
	})
	writeJSONL(t, realTx, []map[string]any{
		{"step_index": 1, "type": "SYSTEM_MESSAGE", "content": "Command Working Directory: " + peersDir},
		{"step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + marker + "\n</USER_REQUEST>"},
		{"step_index": 3, "type": "PLANNER_RESPONSE", "content": "reprobed final reply"},
	})

	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", dgateDir, "")
	if cur.Path != staleTx {
		t.Fatalf("SnapshotCursor path = %q, want stale cwd match %q", cur.Path, staleTx)
	}

	st := tracker.Poll(cur, marker)
	if !st.Found || !st.TurnStarted {
		t.Fatalf("expected accepted reprobe with TurnStarted, got %+v", st)
	}
	if st.FinalReply != "reprobed final reply" {
		t.Fatalf("FinalReply = %q, want reprobed final reply", st.FinalReply)
	}
	if st.NextCursor.Path != realTx {
		t.Fatalf("NextCursor.Path = %q, want reprobed path %q", st.NextCursor.Path, realTx)
	}
	if st.LocalUserInput {
		t.Fatalf("reprobe must not flag LocalUserInput: %+v", st)
	}
}

func TestTrackerPollReprobeDiscardsCandidateWithoutMarker(t *testing.T) {
	home := t.TempDir()
	staleTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-stale", ".system_generated", "logs", "transcript.jsonl")
	fallbackCID := "cid-fallback"
	fallbackTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", fallbackCID, ".system_generated", "logs", "transcript.jsonl")
	marker := "[peers-bridge · CEO] strictly required marker"
	writeJSONL(t, staleTx, []map[string]any{
		{"step_index": 1, "type": "SYSTEM_MESSAGE", "content": "Command Working Directory: /stale/project"},
	})
	writeJSONL(t, fallbackTx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "old local non-bridge question"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "old stale final reply"},
	})

	tracker := &Tracker{HomeDir: home}
	cur := Cursor{
		CLI:            "agy",
		Path:           staleTx,
		ConversationID: fallbackCID,
		CWD:            "/stale/project",
		SnapshotAt:     time.Now(),
	}
	st := tracker.Poll(cur, marker)
	if !st.Found {
		t.Fatalf("original transcript should still be found: %+v", st)
	}
	if st.TurnStarted {
		t.Fatalf("candidate without marker must not start the turn: %+v", st)
	}
	if st.FinalReply != "" {
		t.Fatalf("stale candidate final reply leaked: %q", st.FinalReply)
	}
	if st.LocalUserInput {
		t.Fatalf("discarded candidate must not suppress the bridge turn as local input: %+v", st)
	}
	if st.NextCursor.Path != staleTx {
		t.Fatalf("NextCursor.Path = %q, want original locked path %q", st.NextCursor.Path, staleTx)
	}
}

func TestAgyIncrementalSystemMessageFollowupEmptyMarker(t *testing.T) {
	home := t.TempDir()
	cid := "conv-bg-sysmsg"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")

	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>\n[peers-bridge · CEO] 백그라운드 작업 실행해줘\n</USER_REQUEST>"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "알겠습니다, 진행 중입니다"},
	})

	tracker := &Tracker{HomeDir: home}
	curAfterInit := tracker.SnapshotCursor("agy", "", cid)
	if curAfterInit.LineCount != 2 || curAfterInit.Path != tx {
		t.Fatalf("unexpected cursor: %+v", curAfterInit)
	}

	// Background wakeup arrives via SYSTEM_MESSAGE and starts tool work.
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 3, "type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>background task finished</SYSTEM_MESSAGE>"},
		{
			"step_index": 4,
			"type":       "PLANNER_RESPONSE",
			"tool_calls": []any{
				map[string]any{"name": "run_command", "arguments": map[string]any{"CommandLine": "go test ./..."}},
			},
		},
		{"step_index": 5, "type": "TOOL_RESULT", "content": "PASS"},
	})

	stMid := tracker.Poll(curAfterInit, "")
	if !stMid.Found || !stMid.IsWorking || stMid.FinalReply != "" {
		t.Fatalf("expected working mid-state after SYSTEM_MESSAGE, got %+v", stMid)
	}
	if stMid.LocalUserInput || stMid.SawUserInput || stMid.SawLocalUserInput || stMid.UserInputCount != 0 {
		t.Fatalf("SYSTEM_MESSAGE must not set user-input flags: %+v", stMid)
	}

	// Final follow-up reply lands.
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "작업 완료 결과"},
	})

	stDone := tracker.Poll(curAfterInit, "")
	if !stDone.Found || stDone.IsWorking {
		t.Fatalf("expected completed follow-up state, got %+v", stDone)
	}
	if stDone.FinalReply != "작업 완료 결과" {
		t.Fatalf("FinalReply = %q, want %q", stDone.FinalReply, "작업 완료 결과")
	}
	if stDone.FinalEventID != "agy:6" {
		t.Fatalf("FinalEventID = %q, want %q", stDone.FinalEventID, "agy:6")
	}
	if stDone.LocalUserInput {
		t.Fatalf("LocalUserInput = true, want false: %+v", stDone)
	}
	if stDone.SawUserInput || stDone.SawLocalUserInput || stDone.UserInputCount != 0 {
		t.Fatalf("unexpected user-input flags on SYSTEM_MESSAGE follow-up: %+v", stDone)
	}
}

func TestAgyStickySawLocalUserInputAcrossPeersBridgeFormattedInput(t *testing.T) {
	home := t.TempDir()
	cid := "conv-bg-sticky-local"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")

	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>\n[peers-bridge · CEO] 초기 요청\n</USER_REQUEST>"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "초기 응답"},
	})

	tracker := &Tracker{HomeDir: home}
	curAfterInit := tracker.SnapshotCursor("agy", "", cid)

	// (1) Local USER_INPUT alone: LocalUserInput == true, FinalReply == "".
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 3, "type": "USER_INPUT", "content": "<USER_REQUEST>\n로컬 터미널 비밀 질문\n</USER_REQUEST>"},
		{"step_index": 4, "type": "PLANNER_RESPONSE", "content": "로컬 비밀 답변"},
	})

	stLocalOnly := tracker.Poll(curAfterInit, "")
	if !stLocalOnly.Found || !stLocalOnly.LocalUserInput {
		t.Fatalf("expected LocalUserInput=true on local-only turn, got %+v", stLocalOnly)
	}
	if stLocalOnly.FinalReply != "" {
		t.Fatalf("local-only FinalReply must be empty, got %q", stLocalOnly.FinalReply)
	}
	if !stLocalOnly.SawUserInput || !stLocalOnly.SawLocalUserInput || stLocalOnly.UserInputCount != 1 {
		t.Fatalf("unexpected user-input counters on local-only turn: %+v", stLocalOnly)
	}

	// (2) Followed by a peers-bridge-formatted USER_INPUT in the same poll window:
	// SawLocalUserInput must remain sticky true and UserInputCount must be 2,
	// even if LocalUserInput is reset by the later peers-bridge-formatted input.
	peerPrompt := "[peers-bridge · CEO] 후속 포맷 입력"
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 5, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + peerPrompt + "\n</USER_REQUEST>"},
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "후속 답변"},
	})

	for _, marker := range []string{"", peerPrompt} {
		st := tracker.Poll(curAfterInit, marker)
		if !st.Found {
			t.Fatalf("marker=%q: expected Found=true, got %+v", marker, st)
		}
		if !st.SawUserInput {
			t.Fatalf("marker=%q: expected SawUserInput=true, got %+v", marker, st)
		}
		if !st.SawLocalUserInput {
			t.Fatalf("marker=%q: expected sticky SawLocalUserInput=true, got %+v", marker, st)
		}
		if st.UserInputCount != 2 {
			t.Fatalf("marker=%q: UserInputCount = %d, want 2 (%+v)", marker, st.UserInputCount, st)
		}
	}
}

func TestAgyAutomatedSystemUserInputDoesNotTriggerLocalDisarm(t *testing.T) {
	automated := []string{
		"<hc>t8q8 worker exited with code 0</hc>",
		"<USER_REQUEST>\n<hc from=\"worker-1\">finished</hc>\n</USER_REQUEST>",
		"[dgate 병렬 배차 깨우기]\n작업 완료",
		"<USER_REQUEST>\n[dgate 자동 깨우기] 확인해줘\n</USER_REQUEST>",
		"[dgate 병렬 배차 요청] 다음 단계",
		"<USER_REQUEST>\n<SYSTEM_MESSAGE>task finished</SYSTEM_MESSAGE>\n</USER_REQUEST>",
	}
	for _, s := range automated {
		if !isAutomatedSystemUserInput(s) {
			t.Errorf("isAutomatedSystemUserInput(%q) = false, want true", s)
		}
	}

	human := []string{
		"로컬 터미널 비공개 질문",
		"<USER_REQUEST>\n로컬에서 직접 입력\n</USER_REQUEST>",
		"what does <hc> mean in this repo?",
		"dgate 설정 어떻게 바꿔?",
		"[peers-bridge · CEO] 원격 메시지",
		"",
	}
	for _, s := range human {
		if isAutomatedSystemUserInput(s) {
			t.Errorf("isAutomatedSystemUserInput(%q) = true, want false", s)
		}
	}

	home := t.TempDir()
	cid := "conv-auto-sys"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")
	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>\n[peers-bridge · CEO] 병렬 작업 시작\n</USER_REQUEST>"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "시작했습니다"},
	})

	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)

	appendJSONL(t, tx, []map[string]any{
		{"step_index": 3, "type": "USER_INPUT", "content": "<USER_REQUEST>\n<hc>t8q8 exited with code 0</hc>\n</USER_REQUEST>"},
		{"step_index": 4, "type": "PLANNER_RESPONSE", "content": "워커 t8q8 작업 완료 보고"},
	})

	st := tracker.Poll(cur, "")
	if !st.Found || st.IsWorking {
		t.Fatalf("expected completed state after <hc> wakeup, got %+v", st)
	}
	if st.SawLocalUserInput || st.LocalUserInput || st.SawUserInput || st.UserInputCount != 0 || st.LastUserPrompt != "" {
		t.Fatalf("automated <hc> USER_INPUT must not set local/user flags: %+v", st)
	}
	if st.FinalReply != "워커 t8q8 작업 완료 보고" {
		t.Fatalf("FinalReply = %q, want 워커 t8q8 작업 완료 보고", st.FinalReply)
	}

	cur2 := tracker.AdvanceCursor(cur, st)
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 5, "type": "USER_INPUT", "content": "<USER_REQUEST>\n[dgate 자동 깨우기] 결과 정리\n</USER_REQUEST>"},
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "dgate 자동 깨우기 후속 보고"},
	})
	st2 := tracker.Poll(cur2, "")
	if st2.SawLocalUserInput || st2.LocalUserInput || st2.SawUserInput || st2.UserInputCount != 0 {
		t.Fatalf("automated [dgate ...] USER_INPUT must not set local/user flags: %+v", st2)
	}
	if st2.FinalReply != "dgate 자동 깨우기 후속 보고" {
		t.Fatalf("FinalReply = %q, want dgate 자동 깨우기 후속 보고", st2.FinalReply)
	}

	// Real local human input MUST still trigger SawLocalUserInput & suppress FinalReply.
	cur3 := tracker.AdvanceCursor(cur2, st2)
	appendJSONL(t, tx, []map[string]any{
		{"step_index": 7, "type": "USER_INPUT", "content": "<USER_REQUEST>\n비밀 로컬 질문\n</USER_REQUEST>"},
		{"step_index": 8, "type": "PLANNER_RESPONSE", "content": "비공개 로컬 답변"},
	})
	st3 := tracker.Poll(cur3, "")
	if !st3.SawLocalUserInput || !st3.LocalUserInput || !st3.SawUserInput || st3.UserInputCount != 1 {
		t.Fatalf("real local human input must set local/user flags: %+v", st3)
	}
	if st3.FinalReply != "" {
		t.Fatalf("real local reply leaked into FinalReply: %q", st3.FinalReply)
	}
}

func TestAgyTranscriptShrinkGuardNoFalseLocalDisarm(t *testing.T) {
	home := t.TempDir()
	cid := "conv-shrink"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")
	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "오래된 로컬 질문"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "오래된 로컬 답변"},
		{"step_index": 3, "type": "USER_INPUT", "content": "두번째 로컬 질문"},
		{"step_index": 4, "type": "PLANNER_RESPONSE", "content": "두번째 로컬 답변"},
		{"step_index": 5, "type": "USER_INPUT", "content": "[peers-bridge · CEO] 작업 요청"},
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "초기 응답"},
	})

	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)
	if cur.LineCount != 6 || cur.LastEventID != "agy:6" {
		t.Fatalf("unexpected initial cursor: %+v", cur)
	}

	// Case A: Rollup shrinks file from 6 lines to 4 lines keeping step 1 (old local) + step 6 + new steps 7..8.
	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "오래된 로컬 질문"},
		{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "초기 응답"},
		{"step_index": 7, "type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>done</SYSTEM_MESSAGE>"},
		{"step_index": 8, "type": "PLANNER_RESPONSE", "content": "롤업 이후 완료"},
	})
	stA := tracker.Poll(cur, "")
	if stA.SawLocalUserInput || stA.LocalUserInput || stA.SawUserInput || stA.UserInputCount != 0 {
		t.Fatalf("Case A rollup shrink triggered false local disarm: %+v", stA)
	}
	if stA.FinalReply != "롤업 이후 완료" || stA.FinalEventID != "agy:8" {
		t.Fatalf("Case A unexpected reply: %+v", stA)
	}

	// Case B: Rollup drops step 6 completely and keeps only newer steps 7..8.
	writeJSONL(t, tx, []map[string]any{
		{"step_index": 7, "type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>done</SYSTEM_MESSAGE>"},
		{"step_index": 8, "type": "PLANNER_RESPONSE", "content": "스텝 전진 완료"},
	})
	stB := tracker.Poll(cur, "")
	if stB.SawLocalUserInput || stB.LocalUserInput || stB.FinalReply != "스텝 전진 완료" {
		t.Fatalf("Case B unexpected state: %+v", stB)
	}

	// Case C: Truncation leaves only older historical lines (<= step 6) containing old local USER_INPUT.
	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "오래된 로컬 질문"},
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "오래된 로컬 답변"},
	})
	stC := tracker.Poll(cur, "")
	if stC.SawLocalUserInput || stC.LocalUserInput || stC.SawUserInput || stC.UserInputCount != 0 || stC.FinalReply != "" {
		t.Fatalf("Case C historical truncation must not falsely disarm or leak old reply: %+v", stC)
	}

	// Case D: Legacy cursor with empty LastEventID + shrink must also avoid scanning index 0.
	legacyCur := cur
	legacyCur.LastEventID = ""
	stD := tracker.Poll(legacyCur, "")
	if stD.SawLocalUserInput || stD.LocalUserInput || stD.SawUserInput || stD.UserInputCount != 0 || stD.FinalReply != "" {
		t.Fatalf("Case D legacy shrink must not falsely disarm: %+v", stD)
	}
}

func TestTrackerPollSafeReResolveOnMissingOrEmptyPinnedFile(t *testing.T) {
	home := t.TempDir()
	projDir := filepath.Join(home, "work", "app")
	if err := os.MkdirAll(projDir, 0o755); err != nil {
		t.Fatal(err)
	}
	marker := "[peers-bridge · CEO] 새 대화 파일 재해석"

	oldTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-old-pinned", ".system_generated", "logs", "transcript.jsonl")
	newTx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "cid-new-active", ".system_generated", "logs", "transcript.jsonl")
	writeJSONL(t, oldTx, []map[string]any{
		{"step_index": 1, "type": "SYSTEM_MESSAGE", "content": "Command Working Directory: " + projDir},
	})

	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", projDir, "")
	if cur.Path != oldTx {
		t.Fatalf("SnapshotCursor path = %q, want %q", cur.Path, oldTx)
	}

	// Trigger once on oldTx so shouldReprobe's 1s cache is warm.
	_ = tracker.Poll(cur, marker)

	// Old pinned file becomes empty (0 bytes) while newTx appears with marker.
	if err := os.WriteFile(oldTx, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	writeJSONL(t, newTx, []map[string]any{
		{"step_index": 1, "type": "SYSTEM_MESSAGE", "content": "Command Working Directory: " + projDir},
		{"step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + marker + "\n</USER_REQUEST>"},
		{"step_index": 3, "type": "PLANNER_RESPONSE", "content": "빈 파일에서 새 파일로 복구"},
	})

	stEmpty := tracker.Poll(cur, marker)
	if !stEmpty.Found || !stEmpty.TurnStarted || stEmpty.FinalReply != "빈 파일에서 새 파일로 복구" || stEmpty.NextCursor.Path != newTx {
		t.Fatalf("empty pinned file re-resolve failed: %+v", stEmpty)
	}

	// Old pinned file is removed completely while newTx has marker -> safely re-resolves with zeroed offsets.
	if err := os.Remove(oldTx); err != nil {
		t.Fatal(err)
	}
	curHighOffset := cur
	curHighOffset.LineCount = 99
	stRemoved := tracker.Poll(curHighOffset, marker)
	if !stRemoved.Found || !stRemoved.TurnStarted || stRemoved.FinalReply != "빈 파일에서 새 파일로 복구" || stRemoved.NextCursor.Path != newTx {
		t.Fatalf("removed pinned file re-resolve failed: %+v", stRemoved)
	}

	// If marker is NOT in any remaining file, removed pinned file must NOT attach to unrelated transcript.
	stMismatch := tracker.Poll(curHighOffset, "[peers-bridge · CEO] 존재하지 않는 마커")
	if stMismatch.Found || stMismatch.FinalReply != "" {
		t.Fatalf("removed pinned file must not attach to unrelated file: %+v", stMismatch)
	}
}

// Production reproduction: a complete non-tool reply must not be overwritten by
// a later background SYSTEM_MESSAGE notification that arrives before the settle
// poll finishes. The cursor must advance only past the delivered reply.
func TestAgyAnchoredReplySurvivesSystemMessageOverwrite(t *testing.T) {
	home := t.TempDir()
	cid := "conv-reply-anchor-sysmsg"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")
	marker := "[peers-bridge · CEO] 궁금한 게 있는데 완전히 다른 방식인가요?"

	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + marker + "\n</USER_REQUEST>"},
	})
	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)
	if cur.LineCount != 1 {
		t.Fatalf("unexpected initial cursor: %+v", cur)
	}

	appendJSONL(t, tx, []map[string]any{
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "네, 완전히 다른 방식입니다."},
		{"step_index": 3, "type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>background task finished</SYSTEM_MESSAGE>"},
		{"step_index": 4, "type": "PLANNER_RESPONSE", "content": "모바일 전체 테스트에서 실패가 있어 재실행 중입니다."},
	})

	st := tracker.Poll(cur, marker)
	if !st.Found {
		t.Fatalf("transcript should be found: %+v", st)
	}
	if st.IsWorking {
		t.Fatalf("anchored reply must report IsWorking=false: %+v", st)
	}
	if st.FinalReply != "네, 완전히 다른 방식입니다." {
		t.Fatalf("FinalReply = %q, want anchored reply", st.FinalReply)
	}
	if st.FinalEventID != "agy:2" {
		t.Fatalf("FinalEventID = %q, want agy:2", st.FinalEventID)
	}
	if st.NextCursor.LineCount != 2 {
		t.Fatalf("NextCursor.LineCount = %d, want 2 (reply line + 1)", st.NextCursor.LineCount)
	}
	if st.NextCursor.LineCount >= 4 {
		t.Fatalf("cursor must not jump to EOF and swallow later events: %+v", st.NextCursor)
	}
	if st.NextCursor.MessageCount != 2 {
		t.Fatalf("NextCursor.MessageCount = %d, want 2", st.NextCursor.MessageCount)
	}
	if st.NextCursor.LastEventID != "agy:2" {
		t.Fatalf("NextCursor.LastEventID = %q, want agy:2", st.NextCursor.LastEventID)
	}
}

// Same production reproduction, but the background boundary is recorded as an
// automated USER_INPUT carrying <SYSTEM_MESSAGE> / <hc>.
func TestAgyAnchoredReplySurvivesAutomatedUserInputOverwrite(t *testing.T) {
	home := t.TempDir()
	cid := "conv-reply-anchor-userinput"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")
	marker := "[peers-bridge · CEO] 궁금한 게 있는데 완전히 다른 방식인가요?"

	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + marker + "\n</USER_REQUEST>"},
	})
	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)

	appendJSONL(t, tx, []map[string]any{
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "네, 완전히 다른 방식입니다."},
		{"step_index": 3, "type": "USER_INPUT", "content": "<USER_REQUEST>\n<SYSTEM_MESSAGE>background task finished</SYSTEM_MESSAGE>\n<hc>ping</hc>\n</USER_REQUEST>"},
		{"step_index": 4, "type": "PLANNER_RESPONSE", "content": "재실행 중입니다."},
	})

	st := tracker.Poll(cur, marker)
	if st.IsWorking {
		t.Fatalf("anchored reply must report IsWorking=false: %+v", st)
	}
	if st.FinalReply != "네, 완전히 다른 방식입니다." {
		t.Fatalf("FinalReply = %q, want anchored reply", st.FinalReply)
	}
	if st.FinalEventID != "agy:2" {
		t.Fatalf("FinalEventID = %q, want agy:2", st.FinalEventID)
	}
	if st.NextCursor.LineCount != 2 {
		t.Fatalf("NextCursor.LineCount = %d, want 2 (reply line + 1)", st.NextCursor.LineCount)
	}
	if st.SawLocalUserInput || st.LocalUserInput {
		t.Fatalf("automated USER_INPUT must not disarm local privacy guard: %+v", st)
	}
}

// A background notification that arrives BEFORE any completed reply belongs to
// the active turn: keep waiting for the eventual final answer.
func TestAgyBackgroundSystemMessageBeforeReplyStillAwaitsFinal(t *testing.T) {
	home := t.TempDir()
	cid := "conv-anchor-tool-turn"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")
	marker := "[peers-bridge · CEO] 전체 테스트 실행해줘"

	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + marker + "\n</USER_REQUEST>"},
	})
	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)

	appendJSONL(t, tx, []map[string]any{
		{
			"step_index": 2,
			"type":       "PLANNER_RESPONSE",
			"tool_calls": []any{
				map[string]any{"name": "run_command", "arguments": map[string]any{"CommandLine": "go test ./..."}},
			},
		},
		{"step_index": 3, "type": "TOOL_RESULT", "content": "PASS"},
		{"step_index": 4, "type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>background task finished</SYSTEM_MESSAGE>"},
		{"step_index": 5, "type": "PLANNER_RESPONSE", "content": "작업 완료했습니다."},
	})

	st := tracker.Poll(cur, marker)
	if !st.Found || st.IsWorking {
		t.Fatalf("expected completed turn, got %+v", st)
	}
	if st.FinalReply != "작업 완료했습니다." {
		t.Fatalf("FinalReply = %q, want final tool-turn answer", st.FinalReply)
	}
	if st.FinalEventID != "agy:5" {
		t.Fatalf("FinalEventID = %q, want agy:5", st.FinalEventID)
	}
}

// A real local follow-up after a completed reply must keep the privacy guard:
// LocalUserInput stays sticky and no reply leaks.
func TestAgyLocalFollowupAfterReplyNotAnchored(t *testing.T) {
	home := t.TempDir()
	cid := "conv-anchor-local-followup"
	tx := filepath.Join(home, ".gemini", "antigravity-cli", "brain", cid, ".system_generated", "logs", "transcript.jsonl")
	marker := "[peers-bridge · CEO] 첫 질문"

	writeJSONL(t, tx, []map[string]any{
		{"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>\n" + marker + "\n</USER_REQUEST>"},
	})
	tracker := &Tracker{HomeDir: home}
	cur := tracker.SnapshotCursor("agy", "", cid)

	appendJSONL(t, tx, []map[string]any{
		{"step_index": 2, "type": "PLANNER_RESPONSE", "content": "첫 답변"},
		{"step_index": 3, "type": "USER_INPUT", "content": "<USER_REQUEST>\n비밀 로컬 질문\n</USER_REQUEST>"},
		{"step_index": 4, "type": "PLANNER_RESPONSE", "content": "비공개 로컬 답변"},
	})

	st := tracker.Poll(cur, marker)
	if !st.LocalUserInput || !st.SawLocalUserInput {
		t.Fatalf("real local input must set local flags: %+v", st)
	}
	if st.FinalReply != "" {
		t.Fatalf("local reply leaked into FinalReply: %q", st.FinalReply)
	}
}
