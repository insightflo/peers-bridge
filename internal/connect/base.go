package connect

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
)

type Handler interface {
	HandleMessages(context.Context, []hub.Message) error
	Interrupt(string)
}

const (
	DefaultWakeCheckInterval = 5 * time.Second
	DefaultWakeJumpThreshold = 15 * time.Second
	defaultSSEMinBackoff     = 1 * time.Second
	defaultSSEMaxBackoff     = 30 * time.Second
)

// WakeWatch detects system sleep/suspend wakeups by comparing wall-clock
// progression against monotonic elapsed time (and expected tick cadence).
//
// In Go, time.Time values returned by time.Now embed a monotonic reading:
// t2.Sub(t1) measures monotonic elapsed time (which pauses during macOS/Linux
// system sleep), while t2.Round(0).Sub(t1.Round(0)) measures wall-clock elapsed
// time (which advances across sleep).
type WakeWatch struct {
	checkInterval time.Duration
	jumpThreshold time.Duration
	nowFn         func() time.Time
	monoFn        func() time.Duration

	mu       sync.Mutex
	hasPrev  bool
	prevTime time.Time
	prevWall time.Time
	prevMono time.Duration
}

// NewWakeWatch constructs a WakeWatch with configurable check interval, jump
// threshold, and optional injectable clocks (nowFn / monoFn) for deterministic
// unit testing.
func NewWakeWatch(checkInterval, jumpThreshold time.Duration, nowFn func() time.Time, monoFn func() time.Duration) *WakeWatch {
	if checkInterval <= 0 {
		checkInterval = DefaultWakeCheckInterval
	}
	if jumpThreshold <= 0 {
		jumpThreshold = DefaultWakeJumpThreshold
	}
	if nowFn == nil {
		nowFn = time.Now
	}
	w := &WakeWatch{
		checkInterval: checkInterval,
		jumpThreshold: jumpThreshold,
		nowFn:         nowFn,
		monoFn:        monoFn,
	}
	w.Mark()
	return w
}

// Mark records the current clock reading as the baseline without emitting a wake.
func (w *WakeWatch) Mark() {
	w.mu.Lock()
	defer w.mu.Unlock()
	nowFn := w.nowFn
	if nowFn == nil {
		nowFn = time.Now
	}
	now := nowFn()
	w.prevTime = now
	w.prevWall = now.Round(0)
	if w.monoFn != nil {
		w.prevMono = w.monoFn()
	} else {
		w.prevMono = 0
	}
	w.hasPrev = true
}

// Check samples the clock and reports (jump, true) if a sleep/suspend jump was
// detected since the previous sample.
func (w *WakeWatch) Check() (time.Duration, bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	nowFn := w.nowFn
	if nowFn == nil {
		nowFn = time.Now
	}
	threshold := w.jumpThreshold
	if threshold <= 0 {
		threshold = DefaultWakeJumpThreshold
	}
	interval := w.checkInterval
	if interval <= 0 {
		interval = DefaultWakeCheckInterval
	}

	now := nowFn()
	nowWall := now.Round(0)
	var nowMono time.Duration
	useCustomMono := w.monoFn != nil
	if useCustomMono {
		nowMono = w.monoFn()
	}

	if !w.hasPrev {
		w.hasPrev = true
		w.prevTime = now
		w.prevWall = nowWall
		w.prevMono = nowMono
		return 0, false
	}

	wallDelta := nowWall.Sub(w.prevWall)
	var monoDelta time.Duration
	if useCustomMono {
		monoDelta = nowMono - w.prevMono
	} else {
		monoDelta = now.Sub(w.prevTime)
	}

	w.prevTime = now
	w.prevWall = nowWall
	w.prevMono = nowMono

	if skew := wallDelta - monoDelta; skew >= threshold {
		return skew, true
	}

	maxDelta := wallDelta
	if monoDelta > maxDelta {
		maxDelta = monoDelta
	}
	if overdue := maxDelta - interval; overdue >= threshold {
		return overdue, true
	}

	return 0, false
}

// Run ticks every checkInterval until ctx is cancelled, invoking onWake whenever
// a sleep/suspend jump is detected.
func (w *WakeWatch) Run(ctx context.Context, onWake func(jump time.Duration)) {
	w.mu.Lock()
	interval := w.checkInterval
	hasPrev := w.hasPrev
	w.mu.Unlock()
	if interval <= 0 {
		interval = DefaultWakeCheckInterval
	}
	if !hasPrev {
		w.Mark()
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if jump, woke := w.Check(); woke && onWake != nil {
				onWake(jump)
			}
		}
	}
}

