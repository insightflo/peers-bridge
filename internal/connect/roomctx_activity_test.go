package connect

import (
	"context"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestClassifyRoomScopeAndRoomRefFromMessage(t *testing.T) {
	cases := []struct {
		roomID string
		scope  RoomScope
		label  string
	}{
		{"direct:bot-1", RoomScopeDirect, "1:1 DM"},
		{"grp:alpha", RoomScopeGroup, "Group Chat"},
		{"task:42", RoomScopeTask, "Task Topic Room"},
		{"peer:a:b", RoomScopePeer, "Bot-to-Bot DM"},
		{"all", RoomScopeBroadcast, "Broadcast"},
		{"custom-room", RoomScopeOther, ""},
		{"", RoomScopeOther, ""},
	}
	for _, tc := range cases {
		scope, label := ClassifyRoomScope(tc.roomID)
		if scope != tc.scope || label != tc.label {
			t.Fatalf("ClassifyRoomScope(%q) = (%q, %q), want (%q, %q)", tc.roomID, scope, label, tc.scope, tc.label)
		}
	}

	msg := hub.Message{
		RoomID:    "task:42",
		RoomName:  "Task #42",
		TaskTitle: "Stabilize stream",
		Extra:     map[string]string{"room_goal": "Keep room isolated"},
	}
	ref := RoomRefFromMessage(msg, "direct:fallback")
	if ref.ID != "task:42" || ref.Scope != RoomScopeTask || ref.Label != "Task Topic Room" || ref.TaskID != 42 || ref.Name != "Task #42" || ref.TaskTitle != "Stabilize stream" || ref.Goal != "Keep room isolated" {
		t.Fatalf("unexpected RoomRefFromMessage: %+v", ref)
	}

	fallbackRef := RoomRefFromMessage(hub.Message{TaskID: 99}, "grp:team")
	if fallbackRef.ID != "grp:team" || fallbackRef.Scope != RoomScopeGroup || fallbackRef.TaskID != 99 {
		t.Fatalf("unexpected fallback RoomRefFromMessage: %+v", fallbackRef)
	}
}

func TestFormatRoomContextHeader(t *testing.T) {
	if got := FormatRoomContextHeader(RoomRef{}, RoomRef{}, false, false); got != "" {
		t.Fatalf("expected empty header for empty room without switch, got %q", got)
	}

	curr := RoomRef{
		ID:        "task:7",
		Scope:     RoomScopeTask,
		Label:     "Task Topic Room",
		TaskTitle: "Fix race",
		Goal:      "Ship clean Go core",
	}
	noSwitch := FormatRoomContextHeader(RoomRef{ID: "task:7"}, curr, false, false)
	for _, want := range []string{
		"[Room: task:7 (Task Topic Room)] · Fix race",
		"[ROOM GOAL: Ship clean Go core]",
	} {
		if !strings.Contains(noSwitch, want) {
			t.Fatalf("expected header to contain %q, got:\n%s", want, noSwitch)
		}
	}
	if strings.Contains(noSwitch, "[ROOM SWITCH:") {
		t.Fatalf("unexpected switch notice when switched=false:\n%s", noSwitch)
	}

	switchedNoFlag := FormatRoomContextHeader(RoomRef{ID: "direct:bot-1"}, curr, true, false)
	if !strings.Contains(switchedNoFlag, "[ROOM SWITCH: 이전 방(direct:bot-1) → 현재 방(task:7 · Task Topic Room)") {
		t.Fatalf("missing switch notice:\n%s", switchedNoFlag)
	}
	if strings.Contains(switchedNoFlag, "--room") {
		t.Fatalf("did not expect --room flag when includeReplyFlag=false:\n%s", switchedNoFlag)
	}

	switchedWithFlag := FormatRoomContextHeader(RoomRef{ID: "direct:bot-1"}, curr, true, true)
	if !strings.Contains(switchedWithFlag, `--room "task:7"`) {
		t.Fatalf("expected --room flag when includeReplyFlag=true:\n%s", switchedWithFlag)
	}

	// Even if switched=true, identical room IDs must not produce a switch notice.
	sameRoom := FormatRoomContextHeader(RoomRef{ID: "task:7"}, curr, true, true)
	if strings.Contains(sameRoom, "[ROOM SWITCH:") {
		t.Fatalf("must not emit switch notice when prev.ID == curr.ID:\n%s", sameRoom)
	}
}

func TestRoomContextTrackerBeginDoesNotMutateAndCommitAdvances(t *testing.T) {
	tr := NewRoomContextTracker()

	// Initial Begin must observe empty prev and NOT mutate state.
	prev, switched := tr.Begin("bot-a", "direct:human")
	if prev != "" || switched {
		t.Fatalf("first Begin = (%q, %v), want (\"\", false)", prev, switched)
	}
	if got := tr.LastRoom("bot-a"); got != "" {
		t.Fatalf("Begin mutated state! LastRoom=%q", got)
	}

	// Simulate failed delivery on a different room: still no mutation, still no fabricated switch!
	prev, switched = tr.Begin("bot-a", "grp:eng")
	if prev != "" || switched {
		t.Fatalf("second Begin before Commit = (%q, %v), want (\"\", false)", prev, switched)
	}
	if got := tr.LastRoom("bot-a"); got != "" {
		t.Fatalf("Begin mutated state on second call! LastRoom=%q", got)
	}

	// Commit advances state.
	tr.Commit("bot-a", "direct:human")
	if got := tr.LastRoom("bot-a"); got != "direct:human" {
		t.Fatalf("LastRoom after Commit = %q", got)
	}

	// Failed turn in grp:eng observes switch from direct:human, but does NOT advance lastRoom.
	prev, switched = tr.Begin("bot-a", "grp:eng")
	if prev != "direct:human" || !switched {
		t.Fatalf("Begin(grp:eng) = (%q, %v), want (direct:human, true)", prev, switched)
	}
	if got := tr.LastRoom("bot-a"); got != "direct:human" {
		t.Fatalf("Begin mutated lastRoom on switch! got %q", got)
	}

	// Retry of direct:human must NOT think it switched from grp:eng!
	prev, switched = tr.Begin("bot-a", "direct:human")
	if prev != "direct:human" || switched {
		t.Fatalf("retry Begin(direct:human) = (%q, %v), want (direct:human, false)", prev, switched)
	}

	// Independent agent key isolation + Reset.
	tr.Commit("bot-b", "task:9")
	tr.Reset("bot-a")
	if got := tr.LastRoom("bot-a"); got != "" {
		t.Fatalf("LastRoom after Reset = %q", got)
	}
	if got := tr.LastRoom("bot-b"); got != "task:9" {
		t.Fatalf("Reset leaked to another agentKey: %q", got)
	}

	// Concurrency safety check under -race.
	var wg sync.WaitGroup
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			key := "agent-concurrent"
			room := "grp:r1"
			if id%2 == 0 {
				room = "task:2"
			}
			for j := 0; j < 50; j++ {
				_, _ = tr.Begin(key, room)
				tr.Commit(key, room)
				_ = tr.LastRoom(key)
				if j%17 == 0 {
					tr.Reset(key)
				}
			}
		}(i)
	}
	wg.Wait()
}

