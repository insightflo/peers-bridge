package connect

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestHerdrStateStorePythonSchemaLegacyAndIsolation(t *testing.T) {
	dir := t.TempDir()
	// Seed a Python herdr_bridge.py state.json containing both object entries and a legacy string entry.
	initial := `{
  "sessions": {
    "__host__:Herdr-Mac": {
      "peer_id": "zc5pq1ot",
      "terminal": "host",
      "updated_at": "2026-04-01T00:00:00+00:00"
    },
    "Agy-Main": {
      "peer_id": "uoo2sp7p",
      "terminal": "t155",
      "updated_at": "2026-04-01T00:00:00+00:00"
    },
    "Legacy-Peer": "brjgrcv7"
  },
  "updated_at": "2026-04-01T00:00:00+00:00"
}
`
	stateFile := filepath.Join(dir, "state.json")
	if err := os.WriteFile(stateFile, []byte(initial), 0600); err != nil {
		t.Fatal(err)
	}

	store := NewHerdrStateStore(dir)
	if got := store.GetHostPeerID("Herdr-Mac"); got != "zc5pq1ot" {
		t.Fatalf("host peer_id = %q, want zc5pq1ot", got)
	}
	if got := store.GetPeerID("Agy-Main"); got != "uoo2sp7p" {
		t.Fatalf("Agy-Main peer_id = %q, want uoo2sp7p", got)
	}
	if got := store.GetPeerID("Legacy-Peer"); got != "brjgrcv7" {
		t.Fatalf("Legacy-Peer peer_id = %q, want brjgrcv7", got)
	}

	// Verify atomic save writes 0600 permissions and preserves Python schema.
	if err := store.SetPeerID("Agy-Sub", "brjgrcv7", "t4kw"); err != nil {
		t.Fatal(err)
	}
	st, err := os.Stat(stateFile)
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" && st.Mode().Perm() != 0600 {
		t.Fatalf("state.json mode = %o, want 0600", st.Mode().Perm())
	}

	// Verify hub.Client.SavePeerID on isolated host/children subdirs NEVER clobbers <dir>/state.json.
	hostClient := hub.New(config.Config{BrokerURL: "http://127.0.0.1:1", Name: "Herdr-Mac", StateDir: filepath.Join(dir, "host")})
	childClient := hub.New(config.Config{BrokerURL: "http://127.0.0.1:1", Name: "Agy-Main", StateDir: filepath.Join(dir, "children", "t155")})
	if err := hostClient.SavePeerID("zc5pq1ot"); err != nil {
		t.Fatal(err)
	}
	if err := childClient.SavePeerID("uoo2sp7p"); err != nil {
		t.Fatal(err)
	}

	reloaded := NewHerdrStateStore(dir)
	if reloaded.GetHostPeerID("Herdr-Mac") != "zc5pq1ot" ||
		reloaded.GetPeerID("Agy-Main") != "uoo2sp7p" ||
		reloaded.GetPeerID("Agy-Sub") != "brjgrcv7" {
		t.Fatalf("state.json clobbered: %+v", reloaded.Snapshot())
	}
	b, err := os.ReadFile(stateFile)
	if err != nil {
		t.Fatal(err)
	}
	var raw map[string]any
	if err := json.Unmarshal(b, &raw); err != nil {
		t.Fatal(err)
	}
	if _, hasFlatPeerID := raw["peer_id"]; hasFlatPeerID {
		t.Fatalf("hub.Client flat peer_id leaked into herdr-state/state.json: %s", string(b))
	}
}

func TestDaemonOptInSkipRegisterAndSkipUnregister(t *testing.T) {
	t.Run("skip register when heartbeat ok and skip unregister on exit", func(t *testing.T) {
		var regCount, hbCount, unregCount int32
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/register":
				atomic.AddInt32(&regCount, 1)
				fmt.Fprint(w, `{"id":"new-id"}`)
			case "/heartbeat":
				atomic.AddInt32(&hbCount, 1)
				fmt.Fprint(w, `{"ok":true}`)
			case "/poll-messages":
				fmt.Fprint(w, `{"messages":[]}`)
			case "/unregister":
				atomic.AddInt32(&unregCount, 1)
				fmt.Fprint(w, `{"ok":true}`)
			default:
				fmt.Fprint(w, `{"ok":true}`)
			}
		}))
		defer ts.Close()

		hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "child", StateDir: t.TempDir()})
		if err := hc.SavePeerID("uoo2sp7p"); err != nil {
			t.Fatal(err)
		}
		d := NewDaemon(hc, nil)
		d.SkipRegisterIfOnline = true
		d.SkipUnregisterOnExit = true
		d.PollInterval = 50 * time.Millisecond
		d.HeartbeatInterval = 50 * time.Millisecond
		d.streamEventsFn = func(ctx context.Context, _ string, _ func(hub.Event)) error {
			<-ctx.Done()
			return ctx.Err()
		}

		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error, 1)
		go func() { done <- d.Run(ctx) }()
		time.Sleep(120 * time.Millisecond)
		cancel()
		if err := <-done; err != nil {
			t.Fatalf("daemon run err = %v", err)
		}
		if atomic.LoadInt32(&regCount) != 0 {
			t.Fatalf("expected 0 /register calls when heartbeat ok, got %d", regCount)
		}
		if atomic.LoadInt32(&hbCount) == 0 {
			t.Fatalf("expected >= 1 /heartbeat calls")
		}
		if atomic.LoadInt32(&unregCount) != 0 {
			t.Fatalf("expected 0 /unregister calls with SkipUnregisterOnExit=true, got %d", unregCount)
		}
		if hc.PeerID() != "uoo2sp7p" {
			t.Fatalf("peer id changed to %q, want uoo2sp7p", hc.PeerID())
		}
	})

	t.Run("fallback to register on reregister=true and default unregister=true", func(t *testing.T) {
		var regCount, unregCount int32
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/register":
				atomic.AddInt32(&regCount, 1)
				fmt.Fprint(w, `{"id":"fresh-id"}`)
			case "/heartbeat":
				var body map[string]any
				_ = json.NewDecoder(r.Body).Decode(&body)
				if body["id"] == "stale-id" {
					fmt.Fprint(w, `{"ok":true,"reregister":true}`)
					return
				}
				fmt.Fprint(w, `{"ok":true}`)
			case "/poll-messages":
				fmt.Fprint(w, `{"messages":[]}`)
			case "/unregister":
				atomic.AddInt32(&unregCount, 1)
				fmt.Fprint(w, `{"ok":true}`)
			default:
				fmt.Fprint(w, `{"ok":true}`)
			}
		}))
		defer ts.Close()

		hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "child", StateDir: t.TempDir()})
		if err := hc.SavePeerID("stale-id"); err != nil {
			t.Fatal(err)
		}
		d := NewDaemon(hc, nil)
		d.SkipRegisterIfOnline = true
		d.PollInterval = 50 * time.Millisecond
		d.HeartbeatInterval = 50 * time.Millisecond
		d.streamEventsFn = func(ctx context.Context, _ string, _ func(hub.Event)) error {
			<-ctx.Done()
			return ctx.Err()
		}

		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error, 1)
		go func() { done <- d.Run(ctx) }()
		time.Sleep(120 * time.Millisecond)
		cancel()
		if err := <-done; err != nil {
			t.Fatalf("daemon run err = %v", err)
		}
		if atomic.LoadInt32(&regCount) != 1 {
			t.Fatalf("expected fallback to /register once, got %d", regCount)
		}
		if atomic.LoadInt32(&unregCount) != 1 {
			t.Fatalf("expected default SkipUnregisterOnExit=false to call /unregister once, got %d", unregCount)
		}
	})
}