type sseSupervisor struct {
	streamFn   func(context.Context, string, func(hub.Event)) error
	minBackoff time.Duration
	maxBackoff time.Duration

	mu        sync.Mutex
	cancelSSE context.CancelFunc
	wakeGen   uint64
	backoff   time.Duration
	wakeCh    chan struct{}
}

func newSSESupervisor(streamFn func(context.Context, string, func(hub.Event)) error, minBackoff, maxBackoff time.Duration) *sseSupervisor {
	if minBackoff <= 0 {
		minBackoff = defaultSSEMinBackoff
	}
	if maxBackoff <= 0 {
		maxBackoff = defaultSSEMaxBackoff
	}
	if maxBackoff < minBackoff {
		maxBackoff = minBackoff
	}
	return &sseSupervisor{
		streamFn:   streamFn,
		minBackoff: minBackoff,
		maxBackoff: maxBackoff,
		backoff:    minBackoff,
		wakeCh:     make(chan struct{}, 1),
	}
}

func (s *sseSupervisor) Backoff() time.Duration {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.backoff
}

func (s *sseSupervisor) resetBackoff() {
	s.mu.Lock()
	s.backoff = s.minBackoff
	s.mu.Unlock()
}

// ResetForWake immediately cancels any active half-open SSE stream context,
// resets reconnect backoff to minimum, and interrupts any backoff wait.
func (s *sseSupervisor) ResetForWake() bool {
	s.mu.Lock()
	s.wakeGen++
	s.backoff = s.minBackoff
	cancel := s.cancelSSE
	s.mu.Unlock()
	cancelled := false
	if cancel != nil {
		cancel()
		cancelled = true
	}
	select {
	case s.wakeCh <- struct{}{}:
	default:
	}
	return cancelled
}

func (s *sseSupervisor) Run(runCtx context.Context, peerIDFn func() string, onEvent func(hub.Event) bool, onRevoked func()) error {
	for {
		if runCtx.Err() != nil {
			return nil
		}
		select {
		case <-s.wakeCh:
		default:
		}

		sseCtx, cancelSSE := context.WithCancel(runCtx)
		s.mu.Lock()
		startGen := s.wakeGen
		s.cancelSSE = cancelSSE
		s.mu.Unlock()

		err := s.streamFn(sseCtx, peerIDFn(), func(ev hub.Event) {
			s.resetBackoff()
			if !onEvent(ev) && onRevoked != nil {
				onRevoked()
			}
		})

		s.mu.Lock()
		s.cancelSSE = nil
		wakeReset := s.wakeGen != startGen
		curBackoff := s.backoff
		s.mu.Unlock()
		cancelSSE()

		if runCtx.Err() != nil {
			return nil
		}

		if wakeReset {
			s.resetBackoff()
			continue
		}

		if err != nil && (hub.IsHTTPStatus(err, 410) || strings.Contains(err.Error(), "410")) {
			return err
		}

		if curBackoff <= 0 {
			curBackoff = s.minBackoff
		}
		timer := time.NewTimer(curBackoff)
		select {
		case <-runCtx.Done():
			timer.Stop()
			return nil
		case <-s.wakeCh:
			timer.Stop()
			s.resetBackoff()
		case <-timer.C:
			s.mu.Lock()
			next := s.backoff * 2
			if next <= 0 {
				next = s.minBackoff
			}
			if next > s.maxBackoff {
				next = s.maxBackoff
			}
			s.backoff = next
			s.mu.Unlock()
		}
	}
}

type Daemon struct {
	Hub                  *hub.Client
	Handler              Handler
	PollInterval         time.Duration
	HeartbeatInterval    time.Duration
	WakeCheckInterval    time.Duration
	WakeJumpThreshold    time.Duration
	UpdateRequest        func()
	ReconnectRequest     func(mode string)
	Logger               func(string)
	OnWake               func(jump time.Duration)
	SkipRegisterIfOnline bool
	SkipUnregisterOnExit bool
	lastInterruptSeq        int64
	lastReconnectSeq        int64
	lastReconnectAt         string
	heartbeatObserverActive bool
	mu                      sync.Mutex
	processes            map[int]*processEntry
	interruptPending     bool
	wakeCh               chan struct{}
	sysWakeCh            chan time.Duration
	turnCh               chan hub.Message
	inflight             map[int64]bool

	nowFn          func() time.Time
	monoFn         func() time.Duration
	sseMinBackoff  time.Duration
	sseMaxBackoff  time.Duration
	streamEventsFn func(context.Context, string, func(hub.Event)) error
	activeSSE      *sseSupervisor
}

