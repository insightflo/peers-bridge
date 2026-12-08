package connect

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func r2HubClient(server, stateDir string) *hub.Client {
	return hub.New(config.Config{BrokerURL: server, BrokerAuth: "tok", Name: "tester", StateDir: stateDir})
}

func TestR2GrokOwnerRouteFallbackSuppressionAndDedup(t *testing.T) {
	var mu sync.Mutex
	var sends []map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/send-message":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			mu.Lock()
			sends = append(sends, m)
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true,"id":99}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	newAgent := func(calls *int32) (*GrokBotAgent, *hub.Client) {
		hc := r2HubClient(ts.URL, t.TempDir())
		if err := hc.SavePeerID("grok-self"); err != nil {
			t.Fatal(err)
		}
		ag := NewGrokBotAgent(hc, nil, "GrokBot")
		ag.SendPrompt = func(ctx context.Context, prompt string) (string, error) {
			atomic.AddInt32(calls, 1)
			return "owner reply", nil
		}
		return ag, hc
	}

	var calls int32
	ag, _ := newAgent(&calls)
	ag.rememberHumanRoute(hub.Message{FromID: "human", FromKind: "human", RoomID: "room-human", Text: "hi"})
	err := ag.HandleMessages(context.Background(), []hub.Message{{ID: 10, FromID: "sender-bot", FromKind: "openbot", RoomID: "peer:sender-bot", Text: "status update"}})
	if err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	if len(sends) != 1 || sends[0]["to_id"] != "human" || sends[0]["room_id"] != "room-human" {
		t.Fatalf("remembered owner route sends=%v", sends)
	}
	if _, exists := sends[0]["reply_to_id"]; exists {
		t.Fatalf("bot owner forward must not thread back into peer loop: %v", sends[0])
	}
	mu.Unlock()

	calls, sends = 0, nil
	ag, _ = newAgent(&calls)
	err = ag.HandleMessages(context.Background(), []hub.Message{{ID: 11, FromID: "sender-bot", FromKind: "openbot", RoomID: "peer:sender-bot", Text: "fallback status update"}})
	if err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	if len(sends) != 1 || sends[0]["to_id"] != "human" || sends[0]["room_id"] != "direct:grok-self" {
		t.Fatalf("fallback owner route sends=%v", sends)
	}
	mu.Unlock()

	calls, sends = 0, nil
	ag, _ = newAgent(&calls)
	err = ag.HandleMessages(context.Background(), []hub.Message{{ID: 12, FromID: "sender-bot", FromKind: "openbot", RoomID: "peer:sender-bot", Text: "⚠️ quota exceeded: usage limit will reset soon"}})
	if err != nil {
		t.Fatal(err)
	}
	if atomic.LoadInt32(&calls) != 0 {
		t.Fatal("incoming bot alert reached Grok instead of being suppressed")
	}
	mu.Lock()
	if len(sends) != 0 {
		t.Fatalf("suppressed alert produced sends=%v", sends)
	}
	mu.Unlock()

	if NormalizeBotText("  Hello\n\tWORLD  ") != "hello world" {
		t.Fatalf("normalized text=%q", NormalizeBotText("  Hello\n\tWORLD  "))
	}
	key := BotAntiLoopKey("bot1", "Hello\nWORLD")
	if !AntiLoopAllow(key, 180*time.Second) {
		t.Fatal("first normalized bot text should be allowed")
	}
	if AntiLoopAllow(BotAntiLoopKey("bot1", "hello world"), 180*time.Second) {
		t.Fatal("same normalized text from same bot should dedup for 180s")
	}
	if !AntiLoopAllow(BotAntiLoopKey("bot2", "hello world"), 180*time.Second) {
		t.Fatal("dedup key must include sender bot")
	}
}

func TestR2GrokRowsStrictlyAfterSnapshotAndTables(t *testing.T) {
	before := []grokRow{{Key: "row:idx:0", HTML: "<p>old</p>", Text: "old", Idx: 0}}
	rows := append(append([]grokRow(nil), before...), grokRow{Key: "row:idx:1", HTML: `<div>new<table><tr><th>A</th></tr><tr><td>1</td></tr></table></div>`, Text: "new", Idx: 1})
	newRows := filterNewGrokRows(rows, grokKeySet(before))
	if len(newRows) != 1 || newRows[0].Key != "row:idx:1" {
		t.Fatalf("new rows=%+v", newRows)
	}
	md := grokRowsToMarkdown(newRows)
	if !strings.Contains(md, "| A |") || !strings.Contains(md, "| --- |") || !strings.Contains(md, "| 1 |") {
		t.Fatalf("table was not converted to GFM markdown: %q", md)
	}
	if strings.Contains(md, "old") {
		t.Fatalf("pre-snapshot assistant row leaked into reply: %q", md)
	}
}