type fakeFullHcRunner struct {
	mu          sync.Mutex
	terminals   []HcTerminal
	readBefore  string
	readAfter   string
	reads       int
	sends       []string
	waitErr     error
	waitDelay   time.Duration
	waitCalled  int
	interrupted []string
	findErr     error
}

func (f *fakeFullHcRunner) List(context.Context) ([]HcTerminal, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.findErr != nil {
		return nil, f.findErr
	}
	return append([]HcTerminal(nil), f.terminals...), nil
}

func (f *fakeFullHcRunner) Find(_ context.Context, ref string) (HcTerminal, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.findErr != nil {
		return HcTerminal{}, f.findErr
	}
	if t, ok := findTerminalInSlice(f.terminals, ref); ok {
		return t, nil
	}
	return HcTerminal{}, errors.New("terminal not found")
}

func (f *fakeFullHcRunner) Read(_ context.Context, _ string, _ int) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.reads++
	if f.reads == 1 {
		return f.readBefore, nil
	}
	return f.readAfter, nil
}

func (f *fakeFullHcRunner) Send(_ context.Context, _ string, prompt string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sends = append(f.sends, prompt)
	return nil
}

func (f *fakeFullHcRunner) Interrupt(_ context.Context, terminal string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.interrupted = append(f.interrupted, terminal)
	return nil
}

func TestRunHerdrHostExactReclaimNoUnregisterAndStateIsolation(t *testing.T) {
	stateDir := t.TempDir()
	// Seed live Python herdr-state/state.json with exact Mac Herdr-Mac peer IDs.
	seed := `{
  "sessions": {
    "__host__:Herdr-Mac": {"peer_id": "zc5pq1ot", "terminal": "host", "updated_at": "2026-04-01T00:00:00Z"},
    "Alpha": {"peer_id": "uoo2sp7p", "terminal": "t155", "updated_at": "2026-04-01T00:00:00Z"},
    "Beta": {"peer_id": "brjgrcv7", "terminal": "t4kw", "updated_at": "2026-04-01T00:00:00Z"}
  },
  "updated_at": "2026-04-01T00:00:00Z"
}`
	if err := os.WriteFile(filepath.Join(stateDir, "state.json"), []byte(seed), 0600); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var registerCalls int
	var unregisterCalls int
	heartbeatsByID := map[string]int{}
	summariesByID := map[string][]string{}
	activitiesByID := map[string][]string{}

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			mu.Lock()
			registerCalls++
			mu.Unlock()
			fmt.Fprint(w, `{"id":"unexpected-new-id"}`)
		case "/unregister":
			mu.Lock()
			unregisterCalls++
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/list-peers":
			// Only Alpha is returned in ListPeers; Beta must be reclaimed from state.json!
			fmt.Fprint(w, `{"peers":[{"id":"uoo2sp7p","alias":"Alpha","kind":"openbot","host_id":"zc5pq1ot","agent_id":"t155"}]}`)
		case "/heartbeat":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			id, _ := body["id"].(string)
			mu.Lock()
			heartbeatsByID[id]++
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/set-summary":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			id, _ := body["id"].(string)
			sum, _ := body["summary"].(string)
			mu.Lock()
			summariesByID[id] = append(summariesByID[id], sum)
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/activity":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			id, _ := body["id"].(string)
			detail, _ := body["activity_detail"].(string)
			mu.Lock()
			activitiesByID[id] = append(activitiesByID[id], detail)
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/poll-messages":
			fmt.Fprint(w, `{"messages":[]}`)
		case "/events":
			w.Header().Set("Content-Type", "text/event-stream")
			flusher, _ := w.(http.Flusher)
			fmt.Fprint(w, ": ok\n\n")
			if flusher != nil {
				flusher.Flush()
			}
			<-r.Context().Done()
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	defer ts.Close()

	runner := &fakeFullHcRunner{
		terminals: []HcTerminal{
			{Address: "t155", Name: "Alpha", Status: "idle", State: "live"},
			{Address: "t155-sub", Name: "Worker1", Status: "working", State: "live", Parent: "t155"},
			{Address: "t4kw", Name: "Beta", Status: "idle", State: "closed"},
		},
	}

	cfg := &HerdrHostConfig{
		HostName: "Herdr-Mac",
		Sessions: []HerdrHostSessionConfig{
			{Alias: "Alpha", Terminal: "t155", Summary: "Main session", CLI: "agy"},
			{Alias: "Beta", Terminal: "t4kw", Summary: "Sub session", CLI: "agy"},
		},
	}

	base := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "Herdr-Mac", StateDir: stateDir})

	// Verify child Kind="openbot", Role="", exact AgentID via WireDaemon hook.
	var hookedChildren []*hub.Client
	hooks := HostHooks{
		WireDaemon: func(child *hub.Client, _ *Daemon) {
			mu.Lock()
			hookedChildren = append(hookedChildren, child)
			mu.Unlock()
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- RunHerdrHost(
			ctx, base, cfg, runner,
			2*time.Second, 50*time.Millisecond, 50*time.Millisecond,
			hooks,
			WithHerdrStatusSyncInterval(40*time.Millisecond),
		)
	}()

	time.Sleep(180 * time.Millisecond)
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("RunHerdrHost err = %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if registerCalls != 0 {
		t.Fatalf("expected 0 /register calls on exact reclaim, got %d", registerCalls)
	}
	if unregisterCalls != 0 {
		t.Fatalf("expected 0 /unregister calls on shutdown, got %d", unregisterCalls)
	}
	for _, wantID := range []string{"zc5pq1ot", "uoo2sp7p", "brjgrcv7"} {
		if heartbeatsByID[wantID] == 0 {
			t.Fatalf("expected heartbeat for reclaimed peer %s, got map=%v", wantID, heartbeatsByID)
		}
	}
	if len(hookedChildren) != 2 {
		t.Fatalf("hookedChildren = %d, want 2", len(hookedChildren))
	}
	for _, ch := range hookedChildren {
		if ch.Kind != "openbot" {
			t.Fatalf("child %s Kind = %q, want openbot", ch.Name, ch.Kind)
		}
		if ch.Role != "" {
			t.Fatalf("child %s Role = %q, want empty", ch.Name, ch.Role)
		}
		if ch.HostID != "zc5pq1ot" {
			t.Fatalf("child %s HostID = %q, want zc5pq1ot", ch.Name, ch.HostID)
		}
		if ch.Name == "Alpha" && ch.AgentID != "t155" {
			t.Fatalf("Alpha AgentID = %q, want t155", ch.AgentID)
		}
		if ch.Name == "Beta" && ch.AgentID != "t4kw" {
			t.Fatalf("Beta AgentID = %q, want t4kw", ch.AgentID)
		}
	}

	// Verify state.json isolation: root state.json still holds Python sessions schema; subdirs hold flat peer_ids.
	store := NewHerdrStateStore(stateDir)
	if store.GetHostPeerID("Herdr-Mac") != "zc5pq1ot" || store.GetPeerID("Alpha") != "uoo2sp7p" || store.GetPeerID("Beta") != "brjgrcv7" {
		t.Fatalf("herdr-state/state.json corrupted: %+v", store.Snapshot())
	}
	if _, err := os.Stat(filepath.Join(stateDir, "host", "state.json")); err != nil {
		t.Fatalf("host subdir state.json missing: %v", err)
	}
	if _, err := os.Stat(filepath.Join(stateDir, "children", "t155", "state.json")); err != nil {
		t.Fatalf("child t155 subdir state.json missing: %v", err)
	}
	// Verify periodic status sync noticed child worker under t155 and closed summary on t4kw.
	foundChildWorkerActivity := false
	for _, det := range activitiesByID["uoo2sp7p"] {
		if strings.Contains(det, "하위 워커 1개") && strings.Contains(det, "Worker1") {
			foundChildWorkerActivity = true
			break
		}
	}
	if !foundChildWorkerActivity {
		t.Fatalf("expected status sync child worker activity for t155, got %v", activitiesByID["uoo2sp7p"])
	}
	foundClosedSummary := false
	for _, s := range summariesByID["brjgrcv7"] {
		if strings.Contains(s, HerdrClosedSummarySuffix) {
			foundClosedSummary = true
			break
		}
	}
	if !foundClosedSummary {
		t.Fatalf("expected closed summary suffix for t4kw, got %v", summariesByID["brjgrcv7"])
	}
}