type processEntry struct {
	kill        func() error
	terminate   func() error
	mu          sync.Mutex
	timer       *time.Timer
	interrupted bool
}

func (e *processEntry) armKill(delay time.Duration) {
	e.mu.Lock()
	e.interrupted = true
	if e.timer != nil {
		e.timer.Stop()
	}
	e.timer = time.AfterFunc(delay, func() {
		e.mu.Lock()
		active := e.interrupted
		kill := e.kill
		e.mu.Unlock()
		if active && kill != nil {
			_ = kill()
		}
	})
	e.mu.Unlock()
}

func (e *processEntry) cancelKill() {
	e.mu.Lock()
	e.interrupted = false
	if e.timer != nil {
		e.timer.Stop()
		e.timer = nil
	}
	e.mu.Unlock()
}

func NewDaemon(h *hub.Client, handler Handler) *Daemon {
	return &Daemon{
		Hub:               h,
		Handler:           handler,
		PollInterval:      5 * time.Second,
		HeartbeatInterval: 30 * time.Second,
		WakeCheckInterval: DefaultWakeCheckInterval,
		WakeJumpThreshold: DefaultWakeJumpThreshold,
		processes:         map[int]*processEntry{},
		inflight:          map[int64]bool{},
		wakeCh:            make(chan struct{}, 1),
		sysWakeCh:         make(chan time.Duration, 1),
		turnCh:            make(chan hub.Message, 64),
		Logger:            func(s string) { fmt.Println(s) },
	}
}

func (d *Daemon) ensureDefaults() {
	if d.PollInterval <= 0 {
		d.PollInterval = 5 * time.Second
	}
	if d.HeartbeatInterval <= 0 {
		d.HeartbeatInterval = 30 * time.Second
	}
	if d.WakeCheckInterval <= 0 {
		d.WakeCheckInterval = DefaultWakeCheckInterval
	}
	if d.WakeJumpThreshold <= 0 {
		d.WakeJumpThreshold = DefaultWakeJumpThreshold
	}
	d.mu.Lock()
	if d.processes == nil {
		d.processes = map[int]*processEntry{}
	}
	if d.inflight == nil {
		d.inflight = map[int64]bool{}
	}
	if d.wakeCh == nil {
		d.wakeCh = make(chan struct{}, 1)
	}
	if d.sysWakeCh == nil {
		d.sysWakeCh = make(chan time.Duration, 1)
	}
	if d.turnCh == nil {
		d.turnCh = make(chan hub.Message, 64)
	}
	d.mu.Unlock()
}

// TriggerWake immediately cancels any active SSE stream (resetting backoff)
// and nudges the daemon loop to perform an immediate heartbeat and inbox poll.
func (d *Daemon) TriggerWake(jump time.Duration) {
	d.mu.Lock()
	sse := d.activeSSE
	sysWakeCh := d.sysWakeCh
	wakeCh := d.wakeCh
	d.mu.Unlock()
	if sse != nil {
		sse.ResetForWake()
	}
	if sysWakeCh != nil {
		select {
		case sysWakeCh <- jump:
		default:
		}
		return
	}
	if wakeCh != nil {
		select {
		case wakeCh <- struct{}{}:
		default:
		}
	}
}

func (d *Daemon) newWakeWatch() *WakeWatch {
	return NewWakeWatch(d.WakeCheckInterval, d.WakeJumpThreshold, d.nowFn, d.monoFn)
}

func (d *Daemon) newSSESupervisor() *sseSupervisor {
	streamFn := d.streamEventsFn
	if streamFn == nil {
		streamFn = d.Hub.StreamEvents
	}
	return newSSESupervisor(streamFn, d.sseMinBackoff, d.sseMaxBackoff)
}

func (d *Daemon) setActiveSSE(s *sseSupervisor) {
	d.mu.Lock()
	d.activeSSE = s
	d.mu.Unlock()
}

