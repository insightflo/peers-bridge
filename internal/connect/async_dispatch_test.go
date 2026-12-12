package connect

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

type funcTestHandler struct {
	handleFn    func(context.Context, []hub.Message) error
	interruptFn func(string)
}

func (f *funcTestHandler) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	if f.handleFn != nil {
		return f.handleFn(ctx, msgs)
	}
	return nil
}

func (f *funcTestHandler) Interrupt(reason string) {
	if f.interruptFn != nil {
		f.interruptFn(reason)
	}
}

type asyncMockBroker struct {
	server *httptest.Server

	mu            sync.Mutex
	sentMessages  []map[string]any
	splitRequests []hub.SplitTaskFromRoomRequest
	taskUpdates   []map[string]any
	activities    []recordedActivity
	splitFailCode int
	splitTaskID   int64
}

func newAsyncMockBroker(t *testing.T) *asyncMockBroker {
	t.Helper()
	b := &asyncMockBroker{splitTaskID: 42}
	b.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		bodyBytes, _ := io.ReadAll(r.Body)
		switch r.URL.Path {
		case "/send-message":
			var m map[string]any
			_ = json.Unmarshal(bodyBytes, &m)
			b.mu.Lock()
			b.sentMessages = append(b.sentMessages, m)
			b.mu.Unlock()
			fmt.Fprint(w, `{"ok":true,"id":9001}`)
		case "/tasks/split-from-room", "/api/tasks/split-from-room":
			var req hub.SplitTaskFromRoomRequest
			_ = json.Unmarshal(bodyBytes, &req)
			b.mu.Lock()
			b.splitRequests = append(b.splitRequests, req)
			failCode := b.splitFailCode
			tid := b.splitTaskID
			b.mu.Unlock()
			if failCode > 0 {
				w.WriteHeader(failCode)
				fmt.Fprintf(w, `{"error":"split failed %d"}`, failCode)
				return
			}
			_ = json.NewEncoder(w).Encode(hub.SplitTaskFromRoomResult{
				OK:           true,
				Task:         hub.Task{ID: tid, Title: req.Title, RoomID: fmt.Sprintf("task:%d", tid)},
				Room:         hub.ChatRoomSummary{ID: fmt.Sprintf("task:%d", tid), Name: req.Title},
				SourceRoomID: req.SourceRoomID,
			})
		case "/update-task":
			var m map[string]any
			_ = json.Unmarshal(bodyBytes, &m)
			b.mu.Lock()
			b.taskUpdates = append(b.taskUpdates, m)
			b.mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/activity":
			var m map[string]any
			_ = json.Unmarshal(bodyBytes, &m)
			b.mu.Lock()
			b.activities = append(b.activities, recordedActivity{
				peerID: fmt.Sprint(m["id"]),
				state:  fmt.Sprint(m["activity"]),
				detail: fmt.Sprint(m["activity_detail"]),
			})
			b.mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	t.Cleanup(b.server.Close)
	return b
}

func (b *asyncMockBroker) newHubClient(t *testing.T, peerID string) *hub.Client {
	t.Helper()
	hc := hub.New(config.Config{
		BrokerURL:  b.server.URL,
		BrokerAuth: "tok",
		Name:       "bot-test",
		StateDir:   t.TempDir(),
	})
	if peerID != "" {
		if err := hc.SavePeerID(peerID); err != nil {
			t.Fatal(err)
		}
	}
	return hc
}

func (b *asyncMockBroker) sentSnapshot() []map[string]any {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]map[string]any, len(b.sentMessages))
	copy(out, b.sentMessages)
	return out
}

func (b *asyncMockBroker) splitSnapshot() []hub.SplitTaskFromRoomRequest {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]hub.SplitTaskFromRoomRequest, len(b.splitRequests))
	copy(out, b.splitRequests)
	return out
}

func (b *asyncMockBroker) updateSnapshot() []map[string]any {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]map[string]any, len(b.taskUpdates))
	copy(out, b.taskUpdates)
	return out
}

// activitySnapshot returns the peer activity updates received via POST /activity
// (i.e. what hub.Client.SetActivity/safeSetActivity reported to the broker).
func (b *asyncMockBroker) activitySnapshot() []recordedActivity {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]recordedActivity, len(b.activities))
	copy(out, b.activities)
	return out
}

// lastActivity returns the most recent POST /activity update for peerID.
func (b *asyncMockBroker) lastActivity(peerID string) (recordedActivity, bool) {
	calls := b.activitySnapshot()
	for i := len(calls) - 1; i >= 0; i-- {
		if calls[i].peerID == peerID {
			return calls[i], true
		}
	}
	return recordedActivity{}, false
}

func TestAsyncDispatcherFastTurnNoAck(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{Sender: sender, Interval: time.Hour})

	var handled int32
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			atomic.AddInt32(&handled, int32(len(msgs)))
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      200 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc,
		Activity:      act,
	})

	err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       10,
		FromID:   "human-1",
		FromRole: "human",
		RoomID:   "direct:bot-1",
		Text:     "quick ping",
	}})
	if err != nil {
		t.Fatalf("HandleMessages returned error: %v", err)
	}
	disp.Wait()

	if atomic.LoadInt32(&handled) != 1 {
		t.Fatalf("handled=%d want 1", handled)
	}
	if sent := broker.sentSnapshot(); len(sent) != 0 {
		t.Fatalf("fast turn must emit 0 ack messages, got %+v", sent)
	}
	if splits := broker.splitSnapshot(); len(splits) != 0 {
		t.Fatalf("fast turn must emit 0 split calls, got %+v", splits)
	}
	calls := sender.snapshot()
	if len(calls) < 2 || calls[0].state != "working" || calls[len(calls)-1].state != "idle" {
		t.Fatalf("unexpected activity sequence: %+v", calls)
	}
	for _, c := range calls {
		if c.state == "waiting" {
			t.Fatalf("forbidden waiting state: %+v", c)
		}
	}
}

func TestAsyncDispatcherSlowTurnInstantAckAndLiveWorking(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")
	clk := &fakeClock{now: time.Date(2026, 12, 11, 15, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})

	started := make(chan struct{})
	release := make(chan struct{})
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			close(started)
			<-release
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      35 * time.Millisecond,
		AutoSplitTask: false,
		Hub:           hc,
		Activity:      act,
	})

	t0 := time.Now()
	err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       20,
		FromID:   "human-1",
		FromRole: "human",
		RoomID:   "direct:bot-1",
		Text:     "deep analysis request",
	}})
	if err != nil {
		t.Fatalf("HandleMessages error: %v", err)
	}
	if elapsed := time.Since(t0); elapsed > 100*time.Millisecond {
		t.Fatalf("HandleMessages blocked for %v; expected immediate return", elapsed)
	}

	<-started
	// Wait for slow ack to be sent while turn is still running.
	deadline := time.Now().Add(2 * time.Second)
	for len(broker.sentSnapshot()) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for slow-turn instant ack")
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Simulate elapsed time tick while working.
	clk.Advance(30 * time.Second)
	act.tick(context.Background())

	close(release)
	disp.Wait()

	sent := broker.sentSnapshot()
	if len(sent) != 1 {
		t.Fatalf("expected exactly 1 instant ack, got %d: %+v", len(sent), sent)
	}
	ackText := fmt.Sprint(sent[0]["text"])
	if !strings.Contains(ackText, "접수했습니다") {
		t.Fatalf("unexpected ack text: %q", ackText)
	}
	if sent[0]["room_id"] != "direct:bot-1" || sent[0]["to_id"] != "human-1" || sent[0]["from_id"] != "bot-1" {
		t.Fatalf("unexpected ack routing: %+v", sent[0])
	}

	calls := sender.snapshot()
	foundElapsed := false
	idleCount := 0
	for _, c := range calls {
		if c.state == "waiting" {
			t.Fatalf("forbidden waiting state: %+v", c)
		}
		if c.state == "working" && strings.Contains(c.detail, "(30초)") {
			foundElapsed = true
		}
		if c.state == "idle" {
			idleCount++
		}
	}
	if !foundElapsed {
		t.Fatalf("expected working activity detail with elapsed time (30초), got %+v", calls)
	}
	if idleCount != 1 || calls[len(calls)-1].state != "idle" {
		t.Fatalf("expected single final idle transition, got %+v", calls)
	}
}