func TestAgyRunnerArgsResumeContinueANSIAndStdoutOnNonZero(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh test")
	}
	r := NewExecAgyRunner("agy", 5*time.Second)
	gotResume := r.BuildArgs("conv-123", "hello")
	wantResume := []string{"--resume", "conv-123", "-p", "hello", "--output-format", "text"}
	if strings.Join(gotResume, "\x00") != strings.Join(wantResume, "\x00") {
		t.Fatalf("resume args = %v, want %v", gotResume, wantResume)
	}
	gotCont := r.BuildArgs("", "hello")
	wantCont := []string{"--continue", "-p", "hello", "--output-format", "text"}
	if strings.Join(gotCont, "\x00") != strings.Join(wantCont, "\x00") {
		t.Fatalf("continue args = %v, want %v", gotCont, wantCont)
	}

	dir := t.TempDir()
	// Script that prints ANSI-colored stdout and exits non-zero (exit 1).
	bin := filepath.Join(dir, "fake-agy")
	script := "#!/bin/sh\nprintf '\\033[32mpartial answer\\033[0m\\r\\n'\nprintf 'stderr warning\\n' >&2\nexit 1\n"
	if err := os.WriteFile(bin, []byte(script), 0755); err != nil {
		t.Fatal(err)
	}
	runner := NewExecAgyRunner(bin, 5*time.Second)
	out, err := runner.RunResume(context.Background(), dir, "cid-1", "test")
	if err != nil {
		t.Fatalf("expected stdout-on-nonzero to succeed, got err=%v", err)
	}
	if out != "partial answer" {
		t.Fatalf("out = %q, want %q", out, "partial answer")
	}

	// Missing cwd should fail cleanly.
	if _, err := runner.RunResume(context.Background(), filepath.Join(dir, "no-such-dir"), "", "hi"); err == nil || !strings.Contains(err.Error(), "working directory not found") {
		t.Fatalf("expected missing cwd error, got %v", err)
	}

	// Non-zero exit with empty stdout should return error.
	binErr := filepath.Join(dir, "fake-agy-err")
	if err := os.WriteFile(binErr, []byte("#!/bin/sh\necho 'boom' >&2\nexit 2\n"), 0755); err != nil {
		t.Fatal(err)
	}
	runnerErr := NewExecAgyRunner(binErr, 5*time.Second)
	if _, err := runnerErr.RunResume(context.Background(), dir, "", "hi"); err == nil || !strings.Contains(err.Error(), "boom") {
		t.Fatalf("expected stderr error, got %v", err)
	}
}

type fakeAgyRunner struct {
	mu       sync.Mutex
	calls    int
	lastCwd  string
	lastCID  string
	lastText string
	reply    string
	err      error
}

func (f *fakeAgyRunner) RunResume(_ context.Context, cwd, cid, prompt string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	f.lastCwd = cwd
	f.lastCID = cid
	f.lastText = prompt
	return f.reply, f.err
}