func (d *Daemon) currentSSEBackoff() time.Duration {
	d.mu.Lock()
	s := d.activeSSE
	d.mu.Unlock()
	if s == nil {
		return 0
	}
	return s.Backoff()
}

func formatWakeLog(jump time.Duration) string {
	return fmt.Sprintf("wake detected: wall_jump=%s; cancelling SSE & flushing inbox", jump.Round(time.Millisecond))
}

func (d *Daemon) log(s string) {
	if d.Logger != nil {
		d.Logger(s)
	}
}

func (d *Daemon) SetSkipUnregisterOnExit(skip bool) {
	d.mu.Lock()
	d.SkipUnregisterOnExit = skip
	d.mu.Unlock()
}

func (d *Daemon) shouldSkipUnregisterOnExit() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.SkipUnregisterOnExit
}

func (d *Daemon) RegisterProcess(pid int, terminate, kill func() error) {
	d.mu.Lock()
	d.processes[pid] = &processEntry{kill: kill, terminate: terminate}
	d.mu.Unlock()
}

func (d *Daemon) UnregisterProcess(pid int) {
	d.mu.Lock()
	e := d.processes[pid]
	delete(d.processes, pid)
	d.mu.Unlock()
	if e != nil {
		e.cancelKill()
	}
}

func (d *Daemon) Interrupt(reason string) {
	d.mu.Lock()
	entries := make([]*processEntry, 0, len(d.processes))
	for _, e := range d.processes {
		entries = append(entries, e)
	}
	// Record the interrupt even when subprocesses were present. Their exit is
	// an interrupted turn, not an ordinary CLI failure/success.
	d.interruptPending = true
	d.mu.Unlock()
	for _, e := range entries {
		if e.terminate != nil {
			_ = e.terminate()
		}
		e.armKill(2 * time.Second)
	}
	if d.Handler != nil {
		d.Handler.Interrupt(reason)
	}
}

func (d *Daemon) ConsumeInterruptPending() bool {
	d.mu.Lock()
	v := d.interruptPending
	d.interruptPending = false
	d.mu.Unlock()
	return v
}

func (d *Daemon) handleInterruptSeq(seq int64, reason string) bool {
	if seq <= 0 {
		return false
	}
	d.mu.Lock()
	if seq <= d.lastInterruptSeq {
		d.mu.Unlock()
		return false
	}
	d.lastInterruptSeq = seq
	d.mu.Unlock()
	d.Interrupt(reason)
	return true
}

func normalizeReconnectMode(mode string) string {
	if strings.EqualFold(strings.TrimSpace(mode), "restart") {
		return "restart"
	}
	return "probe"
}

func (d *Daemon) attachHeartbeatObserver() func() {
	if d.Hub == nil {
		return func() {}
	}
	d.mu.Lock()
	d.heartbeatObserverActive = true
	d.mu.Unlock()
	d.Hub.SetHeartbeatObserver(func(hb *hub.HeartbeatResponse) {
		if hb != nil && hb.ReconnectRequested {
			d.handleReconnect(hb.ReconnectSeq, hb.ReconnectMode, hb.ReconnectRequestedAt)
		}
	})
	return func() {
		d.Hub.SetHeartbeatObserver(nil)
		d.mu.Lock()
		d.heartbeatObserverActive = false
		d.mu.Unlock()
	}
}

func (d *Daemon) handleHeartbeatReconnect(hb *hub.HeartbeatResponse) {
	if hb == nil || !hb.ReconnectRequested {
		return
	}
	d.mu.Lock()
	observed := d.heartbeatObserverActive
	d.mu.Unlock()
	if observed {
		return
	}
	d.handleReconnect(hb.ReconnectSeq, hb.ReconnectMode, hb.ReconnectRequestedAt)
}

func (d *Daemon) handleReconnect(seq int64, mode, requestedAt string) {
	mode = normalizeReconnectMode(mode)
	requestedAt = strings.TrimSpace(requestedAt)
	d.mu.Lock()
	duplicate := seq > 0 && seq == d.lastReconnectSeq
	if !duplicate && seq > 0 && seq < d.lastReconnectSeq && (requestedAt == "" || requestedAt <= d.lastReconnectAt) {
		duplicate = true
	}
	if duplicate {
		d.mu.Unlock()
		return
	}
	d.lastReconnectSeq = seq
	d.lastReconnectAt = requestedAt
	callback := d.ReconnectRequest
	d.mu.Unlock()
	if callback != nil {
		go callback(mode)
	}
}