func TestAsyncDispatcherParallelAcrossRoomsAndStrictFIFOWithinRoom(t *testing.T) {
	// 1. Barrier proof: two different rooms MUST run concurrently in parallel.
	var enteredA, enteredB atomic.Bool
	bothEntered := make(chan struct{})
	var closeOnce sync.Once

	// 2. Strict FIFO proof within roomC: m1 must finish before m2 starts, m2 before m3.
	var fifoMu sync.Mutex
	var fifoEvents []string
	var activeInRoomC int32

	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			m := msgs[0]
			switch m.RoomID {
			case "direct:roomA":
				enteredA.Store(true)
				if enteredB.Load() {
					closeOnce.Do(func() { close(bothEntered) })
				}
				select {
				case <-bothEntered:
				case <-time.After(3 * time.Second):
					return errors.New("roomA timed out waiting for parallel roomB")
				}
			case "direct:roomB":
				enteredB.Store(true)
				if enteredA.Load() {
					closeOnce.Do(func() { close(bothEntered) })
				}
				select {
				case <-bothEntered:
				case <-time.After(3 * time.Second):
					return errors.New("roomB timed out waiting for parallel roomA")
				}
			case "direct:roomC":
				if cur := atomic.AddInt32(&activeInRoomC, 1); cur != 1 {
					return fmt.Errorf("roomC ran concurrently! active=%d", cur)
				}
				fifoMu.Lock()
				fifoEvents = append(fifoEvents, "start:"+m.Text)
				fifoMu.Unlock()
				time.Sleep(15 * time.Millisecond)
				fifoMu.Lock()
				fifoEvents = append(fifoEvents, "end:"+m.Text)
				fifoMu.Unlock()
				atomic.AddInt32(&activeInRoomC, -1)
			}
			return nil
		},
	}

	var errMu sync.Mutex
	var turnErrs []error
	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:            true,
		AckDelay:           time.Hour,
		MaxConcurrentRooms: 6,
		OnComplete: func(m hub.Message, err error) {
			if err != nil {
				errMu.Lock()
				turnErrs = append(turnErrs, err)
				errMu.Unlock()
			}
		},
	})

	msgs := []hub.Message{
		{ID: 1, FromID: "human-1", FromRole: "human", RoomID: "direct:roomA", Text: "a"},
		{ID: 2, FromID: "human-1", FromRole: "human", RoomID: "direct:roomB", Text: "b"},
		{ID: 3, FromID: "human-1", FromRole: "human", RoomID: "direct:roomC", Text: "c1"},
		{ID: 4, FromID: "human-1", FromRole: "human", RoomID: "direct:roomC", Text: "c2"},
		{ID: 5, FromID: "human-1", FromRole: "human", RoomID: "direct:roomC", Text: "c3"},
	}
	if err := disp.HandleMessages(context.Background(), msgs); err != nil {
		t.Fatalf("HandleMessages failed: %v", err)
	}
	disp.Wait()

	errMu.Lock()
	if len(turnErrs) > 0 {
		t.Fatalf("unexpected turn errors: %v", turnErrs)
	}
	errMu.Unlock()

	select {
	case <-bothEntered:
	default:
		t.Fatal("roomA and roomB did not execute concurrently")
	}

	wantFIFO := []string{"start:c1", "end:c1", "start:c2", "end:c2", "start:c3", "end:c3"}
	fifoMu.Lock()
	gotFIFO := append([]string(nil), fifoEvents...)
	fifoMu.Unlock()
	if strings.Join(gotFIFO, ",") != strings.Join(wantFIFO, ",") {
		t.Fatalf("roomC FIFO violation: got %v, want %v", gotFIFO, wantFIFO)
	}

	// 3. Verify MaxConcurrentRooms bound (cap = 2 across 5 distinct rooms).
	var curActive, maxObserved int32
	boundedInner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			n := atomic.AddInt32(&curActive, 1)
			for {
				prev := atomic.LoadInt32(&maxObserved)
				if n <= prev || atomic.CompareAndSwapInt32(&maxObserved, prev, n) {
					break
				}
			}
			time.Sleep(25 * time.Millisecond)
			atomic.AddInt32(&curActive, -1)
			return nil
		},
	}
	bounded := NewAsyncDispatcher(boundedInner, AsyncReceptionConfig{
		Enabled:            true,
		AckDelay:           time.Hour,
		MaxConcurrentRooms: 2,
	})
	for i := 1; i <= 5; i++ {
		_ = bounded.HandleMessages(context.Background(), []hub.Message{{
			ID:     int64(100 + i),
			FromID: "human-1",
			RoomID: fmt.Sprintf("direct:cap-%d", i),
			Text:   "work",
		}})
	}
	bounded.Wait()
	if got := atomic.LoadInt32(&maxObserved); got > 2 {
		t.Fatalf("MaxConcurrentRooms=2 exceeded: observed peak=%d", got)
	}
}

func TestAsyncDispatcherAutoSplitTaskAndLoopGuards(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 77
	hc := broker.newHubClient(t, "bot-main")
	clk := &fakeClock{now: time.Date(2026, 12, 11, 16, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})

	gate := make(chan struct{})
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      30 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc,
		Activity:      act,
	})

	// 1. Slow human direct: turn -> MUST split with NotifyBots=false & SkipRequesterTrigger=true.
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       501,
		FromID:   "human-ceo",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-main",
		Text:     "분기 보고서 분석 및 코드 리팩터링 진행해줘",
	}}); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for len(broker.sentSnapshot()) < 1 {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for auto-split ack")
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Verify ActivityStreamer phase updated to task #77.
	clk.Advance(10 * time.Second)
	act.tick(context.Background())

	close(gate)
	disp.Wait()

	splits := broker.splitSnapshot()
	if len(splits) != 1 {
		t.Fatalf("expected 1 split request, got %d: %+v", len(splits), splits)
	}
	req := splits[0]
	if req.SourceRoomID != "direct:bot-main" || req.AnchorMessageID != 501 || req.ContextMode != "from_message" || req.FromID != "bot-main" {
		t.Fatalf("unexpected split request metadata: %+v", req)
	}
	if req.NotifyBots == nil || *req.NotifyBots != false {
		t.Fatalf("NotifyBots MUST be explicitly false to prevent self-trigger loops: %+v", req.NotifyBots)
	}
	if !req.SkipRequesterTrigger {
		t.Fatalf("SkipRequesterTrigger MUST be true to prevent self-trigger loops")
	}
	if req.PostSourceNotice == nil || *req.PostSourceNotice != true {
		t.Fatalf("PostSourceNotice MUST be true: %+v", req.PostSourceNotice)
	}
	if len(req.Assignees) != 1 || req.Assignees[0] != "bot-main" {
		t.Fatalf("unexpected assignees: %+v", req.Assignees)
	}

	sent := broker.sentSnapshot()
	if len(sent) != 1 {
		t.Fatalf("expected 1 source ack after split, got %d: %+v", len(sent), sent)
	}
	if txt := fmt.Sprint(sent[0]["text"]); !strings.Contains(txt, "업무 #77") {
		t.Fatalf("expected source ack to reference 업무 #77, got %q", txt)
	}

	updates := broker.updateSnapshot()
	if len(updates) != 1 || int64(updates[0]["id"].(float64)) != 77 {
		t.Fatalf("expected UpdateTask(77) on completion, got %+v", updates)
	}
	if status, ok := updates[0]["status"]; ok {
		t.Fatalf("split completion MUST NOT send a status (task stays in_progress until a human marks it done), got %+v", status)
	}
	if note := fmt.Sprint(updates[0]["latest_update"]); !strings.Contains(note, "백그라운드 응답 도착") {
		t.Fatalf("expected background-reply note keeping the task in_progress, got %q", note)
	}

	foundTaskPhase := false
	for _, c := range sender.snapshot() {
		if c.state == "working" && strings.Contains(c.detail, "업무 #77 처리 중") {
			foundTaskPhase = true
		}
	}
	if !foundTaskPhase {
		t.Fatalf("expected ActivityStreamer phase update for 업무 #77, got %+v", sender.snapshot())
	}

	// 2. Loop guards: NEVER split peer:*, task:*, or bot senders (FromKind="openbot").
	broker2 := newAsyncMockBroker(t)
	hc2 := broker2.newHubClient(t, "bot-main")
	gate2 := make(chan struct{})
	inner2 := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate2
			return nil
		},
	}
	disp2 := NewAsyncDispatcher(inner2, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      25 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc2,
	})

	_ = disp2.HandleMessages(context.Background(), []hub.Message{
		{ID: 601, FromID: "bot-other", FromKind: "openbot", FromRole: "openbot", RoomID: "peer:bot-other:bot-main", Text: "bot dm"},
		{ID: 602, FromID: "bot-other", FromKind: "openbot", FromRole: "openbot", RoomID: "direct:bot-main", Text: "bot sender in direct"},
		{ID: 603, FromID: "human-ceo", FromKind: "human", FromRole: "human", RoomID: "task:99", Text: "already in task room"},
	})
	time.Sleep(90 * time.Millisecond)
	close(gate2)
	disp2.Wait()

	if splits2 := broker2.splitSnapshot(); len(splits2) != 0 {
		t.Fatalf("loop guard violated: expected 0 split calls for peer:/bot/task:, got %+v", splits2)
	}
	// task:99 human message should still receive exactly 1 plain instant ack (no split),
	// while bot/peer messages receive 0 acks.
	sent2 := broker2.sentSnapshot()
	if len(sent2) != 1 || sent2[0]["room_id"] != "task:99" {
		t.Fatalf("expected exactly 1 plain ack for task:99 and 0 for bot/peer messages, got %+v", sent2)
	}
}

func TestAsyncDispatcherAutoSplitFailureFallsBackToPlainAck(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitFailCode = http.StatusInternalServerError
	hc := broker.newHubClient(t, "bot-1")
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{Sender: sender, Interval: time.Hour})

	gate := make(chan struct{})
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      30 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc,
		Activity:      act,
	})

	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       701,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "heavy request when split endpoint returns 500",
	}}); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for len(broker.sentSnapshot()) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("split failure dropped the instant ack instead of falling back!")
		}
		time.Sleep(10 * time.Millisecond)
	}
	close(gate)
	disp.Wait()

	// Split must have been attempted once.
	if splits := broker.splitSnapshot(); len(splits) != 1 {
		t.Fatalf("expected 1 split attempt, got %d", len(splits))
	}
	// Fallback must emit EXACTLY 1 plain instant ack (no dropped ack, no double ack!).
	sent := broker.sentSnapshot()
	if len(sent) != 1 {
		t.Fatalf("expected exactly 1 fallback ack (no double ack!), got %d: %+v", len(sent), sent)
	}
	ackText := fmt.Sprint(sent[0]["text"])
	if !strings.Contains(ackText, "접수했습니다") || strings.Contains(ackText, "업무 #") {
		t.Fatalf("expected plain fallback ack without task #, got %q", ackText)
	}
	// No UpdateTask call since split failed.
	if updates := broker.updateSnapshot(); len(updates) != 0 {
		t.Fatalf("unexpected UpdateTask after failed split: %+v", updates)
	}
	// Activity cleanly transitions working -> idle.
	calls := sender.snapshot()
	if len(calls) < 2 || calls[0].state != "working" || calls[len(calls)-1].state != "idle" {
		t.Fatalf("unexpected activity calls after split failure fallback: %+v", calls)
	}
}