func TestHerdrAgentClosedTerminalAgyFallbackAndSummaryUpdate(t *testing.T) {
	var mu sync.Mutex
	var sent []string
	var summaries []string
	var delivered []int64
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"uoo2sp7p"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/send-message":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			sent = append(sent, fmt.Sprint(body["text"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/set-summary":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			summaries = append(summaries, fmt.Sprint(body["summary"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/mark-message-delivered":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			if id, ok := body["id"].(float64); ok {
				mu.Lock()
				delivered = append(delivered, int64(id))
				mu.Unlock()
			}
			fmt.Fprint(w, `{"ok":true}`)
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	defer ts.Close()

	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "Alpha", StateDir: t.TempDir()})
	_ = hc.SavePeerID("uoo2sp7p")
	agy := &fakeAgyRunner{reply: "resumed answer"}
	runner := &fakeFullHcRunner{
		terminals: []HcTerminal{{Address: "t155", Name: "Alpha", Status: "idle", State: "closed"}},
	}
	ag := &HerdrAgent{
		Hub:            hc,
		Runner:         runner,
		Terminal:       "t155",
		Alias:          "Alpha",
		CLI:            "agy",
		Cwd:            "/tmp/work",
		ConversationID: "conv-xyz",
		Summary:        "Main",
		AgyRunner:      agy,
	}

	msg := hub.Message{ID: 42, FromID: "human", FromAlias: "CEO", RoomID: "room-1", Text: "resume please"}
	if err := ag.HandleMessages(context.Background(), []hub.Message{msg}); err != nil {
		t.Fatal(err)
	}
	// Sending duplicate message ID must be ignored by in-memory deliveredIDs dedup.
	if err := ag.HandleMessages(context.Background(), []hub.Message{msg}); err != nil {
		t.Fatal(err)
	}

	agy.mu.Lock()
	if agy.calls != 1 || agy.lastCwd != "/tmp/work" || agy.lastCID != "conv-xyz" || !strings.Contains(agy.lastText, "[peers-bridge · CEO] resume please") {
		t.Fatalf("unexpected agy call: calls=%d cwd=%q cid=%q prompt=%q", agy.calls, agy.lastCwd, agy.lastCID, agy.lastText)
	}
	agy.mu.Unlock()

	mu.Lock()
	defer mu.Unlock()
	if len(sent) != 1 || sent[0] != "resumed answer" {
		t.Fatalf("sent = %v, want [resumed answer]", sent)
	}
	if len(delivered) != 1 || delivered[0] != 42 {
		t.Fatalf("delivered = %v, want [42]", delivered)
	}
	if len(summaries) == 0 || !strings.Contains(summaries[0], HerdrClosedSummarySuffix) {
		t.Fatalf("summaries = %v, want suffix %q", summaries, HerdrClosedSummarySuffix)
	}
}

func TestHcRunnerTimeoutMetadataAndInterruptFallback(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh test")
	}
	dir := t.TempDir()
	logFile := filepath.Join(dir, "hc.log")
	bin := filepath.Join(dir, "fake-hc")
	script := fmt.Sprintf(`#!/bin/sh
echo "$@" >> %q
case "$1" in
  ls)
    printf '[{"address":"t155","name":"Main","status":"idle","state":"live","cwd":"/repo","agent":"agy","parent":"root"}]'
    exit 0
    ;;
  read)
    sleep 2
    exit 0
    ;;
  interrupt)
    echo "interrupt unsupported" >&2
    exit 1
    ;;
  keys)
    exit 0
    ;;
  wait)
    exit 0
    ;;
esac
exit 0
`, logFile)
	if err := os.WriteFile(bin, []byte(script), 0755); err != nil {
		t.Fatal(err)
	}

	r := NewHcRunner(bin)
	r.CmdTimeout = 3 * time.Second

	terms, err := r.List(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(terms) != 1 || terms[0].Cwd != "/repo" || terms[0].Agent != "agy" || terms[0].Parent != "root" {
		t.Fatalf("parsed metadata = %+v", terms)
	}

	// Interrupt fails primary `hc interrupt`, falls back to `hc keys t155 esc`.
	if err := r.Interrupt(context.Background(), "t155"); err != nil {
		t.Fatalf("expected esc fallback to succeed, got %v", err)
	}
	logBytes, _ := os.ReadFile(logFile)
	logStr := string(logBytes)
	if !strings.Contains(logStr, "interrupt t155") || !strings.Contains(logStr, "keys t155 esc") {
		t.Fatalf("expected interrupt + keys esc fallback in log, got:\n%s", logStr)
	}

	// Read sleeps 2s, tight CmdTimeout must time out cleanly without deadlocking.
	r.CmdTimeout = 200 * time.Millisecond
	if _, err := r.Read(context.Background(), "t155", 50); err == nil || !strings.Contains(err.Error(), "timed out") {
		t.Fatalf("expected timeout error, got %v", err)
	}

	// Wire HerdrAgent.Interrupt to call HcInterrupter.
	fake := &fakeFullHcRunner{}
	ag := &HerdrAgent{Runner: fake, Terminal: "t155", Alias: "Alpha"}
	ag.Interrupt("hub")
	fake.mu.Lock()
	if len(fake.interrupted) != 1 || fake.interrupted[0] != "t155" {
		t.Fatalf("HerdrAgent.Interrupt did not invoke runner.Interrupt: %v", fake.interrupted)
	}
	fake.mu.Unlock()
}