func (d *Daemon) handleEvent(ev hub.Event, peerID string) bool {
	pid, seq, typ := ev.InterruptPayload()
	if ev.Name == "wake" && typ != "interrupt" {
		select {
		case d.wakeCh <- struct{}{}:
		default:
		}
	}
	if ev.Name == "revoked" {
		_ = d.Hub.ClearPeerID()
		return false
	}
	if ev.Name == "interrupt" || (ev.Name == "wake" && typ == "interrupt") {
		if pid == "" || pid == peerID || pid == d.Hub.PeerID() {
			if seq > 0 {
				d.handleInterruptSeq(seq, "hub")
			} else {
				d.Interrupt("hub")
			}
		}
	}
	if ev.Name == "peer_reconnect_requested" {
		reconnectPeerID, mode, reconnectSeq, ok := ev.ReconnectPayload()
		if ok && (reconnectPeerID == "" || reconnectPeerID == peerID || reconnectPeerID == d.Hub.PeerID()) {
			d.handleReconnect(reconnectSeq, mode, ev.ReconnectRequestedAt())
		}
	}
	if ev.Name == "peer_update_requested" && d.UpdateRequest != nil {
		go d.UpdateRequest()
	}
	return true
}

func messageIDs(m hub.Message) []int64 {
	ids := append([]int64(nil), m.CoalescedIDs...)
	if len(ids) == 0 && m.ID != 0 {
		ids = []int64{m.ID}
	}
	return ids
}

func (d *Daemon) claimMessage(m hub.Message) bool {
	ids := messageIDs(m)
	if len(ids) == 0 {
		return true
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, id := range ids {
		if d.inflight[id] {
			return false
		}
	}
	for _, id := range ids {
		d.inflight[id] = true
	}
	return true
}

func (d *Daemon) releaseMessage(m hub.Message) {
	ids := messageIDs(m)
	if len(ids) == 0 {
		return
	}
	d.mu.Lock()
	for _, id := range ids {
		delete(d.inflight, id)
	}
	d.mu.Unlock()
}

func (d *Daemon) processMessage(ctx context.Context, m hub.Message) {
	defer d.releaseMessage(m)
	if d.Handler != nil {
		if err := d.Handler.HandleMessages(ctx, []hub.Message{m}); err != nil {
			d.log("message handling error: " + err.Error())
		}
	}
	// Crash safety comes from marking delivery only after the handler returns;
	// the in-flight map prevents duplicate concurrent execution while the hub
	// still reports the message as unread.
	for _, id := range messageIDs(m) {
		_ = d.Hub.MarkMessageDelivered(ctx, id)
	}
}

func (d *Daemon) turnWorker(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case m := <-d.turnCh:
			d.processMessage(ctx, m)
		}
	}
}

func (d *Daemon) pollOnceMode(ctx context.Context, asyncTurns bool) error {
	res, err := d.Hub.PollInbox(ctx, true, false, true)
	if err != nil {
		return err
	}
	if res.Reregister {
		_ = d.Hub.ClearPeerID()
		_, _ = d.Hub.Register(ctx)
		return nil
	}
	if res.InterruptSeq != 0 {
		d.handleInterruptSeq(res.InterruptSeq, "poll")
	}
	if seq, ok := res.Interrupts[d.Hub.PeerID()]; ok {
		d.handleInterruptSeq(seq, "poll")
	}
	for _, m := range res.Messages {
		if len(m.CoalescedIDs) == 0 && m.ID != 0 {
			m.CoalescedIDs = []int64{m.ID}
		}
		if hub.IsInterruptText(m.Text) {
			d.Interrupt("message")
			for _, id := range m.CoalescedIDs {
				_ = d.Hub.MarkMessageDelivered(ctx, id)
			}
			continue
		}
		if !d.claimMessage(m) {
			continue
		}
		if asyncTurns {
			select {
			case d.turnCh <- m:
			case <-ctx.Done():
				d.releaseMessage(m)
				return ctx.Err()
			default:
				d.releaseMessage(m)
				d.log("message worker queue full; message left for next poll")
			}
			continue
		}
		d.processMessage(ctx, m)
	}
	return nil
}

func (d *Daemon) pollOnce(ctx context.Context) error { return d.pollOnceMode(ctx, false) }

func (d *Daemon) PollOncePublic(ctx context.Context) error { return d.pollOnce(ctx) }