func TestR2CLIAutoDetectionPriority(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"pi", "agy", "claude"} {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte("#!/bin/sh\nexit 0\n"), 0755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir)
	got, err := ResolveCLITool("auto")
	if err != nil || got != "claude" {
		t.Fatalf("auto resolved %q err=%v, want claude priority", got, err)
	}
	_ = os.Remove(filepath.Join(dir, "claude"))
	got, err = ResolveCLITool("auto")
	if err != nil || got != "agy" {
		t.Fatalf("auto resolved %q err=%v, want agy before pi", got, err)
	}
	inv, err := BuildCLIInvocation("auto", "prompt", dir, "", "", "", false, "", filepath.Join(dir, "session.jsonl"))
	if err != nil || len(inv.Argv) == 0 || inv.Argv[0] != "agy" {
		t.Fatalf("auto invocation=%+v err=%v", inv, err)
	}
}

func TestR2SessionFileHashAndComposePrompt(t *testing.T) {
	a := &CLIAgent{Alias: "bot", State: NewStateStore(t.TempDir())}
	// These two room IDs intentionally have the same byte length; the old
	// len(room)-based filename made them collide.
	r1 := "room:aaaa"
	r2 := "room:bbbb"
	f1, f2 := a.sessionFile(r1), a.sessionFile(r2)
	if f1 == f2 {
		t.Fatalf("same-length rooms collided: %q", f1)
	}
	prompt := a.composePrompt(hub.Message{Text: "new question", ReplyToText: "quoted", LocalFiles: []string{filepath.Join(t.TempDir(), "a.txt")}})
	if !strings.Contains(prompt, "[replying to] quoted") || !strings.Contains(prompt, "new question") {
		t.Fatalf("prompt missing reply context: %q", prompt)
	}
	long := strings.Repeat("한", 20)
	if got := truncate(long, 7); len([]rune(got)) != 7 || !utf8.ValidString(got) {
		t.Fatalf("rune truncation invalid: %q", got)
	}
}

func TestR2CLIEnvironmentScrubbing(t *testing.T) {
	t.Setenv("CLAUDE_PEERS_BROKER_AUTH", "broker-secret")
	t.Setenv("CLAUDE_PEERS_HUB_TOKEN", "hub-secret")
	a := &CLIAgent{}
	inv := CliInvocation{Argv: []string{"/bin/sh", "-c", "env"}, Cwd: t.TempDir(), Env: map[string]string{}, StdinDevNull: true}
	code, stdout, _, _ := a.runCLI(context.Background(), inv)
	if code != 0 {
		t.Fatalf("env command exit=%d", code)
	}
	if strings.Contains(stdout, "broker-secret") || strings.Contains(stdout, "hub-secret") || strings.Contains(stdout, "CLAUDE_PEERS_HUB_TOKEN=") {
		t.Fatalf("secret hub env leaked into child env: %q", stdout)
	}
}

func TestR2InterruptPendingAndKillTimerCancel(t *testing.T) {
	d := NewDaemon(nil, nil)
	var killed int32
	d.RegisterProcess(123, func() error { return nil }, func() error { atomic.AddInt32(&killed, 1); return nil })
	d.Interrupt("test")
	if !d.ConsumeInterruptPending() {
		t.Fatal("interrupt with active subprocess was not recorded as pending")
	}
	d.mu.Lock()
	entry := d.processes[123]
	d.mu.Unlock()
	if entry == nil {
		t.Fatal("process entry missing")
	}
	d.UnregisterProcess(123)
	entry.mu.Lock()
	cancelled := entry.timer == nil && !entry.interrupted
	entry.mu.Unlock()
	if !cancelled {
		t.Fatal("early process exit did not cancel delayed kill timer")
	}
	time.Sleep(30 * time.Millisecond)
	if atomic.LoadInt32(&killed) != 0 {
		t.Fatal("cancelled timer still killed process")
	}
}

func TestR2DaemonWakeChannel(t *testing.T) {
	d := NewDaemon(nil, nil)
	d.handleEvent(hub.Event{Name: "wake", Data: `{"type":"message"}`}, "p")
	select {
	case <-d.wakeCh:
	case <-time.After(100 * time.Millisecond):
		t.Fatal("non-interrupt wake event did not wake poll loop")
	}
	d.handleEvent(hub.Event{Name: "wake", Data: `{"type":"interrupt","peer_id":"p","seq":9}`}, "p")
	select {
	case <-d.wakeCh:
		t.Fatal("interrupt wake incorrectly queued normal wake")
	case <-time.After(20 * time.Millisecond):
	}
}