func TestFormatHerdrPromptForcePrefixAndDefaultRefiner(t *testing.T) {
	forced, cleaned := StripForcePrefix("[예약] 내일 배포 확인")
	if !forced || cleaned != "내일 배포 확인" {
		t.Fatalf("StripForcePrefix([예약]) = (%v, %q)", forced, cleaned)
	}
	forced2, cleaned2 := StripForcePrefix("!! urgent")
	if !forced2 || cleaned2 != "urgent" {
		t.Fatalf("StripForcePrefix(!!) = (%v, %q)", forced2, cleaned2)
	}

	msg := hub.Message{
		ID:           7,
		FromID:       "human",
		FromAlias:    "CEO",
		FromRole:     "human",
		Text:         "보고서 확인해줘",
		ReplyToText:  "첫 줄\n둘째 줄",
		ReplyToAlias: "Alpha",
	}
	prompt, marker := FormatHerdrPrompt(msg, []string{"/tmp/att/7/report.pdf"})
	if marker != "[peers-bridge · CEO]" {
		t.Fatalf("marker = %q", marker)
	}
	for _, want := range []string{
		"[peers-bridge · CEO] 보고서 확인해줘",
		"(참고 인용 · Alpha: 첫 줄 둘째 줄)",
		"첨부파일:",
		"- /tmp/att/7/report.pdf (report.pdf)",
	} {
		if !strings.Contains(prompt, want) {
			t.Fatalf("prompt missing %q:\n%s", want, prompt)
		}
	}

	// Non-echoed marker falls back to ExtractHcReply (preserving R2 regression behavior).
	gotFallback := DefaultHerdrReplyRefiner("prompt>", "\x1b[32mprompt>\nold\nnew answer\x1b[0m", "[peers-bridge · CEO]")
	if gotFallback != "old\nnew answer" {
		t.Fatalf("non-echoed refiner = %q, want %q", gotFallback, "old\nnew answer")
	}
	// Echoed marker slices cleanly after the marker line.
	gotEchoed := DefaultHerdrReplyRefiner("before", "before\n[peers-bridge · CEO] hi\nactual reply", "[peers-bridge · CEO]")
	if gotEchoed != "actual reply" {
		t.Fatalf("echoed refiner = %q, want %q", gotEchoed, "actual reply")
	}

	// Recent reply dedup ring retains 10 entries with full-duplicate suppression.
	ringAgent := &HerdrAgent{}
	for i := 1; i <= 12; i++ {
		ringAgent.rememberReply(fmt.Sprintf("reply-%d", i))
	}
	snap := ringAgent.recentReplySnapshot()
	if len(snap) != 10 || snap[0] != "reply-3" || snap[9] != "reply-12" {
		t.Fatalf("recent reply ring = %v, want 10 entries [reply-3..reply-12]", snap)
	}
	if got := StripAlreadySentReply("reply-3", snap...); got != "" {
		t.Fatalf("expected full duplicate suppression for reply-3, got %q", got)
	}

	// LoadHerdrHostConfig parses cli, cwd, conversation_id, and agent alias.
	cfgPath := filepath.Join(t.TempDir(), "herdr-sessions.json")
	cfgJSON := `{"host_name":"Herdr-Mac","host_summary":"Mac","sessions":[{"alias":"Main","terminal":"t155","cli":"agy","cwd":"~/proj","conversation_id":"conv-1","summary":"Primary"},{"alias":"Alt","terminal":"t4kw","agent":"claude"}]}`
	if err := os.WriteFile(cfgPath, []byte(cfgJSON), 0600); err != nil {
		t.Fatal(err)
	}
	loaded, err := LoadHerdrHostConfig(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	if loaded.HostName != "Herdr-Mac" || len(loaded.Sessions) != 2 ||
		loaded.Sessions[0].CLI != "agy" || loaded.Sessions[0].Cwd != "~/proj" || loaded.Sessions[0].ConversationID != "conv-1" ||
		loaded.Sessions[1].CLI != "claude" {
		t.Fatalf("loaded config mismatch: %+v", loaded)
	}
}

func TestHerdrAttachmentStagingFromLocalFilesAndDownload(t *testing.T) {
	var dlCount int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/register":
			fmt.Fprint(w, `{"id":"p1"}`)
		case r.URL.Path == "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case r.URL.Path == "/attachments/att-1":
			atomic.AddInt32(&dlCount, 1)
			_, _ = w.Write([]byte("downloaded-bytes"))
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	defer ts.Close()

	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "Alpha", StateDir: t.TempDir()})
	stageRoot := t.TempDir()
	ag := &HerdrAgent{Hub: hc, AttachmentsDir: stageRoot}

	// 1) Pre-populated LocalFiles staged into <AttachmentsDir>/<msgID>/<sanitizedName>.
	srcDir := t.TempDir()
	srcFile := filepath.Join(srcDir, "spec.txt")
	if err := os.WriteFile(srcFile, []byte("hello-file"), 0600); err != nil {
		t.Fatal(err)
	}
	staged := ag.prepareAttachments(context.Background(), hub.Message{ID: 101, LocalFiles: []string{srcFile}})
	wantPath := filepath.Join(stageRoot, "101", "spec.txt")
	if len(staged) != 1 || staged[0] != wantPath {
		t.Fatalf("staged = %v, want [%s]", staged, wantPath)
	}
	data, err := os.ReadFile(wantPath)
	if err != nil || string(data) != "hello-file" {
		t.Fatalf("staged content = %q err=%v", string(data), err)
	}

	// 2) Fallback download via Hub.DownloadAttachments(ctx, m) value call when LocalFiles is empty.
	staged2 := ag.prepareAttachments(context.Background(), hub.Message{
		ID:          202,
		Attachments: []hub.Attachment{{ID: "att-1", Name: "../evil/doc.md", Size: int64(len("downloaded-bytes"))}},
	})
	wantPath2 := filepath.Join(stageRoot, "202", "doc.md")
	if len(staged2) != 1 || staged2[0] != wantPath2 {
		t.Fatalf("downloaded+staged = %v, want [%s]", staged2, wantPath2)
	}
	if atomic.LoadInt32(&dlCount) != 1 {
		t.Fatalf("download calls = %d, want 1", dlCount)
	}
	data2, err := os.ReadFile(wantPath2)
	if err != nil || string(data2) != "downloaded-bytes" {
		t.Fatalf("staged2 content = %q err=%v", string(data2), err)
	}
}

func TestHerdrBusyPolicyRejectQueueForceAndCoalesce(t *testing.T) {
	var mu sync.Mutex
	var sentMsgs []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"p1"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/send-message":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			sentMsgs = append(sentMsgs, fmt.Sprint(body["text"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	defer ts.Close()

	// 1) BusyPolicy="reject" blocks busy terminal unless forced.
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "Alpha", StateDir: t.TempDir()})
	runner := &fakeFullHcRunner{
		terminals:  []HcTerminal{{Address: "t1", Status: "working", State: "live"}},
		readBefore: "before",
		readAfter:  "before\nforced answer",
	}
	ag := &HerdrAgent{
		Hub:               hc,
		Runner:            runner,
		Terminal:          "t1",
		Alias:             "Alpha",
		BusyPolicy:        "reject",
		ReplyWait:         300 * time.Millisecond,
		ReplyPollInterval: 30 * time.Millisecond,
	}
	if err := ag.HandleMessages(context.Background(), []hub.Message{{ID: 1, FromID: "human", FromRole: "human", RoomID: "r1", Text: "normal"}}); err != nil {
		t.Fatal(err)
	}
	runner.mu.Lock()
	if len(runner.sends) != 0 {
		t.Fatalf("reject policy should not send to busy terminal, sends=%v", runner.sends)
	}
	runner.mu.Unlock()
	mu.Lock()
	if len(sentMsgs) != 1 || !strings.Contains(sentMsgs[0], "!!") {
		t.Fatalf("expected busy rejection reply, got %v", sentMsgs)
	}
	sentMsgs = nil
	mu.Unlock()

	// Force prefix [예약] bypasses reject policy; once terminal becomes idle reply returns.
	go func() {
		time.Sleep(60 * time.Millisecond)
		runner.mu.Lock()
		runner.terminals[0].Status = "idle"
		runner.mu.Unlock()
	}()
	if err := ag.HandleMessages(context.Background(), []hub.Message{{ID: 2, FromID: "human", FromRole: "human", RoomID: "r1", Text: "[예약] run now"}}); err != nil {
		t.Fatal(err)
	}
	runner.mu.Lock()
	if len(runner.sends) != 1 || !strings.Contains(runner.sends[0], "run now") || strings.Contains(runner.sends[0], "[예약]") {
		t.Fatalf("forced send = %v", runner.sends)
	}
	runner.mu.Unlock()

	// 2) BusyPolicy="queue" + QueueAck injects directly even when terminal is working,
	//    and coalesces concurrent follow-ups arriving while dispatchingLive.
	runner2 := &fakeFullHcRunner{
		terminals:  []HcTerminal{{Address: "t2", Status: "working", State: "live"}},
		readBefore: "before",
		readAfter:  "before\nqueue reply",
	}
	ag2 := &HerdrAgent{
		Hub:               hc,
		Runner:            runner2,
		Terminal:          "t2",
		Alias:             "Alpha",
		BusyPolicy:        "queue",
		QueueAck:          true,
		CoalesceSec:       0.08,
		ReplyWait:         600 * time.Millisecond,
		ReplyPollInterval: 30 * time.Millisecond,
	}

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		_ = ag2.HandleMessages(context.Background(), []hub.Message{{ID: 10, FromID: "human", FromRole: "human", RoomID: "r1", Text: "first"}})
	}()

	// Wait until first turn is dispatching live.
	deadline := time.Now().Add(500 * time.Millisecond)
	for !ag2.isDispatchingLive() && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if !ag2.isDispatchingLive() {
		t.Fatal("first turn did not enter dispatchingLive")
	}

	// Send two rapid follow-ups concurrently -> must coalesce into a single runner.Send!
	wg.Add(2)
	go func() {
		defer wg.Done()
		_ = ag2.HandleMessages(context.Background(), []hub.Message{{ID: 11, FromID: "human", FromRole: "human", RoomID: "r1", Text: "follow-a"}})
	}()
	time.Sleep(15 * time.Millisecond)
	go func() {
		defer wg.Done()
		_ = ag2.HandleMessages(context.Background(), []hub.Message{{ID: 12, FromID: "human", FromRole: "human", RoomID: "r1", Text: "follow-b"}})
	}()

	time.Sleep(140 * time.Millisecond)
	runner2.mu.Lock()
	runner2.terminals[0].Status = "idle"
	runner2.mu.Unlock()
	wg.Wait()

	runner2.mu.Lock()
	sendsCopy := append([]string(nil), runner2.sends...)
	runner2.mu.Unlock()
	if len(sendsCopy) != 2 {
		t.Fatalf("expected 2 total sends (first + coalesced follow-up), got %d: %v", len(sendsCopy), sendsCopy)
	}
	if !strings.Contains(sendsCopy[1], "follow-a") || !strings.Contains(sendsCopy[1], "follow-b") {
		t.Fatalf("coalesced send missing follow-up parts: %q", sendsCopy[1])
	}
}