func (d *Daemon) heartbeatOnce(ctx context.Context) error {
	hb, err := d.Hub.Heartbeat(ctx, d.Hub.PeerID(), "", "")
	if err != nil {
		return err
	}
	if hb.Reregister {
		_ = d.Hub.ClearPeerID()
		_, _ = d.Hub.Register(ctx)
	}
	if hb.UpdateRequested && d.UpdateRequest != nil {
		d.UpdateRequest()
	}
	d.handleHeartbeatReconnect(hb)
	return nil
}

func (d *Daemon) Run(ctx context.Context) error {
	d.ensureDefaults()
	registered := false
	if d.SkipRegisterIfOnline {
		if id := d.Hub.PeerID(); id != "" {
			if hb, err := d.Hub.Heartbeat(ctx, id, "", ""); err == nil && hb != nil && !hb.Reregister {
				registered = true
			}
		}
	}
	if !registered {
		if _, err := d.Hub.Register(ctx); err != nil {
			return err
		}
	}
	runCtx, cancel := context.WithCancel(ctx)
	var wg sync.WaitGroup
	sse := d.newSSESupervisor()
	d.setActiveSSE(sse)
	detachHeartbeatObserver := d.attachHeartbeatObserver()
	defer func() {
		cancel()
		wg.Wait()
		detachHeartbeatObserver()
		d.setActiveSSE(nil)
		if !d.shouldSkipUnregisterOnExit() {
			_, _ = d.Hub.Unregister(context.Background(), d.Hub.PeerID())
		}
	}()

	wg.Add(1)
	go func() {
		defer wg.Done()
		d.turnWorker(runCtx)
	}()

	sseErr := make(chan error, 1)
	wg.Add(1)
	go func() {
		defer wg.Done()
		err := sse.Run(runCtx, d.Hub.PeerID, func(ev hub.Event) bool {
			return d.handleEvent(ev, d.Hub.PeerID())
		}, cancel)
		if err != nil && !errors.Is(err, context.Canceled) {
			select {
			case sseErr <- err:
			default:
			}
		}
	}()

	d.mu.Lock()
	sysWakeCh := d.sysWakeCh
	d.mu.Unlock()
	ww := d.newWakeWatch()
	wg.Add(1)
	go func() {
		defer wg.Done()
		ww.Run(runCtx, func(jump time.Duration) {
			d.log(formatWakeLog(jump))
			sse.ResetForWake()
			select {
			case sysWakeCh <- jump:
			default:
			}
			if d.OnWake != nil {
				d.OnWake(jump)
			}
		})
	}()

	poll := time.NewTicker(d.PollInterval)
	hb := time.NewTicker(d.HeartbeatInterval)
	defer poll.Stop()
	defer hb.Stop()
	_ = d.pollOnceMode(runCtx, true)
	for {
		if runCtx.Err() != nil {
			return nil
		}
		select {
		case <-runCtx.Done():
			return nil
		case err := <-sseErr:
			if strings.Contains(err.Error(), "410") {
				_ = d.Hub.ClearPeerID()
				return err
			}
		case <-sysWakeCh:
			prevPeerID := d.Hub.PeerID()
			if err := d.heartbeatOnce(runCtx); err != nil && runCtx.Err() == nil {
				d.log("wake heartbeat error: " + err.Error())
			}
			if err := d.pollOnceMode(runCtx, true); err != nil && runCtx.Err() == nil {
				d.log("wake poll error: " + err.Error())
			}
			if d.Hub.PeerID() != prevPeerID {
				sse.ResetForWake()
			}
			hb.Reset(d.HeartbeatInterval)
			poll.Reset(d.PollInterval)
		case <-d.wakeCh:
			if err := d.pollOnceMode(runCtx, true); err != nil && runCtx.Err() == nil {
				d.log("wake poll error: " + err.Error())
			}
		case <-poll.C:
			if err := d.pollOnceMode(runCtx, true); err != nil && runCtx.Err() == nil {
				d.log("poll error: " + err.Error())
			}
		case <-hb.C:
			if err := d.heartbeatOnce(runCtx); err != nil && runCtx.Err() == nil {
				d.log("heartbeat error: " + err.Error())
			}
		}
	}
}

func KillProcessGroup(pid int) error      { return proc.KillGroup(pid) }
func TerminateProcessGroup(pid int) error { return proc.TerminateGroup(pid) }