func TestFormatActivityDetail(t *testing.T) {
	cases := []struct {
		phase   string
		elapsed time.Duration
		want    string
	}{
		{"", 35 * time.Second, "작업 중 (35초)"},
		{"코드 분석", 2*time.Minute + 10*time.Second, "코드 분석 (2분 10초)"},
		{"테스트 실행", 2 * time.Minute, "테스트 실행 (2분)"},
		{"배포 검증", 1*time.Hour + 5*time.Minute + 30*time.Second, "배포 검증 (1시간 5분)"},
		{"대기", -5 * time.Second, "대기 (0초)"},
	}
	for _, tc := range cases {
		got := FormatActivityDetail(tc.phase, tc.elapsed)
		if got != tc.want {
			t.Fatalf("FormatActivityDetail(%q, %v) = %q, want %q", tc.phase, tc.elapsed, got, tc.want)
		}
		if utf8.RuneCountInString(got) > 120 {
			t.Fatalf("exceeded 120 runes: %d", utf8.RuneCountInString(got))
		}
	}

	// Long multibyte phase must truncate safely to <= 120 runes AND preserve elapsed duration suffix.
	longPhase := strings.Repeat("한국어단계설명🚀", 30)
	got := FormatActivityDetail(longPhase, 3*time.Minute+45*time.Second)
	if n := utf8.RuneCountInString(got); n > 120 {
		t.Fatalf("truncated detail exceeded 120 runes: %d (%q)", n, got)
	}
	if !strings.HasSuffix(got, "(3분 45초)") {
		t.Fatalf("expected elapsed suffix to be preserved, got %q", got)
	}
}