type fakeTranscriptTracker struct {
	mu       sync.Mutex
	polls    int
	advanced int
}

func (f *fakeTranscriptTracker) SnapshotCursor(cliHint, cwd, conversationID string) any {
	return map[string]string{"cli": cliHint, "cwd": cwd, "cid": conversationID}
}

func (f *fakeTranscriptTracker) Poll(_ any, _ string) HerdrTranscriptState {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.polls++
	if f.polls == 1 {
		return HerdrTranscriptState{Found: true, IsWorking: true, LiveStatus: "Running go test"}
	}
	return HerdrTranscriptState{Found: true, IsWorking: false, FinalReply: "structured transcript reply", NextCursor: "cur-2"}
}

func (f *fakeTranscriptTracker) AdvanceCursor(_ any, st HerdrTranscriptState) any {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.advanced++
	return st.NextCursor
}

func TestHerdrTrackASeamTranscriptHooksAndTimeoutNotice(t *testing.T) {
	var mu sync.Mutex
	var sent []string
	var activities []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"p1"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/send-message":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			sent = append(sent, fmt.Sprint(body["text"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/activity":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			activities = append(activities, fmt.Sprint(body["activity_detail"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	defer ts.Close()

	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "Alpha", StateDir: t.TempDir()})
	_ = hc.SavePeerID("p1")
	tracker := &fakeTranscriptTracker{}
	runner := &fakeFullHcRunner{
		terminals:  []HcTerminal{{Address: "t1", Status: "working", State: "live", Cwd: "/repo", Agent: "agy"}},
		readBefore: "before",
		readAfter:  "before",
	}
	ag := &HerdrAgent{
		Hub:               hc,
		Runner:            runner,
		Terminal:          "t1",
		Alias:             "Alpha",
		BusyPolicy:        "queue",
		ReplyWait:         2 * time.Second,
		ReplyPollInterval: 20 * time.Millisecond,
		Transcripts:       tracker,
	}

	if err := ag.HandleMessages(context.Background(), []hub.Message{{ID: 1, FromID: "human", RoomID: "r1", Text: "check"}}); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	if len(sent) != 1 || sent[0] != "structured transcript reply" {
		t.Fatalf("sent = %v, want structured transcript reply", sent)
	}
	foundLiveStatus := false
	for _, a := range activities {
		if a == "Running go test" {
			foundLiveStatus = true
			break
		}
	}
	mu.Unlock()
	if !foundLiveStatus {
		t.Fatalf("expected transcript LiveStatus relayed to /activity, got %v", activities)
	}
	tracker.mu.Lock()
	if tracker.advanced != 1 {
		t.Fatalf("AdvanceCursor calls = %d, want 1", tracker.advanced)
	}
	tracker.mu.Unlock()

	// Timeout sends concise ⏳ notice instead of silent drop.
	agTimeout := &HerdrAgent{
		Hub:               hc,
		Runner:            runner,
		Terminal:          "t1",
		Alias:             "Alpha",
		BusyPolicy:        "queue",
		ReplyWait:         80 * time.Millisecond,
		ReplyPollInterval: 20 * time.Millisecond,
		ScreenActivityFn:  func(string) bool { return true },
		LiveStatusFn:      func(string) string { return "Compiling" },
	}
	if err := agTimeout.HandleMessages(context.Background(), []hub.Message{{ID: 2, FromID: "human", RoomID: "r1", Text: "slow"}}); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(sent) != 2 || !strings.Contains(sent[1], "⏳") || !strings.Contains(sent[1], "Compiling") {
		t.Fatalf("expected timeout ⏳ notice with live status, got %v", sent)
	}
}

func TestRunHerdrHostWakeWatchTriggersHostAndChildRecovery(t *testing.T) {
	stateDir := t.TempDir()
	seed := `{
  "sessions": {
    "__host__:Herdr-Mac": {"peer_id": "zc5pq1ot", "terminal": "host"},
    "Alpha": {"peer_id": "uoo2sp7p", "terminal": "t155"}
  }
}`
	if err := os.WriteFile(filepath.Join(stateDir, "state.json"), []byte(seed), 0600); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	hbCounts := map[string]int{}
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/heartbeat":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			id, _ := body["id"].(string)
			mu.Lock()
			hbCounts[id]++
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/list-peers":
			fmt.Fprint(w, `{"peers":[{"id":"uoo2sp7p","alias":"Alpha","kind":"openbot","host_id":"zc5pq1ot","agent_id":"t155"}]}`)
		case "/poll-messages":
			fmt.Fprint(w, `{"messages":[]}`)
		case "/events":
			w.Header().Set("Content-Type", "text/event-stream")
			flusher, _ := w.(http.Flusher)
			fmt.Fprint(w, ": ok\n\n")
			if flusher != nil {
				flusher.Flush()
			}
			<-r.Context().Done()
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	defer ts.Close()

	var clkMu sync.Mutex
	wall := time.Date(2026, 4, 1, 10, 0, 0, 0, time.UTC)
	mono := time.Duration(0)
	nowFn := func() time.Time {
		clkMu.Lock()
		defer clkMu.Unlock()
		return wall
	}
	monoFn := func() time.Duration {
		clkMu.Lock()
		defer clkMu.Unlock()
		return mono
	}

	wokeCh := make(chan time.Duration, 2)
	cfg := &HerdrHostConfig{
		HostName: "Herdr-Mac",
		Sessions: []HerdrHostSessionConfig{{Alias: "Alpha", Terminal: "t155"}},
	}
	base := hub.New(config.Config{BrokerURL: ts.URL, Name: "Herdr-Mac", StateDir: stateDir})
	runner := &fakeFullHcRunner{terminals: []HcTerminal{{Address: "t155", Status: "idle", State: "live"}}}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		// Use long normal intervals so ONLY WakeWatch triggers heartbeat after startup!
		done <- RunHerdrHost(
			ctx, base, cfg, runner,
			time.Second, 10*time.Second, 10*time.Second,
			HostHooks{},
			WithHerdrStatusSyncInterval(10*time.Second),
			WithHerdrWakeWatch(10*time.Millisecond, 15*time.Second, nowFn, monoFn, func(jump time.Duration) {
				select {
				case wokeCh <- jump:
				default:
				}
			}),
		)
	}()

	time.Sleep(80 * time.Millisecond)
	mu.Lock()
	hostBefore := hbCounts["zc5pq1ot"]
	childBefore := hbCounts["uoo2sp7p"]
	mu.Unlock()

	// Simulate 2 minutes of macOS sleep (wall clock advances 2m, monotonic advances 10ms).
	clkMu.Lock()
	wall = wall.Add(2 * time.Minute)
	mono += 10 * time.Millisecond
	clkMu.Unlock()

	select {
	case jump := <-wokeCh:
		if jump < time.Minute {
			t.Fatalf("unexpected wake jump %s", jump)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("WakeWatch did not trigger host wake")
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		hNow := hbCounts["zc5pq1ot"]
		cNow := hbCounts["uoo2sp7p"]
		mu.Unlock()
		if hNow > hostBefore && cNow > childBefore {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	cancel()
	if err := <-done; err != nil {
		t.Fatalf("RunHerdrHost err = %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if hbCounts["zc5pq1ot"] <= hostBefore {
		t.Fatalf("host did not heartbeat on wake: before=%d after=%d", hostBefore, hbCounts["zc5pq1ot"])
	}
	if hbCounts["uoo2sp7p"] <= childBefore {
		t.Fatalf("child did not heartbeat on wake: before=%d after=%d", childBefore, hbCounts["uoo2sp7p"])
	}
}

type scriptedHcRunner struct {
	mu         sync.Mutex
	terminals  []HcTerminal
	readBefore string
	readAfter  string
	reads      int
	onSend     func(prompt string)
}

func (s *scriptedHcRunner) Find(_ context.Context, ref string) (HcTerminal, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if t, ok := findTerminalInSlice(s.terminals, ref); ok {
		return t, nil
	}
	return HcTerminal{}, errors.New("terminal not found")
}

func (s *scriptedHcRunner) Read(_ context.Context, _ string, _ int) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.reads++
	if s.reads == 1 {
		return s.readBefore, nil
	}
	return s.readAfter, nil
}

func (s *scriptedHcRunner) Send(_ context.Context, _ string, prompt string) error {
	s.mu.Lock()
	fn := s.onSend
	s.mu.Unlock()
	if fn != nil {
		fn(prompt)
	}
	return nil
}

func appendJSONLLine(t *testing.T, path, line string) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatalf("open %s: %v", path, err)
	}
	defer f.Close()
	if _, err := f.WriteString(line + "\n"); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func TestHerdrTranscriptWiringEndToEndAndLocalUserGuard(t *testing.T) {
	homeDir := t.TempDir()
	t.Setenv("HOME", homeDir)

	// 1) WireHerdrTranscriptDefaults populates nil hooks and never overrides custom fakes.
	empty := &HerdrAgent{}
	WireHerdrTranscriptDefaults(empty)
	if empty.Transcripts == nil || empty.ReplyRefiner == nil || empty.ScreenActivityFn == nil || empty.LiveStatusFn == nil {
		t.Fatalf("WireHerdrTranscriptDefaults did not populate all nil defaults")
	}
	customTracker := &fakeTranscriptTracker{}
	customRefinerCalled := false
	custom := &HerdrAgent{
		Transcripts: customTracker,
		ReplyRefiner: func(before, after, marker string) string {
			customRefinerCalled = true
			return "custom"
		},
	}
	WireHerdrTranscriptDefaults(custom)
	if custom.Transcripts != customTracker {
		t.Fatalf("WireHerdrTranscriptDefaults overwrote custom Transcripts")
	}
	if got := custom.refineReply("a", "b", "m"); got != "custom" || !customRefinerCalled {
		t.Fatalf("WireHerdrTranscriptDefaults overwrote custom ReplyRefiner: got=%q called=%v", got, customRefinerCalled)
	}

	var mu sync.Mutex
	var sent []string
	var activities []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/send-message":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			sent = append(sent, fmt.Sprint(body["text"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/activity":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			activities = append(activities, fmt.Sprint(body["activity_detail"]))
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	defer ts.Close()

	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "Alpha", StateDir: t.TempDir()})
	_ = hc.SavePeerID("p-e2e")

	// 2) End-to-end agy transcript fixture + transcript_full.jsonl hydration + live update_steps status.
	logsDir := filepath.Join(homeDir, ".gemini", "antigravity-cli", "brain", "conv-e2e", ".system_generated", "logs")
	if err := os.MkdirAll(logsDir, 0700); err != nil {
		t.Fatal(err)
	}
	compactPath := filepath.Join(logsDir, "transcript.jsonl")
	fullPath := filepath.Join(logsDir, "transcript_full.jsonl")
	baseline := `{"type":"PLANNER_RESPONSE","step_index":0,"content":"earlier turn"}`
	appendJSONLLine(t, compactPath, baseline)
	appendJSONLLine(t, fullPath, baseline)

	var writerWG sync.WaitGroup
	runner := &scriptedHcRunner{
		terminals:  []HcTerminal{{Address: "t155", Status: "working", State: "live", Cwd: "/repo", Agent: "agy"}},
		readBefore: "❯ ",
		readAfter:  "❯ [peers-bridge · CEO] deploy?\nraw unrefined screen noise",
		onSend: func(prompt string) {
			writerWG.Add(1)
			go func() {
				defer writerWG.Done()
				userJSON, _ := json.Marshal(map[string]any{"type": "USER_INPUT", "content": prompt})
				stepJSON := `{"type":"PLANNER_RESPONSE","step_index":1,"tool_calls":[{"name":"update_steps","arguments":{"steps":[{"title":"Inspect build","status":"done"},{"title":"Hydrating full transcript","status":"in_progress"}]}}]}`
				appendJSONLLine(t, compactPath, string(userJSON))
				appendJSONLLine(t, fullPath, string(userJSON))
				appendJSONLLine(t, compactPath, stepJSON)
				appendJSONLLine(t, fullPath, stepJSON)

				time.Sleep(50 * time.Millisecond)

				truncJSON := `{"type":"PLANNER_RESPONSE","step_index":2,"content":"short truncated preview...","truncated_fields":["content"]}`
				fullJSON := `{"type":"PLANNER_RESPONSE","step_index":2,"content":"## Hydrated Final Reply\n\nAll checks passed."}`
				appendJSONLLine(t, compactPath, truncJSON)
				appendJSONLLine(t, fullPath, fullJSON)
			}()
		},
	}

	ag := &HerdrAgent{
		Hub:               hc,
		Runner:            runner,
		Terminal:          "t155",
		Alias:             "Alpha",
		CLI:               "agy",
		ConversationID:    "conv-e2e",
		BusyPolicy:        "queue",
		ReplyWait:         2 * time.Second,
		ReplyPollInterval: 15 * time.Millisecond,
	}
	WireHerdrTranscriptDefaults(ag)

	if err := ag.HandleMessages(context.Background(), []hub.Message{
		{ID: 10, FromID: "human", FromAlias: "CEO", FromRole: "human", RoomID: "r1", Text: "deploy?"},
	}); err != nil {
		t.Fatal(err)
	}
	writerWG.Wait()

	mu.Lock()
	if len(sent) != 1 || sent[0] != "## Hydrated Final Reply\n\nAll checks passed." {
		t.Fatalf("hydrated reply = %v, want full markdown reply", sent)
	}
	sawStep := false
	for _, act := range activities {
		if strings.Contains(act, "Hydrating full transcript") {
			sawStep = true
			break
		}
	}
	mu.Unlock()
	if !sawStep {
		t.Fatalf("expected live update_steps status relayed to /activity, got %v", activities)
	}

	// 3) LocalUserInput leak guard: local terminal turn must NOT leak even when visible on screen.
	localLogsDir := filepath.Join(homeDir, ".gemini", "antigravity-cli", "brain", "conv-local", ".system_generated", "logs")
	if err := os.MkdirAll(localLogsDir, 0700); err != nil {
		t.Fatal(err)
	}
	localCompact := filepath.Join(localLogsDir, "transcript.jsonl")
	appendJSONLLine(t, localCompact, baseline)

	localRunner := &scriptedHcRunner{
		terminals:  []HcTerminal{{Address: "t156", Status: "idle", State: "live", Cwd: "/repo", Agent: "agy"}},
		readBefore: "❯ ",
		readAfter:  "❯ my private local question\nSECRET LOCAL ANSWER\n──────────────\n> Type a message\n? for shortcuts",
		onSend: func(_ string) {
			appendJSONLLine(t, localCompact, `{"type":"USER_INPUT","content":"my private local question"}`)
			appendJSONLLine(t, localCompact, `{"type":"PLANNER_RESPONSE","step_index":1,"content":"SECRET LOCAL ANSWER"}`)
		},
	}

	agLocal := &HerdrAgent{
		Hub:               hc,
		Runner:            localRunner,
		Terminal:          "t156",
		Alias:             "AlphaLocal",
		CLI:               "agy",
		ConversationID:    "conv-local",
		BusyPolicy:        "queue",
		ReplyWait:         120 * time.Millisecond,
		ReplyPollInterval: 15 * time.Millisecond,
	}
	WireHerdrTranscriptDefaults(agLocal)

	if err := agLocal.HandleMessages(context.Background(), []hub.Message{
		{ID: 11, FromID: "human", FromAlias: "CEO", FromRole: "human", RoomID: "r1", Text: "bridge check"},
	}); err != nil {
		t.Fatal(err)
	}

	mu.Lock()
	if len(sent) != 2 {
		t.Fatalf("expected 2 total hub messages, got %d: %v", len(sent), sent)
	}
	if strings.Contains(sent[1], "SECRET LOCAL ANSWER") || strings.Contains(sent[1], "my private local question") {
		t.Fatalf("LocalUserInput leaked to hub: %q", sent[1])
	}
	mu.Unlock()

	// 4) TUI ANSI/chrome refiner fallback when no transcript exists.
	fallbackRunner := &scriptedHcRunner{
		terminals:  []HcTerminal{{Address: "t999", Status: "idle", State: "live", Agent: "unknown-cli"}},
		readBefore: "❯ ",
		readAfter: "\x1b[32m❯ [peers-bridge · CEO] status?\x1b[0m\n" +
			"○ Thought for 2s\n" +
			"● Read internal/connect/herdr.go (ctrl+o to expand)\n" +
			"Clean TUI fallback answer.\n" +
			"────────────────────\n" +
			"> Type a message\n" +
			"? for shortcuts\n",
	}

	agFallback := &HerdrAgent{
		Hub:               hc,
		Runner:            fallbackRunner,
		Terminal:          "t999",
		Alias:             "Beta",
		CLI:               "unknown-cli",
		BusyPolicy:        "queue",
		ReplyWait:         500 * time.Millisecond,
		ReplyPollInterval: 15 * time.Millisecond,
	}
	WireHerdrTranscriptDefaults(agFallback)

	if err := agFallback.HandleMessages(context.Background(), []hub.Message{
		{ID: 12, FromID: "human", FromAlias: "CEO", FromRole: "human", RoomID: "r1", Text: "status?"},
	}); err != nil {
		t.Fatal(err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(sent) != 3 || sent[2] != "Clean TUI fallback answer." {
		t.Fatalf("TUI fallback reply = %v, want %q", sent, "Clean TUI fallback answer.")
	}
}
