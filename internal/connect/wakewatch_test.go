package connect

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

type fakeWakeClock struct {
	mu   sync.Mutex
	wall time.Time
	mono time.Duration
}

func newFakeWakeClock() *fakeWakeClock {
	return &fakeWakeClock{
		wall: time.Date(2026, 12, 9, 10, 0, 0, 0, time.UTC),
		mono: 0,
	}
}

func (c *fakeWakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.wall
}

func (c *fakeWakeClock) Mono() time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.mono
}

func (c *fakeWakeClock) Advance(wallDelta, monoDelta time.Duration) {
	c.mu.Lock()
	c.wall = c.wall.Add(wallDelta)
	c.mono += monoDelta
	c.mu.Unlock()
}

type wakeCaptureHandler struct {
	mu   sync.Mutex
	msgs []hub.Message
	got  chan hub.Message
}

func newWakeCaptureHandler() *wakeCaptureHandler {
	return &wakeCaptureHandler{got: make(chan hub.Message, 8)}
}

func (h *wakeCaptureHandler) HandleMessages(_ context.Context, msgs []hub.Message) error {
	h.mu.Lock()
	h.msgs = append(h.msgs, msgs...)
	h.mu.Unlock()
	for _, m := range msgs {
		select {
		case h.got <- m:
		default:
		}
	}
	return nil
}

func (h *wakeCaptureHandler) Interrupt(string) {}

func TestWakeWatchCheckNormalAndJump(t *testing.T) {
	clk := newFakeWakeClock()
	ww := NewWakeWatch(5*time.Second, 15*time.Second, clk.Now, clk.Mono)

	// Normal 5s tick: wall and mono move together -> no wake.
	clk.Advance(5*time.Second, 5*time.Second)
	if jump, woke := ww.Check(); woke || jump != 0 {
		t.Fatalf("normal tick falsely detected wake: jump=%v woke=%v", jump, woke)
	}

	// Small forward NTP skew (+2s < 15s threshold) -> no wake.
	clk.Advance(7*time.Second, 5*time.Second)
	if jump, woke := ww.Check(); woke || jump != 0 {
		t.Fatalf("small NTP skew falsely detected wake: jump=%v woke=%v", jump, woke)
	}

	// Negative wall-clock adjustment (NTP step backwards -30s) -> no wake.
	clk.Advance(-25*time.Second, 5*time.Second)
	if jump, woke := ww.Check(); woke || jump != 0 {
		t.Fatalf("backward clock step falsely detected wake: jump=%v woke=%v", jump, woke)
	}

	// Simulated macOS/Linux sleep: wall advances 45s while monotonic only advances 5s.
	clk.Advance(45*time.Second, 5*time.Second)
	jump, woke := ww.Check()
	if !woke || jump != 40*time.Second {
		t.Fatalf("expected 40s wake jump, got jump=%v woke=%v", jump, woke)
	}

	// Subsequent normal tick after wake must NOT re-trigger.
	clk.Advance(5*time.Second, 5*time.Second)
	if jump, woke := ww.Check(); woke || jump != 0 {
		t.Fatalf("post-wake normal tick falsely detected wake: jump=%v woke=%v", jump, woke)
	}

	// Simulated SIGSTOP / VM freeze where both wall and mono advance 25s on a 5s tick.
	clk.Advance(25*time.Second, 25*time.Second)
	jump, woke = ww.Check()
	if !woke || jump != 20*time.Second {
		t.Fatalf("expected 20s freeze wake jump, got jump=%v woke=%v", jump, woke)
	}

	// Wall-only injectable clock (monoFn == nil) jumping past checkInterval + threshold.
	wallOnly := time.Date(2026, 12, 9, 11, 0, 0, 0, time.UTC)
	wwWall := NewWakeWatch(10*time.Millisecond, 15*time.Second, func() time.Time { return wallOnly }, nil)
	wallOnly = wallOnly.Add(10 * time.Millisecond)
	if jump, woke := wwWall.Check(); woke || jump != 0 {
		t.Fatalf("wall-only normal tick falsely detected wake: jump=%v woke=%v", jump, woke)
	}
	wallOnly = wallOnly.Add(30 * time.Second)
	jump, woke = wwWall.Check()
	if !woke || jump < 29*time.Second {
		t.Fatalf("wall-only sleep jump missed: jump=%v woke=%v", jump, woke)
	}
}