func TestCoreMiddlewareRoomContextAndActivityComposition(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "cli-bot")
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{Sender: sender, Interval: time.Hour})
	tracker := NewRoomContextTracker()

	var mu sync.Mutex
	var received []string
	var failNext atomic.Bool

	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			mu.Lock()
			received = append(received, msgs[0].Text)
			mu.Unlock()
			if failNext.Load() {
				return errors.New("simulated failure")
			}
			return nil
		},
	}

	wrapped := WrapHandlerWithCommonCore(inner, CoreMiddlewareConfig{
		Hub:              hc,
		Tracker:          tracker,
		Activity:         act,
		InjectRoomHeader: true,
		DefaultPhase:     "응답 생성 중",
	})

	// 1. First turn in direct:cli-bot -> injects room header, no switch banner, commits.
	if err := wrapped.HandleMessages(context.Background(), []hub.Message{{
		ID: 1, FromID: "human", RoomID: "direct:cli-bot", Text: "hello",
	}}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(received[0], "[Room: direct:cli-bot (1:1 DM)]") || strings.Contains(received[0], "[ROOM SWITCH:") {
		t.Fatalf("unexpected turn 1 text:\n%s", received[0])
	}

	// 2. Failed turn in grp:team -> sees switch banner, does NOT commit grp:team!
	failNext.Store(true)
	if err := wrapped.HandleMessages(context.Background(), []hub.Message{{
		ID: 2, FromID: "human", RoomID: "grp:team", Text: "failing turn",
	}}); err == nil {
		t.Fatal("expected simulated error")
	}
	failNext.Store(false)
	if !strings.Contains(received[1], "[ROOM SWITCH: 이전 방(direct:cli-bot) → 현재 방(grp:team · Group Chat)") {
		t.Fatalf("turn 2 missing switch banner:\n%s", received[1])
	}
	if got := tracker.LastRoom("cli-bot"); got != "direct:cli-bot" {
		t.Fatalf("failed turn must not commit room: LastRoom=%q", got)
	}

	// 3. Turn back in direct:cli-bot -> must NOT fabricate a switch from grp:team.
	if err := wrapped.HandleMessages(context.Background(), []hub.Message{{
		ID: 3, FromID: "human", RoomID: "direct:cli-bot", Text: "still in direct",
	}}); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(received[2], "[ROOM SWITCH:") {
		t.Fatalf("turn 3 fabricated false switch banner:\n%s", received[2])
	}

	// 4. Successful switch to grp:team -> sees switch banner and commits grp:team.
	if err := wrapped.HandleMessages(context.Background(), []hub.Message{{
		ID: 4, FromID: "human", RoomID: "grp:team", Text: "now ok",
	}}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(received[3], "[ROOM SWITCH: 이전 방(direct:cli-bot) → 현재 방(grp:team · Group Chat)") {
		t.Fatalf("turn 4 missing switch banner:\n%s", received[3])
	}
	if got := tracker.LastRoom("cli-bot"); got != "grp:team" {
		t.Fatalf("expected committed room grp:team, got %q", got)
	}

	calls := sender.snapshot()
	if len(calls) == 0 || calls[len(calls)-1].state != "idle" {
		t.Fatalf("expected ActivityStreamer to finish idle, got %+v", calls)
	}
}

type fakeHerdrActivityRunner struct {
	mu     sync.Mutex
	screen string
}

func (r *fakeHerdrActivityRunner) Find(ctx context.Context, ref string) (HcTerminal, error) {
	return HcTerminal{Address: "t1", Name: ref, State: "live", Status: "idle", Agent: "agy"}, nil
}

func (r *fakeHerdrActivityRunner) Read(ctx context.Context, terminal string, lines int) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.screen, nil
}

func (r *fakeHerdrActivityRunner) Send(ctx context.Context, terminal, prompt string) error {
	return nil
}

type fakeHerdrBgTranscript struct {
	mu    sync.Mutex
	polls int
	state HerdrTranscriptState
}

func (tr *fakeHerdrBgTranscript) SnapshotCursor(cliHint, cwd, conversationID string) any {
	return map[string]string{"path": "/tmp/fake-herdr.pb", "cli": "agy"}
}

func (tr *fakeHerdrBgTranscript) Poll(cursor any, promptMarker string) HerdrTranscriptState {
	tr.mu.Lock()
	defer tr.mu.Unlock()
	tr.polls++
	return tr.state
}

func (tr *fakeHerdrBgTranscript) AdvanceCursor(cursor any, st HerdrTranscriptState) any {
	return cursor
}

// herdrBgWatchHoldState reports whether a background follow-up watch is armed
// and whether it currently pins the peer to "working".
func herdrBgWatchHoldState(ag *HerdrAgent) (armed, holding bool) {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	if ag.bgWatch == nil {
		return false, false
	}
	return true, ag.bgWatch.holdingActivity
}

func herdrActivityHasWorkingDetail(calls []recordedActivity, substr string) bool {
	for _, c := range calls {
		if c.state == "working" && strings.Contains(c.detail, substr) {
			return true
		}
	}
	return false
}

func herdrActivityHasBackgroundWorking(calls []recordedActivity) bool {
	return herdrActivityHasWorkingDetail(calls, "백그라운드 후속 작업 진행 중")
}

// TestHerdrAgentBgWatchHoldsWorkingUntilDelayedReplyThenIdleImmediately guards
// the timeout/still-working fallback contract: the turn produced no reply yet,
// so the peer MUST stay visibly working until the delayed reply is relayed, and
// MUST drop to idle immediately after that relay (even with relay budget left).
func TestHerdrAgentBgWatchHoldsWorkingUntilDelayedReplyThenIdleImmediately(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "herdr-1")
	clk := &fakeClock{now: time.Date(2026, 12, 11, 17, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})

	// No transcript reply yet: the turn times out while still working.
	tx := &fakeHerdrBgTranscript{
		state: HerdrTranscriptState{
			Found:          false,
			Provider:       "agy",
			NextCursorPath: "/tmp/fake-herdr.pb",
		},
	}

	ag := &HerdrAgent{
		Hub:               hc,
		Runner:            &fakeHerdrActivityRunner{screen: "은 작업 중..."},
		Terminal:          "t1",
		Alias:             "HerdrBot",
		CLI:               "agy",
		ReplyWait:         25 * time.Millisecond,
		ReplyPollInterval: 5 * time.Millisecond,
		Transcripts:       tx,
		ScreenActivityFn:  func(string) bool { return true },
		Activity:          act,
	}

	if err := ag.HandleMessages(context.Background(), []hub.Message{{
		ID:       801,
		FromID:   "human-ceo",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:herdr-1",
		Text:     "백그라운드 워커 돌려줘",
	}}); err != nil {
		t.Fatalf("HerdrAgent.HandleMessages failed: %v", err)
	}

	armed, holding := herdrBgWatchHoldState(ag)
	if !armed || !holding {
		t.Fatalf("expected an actively holding bgWatch after timeout fallback, armed=%v holding=%v", armed, holding)
	}

	// The peer MUST STILL be working (ZERO idle emitted while the reply is pending).
	for _, c := range sender.snapshot() {
		if c.state == "idle" {
			t.Fatalf("HerdrAgent dropped to idle while the delayed reply was still pending: %+v", sender.snapshot())
		}
		if c.state == "waiting" {
			t.Fatalf("forbidden waiting state: %+v", c)
		}
	}

	// Periodic ActivityStreamer tick during the hold must show working + elapsed duration.
	clk.Advance(25 * time.Second)
	act.tick(context.Background())

	if !herdrActivityHasBackgroundWorking(sender.snapshot()) {
		t.Fatalf("expected working detail with elapsed time during bgWatch, got %+v", sender.snapshot())
	}
	foundBgWorking := false
	for _, c := range sender.snapshot() {
		if c.state == "working" && strings.Contains(c.detail, "백그라운드 후속 작업 진행 중") && strings.Contains(c.detail, "(25초)") {
			foundBgWorking = true
		}
		if c.state == "idle" {
			t.Fatalf("unexpected idle while the delayed reply was still pending: %+v", sender.snapshot())
		}
	}
	if !foundBgWorking {
		t.Fatalf("expected working detail with elapsed time during bgWatch, got %+v", sender.snapshot())
	}

	// The delayed final reply lands: it must be relayed once and the peer must
	// return to idle IMMEDIATELY even though relay budget remains.
	tx.mu.Lock()
	tx.state = HerdrTranscriptState{
		Found:          true,
		FinalReply:     "지연된 최종 응답",
		FinalEventID:   "evt-delayed",
		Provider:       "agy",
		NextCursorPath: "/tmp/fake-herdr.pb",
		NextCursor:     map[string]string{"path": "/tmp/fake-herdr.pb", "cli": "agy"},
	}
	tx.mu.Unlock()

	if relayed := ag.PollBackgroundFollowup(context.Background()); !relayed {
		t.Fatal("expected PollBackgroundFollowup to relay the delayed final reply")
	}

	armed, holding = herdrBgWatchHoldState(ag)
	if !armed {
		t.Fatal("expected bgWatch to stay armed passively for future background wakes")
	}
	if holding {
		t.Fatal("bgWatch must not keep holding activity after relaying a reply")
	}
	afterRelay := sender.snapshot()
	if afterRelay[len(afterRelay)-1].state != "idle" {
		t.Fatalf("expected immediate idle after relaying the delayed reply, got %+v", afterRelay)
	}

	// A later tick must not resurrect the stale hold.
	clk.Advance(25 * time.Second)
	act.tick(context.Background())
	afterTick := sender.snapshot()
	if afterTick[len(afterTick)-1].state != "idle" {
		t.Fatalf("bgWatch resurrected a stale background hold after the reply: %+v", afterTick)
	}

	// Privacy guard still disarms the passive watch on local terminal input.
	tx.mu.Lock()
	tx.state = HerdrTranscriptState{
		Found:          true,
		LocalUserInput: true,
		Provider:       "agy",
		NextCursorPath: "/tmp/fake-herdr.pb",
	}
	tx.mu.Unlock()

	if ag.PollBackgroundFollowup(context.Background()) {
		t.Fatal("expected local USER_INPUT to suppress any relay")
	}
	if ag.HasBackgroundWatch() {
		t.Fatal("expected bgWatch to be cleared on local_user_input")
	}
	finalCalls := sender.snapshot()
	if finalCalls[len(finalCalls)-1].state != "idle" {
		t.Fatalf("expected peer to remain idle after clearWatch, got %+v", finalCalls)
	}
}

