package connect

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

type herdrSnapshotCall struct {
	cli string
	cwd string
	cid string
}

type waitFlushTracker struct {
	mu         sync.Mutex
	polls      int
	finalAfter int
	finalReply string
	snapshots  []herdrSnapshotCall
}

func (f *waitFlushTracker) SnapshotCursor(cliHint, cwd, conversationID string) any {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.snapshots = append(f.snapshots, herdrSnapshotCall{cli: cliHint, cwd: cwd, cid: conversationID})
	return "cursor"
}

func (f *waitFlushTracker) Poll(_ any, _ string) HerdrTranscriptState {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.polls++
	if f.finalAfter > 0 && f.polls >= f.finalAfter {
		return HerdrTranscriptState{Found: true, FinalReply: f.finalReply, NextCursor: "cursor-final"}
	}
	return HerdrTranscriptState{Found: true, NextCursor: "cursor"}
}

func (f *waitFlushTracker) AdvanceCursor(_ any, st HerdrTranscriptState) any {
	if st.NextCursor != nil {
		return st.NextCursor
	}
	return "cursor"
}

type earlyWaitRunner struct {
	mu        sync.Mutex
	terminal  HcTerminal
	readText  string
	waitDelay time.Duration
	waitErr   error
}

func (r *earlyWaitRunner) Find(context.Context, string) (HcTerminal, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.terminal, nil
}

func (r *earlyWaitRunner) Read(context.Context, string, int) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.readText, nil
}

func (r *earlyWaitRunner) Send(context.Context, string, string) error {
	return nil
}

func (r *earlyWaitRunner) Wait(ctx context.Context, _ string, _ time.Duration) error {
	if r.waitDelay <= 0 {
		return r.waitErr
	}
	timer := time.NewTimer(r.waitDelay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return r.waitErr
	}
}

func newHerdrWaitTestHub(t *testing.T) *hub.Client {
	t.Helper()
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/register" {
			fmt.Fprint(w, `{"id":"p-test"}`)
			return
		}
		fmt.Fprint(w, `{"ok":true}`)
	}))
	t.Cleanup(ts.Close)
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "wait-test", StateDir: t.TempDir()})
	if err := hc.SavePeerID("p-test"); err != nil {
		t.Fatal(err)
	}
	return hc
}

func TestHerdrSnapshotCursorPrefersLiveTerminalCWD(t *testing.T) {
	tests := []struct {
		name       string
		liveCWD    string
		configured string
		want       string
	}{
		{name: "live terminal wins", liveCWD: "/live/peers_bridge", configured: "/stale/dgate", want: "/live/peers_bridge"},
		{name: "configured fallback", liveCWD: "", configured: "/stale/dgate", want: "/stale/dgate"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			hc := newHerdrWaitTestHub(t)
			runner := &earlyWaitRunner{
				terminal:  HcTerminal{Address: "t-live", Status: "idle", State: "live", Cwd: tc.liveCWD, Agent: "agy"},
				waitDelay: 50 * time.Millisecond,
			}
			tracker := &waitFlushTracker{finalAfter: 1, finalReply: "done"}
			ag := &HerdrAgent{
				Hub:               hc,
				Runner:            runner,
				Terminal:          "t-live",
				Alias:             "Alpha",
				CLI:               "agy",
				Cwd:               tc.configured,
				BusyPolicy:        "queue",
				ReplyWait:         300 * time.Millisecond,
				ReplyPollInterval: 5 * time.Millisecond,
				Transcripts:       tracker,
				ScreenActivityFn:  func(string) bool { return false },
				LiveStatusFn:      func(string) string { return "" },
			}
			if err := ag.HandleMessages(context.Background(), []hub.Message{{ID: 1, FromID: "human", FromRole: "human", RoomID: "r1", Text: "ping"}}); err != nil {
				t.Fatal(err)
			}
			tracker.mu.Lock()
			defer tracker.mu.Unlock()
			if len(tracker.snapshots) != 1 {
				t.Fatalf("SnapshotCursor calls = %d, want 1", len(tracker.snapshots))
			}
			if tracker.snapshots[0].cwd != tc.want {
				t.Fatalf("SnapshotCursor cwd = %q, want %q", tracker.snapshots[0].cwd, tc.want)
			}
		})
	}
}

func TestWaitForLiveReplyCleanWaitCatchesLateTranscriptFlush(t *testing.T) {
	runner := &earlyWaitRunner{
		terminal:  HcTerminal{Address: "t-live", Status: "idle", State: "live"},
		waitDelay: 5 * time.Millisecond,
	}
	tracker := &waitFlushTracker{finalAfter: 2, finalReply: "flushed final reply"}
	ag := &HerdrAgent{
		Runner:            runner,
		ReplyWait:         500 * time.Millisecond,
		ReplyPollInterval: 10 * time.Millisecond,
		Transcripts:       tracker,
		ScreenActivityFn:  func(string) bool { return false },
		LiveStatusFn:      func(string) string { return "" },
	}

	out, err := ag.waitForLiveReply(context.Background(), "t-live", "", "prompt", "marker", 0, "cursor")
	if err != nil {
		t.Fatal(err)
	}
	if out.reply != "flushed final reply" {
		t.Fatalf("reply = %q, want flushed final reply (outcome %+v)", out.reply, out)
	}
	if out.timedOut {
		t.Fatalf("clean early hc wait must not time out while time remains: %+v", out)
	}
}

func TestWaitForLiveReplyCleanEarlyWaitWithoutReplyIsNotFalseTimeout(t *testing.T) {
	runner := &earlyWaitRunner{
		terminal:  HcTerminal{Address: "t-live", Status: "idle", State: "live"},
		waitDelay: time.Millisecond,
	}
	tracker := &waitFlushTracker{}
	ag := &HerdrAgent{
		Runner:            runner,
		ReplyWait:         2 * time.Second,
		ReplyPollInterval: 10 * time.Millisecond,
		Transcripts:       tracker,
		ScreenActivityFn:  func(string) bool { return false },
		LiveStatusFn:      func(string) string { return "" },
	}

	start := time.Now()
	out, err := ag.waitForLiveReply(context.Background(), "t-live", "", "prompt", "marker", 0, "cursor")
	if err != nil {
		t.Fatal(err)
	}
	if out.timedOut {
		t.Fatalf("clean early hc wait with no reply must not report timeout before deadline: %+v", out)
	}
	if out.reply != "" {
		t.Fatalf("unexpected reply: %q", out.reply)
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("idle post-wait settle window was not bounded: elapsed=%s outcome=%+v", elapsed, out)
	}
}