func TestDaemonWakeWatchNoFalsePositiveOnNormalTicks(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"peer-normal"}`)
		case "/poll-messages":
			fmt.Fprint(w, `{"messages":[]}`)
		case "/heartbeat", "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "wake-normal", StateDir: t.TempDir()})
	d := NewDaemon(hc, newWakeCaptureHandler())
	d.PollInterval = time.Hour
	d.HeartbeatInterval = time.Hour
	d.WakeCheckInterval = 5 * time.Millisecond
	d.WakeJumpThreshold = 15 * time.Second

	var wakeCount, sseStarts int32
	d.OnWake = func(time.Duration) { atomic.AddInt32(&wakeCount, 1) }
	d.Logger = func(string) {}
	d.streamEventsFn = func(ctx context.Context, _ string, _ func(hub.Event)) error {
		atomic.AddInt32(&sseStarts, 1)
		<-ctx.Done()
		return ctx.Err()
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- d.Run(ctx) }()

	// Let WakeWatch tick several times normally (~45ms = ~9 ticks).
	time.Sleep(45 * time.Millisecond)
	cancel()

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run error: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("daemon did not shut down")
	}

	if got := atomic.LoadInt32(&wakeCount); got != 0 {
		t.Fatalf("expected 0 false positive wakes on normal ticks, got %d", got)
	}
	if got := atomic.LoadInt32(&sseStarts); got != 1 {
		t.Fatalf("expected SSE stream to stay open (1 start), got %d", got)
	}
}

func TestDaemonWakeWatchRecoveryOnSleepJump(t *testing.T) {
	var (
		regCount   int32
		hbCount    int32
		pollCount  int32
		sseReqs    int32
		sseCancels int32
		queuedMu   sync.Mutex
		queuedMsgs []hub.Message
	)

	sseStarted := make(chan int32, 4)
	sseCancelled := make(chan struct{}, 4)

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			n := atomic.AddInt32(&regCount, 1)
			fmt.Fprintf(w, `{"id":"peer-%d"}`, n)
		case "/heartbeat":
			n := atomic.AddInt32(&hbCount, 1)
			// Simulate hub requesting reregister after long sleep.
			if n == 1 {
				fmt.Fprint(w, `{"ok":true,"reregister":true}`)
				return
			}
			fmt.Fprint(w, `{"ok":true}`)
		case "/poll-messages":
			atomic.AddInt32(&pollCount, 1)
			queuedMu.Lock()
			msgs := append([]hub.Message(nil), queuedMsgs...)
			queuedMsgs = nil
			queuedMu.Unlock()
			if len(msgs) == 0 {
				fmt.Fprint(w, `{"messages":[]}`)
				return
			}
			fmt.Fprintf(w, `{"messages":[{"id":%d,"from_id":"human-1","text":%q}]}`, msgs[0].ID, msgs[0].Text)
		case "/mark-message-delivered", "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		case "/events":
			// Real HTTP SSE endpoint that stays open until client cancels the request context.
			n := atomic.AddInt32(&sseReqs, 1)
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			if fl, ok := w.(http.Flusher); ok {
				fl.Flush()
			}
			select {
			case sseStarted <- n:
			default:
			}
			<-r.Context().Done()
			atomic.AddInt32(&sseCancels, 1)
			select {
			case sseCancelled <- struct{}{}:
			default:
			}
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	clk := newFakeWakeClock()
	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "wake-recover", StateDir: t.TempDir()})
	handler := newWakeCaptureHandler()
	d := NewDaemon(hc, handler)
	// Long intervals ensure ONLY WakeWatch recovery triggers heartbeat & inbox poll.
	d.PollInterval = time.Hour
	d.HeartbeatInterval = time.Hour
	d.WakeCheckInterval = 5 * time.Millisecond
	d.WakeJumpThreshold = 15 * time.Second
	d.nowFn = clk.Now
	d.monoFn = clk.Mono

	var logMu sync.Mutex
	var logs []string
	d.Logger = func(s string) {
		logMu.Lock()
		logs = append(logs, s)
		logMu.Unlock()
	}

	wakeFired := make(chan time.Duration, 2)
	d.OnWake = func(jump time.Duration) {
		select {
		case wakeFired <- jump:
		default:
		}
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- d.Run(ctx) }()

	// Wait for initial SSE connection to be established.
	select {
	case n := <-sseStarted:
		if n != 1 {
			t.Fatalf("expected first SSE connection #1, got #%d", n)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("initial SSE stream did not connect")
	}

	// Queue a message that arrived while the machine slept.
	queuedMu.Lock()
	queuedMsgs = []hub.Message{{ID: 42, Text: "queued while asleep"}}
	queuedMu.Unlock()

	// Simulate 60s sleep: wall clock jumps +60s while monotonic only moves +5ms.
	clk.Advance(60*time.Second, 5*time.Millisecond)

	// 1) OnWake callback must fire immediately with ~60s jump.
	select {
	case jump := <-wakeFired:
		if jump < 59*time.Second {
			t.Fatalf("unexpected wake jump=%v", jump)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("wake callback did not fire on simulated sleep jump")
	}

	// 2) Active half-open SSE stream must be cancelled immediately & reconnected.
	select {
	case <-sseCancelled:
	case <-time.After(2 * time.Second):
		t.Fatal("active SSE stream was not cancelled on wake")
	}
	select {
	case n := <-sseStarted:
		if n < 2 {
			t.Fatalf("expected reconnected SSE stream >= #2, got #%d", n)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("SSE stream did not immediately reconnect after wake")
	}

	// 3) Queued inbox message must be flushed immediately and delivered to handler.
	select {
	case msg := <-handler.got:
		if msg.ID != 42 || msg.Text != "queued while asleep" {
			t.Fatalf("unexpected delivered message: %+v", msg)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("queued inbox message was not flushed on wake")
	}

	// 4) Heartbeat + reregister must have executed on wake.
	if got := atomic.LoadInt32(&hbCount); got < 1 {
		t.Fatalf("expected immediate heartbeat on wake, got %d", got)
	}
	if got := atomic.LoadInt32(&regCount); got < 2 {
		t.Fatalf("expected reregister after wake heartbeat reregister=true, got regCount=%d", got)
	}

	// 5) Structured wake log must be emitted.
	logMu.Lock()
	joinedLogs := strings.Join(logs, "\n")
	logMu.Unlock()
	if !strings.Contains(joinedLogs, "wake detected: wall_jump=") || !strings.Contains(joinedLogs, "cancelling SSE & flushing inbox") {
		t.Fatalf("missing structured wake log, got:\n%s", joinedLogs)
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("daemon Run error: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("daemon did not shut down cleanly")
	}
	if atomic.LoadInt32(&sseCancels) < 2 {
		t.Fatalf("expected SSE streams cancelled on wake and shutdown, got %d", atomic.LoadInt32(&sseCancels))
	}
}

func TestDaemonWakeWatchResetsSSEBackoff(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"peer-backoff"}`)
		case "/poll-messages":
			fmt.Fprint(w, `{"messages":[]}`)
		case "/heartbeat", "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	clk := newFakeWakeClock()
	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "wake-backoff", StateDir: t.TempDir()})
	d := NewDaemon(hc, newWakeCaptureHandler())
	d.PollInterval = time.Hour
	d.HeartbeatInterval = time.Hour
	d.WakeCheckInterval = 5 * time.Millisecond
	d.WakeJumpThreshold = 15 * time.Second
	d.nowFn = clk.Now
	d.monoFn = clk.Mono
	d.sseMinBackoff = 10 * time.Millisecond
	d.sseMaxBackoff = 30 * time.Second
	d.Logger = func(string) {}

	var attempts int32
	attemptCh := make(chan int32, 16)
	d.streamEventsFn = func(ctx context.Context, _ string, _ func(hub.Event)) error {
		n := atomic.AddInt32(&attempts, 1)
		select {
		case attemptCh <- n:
		default:
		}
		if n <= 3 {
			// Fail immediately so supervisor doubles backoff (10ms -> 20ms -> 40ms).
			return errors.New("simulated disconnect")
		}
		<-ctx.Done()
		return ctx.Err()
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- d.Run(ctx) }()

	// Wait for attempt #3 to fail and enter backoff wait; then artificially push backoff
	// to 30s (as after prolonged offline sleep) and verify wake aborts the 30s wait immediately.
	for want := int32(1); want <= 3; want++ {
		select {
		case got := <-attemptCh:
			if got != want {
				t.Fatalf("expected attempt #%d, got #%d", want, got)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for SSE attempt #%d", want)
		}
	}

	// Verify exponential backoff increased above minimum before wake.
	deadline := time.Now().Add(time.Second)
	for d.currentSSEBackoff() <= d.sseMinBackoff && time.Now().Before(deadline) {
		time.Sleep(2 * time.Millisecond)
	}
	if b := d.currentSSEBackoff(); b <= d.sseMinBackoff {
		t.Fatalf("expected backoff > %v before wake, got %v", d.sseMinBackoff, b)
	}

	// Force supervisor into maximum 30s backoff to prove wake cancels long backoff without waiting.
	d.mu.Lock()
	sup := d.activeSSE
	d.mu.Unlock()
	sup.mu.Lock()
	sup.backoff = 30 * time.Second
	sup.mu.Unlock()

	wakeStart := time.Now()
	clk.Advance(90*time.Second, 5*time.Millisecond)

	// Attempt #4 must begin immediately (< 500ms, NOT waiting 30s!) and backoff must reset to min.
	select {
	case got := <-attemptCh:
		if got < 4 {
			t.Fatalf("expected attempt >= 4 after wake, got %d", got)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("SSE reconnect did not break out of exponential backoff on wake")
	}
	if elapsed := time.Since(wakeStart); elapsed > time.Second {
		t.Fatalf("wake reconnect took too long: %v", elapsed)
	}
	if got := d.currentSSEBackoff(); got != d.sseMinBackoff {
		t.Fatalf("expected SSE backoff reset to %v after wake, got %v", d.sseMinBackoff, got)
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("daemon Run error: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("daemon did not shut down")
	}
}

func TestDaemonWakeWatchCleanShutdownNoGoroutineLeaks(t *testing.T) {
	// Standalone WakeWatch.Run goroutine leak check.
	{
		runtime.GC()
		time.Sleep(10 * time.Millisecond)
		before := runtime.NumGoroutine()

		clk := newFakeWakeClock()
		ww := NewWakeWatch(5*time.Millisecond, 15*time.Second, clk.Now, clk.Mono)
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() {
			defer close(done)
			ww.Run(ctx, func(time.Duration) {})
		}()
		time.Sleep(20 * time.Millisecond)
		cancel()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("WakeWatch.Run did not exit on cancel")
		}

		deadline := time.Now().Add(time.Second)
		for runtime.NumGoroutine() > before && time.Now().Before(deadline) {
			runtime.Gosched()
			time.Sleep(5 * time.Millisecond)
		}
		if after := runtime.NumGoroutine(); after > before {
			t.Fatalf("WakeWatch goroutine leak: before=%d after=%d", before, after)
		}
	}

	// Full Daemon.Run goroutine leak check (with WakeWatch + SSE supervisor + turnWorker).
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"peer-leak"}`)
		case "/poll-messages":
			fmt.Fprint(w, `{"messages":[]}`)
		case "/heartbeat", "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))

	// Force client connections non-keepalive so HTTP transport leaves zero idle goroutines.
	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "wake-leak", StateDir: t.TempDir()})
	hc.HTTP = &http.Client{
		Timeout:   5 * time.Second,
		Transport: &http.Transport{DisableKeepAlives: true},
	}

	runtime.GC()
	time.Sleep(15 * time.Millisecond)
	before := runtime.NumGoroutine()

	clk := newFakeWakeClock()
	d := NewDaemon(hc, newWakeCaptureHandler())
	d.PollInterval = time.Hour
	d.HeartbeatInterval = time.Hour
	d.WakeCheckInterval = 5 * time.Millisecond
	d.WakeJumpThreshold = 15 * time.Second
	d.nowFn = clk.Now
	d.monoFn = clk.Mono
	d.Logger = func(string) {}
	d.streamEventsFn = func(ctx context.Context, _ string, _ func(hub.Event)) error {
		<-ctx.Done()
		return ctx.Err()
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- d.Run(ctx) }()

	time.Sleep(25 * time.Millisecond)
	clk.Advance(30*time.Second, 5*time.Millisecond)
	time.Sleep(25 * time.Millisecond)

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("daemon Run error: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("daemon did not exit on cancel")
	}
	ts.Close()
	if tr, ok := hc.HTTP.Transport.(*http.Transport); ok {
		tr.CloseIdleConnections()
	}

	deadline := time.Now().Add(time.Second)
	for runtime.NumGoroutine() > before && time.Now().Before(deadline) {
		runtime.GC()
		runtime.Gosched()
		time.Sleep(10 * time.Millisecond)
	}
	if after := runtime.NumGoroutine(); after > before {
		t.Fatalf("Daemon goroutine leak on cancel: before=%d after=%d", before, after)
	}
}

func TestDynamicOpenBotAndGrokBotWakeRecovery(t *testing.T) {
	t.Run("dynamic openbot daemon", func(t *testing.T) {
		var hbCount, pollCount, sseStarts int32
		sseStarted := make(chan int32, 4)
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/register":
				fmt.Fprint(w, `{"id":"ob-host"}`)
			case "/heartbeat":
				atomic.AddInt32(&hbCount, 1)
				fmt.Fprint(w, `{"ok":true}`)
			case "/poll-messages":
				atomic.AddInt32(&pollCount, 1)
				fmt.Fprint(w, `{"messages":[]}`)
			case "/unregister":
				fmt.Fprint(w, `{"ok":true}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer ts.Close()

		clk := newFakeWakeClock()
		hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "ob-wake", StateDir: t.TempDir()})
		dyn := NewDynamicOpenBotHost(hc, NewOpenBotClient("http://127.0.0.1:1", "", t.TempDir(), "api"), "ob-wake")
		dyn.Logger = func(string) {}
		d := NewDaemon(hc, dyn)
		d.PollInterval = time.Hour
		d.HeartbeatInterval = time.Hour
		d.WakeCheckInterval = 5 * time.Millisecond
		d.WakeJumpThreshold = 15 * time.Second
		d.nowFn = clk.Now
		d.monoFn = clk.Mono
		d.Logger = func(string) {}
		d.streamEventsFn = func(ctx context.Context, _ string, _ func(hub.Event)) error {
			n := atomic.AddInt32(&sseStarts, 1)
			select {
			case sseStarted <- n:
			default:
			}
			<-ctx.Done()
			return ctx.Err()
		}

		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		done := make(chan error, 1)
		go func() { done <- runDynamicOpenBotDaemon(ctx, d, dyn) }()

		select {
		case <-sseStarted:
		case <-time.After(2 * time.Second):
			t.Fatal("openbot initial SSE did not start")
		}
		// Wait for initial heartbeat + poll to finish before capturing baseline.
		deadline := time.Now().Add(time.Second)
		for (atomic.LoadInt32(&hbCount) < 1 || atomic.LoadInt32(&pollCount) < 1) && time.Now().Before(deadline) {
			time.Sleep(5 * time.Millisecond)
		}
		baseHB := atomic.LoadInt32(&hbCount)
		basePoll := atomic.LoadInt32(&pollCount)

		clk.Advance(45*time.Second, 5*time.Millisecond)

		select {
		case n := <-sseStarted:
			if n < 2 {
				t.Fatalf("expected openbot SSE restart >= 2, got %d", n)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("openbot SSE did not restart on wake")
		}
		deadline = time.Now().Add(2 * time.Second)
		for (atomic.LoadInt32(&hbCount) <= baseHB || atomic.LoadInt32(&pollCount) <= basePoll) && time.Now().Before(deadline) {
			time.Sleep(5 * time.Millisecond)
		}
		if atomic.LoadInt32(&hbCount) <= baseHB || atomic.LoadInt32(&pollCount) <= basePoll {
			t.Fatalf("openbot wake recovery did not run hb/poll: hb=%d(base=%d) poll=%d(base=%d)",
				atomic.LoadInt32(&hbCount), baseHB, atomic.LoadInt32(&pollCount), basePoll)
		}

		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("runDynamicOpenBotDaemon error: %v", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("openbot daemon did not shut down")
		}
	})

	t.Run("dynamic grokbot host", func(t *testing.T) {
		mock := newGrokHubMock(t)
		mock.setPeers(legacyMachinePeers())
		hc := hub.New(config.Config{BrokerURL: mock.server.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: t.TempDir()})
		driver := &fakeGrokDriver{bots: []hub.AgentSpec{{ID: "grokbot-Grok-Bot", Name: "Grok Bot"}}}
		clk := newFakeWakeClock()
		h := NewDynamicGrokBotHost(hc, driver, "GrokBot")
		h.Logger = func(string) {}
		h.WakeCheckInterval = 5 * time.Millisecond
		h.WakeJumpThreshold = 15 * time.Second
		h.nowFn = clk.Now
		h.monoFn = clk.Mono

		var sseStarts int32
		sseStarted := make(chan int32, 4)
		h.streamEventsFn = func(ctx context.Context, _ string, _ func(hub.Event)) error {
			n := atomic.AddInt32(&sseStarts, 1)
			select {
			case sseStarted <- n:
			default:
			}
			<-ctx.Done()
			return ctx.Err()
		}

		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		done := make(chan error, 1)
		go func() { done <- h.Run(ctx, time.Hour, time.Hour) }()

		select {
		case <-sseStarted:
		case <-time.After(2 * time.Second):
			t.Fatal("grokbot initial SSE did not start")
		}
		_, baseHB, _, _, _, _, _ := mock.snapshot()
		mock.setMessages(false, hub.Message{ID: 901, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-wake", Text: "queued grok message"})

		clk.Advance(45*time.Second, 5*time.Millisecond)

		select {
		case n := <-sseStarted:
			if n < 2 {
				t.Fatalf("expected grokbot SSE restart >= 2, got %d", n)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("grokbot SSE did not restart on wake")
		}
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			_, hb, _, _, _, delivered, _ := mock.snapshot()
			if hb > baseHB && len(delivered) > 0 {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		_, hb, _, _, _, delivered, _ := mock.snapshot()
		if hb <= baseHB || len(delivered) == 0 {
			t.Fatalf("grokbot wake recovery did not run hb/inbox flush: hb=%d(base=%d) delivered=%v", hb, baseHB, delivered)
		}

		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("grokbot Run error: %v", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("grokbot host did not shut down")
		}
	})
}