// TestHerdrAgentBgWatchPassiveAfterCompletedReplyRelaysFollowupWake reproduces
// the CEO-reported bug: after a NORMAL completed reply the peer used to stay
// stuck on "백그라운드 후속 작업 진행 중" for 30-60 minutes. It must instead show
// idle immediately, keep the watch armed passively, switch back to working only
// when real background execution is live, relay the follow-up reply, and drop
// back to idle right away.
func TestHerdrAgentBgWatchPassiveAfterCompletedReplyRelaysFollowupWake(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "herdr-1")
	clk := &fakeClock{now: time.Date(2026, 12, 11, 18, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})

	tx := &fakeHerdrBgTranscript{
		state: HerdrTranscriptState{
			Found:          true,
			FinalReply:     "정상 최종 응답",
			FinalEventID:   "evt-normal",
			Provider:       "agy",
			NextCursorPath: "/tmp/fake-herdr.pb",
			NextCursor:     map[string]string{"path": "/tmp/fake-herdr.pb", "cli": "agy"},
		},
	}

	ag := &HerdrAgent{
		Hub:               hc,
		Runner:            &fakeHerdrActivityRunner{screen: "ready>"},
		Terminal:          "t1",
		Alias:             "HerdrBot",
		CLI:               "agy",
		ReplyWait:         2 * time.Second,
		ReplyPollInterval: 5 * time.Millisecond,
		Transcripts:       tx,
		ScreenActivityFn:  func(string) bool { return false },
		Activity:          act,
	}

	if err := ag.HandleMessages(context.Background(), []hub.Message{{
		ID:       811,
		FromID:   "human-ceo",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:herdr-1",
		Text:     "정상 작업 진행해줘",
	}}); err != nil {
		t.Fatalf("HerdrAgent.HandleMessages failed: %v", err)
	}

	armed, holding := herdrBgWatchHoldState(ag)
	if !armed {
		t.Fatal("expected bgWatch to stay armed after a completed reply")
	}
	if holding {
		t.Fatal("bgWatch must be passive (not holding activity) after a completed reply")
	}
	if herdrActivityHasBackgroundWorking(sender.snapshot()) {
		t.Fatalf("peer must NOT be reported as \"백그라운드 후속 작업 진행 중\" after a completed reply: %+v", sender.snapshot())
	}
	afterReply := sender.snapshot()
	if afterReply[len(afterReply)-1].state != "idle" {
		t.Fatalf("expected immediate idle after a completed reply, got %+v", afterReply)
	}

	// Periodic tick while passive must NOT resurrect the stuck label.
	clk.Advance(25 * time.Second)
	act.tick(context.Background())
	if herdrActivityHasBackgroundWorking(sender.snapshot()) {
		t.Fatalf("passive bgWatch tick emitted a stuck background hold: %+v", sender.snapshot())
	}

	// A real background subagent wake arrives: peer switches back to working.
	tx.mu.Lock()
	tx.state = HerdrTranscriptState{
		Found:          true,
		IsWorking:      true,
		LiveStatus:     "백그라운드 빌드 실행 중",
		Provider:       "agy",
		NextCursorPath: "/tmp/fake-herdr.pb",
		NextCursor:     map[string]string{"path": "/tmp/fake-herdr.pb", "cli": "agy"},
	}
	tx.mu.Unlock()

	if relayed := ag.PollBackgroundFollowup(context.Background()); relayed {
		t.Fatal("in-progress background execution must not relay anything yet")
	}
	armed, holding = herdrBgWatchHoldState(ag)
	if !armed || !holding {
		t.Fatalf("expected bgWatch to hold activity during live background execution, armed=%v holding=%v", armed, holding)
	}
	if !herdrActivityHasWorkingDetail(sender.snapshot(), "백그라운드 빌드 실행 중") {
		t.Fatalf("expected working hold during live background execution, got %+v", sender.snapshot())
	}

	// The follow-up reply lands: relay once, then idle immediately.
	tx.mu.Lock()
	tx.state = HerdrTranscriptState{
		Found:          true,
		FinalReply:     "백그라운드 결과 도착",
		FinalEventID:   "evt-bg",
		Provider:       "agy",
		NextCursorPath: "/tmp/fake-herdr.pb",
		NextCursor:     map[string]string{"path": "/tmp/fake-herdr.pb", "cli": "agy"},
	}
	tx.mu.Unlock()

	if relayed := ag.PollBackgroundFollowup(context.Background()); !relayed {
		t.Fatal("expected PollBackgroundFollowup to relay the follow-up reply")
	}
	armed, holding = herdrBgWatchHoldState(ag)
	if !armed {
		t.Fatal("expected bgWatch to stay armed passively after relaying the follow-up")
	}
	if holding {
		t.Fatal("bgWatch must not hold activity after relaying the follow-up reply")
	}
	afterFollowup := sender.snapshot()
	if afterFollowup[len(afterFollowup)-1].state != "idle" {
		t.Fatalf("expected immediate idle after relaying the follow-up reply, got %+v", afterFollowup)
	}

	// No further stuck working label from the passive watch.
	clk.Advance(25 * time.Second)
	act.tick(context.Background())
	afterFinal := sender.snapshot()
	if afterFinal[len(afterFinal)-1].state != "idle" {
		t.Fatalf("passive bgWatch resurrected a stuck working label: %+v", afterFinal)
	}
	sent := broker.sentSnapshot()
	if len(sent) < 2 {
		t.Fatalf("expected both replies delivered, got %+v", sent)
	}
	if last := fmt.Sprint(sent[len(sent)-1]["text"]); !strings.Contains(last, "백그라운드 결과 도착") {
		t.Fatalf("expected follow-up reply to be delivered, got %q", last)
	}
}

// TestHerdrAgentSafeSetActivityIdleAllowedDuringPassiveBgWatch is the regression
// guard for the production-stuck "working" bug. Production
// `peers connect --herdr` always runs with ActivityStreamer attached, and a
// completed reply leaves the bgWatch armed in PASSIVE mode
// (holdingActivity == false, HasBackgroundWatch() == true). In that state an
// idle activity update MUST reach the hub instead of being silently dropped.
func TestHerdrAgentSafeSetActivityIdleAllowedDuringPassiveBgWatch(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "herdr-1")
	clk := &fakeClock{now: time.Date(2026, 12, 12, 9, 0, 0, 0, time.UTC)}
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})

	tx := &fakeHerdrBgTranscript{
		state: HerdrTranscriptState{
			Found:          true,
			FinalReply:     "정상 최종 응답",
			FinalEventID:   "evt-normal",
			Provider:       "agy",
			NextCursorPath: "/tmp/fake-herdr.pb",
			NextCursor:     map[string]string{"path": "/tmp/fake-herdr.pb", "cli": "agy"},
		},
	}

	ag := &HerdrAgent{
		Hub:               hc,
		Runner:            &fakeHerdrActivityRunner{screen: "ready>"},
		Terminal:          "t1",
		Alias:             "HerdrBot",
		CLI:               "agy",
		ReplyWait:         2 * time.Second,
		ReplyPollInterval: 5 * time.Millisecond,
		Transcripts:       tx,
		ScreenActivityFn:  func(string) bool { return false },
		Activity:          act,
	}

	if err := ag.HandleMessages(context.Background(), []hub.Message{{
		ID:       851,
		FromID:   "human-ceo",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:herdr-1",
		Text:     "정상 작업 진행해줘",
	}}); err != nil {
		t.Fatalf("HerdrAgent.HandleMessages failed: %v", err)
	}

	armed, holding := herdrBgWatchHoldState(ag)
	if !armed {
		t.Fatal("expected bgWatch to stay armed after a completed reply")
	}
	if holding {
		t.Fatal("expected the post-reply bgWatch to be passive (holdingActivity == false)")
	}
	if !ag.HasBackgroundWatch() {
		t.Fatal("HasBackgroundWatch() must stay true for a passive watch so background wakes are still polled")
	}

	// Arming the passive watch also clears any residual "working" on the hub.
	last, ok := broker.lastActivity("herdr-1")
	if !ok || last.state != "idle" {
		t.Fatalf("expected the passive arm to report idle, got %+v (all: %+v)", last, broker.activitySnapshot())
	}

	// Put the peer back on "working" so the idle transition is observable.
	ag.safeSetActivity(context.Background(), "working", "", true)
	if last, ok := broker.lastActivity("herdr-1"); !ok || last.state != "working" {
		t.Fatalf("expected hub working before the idle probe, got %+v", last)
	}

	// THE REGRESSION: a passive watch must NOT swallow idle activity updates.
	ag.safeSetActivity(context.Background(), "idle", "", false)
	last, ok = broker.lastActivity("herdr-1")
	if !ok || last.state != "idle" {
		t.Fatalf("passive bgWatch suppressed an idle activity update (peer stuck on %q); all: %+v", last.state, broker.activitySnapshot())
	}

	// The idle report must not disarm the passive watch.
	if !ag.HasBackgroundWatch() {
		t.Fatal("passive bgWatch must stay armed across an idle activity update")
	}
	if _, holding := herdrBgWatchHoldState(ag); holding {
		t.Fatal("passive bgWatch must not start holding activity after an idle update")
	}
}

// TestHerdrAgentSafeSetActivityIdleSuppressedWhileActiveBgWatchHolds guards the
// other side of the contract: while a watch actively holds "working" (timeout /
// still-working fallback with no reply yet), idle activity updates are still
// suppressed so the peer never looks idle before the first reply or expiry.
func TestHerdrAgentSafeSetActivityIdleSuppressedWhileActiveBgWatchHolds(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "herdr-1")
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
	})

	// No transcript reply yet: the turn times out while still working.
	tx := &fakeHerdrBgTranscript{
		state: HerdrTranscriptState{
			Found:          false,
			Provider:       "agy",
			NextCursorPath: "/tmp/fake-herdr.pb",
		},
	}

	ag := &HerdrAgent{
		Hub:               hc,
		Runner:            &fakeHerdrActivityRunner{screen: "은 작업 중..."},
		Terminal:          "t1",
		Alias:             "HerdrBot",
		CLI:               "agy",
		ReplyWait:         25 * time.Millisecond,
		ReplyPollInterval: 5 * time.Millisecond,
		Transcripts:       tx,
		ScreenActivityFn:  func(string) bool { return true },
		Activity:          act,
	}

	if err := ag.HandleMessages(context.Background(), []hub.Message{{
		ID:       852,
		FromID:   "human-ceo",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:herdr-1",
		Text:     "백그라운드 워커 돌려줘",
	}}); err != nil {
		t.Fatalf("HerdrAgent.HandleMessages failed: %v", err)
	}

	armed, holding := herdrBgWatchHoldState(ag)
	if !armed || !holding {
		t.Fatalf("expected an actively holding bgWatch after the timeout fallback, armed=%v holding=%v", armed, holding)
	}

	ag.safeSetActivity(context.Background(), "working", "", true)
	if last, ok := broker.lastActivity("herdr-1"); !ok || last.state != "working" {
		t.Fatalf("expected hub working before the idle probe, got %+v", last)
	}

	// Must still be suppressed: the reply is pending.
	ag.safeSetActivity(context.Background(), "idle", "", false)
	if last, ok := broker.lastActivity("herdr-1"); !ok || last.state != "working" {
		t.Fatalf("active bgWatch must keep suppressing idle until the first reply or expiry, got %q", last.state)
	}
	if _, holding := herdrBgWatchHoldState(ag); !holding {
		t.Fatal("active bgWatch must keep holding activity while the reply is pending")
	}

	// Once the watch expires, idle updates flow through again.
	ag.mu.Lock()
	if ag.bgWatch == nil {
		ag.mu.Unlock()
		t.Fatal("expected an armed bgWatch before expiry")
	}
	ag.bgWatch.expiresAt = time.Now().Add(-time.Second)
	ag.bgWatch.maxExpiresAt = time.Now().Add(-time.Second)
	ag.mu.Unlock()

	if relayed := ag.PollBackgroundFollowup(context.Background()); relayed {
		t.Fatal("an expired watch must not relay anything")
	}
	if ag.HasBackgroundWatch() {
		t.Fatal("expected the expired watch to be disarmed")
	}

	ag.safeSetActivity(context.Background(), "idle", "", false)
	if last, ok := broker.lastActivity("herdr-1"); !ok || last.state != "idle" {
		t.Fatalf("after expiry an idle update must reach the hub, got %q (all: %+v)", last.state, broker.activitySnapshot())
	}
}

