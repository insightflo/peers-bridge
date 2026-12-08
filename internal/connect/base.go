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

type Daemon struct {
	Hub               *hub.Client
	Handler           Handler
	PollInterval      time.Duration
	HeartbeatInterval time.Duration
	UpdateRequest     func()
	Logger            func(string)
	lastInterruptSeq  int64
	mu                sync.Mutex
	processes         map[int]*processEntry
	interruptPending  bool
	wakeCh            chan struct{}
	turnCh            chan hub.Message
	inflight          map[int64]bool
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
		Hub: h, Handler: handler, PollInterval: 5 * time.Second, HeartbeatInterval: 30 * time.Second,
		processes: map[int]*processEntry{}, inflight: map[int64]bool{}, wakeCh: make(chan struct{}, 1), turnCh: make(chan hub.Message, 64),
		Logger: func(s string) { fmt.Println(s) },
	}
}

func (d *Daemon) log(s string) {
	if d.Logger != nil {
		d.Logger(s)
	}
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
	return nil
}

func (d *Daemon) Run(ctx context.Context) error {
	if d.PollInterval <= 0 {
		d.PollInterval = 5 * time.Second
	}
	if d.HeartbeatInterval <= 0 {
		d.HeartbeatInterval = 30 * time.Second
	}
	if _, err := d.Hub.Register(ctx); err != nil {
		return err
	}
	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	go d.turnWorker(runCtx)
	sseErr := make(chan error, 1)
	go func() {
		err := d.Hub.StreamEvents(runCtx, d.Hub.PeerID(), func(ev hub.Event) {
			if !d.handleEvent(ev, d.Hub.PeerID()) {
				cancel()
			}
		})
		if err != nil && !errors.Is(err, context.Canceled) {
			sseErr <- err
		}
	}()
	defer func() { _, _ = d.Hub.Unregister(context.Background(), d.Hub.PeerID()) }()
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