type recordedActivity struct {
	peerID string
	state  string
	detail string
}

type fakeActivitySender struct {
	mu      sync.Mutex
	calls   []recordedActivity
	delay   time.Duration
	batches []recordedBatch
}

type recordedBatch struct {
	hostID       string
	hostActivity string
	hostDetail   string
	children     []hub.ChildActivityUpdate
}

func (f *fakeActivitySender) SetActivityAs(ctx context.Context, peerID, state, detail string) (map[string]any, error) {
	if f.delay > 0 {
		time.Sleep(f.delay)
	}
	f.mu.Lock()
	f.calls = append(f.calls, recordedActivity{peerID: peerID, state: state, detail: detail})
	f.mu.Unlock()
	return map[string]any{"ok": true}, nil
}

func (f *fakeActivitySender) SetChildActivities(ctx context.Context, hostID, hostActivity, hostDetail string, children []hub.ChildActivityUpdate) error {
	if f.delay > 0 {
		time.Sleep(f.delay)
	}
	cp := append([]hub.ChildActivityUpdate(nil), children...)
	f.mu.Lock()
	f.batches = append(f.batches, recordedBatch{
		hostID:       hostID,
		hostActivity: hostActivity,
		hostDetail:   hostDetail,
		children:     cp,
	})
	f.mu.Unlock()
	return nil
}

func (f *fakeActivitySender) snapshot() []recordedActivity {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]recordedActivity, len(f.calls))
	copy(out, f.calls)
	return out
}

func (f *fakeActivitySender) batchSnapshot() []recordedBatch {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]recordedBatch, len(f.batches))
	copy(out, f.batches)
	return out
}

func (f *fakeActivitySender) reset() {
	f.mu.Lock()
	f.calls = nil
	f.batches = nil
	f.mu.Unlock()
}

type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	c.now = c.now.Add(d)
	c.mu.Unlock()
}