func TestOpenBotAgentNeverEmitsWaitingActivityAndDelegatesRoomHelpers(t *testing.T) {
	if got := classifyRoomKind("task:5"); got != "Task Topic Room" {
		t.Fatalf("classifyRoomKind(task:5) = %q", got)
	}
	if got := formatRoomSwitchNotice("direct:a", "grp:b", false); !strings.Contains(got, "[ROOM SWITCH: 이전 방(direct:a) → 현재 방(grp:b · Group Chat)") {
		t.Fatalf("unexpected formatRoomSwitchNotice: %q", got)
	}

	var mu sync.Mutex
	var activities []recordedActivity
	brokerTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/activity" {
			b, _ := io.ReadAll(r.Body)
			var body map[string]any
			_ = json.Unmarshal(b, &body)
			mu.Lock()
			activities = append(activities, recordedActivity{
				peerID: fmt.Sprint(body["id"]),
				state:  fmt.Sprint(body["activity"]),
				detail: fmt.Sprint(body["activity_detail"]),
			})
			mu.Unlock()
		}
		fmt.Fprint(w, `{"ok":true}`)
	}))
	defer brokerTS.Close()

	openbotTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v1/agents":
			fmt.Fprint(w, `[{"id":"agent-a","name":"Alpha"}]`)
		case r.URL.Path == "/v1/agents/agent-a/messages":
			fmt.Fprint(w, `{"deliveries":[{"id":"del-1","recipientAgentId":"agent-a"}]}`)
		case r.URL.Path == "/v1/agents/agent-a/deliveries/del-1":
			fmt.Fprint(w, `{"status":"completed"}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer openbotTS.Close()

	hc := hub.New(config.Config{BrokerURL: brokerTS.URL, BrokerAuth: "tok", Name: "Alpha", StateDir: t.TempDir()})
	if err := hc.SavePeerID("ob-1"); err != nil {
		t.Fatal(err)
	}
	ob := NewOpenBotClient("", "", t.TempDir(), "api")
	ob.APIURL = openbotTS.URL
	ag := &OpenBotAgent{Hub: hc, Client: ob, AgentRef: "agent-a", Alias: "Alpha", DeliveryTimeout: time.Second}

	if err := ag.HandleMessages(context.Background(), []hub.Message{{
		ID: 901, FromID: "human-1", FromRole: "human", RoomID: "direct:ob-1", Text: "hi",
	}}); err != nil {
		t.Fatalf("OpenBotAgent.HandleMessages failed: %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	foundWaitDetail := false
	for _, a := range activities {
		if a.state == "waiting" {
			t.Fatalf("OpenBotAgent must NEVER emit waiting activity: %+v", activities)
		}
		if a.state == "working" && a.detail == "응답 대기 중" {
			foundWaitDetail = true
		}
	}
	if !foundWaitDetail {
		t.Fatalf("expected OpenBotAgent to emit working with '응답 대기 중', got %+v", activities)
	}
}

func TestAsyncDispatcherInterruptCancelsActiveTurns(t *testing.T) {
	started := make(chan struct{})
	var ctxCancelled atomic.Bool
	var innerInterrupted atomic.Bool

	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			close(started)
			<-ctx.Done()
			ctxCancelled.Store(true)
			return ctx.Err()
		},
		interruptFn: func(reason string) {
			if reason == "user_stop" {
				innerInterrupted.Store(true)
			}
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:  true,
		AckDelay: time.Hour,
	})

	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID: 1001, FromID: "human-1", FromRole: "human", RoomID: "direct:r1", Text: "long work",
	}}); err != nil {
		t.Fatal(err)
	}

	<-started
	disp.Interrupt("user_stop")
	disp.Wait()

	if !ctxCancelled.Load() {
		t.Fatal("Interrupt did not cancel active worker context")
	}
	if !innerInterrupted.Load() {
		t.Fatal("Interrupt did not forward reason to inner handler")
	}
}

func TestAsyncDispatcherAutoSplitGroupRoomBroadcastToIDFallback(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 88
	hc := broker.newHubClient(t, "bot-grp")

	gate := make(chan struct{})
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      25 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc,
	})

	// 1. Slow human message in grp: room with ToID="all" must split using Hub.PeerID(), NOT "all".
	// 2. Empty RoomID must NOT auto-split (falls back to plain ack).
	if err := disp.HandleMessages(context.Background(), []hub.Message{
		{
			ID:       1101,
			FromID:   "human-ceo",
			FromRole: "human",
			FromKind: "human",
			ToID:     "all",
			RoomID:   "grp:team-alpha",
			Text:     "팀 전체 배포 자동화 작업 진행해줘",
		},
		{
			ID:       1102,
			FromID:   "human-ceo",
			FromRole: "human",
			FromKind: "human",
			ToID:     "bot-grp",
			RoomID:   "",
			Text:     "방 ID 없는 일반 메시지",
		},
	}); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for len(broker.sentSnapshot()) < 2 {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for 2 acks, got %d", len(broker.sentSnapshot()))
		}
		time.Sleep(10 * time.Millisecond)
	}
	close(gate)
	disp.Wait()

	splits := broker.splitSnapshot()
	if len(splits) != 1 {
		t.Fatalf("expected exactly 1 split (grp:team-alpha only, not empty RoomID), got %d: %+v", len(splits), splits)
	}
	req := splits[0]
	if req.SourceRoomID != "grp:team-alpha" || req.FromID != "bot-grp" {
		t.Fatalf("expected grp:team-alpha with FromID=bot-grp (not 'all'), got %+v", req)
	}
	if len(req.Assignees) != 1 || req.Assignees[0] != "bot-grp" {
		t.Fatalf("expected Assignees=[bot-grp], got %+v", req.Assignees)
	}
	if req.NotifyBots == nil || *req.NotifyBots != false || !req.SkipRequesterTrigger {
		t.Fatalf("loop guard flags missing on grp split: %+v", req)
	}
}

func TestAsyncDispatcherDefaultAckDelayIsFifteenSeconds(t *testing.T) {
	disp := NewAsyncDispatcher(&funcTestHandler{}, AsyncReceptionConfig{Enabled: true})
	if disp.ackDelay != 15*time.Second {
		t.Fatalf("default ack delay = %v, want 15s", disp.ackDelay)
	}
	if DefaultAsyncAckDelay != 15*time.Second {
		t.Fatalf("DefaultAsyncAckDelay = %v, want 15s", DefaultAsyncAckDelay)
	}
	// A zero-value dispatcher config keeps synchronous behavior.
	if disp.Enabled() != true {
		t.Fatal("explicit Enabled=true must be preserved")
	}
	if (&AsyncDispatcher{cfg: AsyncReceptionConfig{}}).Enabled() {
		t.Fatal("zero-value config must stay disabled")
	}
}

func TestAsyncDispatcherSilentAckSendsNoAckButCompletesTurn(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")
	sender := &fakeActivitySender{}
	act := NewActivityStreamer(ActivityStreamerConfig{Sender: sender, Interval: time.Hour})

	var handled int32
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			// A silent ack turn must never signal AsyncAckWasSent.
			if AsyncAckWasSent(ctx) {
				t.Error("SilentAck turn must not mark AsyncAckWasSent")
			}
			time.Sleep(80 * time.Millisecond)
			atomic.AddInt32(&handled, int32(len(msgs)))
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		SilentAck:     true,
		AutoSplitTask: false,
		Hub:           hc,
		Activity:      act,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       70,
		FromID:   "human-1",
		FromRole: "human",
		RoomID:   "direct:bot-1",
		Text:     "silent ack request",
	}}); err != nil {
		t.Fatal(err)
	}
	disp.Wait()

	if atomic.LoadInt32(&handled) != 1 {
		t.Fatalf("handled=%d want 1", handled)
	}
	if sent := broker.sentSnapshot(); len(sent) != 0 {
		t.Fatalf("SilentAck must send 0 chat messages, got %+v", sent)
	}
	if splits := broker.splitSnapshot(); len(splits) != 0 {
		t.Fatalf("SilentAck must not split tasks, got %+v", splits)
	}
	calls := sender.snapshot()
	if len(calls) < 2 || calls[0].state != "working" || calls[len(calls)-1].state != "idle" {
		t.Fatalf("SilentAck must still stream activity updates: %+v", calls)
	}
}

func TestAsyncDispatcherSilentAckAutoSplitSplitsQuietlyAndCompletesTask(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 55
	hc := broker.newHubClient(t, "bot-1")
	sender := &fakeActivitySender{}
	clk := &fakeClock{now: time.Date(2026, 12, 11, 17, 0, 0, 0, time.UTC)}
	act := NewActivityStreamer(ActivityStreamerConfig{
		Sender:   sender,
		Interval: 25 * time.Second,
		Clock:    clk.Now,
	})

	gate := make(chan struct{})
	turnCtxCh := make(chan context.Context, 1)
	var sawAckSent atomic.Bool
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			turnCtxCh <- ctx
			<-gate
			// The split must mark the turn as acknowledged so downstream handlers
			// suppress a duplicate ⏳ notice, even though no chat ack was sent.
			sawAckSent.Store(AsyncAckWasSent(ctx))
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		SilentAck:     true,
		AutoSplitTask: true,
		Hub:           hc,
		Activity:      act,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       80,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "장기 리팩터링 작업을 백그라운드로 진행해줘",
	}}); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for len(broker.splitSnapshot()) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for silent auto-split")
		}
		time.Sleep(10 * time.Millisecond)
	}

	var turnCtx context.Context
	select {
	case turnCtx = <-turnCtxCh:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for the turn handler to start")
	}
	// The split is observable on the broker before SplitTaskFromRoom returns and
	// the ack goroutine calls ackState.MarkSent(). Poll that state while the
	// handler is still blocked on gate so sawAckSent can never read an early
	// false from HTTP return scheduling.
	ackDeadline := time.Now().Add(2 * time.Second)
	for !AsyncAckWasSent(turnCtx) {
		if time.Now().After(ackDeadline) {
			t.Fatal("timed out waiting for the silent split to mark AsyncAckWasSent")
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Surface the split phase through the streamer before the turn completes.
	clk.Advance(10 * time.Second)
	act.tick(context.Background())
	close(gate)
	disp.Wait()

	splits := broker.splitSnapshot()
	if len(splits) != 1 {
		t.Fatalf("expected 1 split under SilentAck+AutoSplitTask, got %d: %+v", len(splits), splits)
	}
	if sent := broker.sentSnapshot(); len(sent) != 0 {
		t.Fatalf("SilentAck split must send 0 chat acks, got %+v", sent)
	}
	if !sawAckSent.Load() {
		t.Fatal("silent split must mark AsyncAckWasSent so duplicate ⏳ notices are suppressed")
	}
	updates := broker.updateSnapshot()
	if len(updates) != 1 || int64(updates[0]["id"].(float64)) != 55 {
		t.Fatalf("expected UpdateTask(55) on completion, got %+v", updates)
	}
	if status, ok := updates[0]["status"]; ok {
		t.Fatalf("split completion MUST NOT send a status (task stays in_progress until a human marks it done), got %+v", status)
	}
	if note := fmt.Sprint(updates[0]["latest_update"]); !strings.Contains(note, "백그라운드 응답 도착") {
		t.Fatalf("expected background-reply note keeping the task in_progress, got %q", note)
	}
	foundTaskPhase := false
	for _, c := range sender.snapshot() {
		if c.state == "working" && strings.Contains(c.detail, "업무 #55 처리 중") {
			foundTaskPhase = true
		}
	}
	if !foundTaskPhase {
		t.Fatalf("expected ActivityStreamer phase update for 업무 #55, got %+v", sender.snapshot())
	}
}

func TestAsyncDispatcherSilentAckAutoSplitFastTurnDoesNothing(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")

	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      200 * time.Millisecond,
		SilentAck:     true,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       81,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "빠르게 끝나는 장문 요청입니다만 즉시 처리됩니다",
	}}); err != nil {
		t.Fatal(err)
	}
	disp.Wait()

	if splits := broker.splitSnapshot(); len(splits) != 0 {
		t.Fatalf("fast turn must not split, got %+v", splits)
	}
	if sent := broker.sentSnapshot(); len(sent) != 0 {
		t.Fatalf("fast turn must not ack, got %+v", sent)
	}
}

func TestAsyncDispatcherSilentAckAutoSplitFailureStaysSilent(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitFailCode = http.StatusInternalServerError
	hc := broker.newHubClient(t, "bot-1")

	gate := make(chan struct{})
	var sawAckSent atomic.Bool
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate
			sawAckSent.Store(AsyncAckWasSent(ctx))
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		SilentAck:     true,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       82,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "분할 엔드포인트가 500으로 실패하는 장문 요청",
	}}); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for len(broker.splitSnapshot()) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for split attempt")
		}
		time.Sleep(10 * time.Millisecond)
	}
	// Give the failed split time to (not) fall back to a plain ack before finishing.
	time.Sleep(50 * time.Millisecond)
	close(gate)
	disp.Wait()

	if splits := broker.splitSnapshot(); len(splits) != 1 {
		t.Fatalf("expected 1 split attempt, got %d", len(splits))
	}
	if sent := broker.sentSnapshot(); len(sent) != 0 {
		t.Fatalf("SilentAck split failure must stay silent (0 acks), got %+v", sent)
	}
	if sawAckSent.Load() {
		t.Fatal("SilentAck split failure must not mark AsyncAckWasSent")
	}
	if updates := broker.updateSnapshot(); len(updates) != 0 {
		t.Fatalf("unexpected UpdateTask after failed split: %+v", updates)
	}
}

func TestAsyncDispatcherSilentAckAutoSplitSkipsTrivialShortMessages(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")

	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			time.Sleep(60 * time.Millisecond)
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		SilentAck:     true,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{
		{ID: 83, FromID: "human-1", FromRole: "human", FromKind: "human", RoomID: "direct:bot-1", Text: "응"},
		{ID: 84, FromID: "human-1", FromRole: "human", FromKind: "human", RoomID: "direct:bot-2", Text: "잠깐만."},
	}); err != nil {
		t.Fatal(err)
	}
	disp.Wait()

	if splits := broker.splitSnapshot(); len(splits) != 0 {
		t.Fatalf("short trivial messages must not split (min %d runes), got %+v", DefaultAsyncSplitMinRunes, splits)
	}
	if sent := broker.sentSnapshot(); len(sent) != 0 {
		t.Fatalf("SilentAck short turns must send 0 acks, got %+v", sent)
	}
}

func TestAsyncDispatcherAckStateSignalsHandler(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")

	var sawBefore, sawAfter bool
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			sawBefore = AsyncAckWasSent(ctx)
			// Wait for the ack goroutine (AckDelay 20ms) to mark the shared state.
			deadline := time.Now().Add(2 * time.Second)
			for !AsyncAckWasSent(ctx) && time.Now().Before(deadline) {
				time.Sleep(5 * time.Millisecond)
			}
			sawAfter = AsyncAckWasSent(ctx)
			return nil
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:  true,
		AckDelay: 20 * time.Millisecond,
		Hub:      hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       71,
		FromID:   "human-1",
		FromRole: "human",
		RoomID:   "direct:bot-1",
		Text:     "slow request",
	}}); err != nil {
		t.Fatal(err)
	}
	disp.Wait()

	if sawBefore {
		t.Fatal("AsyncAckWasSent must be false before the ack is sent")
	}
	if !sawAfter {
		t.Fatal("AsyncAckWasSent must become true once the ack is posted")
	}
	if sent := broker.sentSnapshot(); len(sent) != 1 {
		t.Fatalf("expected exactly 1 ack, got %+v", sent)
	}
}

func TestAsyncAckStateHelpers(t *testing.T) {
	if AsyncAckWasSent(context.Background()) {
		t.Fatal("bare context must report no ack")
	}
	//nolint:staticcheck // explicit nil ctx guard coverage
	if AsyncAckWasSent(nil) {
		t.Fatal("nil context must report no ack")
	}
	var nilState *AsyncAckState
	nilState.MarkSent()
	if nilState.WasSent() || AsyncAckWasSent(context.Background()) {
		t.Fatal("nil state must be inert")
	}

	ctx, state := WithAsyncAckState(context.Background())
	if state == nil {
		t.Fatal("WithAsyncAckState returned nil state")
	}
	if AsyncAckWasSent(ctx) {
		t.Fatal("fresh ack state must report false")
	}
	state.MarkSent()
	if !AsyncAckWasSent(ctx) {
		t.Fatal("marked ack state must report true")
	}
	// A derived context keeps the same state pointer.
	derived := context.WithValue(ctx, struct{ k string }{}, "v")
	if !AsyncAckWasSent(derived) {
		t.Fatal("derived context must retain ack state")
	}
}

func TestAsyncSplitStateAndAsyncReplyRoom(t *testing.T) {
	ctx, state := WithAsyncSplitState(context.Background())
	if state == nil {
		t.Fatal("WithAsyncSplitState returned nil state")
	}
	if got := AsyncReplyRoom(ctx, "direct:bot1"); got != "direct:bot1" {
		t.Fatalf("pre-split AsyncReplyRoom = %q, want direct:bot1", got)
	}
	if got := AsyncSplitRoom(ctx); got != "" {
		t.Fatalf("pre-split AsyncSplitRoom = %q, want empty", got)
	}

	state.Set(42, "task:42")
	if tid, room := state.Get(); tid != 42 || room != "task:42" {
		t.Fatalf("Get() = (%d, %q), want (42, task:42)", tid, room)
	}
	if got := AsyncSplitRoom(ctx); got != "task:42" {
		t.Fatalf("post-split AsyncSplitRoom = %q, want task:42", got)
	}
	if got := AsyncReplyRoom(ctx, "direct:bot1"); got != "task:42" {
		t.Fatalf("post-split AsyncReplyRoom = %q, want task:42", got)
	}

	// A derived context keeps the same state pointer.
	derived := context.WithValue(ctx, struct{ k string }{}, "v")
	if got := AsyncReplyRoom(derived, "direct:bot1"); got != "task:42" {
		t.Fatalf("derived context AsyncReplyRoom = %q, want task:42", got)
	}

	// Contexts without split state are a verbatim pass-through.
	if got := AsyncReplyRoom(context.Background(), "direct:bot1"); got != "direct:bot1" {
		t.Fatalf("bare context AsyncReplyRoom = %q, want direct:bot1", got)
	}
	//nolint:staticcheck // explicit nil ctx guard coverage
	if got := AsyncReplyRoom(nil, "direct:bot1"); got != "direct:bot1" {
		t.Fatalf("nil context AsyncReplyRoom = %q, want direct:bot1", got)
	}
	//nolint:staticcheck // explicit nil ctx guard coverage
	nilCtx, nilCtxState := WithAsyncSplitState(nil)
	if nilCtx == nil || nilCtxState == nil || AsyncSplitRoom(nilCtx) != "" {
		t.Fatal("WithAsyncSplitState(nil) must return an inert-state context")
	}

	// A nil state pointer must stay inert.
	var nilState *AsyncSplitState
	nilState.Set(1, "task:1")
	if tid, room := nilState.Get(); tid != 0 || room != "" {
		t.Fatalf("nil state Get() = (%d, %q), want zero values", tid, room)
	}
}

func TestAsyncDispatcherSplitRoutesInFlightReplyToTaskRoom(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 55
	hc := broker.newHubClient(t, "bot-1")

	var mu sync.Mutex
	observedRoom := ""
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			m := msgs[0]
			// Wait for the background split to land while this turn is in flight.
			deadline := time.Now().Add(3 * time.Second)
			for AsyncSplitRoom(ctx) == "" && time.Now().Before(deadline) {
				time.Sleep(5 * time.Millisecond)
			}
			room := AsyncReplyRoom(ctx, m.RoomID)
			mu.Lock()
			observedRoom = room
			mu.Unlock()
			_, err := hc.SendMessage(ctx, m.FromID, "작업 완료했습니다", room, m.ID, false, nil)
			return err
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      50 * time.Millisecond,
		SplitDelay:    50 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       701,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "장기 리팩터링 작업을 백그라운드로 진행해줘",
	}}); err != nil {
		t.Fatal(err)
	}
	disp.Wait()

	mu.Lock()
	room := observedRoom
	mu.Unlock()
	if room != "task:55" {
		t.Fatalf("in-flight handler reply room = %q, want task:55 (split room)", room)
	}

	if splits := broker.splitSnapshot(); len(splits) != 1 {
		t.Fatalf("expected 1 split, got %d: %+v", len(splits), splits)
	}

	var ackText, replyRoom, replyText string
	for _, sent := range broker.sentSnapshot() {
		txt := fmt.Sprint(sent["text"])
		switch {
		case strings.HasPrefix(txt, "⏳"):
			ackText = txt
		case txt == "작업 완료했습니다":
			replyText = txt
			replyRoom = fmt.Sprint(sent["room_id"])
		}
	}
	if replyText == "" {
		t.Fatal("final reply was never delivered to the broker")
	}
	if replyRoom != "task:55" {
		t.Fatalf("final reply room_id = %q, want task:55 (source room direct:bot-1 must stay unanswered)", replyRoom)
	}
	if strings.Contains(ackText, "direct:bot-1") {
		t.Fatalf("split ack must not point at the source room, got %q", ackText)
	}
	if !strings.Contains(ackText, "업무 #55") || !strings.Contains(ackText, "task:55") {
		t.Fatalf("split ack must announce 업무 #55 in task:55, got %q", ackText)
	}
}

func TestAsyncDispatcherNonSplitReplyKeepsSourceRoom(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")

	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			m := msgs[0]
			_, err := hc.SendMessage(ctx, m.FromID, "일반 답변", AsyncReplyRoom(ctx, m.RoomID), m.ID, false, nil)
			return err
		},
	}

	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:  true,
		AckDelay: 200 * time.Millisecond,
		Hub:      hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       702,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "quick ping",
	}}); err != nil {
		t.Fatal(err)
	}
	disp.Wait()

	sent := broker.sentSnapshot()
	if len(sent) != 1 {
		t.Fatalf("expected 1 reply message, got %d: %+v", len(sent), sent)
	}
	if room := fmt.Sprint(sent[0]["room_id"]); room != "direct:bot-1" {
		t.Fatalf("non-split reply room_id = %q, want direct:bot-1", room)
	}
}

func TestParseAsyncAckDelay(t *testing.T) {
	cases := map[string]time.Duration{
		"":      0,
		"15s":   15 * time.Second,
		"750ms": 750 * time.Millisecond,
		"15":    15 * time.Second,
		" 20 ":  20 * time.Second,
		"bogus": 0,
		"-5s":   0,
		"-3":    0,
		"1h30m": 90 * time.Minute,
		"0":     0,
	}
	for raw, want := range cases {
		if got := ParseAsyncAckDelay(raw); got != want {
			t.Fatalf("ParseAsyncAckDelay(%q) = %v, want %v", raw, got, want)
		}
	}
}

func TestAsyncReceptionConfigFromEnvAckSettings(t *testing.T) {
	t.Setenv("PEERS_ASYNC_RECEPTION", "1")
	t.Setenv("PEERS_ASYNC_ACK_DELAY", "42")
	t.Setenv("PEERS_ASYNC_SILENT_ACK", "yes")
	t.Setenv("PEERS_AUTO_SPLIT_TASK", "0")

	cfg := AsyncReceptionConfigFromEnv()
	if !cfg.Enabled || cfg.AutoSplitTask {
		t.Fatalf("unexpected enabled/split: %+v", cfg)
	}
	if cfg.AckDelay != 42*time.Second {
		t.Fatalf("AckDelay = %v, want 42s", cfg.AckDelay)
	}
	if !cfg.SilentAck {
		t.Fatal("SilentAck must parse PEERS_ASYNC_SILENT_ACK")
	}

	t.Setenv("PEERS_ASYNC_ACK_DELAY", "1500ms")
	if got := AsyncReceptionConfigFromEnv().AckDelay; got != 1500*time.Millisecond {
		t.Fatalf("AckDelay duration env = %v, want 1500ms", got)
	}

	t.Setenv("PEERS_ASYNC_ACK_DELAY", "")
	t.Setenv("PEERS_ASYNC_SILENT_ACK", "")
	if got := AsyncReceptionConfigFromEnv(); got.AckDelay != 0 || got.SilentAck {
		t.Fatalf("empty env must fall back to zero values, got %+v", got)
	}
}

func TestAsyncDispatcherSplitDelayDefaultsAndOverrides(t *testing.T) {
	if DefaultAsyncSplitDelay != 60*time.Second {
		t.Fatalf("DefaultAsyncSplitDelay = %v, want 60s", DefaultAsyncSplitDelay)
	}
	// No delays configured: split waits the conservative 60s default.
	disp := NewAsyncDispatcher(&funcTestHandler{}, AsyncReceptionConfig{Enabled: true})
	if disp.splitDelay != 60*time.Second {
		t.Fatalf("default split delay = %v, want 60s", disp.splitDelay)
	}
	if disp.ackDelay != 15*time.Second {
		t.Fatalf("default ack delay = %v, want 15s", disp.ackDelay)
	}
	// Backward compatibility: an explicit AckDelay still drives SplitDelay.
	inherited := NewAsyncDispatcher(&funcTestHandler{}, AsyncReceptionConfig{
		Enabled:  true,
		AckDelay: 20 * time.Millisecond,
	})
	if inherited.splitDelay != 20*time.Millisecond {
		t.Fatalf("split delay must inherit explicit ack delay, got %v", inherited.splitDelay)
	}
	// SplitDelay overrides AckDelay cleanly.
	overridden := NewAsyncDispatcher(&funcTestHandler{}, AsyncReceptionConfig{
		Enabled:    true,
		AckDelay:   10 * time.Millisecond,
		SplitDelay: 250 * time.Millisecond,
	})
	if overridden.splitDelay != 250*time.Millisecond || overridden.ackDelay != 10*time.Millisecond {
		t.Fatalf("unexpected delays: ack=%v split=%v", overridden.ackDelay, overridden.splitDelay)
	}
}

func TestAsyncDispatcherSplitDelayOverridesAckDelayWithoutDuplicateAck(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 91
	hc := broker.newHubClient(t, "bot-1")

	gate := make(chan struct{})
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate
			return nil
		},
	}
	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		SplitDelay:    200 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       201,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "장기 리팩터링 작업을 백그라운드로 진행해줘",
	}}); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(3 * time.Second)
	for len(broker.splitSnapshot()) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for the delayed auto-split")
		}
		time.Sleep(10 * time.Millisecond)
	}
	close(gate)
	disp.Wait()

	splits := broker.splitSnapshot()
	if len(splits) != 1 {
		t.Fatalf("expected 1 split after SplitDelay, got %d: %+v", len(splits), splits)
	}
	sent := broker.sentSnapshot()
	if len(sent) != 1 {
		t.Fatalf("expected exactly 1 plain ⏳ ack before the split, got %d: %+v", len(sent), sent)
	}
	txt := fmt.Sprint(sent[0]["text"])
	if !strings.HasPrefix(txt, "⏳") || strings.Contains(txt, "업무 #") {
		t.Fatalf("post-ack split must not post a second task ack, got %q", txt)
	}
}

func TestAsyncDispatcherSilentAckSplitDelayOverridesAckDelay(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 92
	hc := broker.newHubClient(t, "bot-1")

	gate := make(chan struct{})
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate
			return nil
		},
	}
	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		SplitDelay:    150 * time.Millisecond,
		SilentAck:     true,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{{
		ID:       202,
		FromID:   "human-1",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-1",
		Text:     "장기 리팩터링 작업을 백그라운드로 진행해줘",
	}}); err != nil {
		t.Fatal(err)
	}

	// The split must not fire on the short ack delay.
	time.Sleep(70 * time.Millisecond)
	if splits := broker.splitSnapshot(); len(splits) != 0 {
		t.Fatalf("split fired on ack delay instead of SplitDelay: %+v", splits)
	}
	deadline := time.Now().Add(3 * time.Second)
	for len(broker.splitSnapshot()) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for the silent delayed auto-split")
		}
		time.Sleep(10 * time.Millisecond)
	}
	close(gate)
	disp.Wait()

	if sent := broker.sentSnapshot(); len(sent) != 0 {
		t.Fatalf("SilentAck must stay silent, got %+v", sent)
	}
	if splits := broker.splitSnapshot(); len(splits) != 1 {
		t.Fatalf("expected 1 silent split, got %d: %+v", len(splits), splits)
	}
}

func TestAsyncDispatcherAutoSplitSkipsCasualQuestions(t *testing.T) {
	broker := newAsyncMockBroker(t)
	hc := broker.newHubClient(t, "bot-1")

	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			time.Sleep(60 * time.Millisecond)
			return nil
		},
	}
	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{
		{ID: 211, FromID: "human-1", FromRole: "human", FromKind: "human", RoomID: "direct:bot-1", Text: "이게 뭐야?"},
		{ID: 212, FromID: "human-1", FromRole: "human", FromKind: "human", RoomID: "direct:bot-2", Text: "동시에 할 수 있는건 없어?"},
		{ID: 213, FromID: "human-1", FromRole: "human", FromKind: "human", RoomID: "direct:bot-3", Text: "└ Tip: Use /diff to view uncommitted changes in your workspace. 이게 뭐야?"},
	}); err != nil {
		t.Fatal(err)
	}
	disp.Wait()

	if splits := broker.splitSnapshot(); len(splits) != 0 {
		t.Fatalf("casual questions must not auto-split, got %+v", splits)
	}
}

func TestAsyncDispatcherAutoSplitKeepsRealActionQuestions(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 93
	hc := broker.newHubClient(t, "bot-1")

	gate := make(chan struct{})
	inner := &funcTestHandler{
		handleFn: func(ctx context.Context, msgs []hub.Message) error {
			<-gate
			return nil
		},
	}
	disp := NewAsyncDispatcher(inner, AsyncReceptionConfig{
		Enabled:       true,
		AckDelay:      20 * time.Millisecond,
		SilentAck:     true,
		AutoSplitTask: true,
		Hub:           hc,
	})
	if err := disp.HandleMessages(context.Background(), []hub.Message{
		{ID: 221, FromID: "human-1", FromRole: "human", FromKind: "human", RoomID: "direct:bot-1", Text: "허더 버그 수정해줄 수 있어?"},
		{ID: 222, FromID: "human-1", FromRole: "human", FromKind: "human", RoomID: "direct:bot-2", Text: "브로커에 허브봇 기능 구현해줘"},
	}); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(3 * time.Second)
	for len(broker.splitSnapshot()) < 2 {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for 2 auto-splits, got %d", len(broker.splitSnapshot()))
		}
		time.Sleep(10 * time.Millisecond)
	}
	close(gate)
	disp.Wait()

	if splits := broker.splitSnapshot(); len(splits) != 2 {
		t.Fatalf("real action requests must auto-split, got %+v", splits)
	}
}

func TestAsyncReceptionConfigFromEnvAutoSplitDelay(t *testing.T) {
	t.Setenv("PEERS_AUTO_SPLIT_DELAY", "45s")
	if got := AsyncReceptionConfigFromEnv().SplitDelay; got != 45*time.Second {
		t.Fatalf("SplitDelay = %v, want 45s", got)
	}
	t.Setenv("PEERS_AUTO_SPLIT_DELAY", "90")
	if got := AsyncReceptionConfigFromEnv().SplitDelay; got != 90*time.Second {
		t.Fatalf("SplitDelay seconds env = %v, want 90s", got)
	}
	t.Setenv("PEERS_AUTO_SPLIT_DELAY", "")
	if got := AsyncReceptionConfigFromEnv().SplitDelay; got != 0 {
		t.Fatalf("empty SplitDelay env = %v, want 0", got)
	}
}

// assertConciseAutoSplitTitle enforces the shared contract for auto-split task
// room titles: compact, single-line, and never chopped mid-word.
func assertConciseAutoSplitTitle(t *testing.T, title, source string) {
	t.Helper()
	if title == "" {
		t.Fatal("auto-split title must not be empty")
	}
	if n := utf8.RuneCountInString(title); n > maxAutoSplitTitleRunes {
		t.Fatalf("auto-split title %q has %d runes, want <= %d", title, n, maxAutoSplitTitleRunes)
	}
	if strings.ContainsAny(title, "\n\r\t") || strings.Contains(title, "  ") {
		t.Fatalf("auto-split title %q must be a single collapsed line", title)
	}
	if !utf8.ValidString(title) {
		t.Fatalf("auto-split title %q is not valid UTF-8", title)
	}
	// Every surviving word must still exist in the source, which proves the cap
	// cut on a word boundary instead of slicing a word (or a rune) in half.
	core := strings.TrimSuffix(title, "…")
	for _, tok := range strings.Fields(core) {
		if !strings.Contains(source, tok) {
			t.Fatalf("auto-split title %q contains a partial word %q that is not in the source", title, tok)
		}
	}
}

func TestAutoSplitTaskTitleStripsKoreanSTTFillers(t *testing.T) {
	source := "아, 그리고 대화 목록에서 업무 대화방은 완료된 것도 계속 보이는데 완료된 거는 사용자가 목록에 안나오게 할수 있는 방법을 제공해 줘."
	got := autoSplitTaskTitle(source)
	assertConciseAutoSplitTitle(t, got, source)

	for _, banned := range []string{"아,", "그리고", "그,", "음,", "어..."} {
		if strings.HasPrefix(got, banned) {
			t.Fatalf("auto-split title %q must not start with the STT filler %q", got, banned)
		}
	}
	if strings.Contains(got, "  ") {
		t.Fatalf("auto-split title %q must collapse whitespace", got)
	}
	if !strings.Contains(strings.ReplaceAll(source, " ", ""), strings.ReplaceAll(strings.TrimSuffix(got, "…"), " ", "")) {
		t.Fatalf("auto-split title %q is not a faithful substring of the request", got)
	}
}

func TestAutoSplitTaskTitlePrefersConcreteClause(t *testing.T) {
	source := "그리고 허브봇 좀 이상한데. 그 점검해갖고 미응답이나 뭐 미완료 뭐 이런 것들을 계속 몇 건씩 보여주잖아."
	got := autoSplitTaskTitle(source)
	assertConciseAutoSplitTitle(t, got, source)

	if strings.HasPrefix(got, "그리고") || strings.HasPrefix(got, "허브봇 좀 이상한데") {
		t.Fatalf("auto-split title %q must prefer the informative clause over the vague lead-in", got)
	}
	if !strings.Contains(got, "점검") && !strings.Contains(got, "미완료") {
		t.Fatalf("auto-split title %q should carry a concrete detail from the bug report", got)
	}
	if strings.HasSuffix(got, "보여주잖아") || strings.HasSuffix(got, "잖아.") {
		t.Fatalf("auto-split title %q must drop trailing conversational chatter", got)
	}
}

func TestAutoSplitTaskTitleStripsInlineURL(t *testing.T) {
	source := "이거 확인해봐 https://github.com/foo/bar API 500 오류 수정해줘"
	got := autoSplitTaskTitle(source)
	assertConciseAutoSplitTitle(t, got, source)

	if strings.Contains(got, "http") || strings.Contains(got, "github.com/foo") {
		t.Fatalf("auto-split title %q must not leak the raw URL", got)
	}
	if !strings.Contains(got, "API 500 오류 수정") {
		t.Fatalf("auto-split title %q should keep the actionable core \"API 500 오류 수정\"", got)
	}
	if utf8.RuneCountInString(got) > maxAutoSplitTitleRunes {
		t.Fatalf("auto-split title %q is longer than %d runes", got, maxAutoSplitTitleRunes)
	}
}

func TestAutoSplitTaskTitleURLOnyExtractsHostname(t *testing.T) {
	got := autoSplitTaskTitle("https://github.com/foo/bar")
	if got != "github.com" {
		t.Fatalf("URL-only request title = %q, want hostname github.com", got)
	}
}

func TestAutoSplitTaskTitleKeepsShortCleanTitle(t *testing.T) {
	for _, source := range []string{"캐시 TTL 튜닝", "배포 파이프라인 점검", "캐시 TTL 튜닝."} {
		got := autoSplitTaskTitle(source)
		want := strings.TrimSuffix(source, ".")
		if got != want {
			t.Fatalf("autoSplitTaskTitle(%q) = %q, want %q unchanged", source, got, want)
		}
	}
}

func TestAutoSplitTaskTitleFallsBackOnHeadersOnly(t *testing.T) {
	for _, source := range []string{"", "   ", "[Room:direct:bot-main]\n[ROOM task:7]\n[peers-bridge v1.2.0]"} {
		if got := autoSplitTaskTitle(source); got != "백그라운드 요청" {
			t.Fatalf("autoSplitTaskTitle(%q) = %q, want fallback 백그라운드 요청", source, got)
		}
	}
	got := autoSplitTaskTitle("[Room:direct:bot-main]\n대화방 목록에서 완료된 방 숨기기 구현해줘")
	if got != "대화방 목록에서 완료된 방 숨기기 구현" {
		t.Fatalf("header lines must be skipped, got %q", got)
	}
}

func TestAutoSplitTaskTitleNeverBreaksRunes(t *testing.T) {
	long := strings.Repeat("가나다라마", 12) // 60 runes, one unbroken token
	got := autoSplitTaskTitle(long)
	if !utf8.ValidString(got) {
		t.Fatalf("auto-split title %q broke a multi-byte rune", got)
	}
	if n := utf8.RuneCountInString(got); n > maxAutoSplitTitleRunes {
		t.Fatalf("auto-split title %q has %d runes, want <= %d", got, n, maxAutoSplitTitleRunes)
	}
	if strings.ContainsRune(got, utf8.RuneError) {
		t.Fatalf("auto-split title %q contains a replacement rune", got)
	}

	// Word-boundary cap: many short words must be cut on a space, never mid-word.
	source := "서버 로그 분석해서 미응답 요청 원인 찾아서 보고서 작성해줘요"
	got = autoSplitTaskTitle(source)
	assertConciseAutoSplitTitle(t, got, source)
	if !strings.HasSuffix(got, "…") {
		t.Fatalf("auto-split title %q should be ellipsized when capped", got)
	}
}

func TestSplitAutoTaskSendsConciseTitle(t *testing.T) {
	broker := newAsyncMockBroker(t)
	broker.splitTaskID = 91
	hc := broker.newHubClient(t, "bot-main")
	disp := NewAsyncDispatcher(&funcTestHandler{}, AsyncReceptionConfig{
		Enabled:       true,
		AutoSplitTask: true,
		Hub:           hc,
	})

	source := "아, 그리고 대화 목록에서 업무 대화방은 완료된 것도 계속 보이는데 완료된 거는 사용자가 목록에 안나오게 할수 있는 방법을 제공해 줘."
	msg := hub.Message{
		ID:       711,
		FromID:   "human-ceo",
		FromRole: "human",
		FromKind: "human",
		RoomID:   "direct:bot-main",
		Text:     source,
	}
	taskID, roomID := disp.splitAutoTask(context.Background(), nil, msg, "direct:bot-main", "bot-main")
	if taskID != 91 || roomID != "task:91" {
		t.Fatalf("splitAutoTask = (%d, %q), want (91, \"task:91\")", taskID, roomID)
	}
	splits := broker.splitSnapshot()
	if len(splits) != 1 {
		t.Fatalf("expected 1 split request, got %d: %+v", len(splits), splits)
	}
	title := splits[0].Title
	assertConciseAutoSplitTitle(t, title, source)
	if strings.HasPrefix(title, "아,") || strings.HasPrefix(title, "그리고") {
		t.Fatalf("split task title %q must not copy the raw spoken lead-in", title)
	}
}