type blockingTurnHandler struct {
	started chan struct{}
	release chan struct{}
	once    sync.Once
}

func (h *blockingTurnHandler) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	h.once.Do(func() { close(h.started) })
	select {
	case <-h.release:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}
func (h *blockingTurnHandler) Interrupt(string) {}

func TestR2DaemonHeartbeatNotStarvedByLongTurn(t *testing.T) {
	var heartbeats, polls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"me"}`)
		case "/heartbeat":
			atomic.AddInt32(&heartbeats, 1)
			fmt.Fprint(w, `{"ok":true}`)
		case "/poll-messages":
			if atomic.AddInt32(&polls, 1) == 1 {
				fmt.Fprint(w, `{"messages":[{"id":1,"from_id":"human","text":"slow turn"}]}`)
			} else {
				fmt.Fprint(w, `{"messages":[]}`)
			}
		case "/mark-message-delivered", "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	hc := r2HubClient(ts.URL, t.TempDir())
	handler := &blockingTurnHandler{started: make(chan struct{}), release: make(chan struct{})}
	d := NewDaemon(hc, handler)
	d.PollInterval = 30 * time.Millisecond
	d.HeartbeatInterval = 30 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- d.Run(ctx) }()
	select {
	case <-handler.started:
	case <-time.After(2 * time.Second):
		t.Fatal("long turn did not start")
	}
	time.Sleep(120 * time.Millisecond)
	if got := atomic.LoadInt32(&heartbeats); got < 2 {
		t.Fatalf("heartbeats starved during long turn: got %d", got)
	}
	close(handler.release)
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("daemon did not stop")
	}
}

func TestR2OpenBotDeliveryAndIdleActivity(t *testing.T) {
	var activities []string
	var deliveryChecks int32
	var mu sync.Mutex
	hubTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"child"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/activity":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			mu.Lock()
			activities = append(activities, fmt.Sprint(m["activity"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/send-message":
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer hubTS.Close()
	openTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/agents" {
			fmt.Fprint(w, `[{"id":"agent-a","name":"Alpha"}]`)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/messages") {
			fmt.Fprint(w, `{"deliveries":[{"id":"d1","recipientAgentId":"agent-a"}]}`)
			return
		}
		if strings.Contains(r.URL.Path, "/deliveries/") {
			atomic.AddInt32(&deliveryChecks, 1)
			fmt.Fprint(w, `{"status":"completed"}`)
			return
		}
		w.WriteHeader(404)
	}))
	defer openTS.Close()
	hc := r2HubClient(hubTS.URL, t.TempDir())
	oc := NewOpenBotClient("", "", t.TempDir(), "api")
	oc.APIURL = openTS.URL
	ag := &OpenBotAgent{Hub: hc, Client: oc, AgentRef: "Alpha", DeliveryTimeout: 2 * time.Second}
	err := ag.HandleMessages(context.Background(), []hub.Message{{ID: 1, FromID: "human", RoomID: "room", Text: "run"}})
	if err != nil {
		t.Fatal(err)
	}
	if atomic.LoadInt32(&deliveryChecks) == 0 {
		t.Fatal("DeliveryStatus was not wired")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(activities) == 0 || activities[len(activities)-1] != "idle" {
		t.Fatalf("activity did not reset to idle: %v", activities)
	}
}

type fakeHcRunner struct {
	terminal HcTerminal
	before   string
	after    string
	reads    int32
	sent     string
}

func (f *fakeHcRunner) Find(context.Context, string) (HcTerminal, error) { return f.terminal, nil }
func (f *fakeHcRunner) Read(_ context.Context, _ string, _ int) (string, error) {
	if atomic.AddInt32(&f.reads, 1) == 1 {
		return f.before, nil
	}
	return f.after, nil
}
func (f *fakeHcRunner) Send(_ context.Context, _ string, prompt string) error {
	f.sent = prompt
	return nil
}

func TestR2HerdrWaitsForIdleStableOutputAndStripsDuplicate(t *testing.T) {
	var sentText string
	hubTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"herdr"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/send-message":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			sentText, _ = m["text"].(string)
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer hubTS.Close()
	runner := &fakeHcRunner{terminal: HcTerminal{Address: "t1", Status: "idle", State: "live"}, before: "prompt>", after: "prompt>\nold reply\nnew answer"}
	ag := &HerdrAgent{Hub: r2HubClient(hubTS.URL, t.TempDir()), Runner: runner, Terminal: "t1", ReplyWait: 4 * time.Second}
	ag.rememberReply("old reply")
	err := ag.HandleMessages(context.Background(), []hub.Message{{ID: 1, FromID: "human", RoomID: "room", Text: "continue"}})
	if err != nil {
		t.Fatal(err)
	}
	if sentText != "new answer" {
		t.Fatalf("already-sent prefix was not stripped, got %q", sentText)
	}
	if atomic.LoadInt32(&runner.reads) < 3 {
		t.Fatalf("did not wait for stable repeated output, reads=%d", runner.reads)
	}
}

func TestR2StripAlreadySentReplyReflowAndTail(t *testing.T) {
	sent := strings.Repeat("prefix words ", 8) + "tail anchor final"
	reply := "tail anchor final\n genuinely new"
	if got := StripAlreadySentReply(reply, sent); got != "genuinely new" {
		t.Fatalf("tail anchor strip=%q", got)
	}
	if got := StripAlreadySentReply("hello   world\nnew", "hello world"); got != "new" {
		t.Fatalf("reflow strip=%q", got)
	}
	if got := StripAlreadySentReply("same   text", "same text"); got != "" {
		t.Fatalf("duplicate strip=%q", got)
	}
}

func TestR2HostConfigParsing(t *testing.T) {
	dir := t.TempDir()
	openPath := filepath.Join(dir, "openbot.json")
	if err := os.WriteFile(openPath, []byte(`{"host_name":"OpenHost","agents":["alpha",{"alias":"beta","agent":"agent-b"}]}`), 0600); err != nil {
		t.Fatal(err)
	}
	oc, err := LoadOpenBotHostConfig(openPath)
	if err != nil || len(oc.Agents) != 2 || oc.Agents[1].Agent != "agent-b" || oc.HostName != "OpenHost" {
		t.Fatalf("openbot config=%+v err=%v", oc, err)
	}
	herdrPath := filepath.Join(dir, "herdr.json")
	if err := os.WriteFile(herdrPath, []byte(`{"host_name":"HerdrHost","sessions":[{"alias":"one","terminal":"term-1"}]}`), 0600); err != nil {
		t.Fatal(err)
	}
	hcfg, err := LoadHerdrHostConfig(herdrPath)
	if err != nil || len(hcfg.Sessions) != 1 || hcfg.Sessions[0].Terminal != "term-1" {
		t.Fatalf("herdr config=%+v err=%v", hcfg, err)
	}
}

func TestR2CLIHostHeartbeatHandlesReregisterAndUpdate(t *testing.T) {
	var mu sync.Mutex
	registeredKinds := []string{}
	hostIDs := map[string]bool{}
	var hostHeartbeats int
	var regSeq int
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			mu.Lock()
			regSeq++
			id := fmt.Sprintf("id%d", regSeq)
			kind, _ := m["kind"].(string)
			registeredKinds = append(registeredKinds, kind)
			if kind == "openbot-host" {
				hostIDs[id] = true
				if pid, ok := m["pid"].(float64); !ok || pid != 0 {
					t.Errorf("openbot-host pid=%v, want 0", m["pid"])
				}
			}
			mu.Unlock()
			fmt.Fprintf(w, `{"id":%q}`, id)
		case "/heartbeat":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			id, _ := m["id"].(string)
			mu.Lock()
			isHost := hostIDs[id]
			if isHost {
				hostHeartbeats++
			}
			hbn := hostHeartbeats
			mu.Unlock()
			if isHost && hbn == 1 {
				fmt.Fprint(w, `{"ok":true,"reregister":true}`)
				return
			}
			if isHost && hbn == 2 {
				fmt.Fprint(w, `{"ok":true,"update_requested":true}`)
				return
			}
			fmt.Fprint(w, `{"ok":true}`)
		case "/poll-messages":
			fmt.Fprint(w, `{"messages":[]}`)
		case "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "host.json")
	if err := os.WriteFile(cfgPath, []byte(`{"host_name":"TestHost","bots":[{"alias":"bot-one","cli":"claude"}]}`), 0600); err != nil {
		t.Fatal(err)
	}
	base := r2HubClient(ts.URL, dir)
	updated := make(chan struct{})
	var updateOnce sync.Once
	hooks := HostHooks{UpdateRequestWithClient: func(h *hub.Client) {
		if h == nil || h.PeerID() == "" {
			t.Errorf("update hook did not receive registered host client")
		}
		updateOnce.Do(func() { close(updated) })
	}}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- RunCLIHostWithHooks(ctx, base, cfgPath, dir, false, time.Second, 30*time.Millisecond, 20*time.Millisecond, hooks)
	}()
	select {
	case <-updated:
	case <-time.After(3 * time.Second):
		t.Fatal("host update_requested heartbeat did not invoke update hook")
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("host run err=%v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("host run did not stop")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(registeredKinds) < 3 {
		t.Fatalf("expected host re-register plus child registration, kinds=%v", registeredKinds)
	}
}