func TestActivityStreamerRefcountBackgroundHoldAndUpdate(t *testing.T) {
	clk := &fakeClock{now: time.Date(2026, 12, 11, 10, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{}
	s := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})
	ctx := context.Background()

	// Overlapping leases: 0->1 records startedAt and emits working.
	l1 := s.Begin(ctx, "bot-1", "문서 분석")
	clk.Advance(15 * time.Second)
	l2 := s.Begin(ctx, "bot-1", "코드 수정")

	// Update phase without resetting startedAt.
	clk.Advance(20 * time.Second) // total elapsed = 35s
	s.Update("bot-1", "테스트 실행")
	s.tick(ctx)

	// End l1 twice (idempotent): l2 still active so NO idle transition!
	s.End(ctx, l1)
	s.End(ctx, l1)
	l1.End()

	calls := sender.snapshot()
	for _, c := range calls {
		if c.state == "waiting" {
			t.Fatalf("ActivityStreamer MUST NEVER emit waiting: %+v", c)
		}
		if c.state == "idle" {
			t.Fatalf("must not transition to idle while second lease is active: %+v", calls)
		}
	}
	if last := calls[len(calls)-1]; last.detail != "테스트 실행 (35초)" {
		t.Fatalf("expected elapsed preserved across Update, got %+v", last)
	}

	// Acquire background hold before ending l2: peer MUST stay working!
	holdUntil := clk.Now().Add(2 * time.Minute)
	s.HoldBackground(ctx, "bot-1", "백그라운드 작업 대기 중", holdUntil)
	clk.Advance(10 * time.Second)
	s.End(ctx, l2)

	calls = sender.snapshot()
	last := calls[len(calls)-1]
	if last.state != "working" || last.detail != "백그라운드 작업 대기 중 (10초)" {
		t.Fatalf("expected peer to remain working under background hold, got %+v", last)
	}

	// ReleaseBackground drops to idle exactly once; repeated ReleaseBackground is a no-op.
	s.ReleaseBackground(ctx, "bot-1")
	s.ReleaseBackground(ctx, "bot-1")

	calls = sender.snapshot()
	idleCount := 0
	for _, c := range calls {
		if c.state == "waiting" {
			t.Fatalf("ActivityStreamer MUST NEVER emit waiting: %+v", c)
		}
		if c.state == "idle" {
			idleCount++
		}
	}
	if idleCount != 1 {
		t.Fatalf("expected exactly 1 idle transition, got %d (%+v)", idleCount, calls)
	}
	if last := calls[len(calls)-1]; last.state != "idle" || last.detail != "" {
		t.Fatalf("expected final idle with empty detail, got %+v", last)
	}
}

func TestActivityStreamerConcurrentEndReleaseAndExpiryRaceFree(t *testing.T) {
	// Capture baseline goroutines after settling.
	runtime.GC()
	time.Sleep(10 * time.Millisecond)
	baseGoroutines := runtime.NumGoroutine()

	clk := &fakeClock{now: time.Date(2026, 12, 11, 12, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{delay: 300 * time.Microsecond}
	s := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 2 * time.Millisecond,
		Clock:    clk.Now,
	})

	runCtx, cancel := context.WithCancel(context.Background())
	runDone := make(chan struct{})
	go func() {
		defer close(runDone)
		s.Run(runCtx)
	}()

	const rounds = 40
	for round := 0; round < rounds; round++ {
		sender.reset()
		peerID := "bot-race"
		ctx := context.Background()

		lease1 := s.Begin(ctx, peerID, "병렬 작업 처리")
		lease2 := s.Begin(ctx, peerID, "병렬 작업 검증")
		expiry := clk.Now().Add(30 * time.Second)
		s.HoldBackground(ctx, peerID, "백그라운드 워커 대기", expiry)

		// Synchronize concurrent End + duplicate End + ReleaseBackground + clock expiry + Run ticks.
		start := make(chan struct{})
		var wg sync.WaitGroup
		wg.Add(5)
		go func() {
			defer wg.Done()
			<-start
			s.End(ctx, lease1)
			lease1.End()
		}()
		go func() {
			defer wg.Done()
			<-start
			s.End(ctx, lease2)
			s.End(ctx, lease2)
		}()
		go func() {
			defer wg.Done()
			<-start
			s.ReleaseBackground(ctx, peerID)
		}()
		go func() {
			defer wg.Done()
			<-start
			clk.Advance(35 * time.Second) // crosses expiry while Run() ticker is firing
			s.tick(ctx)
		}()
		go func() {
			defer wg.Done()
			<-start
			s.ReleaseBackground(ctx, peerID)
		}()
		close(start)
		wg.Wait()

		// Allow any in-flight Run tick to settle while peer is idle.
		time.Sleep(5 * time.Millisecond)

		calls := sender.snapshot()
		idleCount := 0
		for _, c := range calls {
			if c.state == "waiting" {
				t.Fatalf("round %d: forbidden waiting state emitted: %+v", round, c)
			}
			if utf8.RuneCountInString(c.detail) > 120 {
				t.Fatalf("round %d: activity_detail > 120 runes: %d", round, utf8.RuneCountInString(c.detail))
			}
			if c.state == "idle" {
				idleCount++
				if c.detail != "" {
					t.Fatalf("round %d: idle state must have empty detail, got %q", round, c.detail)
				}
			}
		}
		if idleCount != 1 {
			t.Fatalf("round %d: expected exactly 1 idempotent idle emission, got %d (calls=%+v)", round, idleCount, calls)
		}
		if last := calls[len(calls)-1]; last.state != "idle" {
			t.Fatalf("round %d: final emitted state must be idle (no stale working overwrite), got %+v", round, calls)
		}
	}

	// Verify Run() shuts down cleanly with zero goroutine leaks.
	cancel()
	select {
	case <-runDone:
	case <-time.After(2 * time.Second):
		t.Fatal("ActivityStreamer.Run did not exit after context cancellation")
	}

	runtime.GC()
	time.Sleep(20 * time.Millisecond)
	afterGoroutines := runtime.NumGoroutine()
	if afterGoroutines > baseGoroutines+2 {
		t.Fatalf("possible goroutine leak: before=%d after=%d", baseGoroutines, afterGoroutines)
	}
}

func TestActivityStreamerHostBatchMode(t *testing.T) {
	clk := &fakeClock{now: time.Date(2026, 12, 11, 14, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{}
	s := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		HostID:   "host-main",
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})
	ctx := context.Background()

	l1 := s.Begin(ctx, "child-a", "리서치")
	clk.Advance(45 * time.Second)
	s.HoldBackground(ctx, "child-b", "백그라운드 동기화", clk.Now().Add(time.Minute))
	clk.Advance(15 * time.Second)
	if err := s.FlushHost(ctx); err != nil {
		t.Fatalf("FlushHost failed: %v", err)
	}

	// Individual SetActivityAs must NOT be used when HostID batch mode is active.
	if individual := sender.snapshot(); len(individual) != 0 {
		t.Fatalf("expected 0 individual SetActivityAs calls in batch mode, got %+v", individual)
	}

	batches := sender.batchSnapshot()
	if len(batches) == 0 {
		t.Fatal("expected batch emissions")
	}
	latest := batches[len(batches)-1]
	if latest.hostID != "host-main" || latest.hostActivity != "working" || len(latest.children) != 2 {
		t.Fatalf("unexpected latest batch: %+v", latest)
	}

	// End child-a and expire child-b -> single idle batch, then subsequent FlushHost is a no-op.
	s.End(ctx, l1)
	clk.Advance(2 * time.Minute)
	if err := s.FlushHost(ctx); err != nil {
		t.Fatalf("FlushHost after expiry failed: %v", err)
	}
	beforeNoop := len(sender.batchSnapshot())
	if err := s.FlushHost(ctx); err != nil {
		t.Fatalf("idempotent FlushHost failed: %v", err)
	}
	afterNoop := len(sender.batchSnapshot())
	if afterNoop != beforeNoop {
		t.Fatalf("expected idempotent no-op when already idle, got %d -> %d batches", beforeNoop, afterNoop)
	}
	final := sender.batchSnapshot()[afterNoop-1]
	if final.hostActivity != "idle" || final.hostDetail != "" {
		t.Fatalf("expected host idle, got %+v", final)
	}
	for _, b := range sender.batchSnapshot() {
		if b.hostActivity == "waiting" {
			t.Fatalf("forbidden waiting host activity: %+v", b)
		}
		for _, ch := range b.children {
			if ch.Activity == "waiting" {
				t.Fatalf("forbidden waiting child activity: %+v", ch)
			}
		}
	}
}
