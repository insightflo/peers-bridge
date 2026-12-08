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
}

type processEntry struct {
	kill      func() error
	terminate func() error
}

func NewDaemon(h *hub.Client, handler Handler) *Daemon {
	return &Daemon{Hub: h, Handler: handler, PollInterval: 5 * time.Second, HeartbeatInterval: 30 * time.Second, processes: map[int]*processEntry{}, Logger: func(s string) { fmt.Println(s) }}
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
func (d *Daemon) UnregisterProcess(pid int) { d.mu.Lock(); delete(d.processes, pid); d.mu.Unlock() }

func (d *Daemon) Interrupt(reason string) {
	d.mu.Lock()
	entries := make([]*processEntry, 0, len(d.processes))
	for _, e := range d.processes {
		entries = append(entries, e)
	}
	if len(entries) == 0 {
		d.interruptPending = true
	}
	d.mu.Unlock()
	for _, e := range entries {
		if e.terminate != nil {
			_ = e.terminate()
		}
	}
	time.AfterFunc(2*time.Second, func() {
		for _, e := range entries {
			if e.kill != nil {
				_ = e.kill()
			}
		}
	})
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
		d.UpdateRequest()
	}
	return true
}

func (d *Daemon) pollOnce(ctx context.Context) error {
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
		if err := d.Handler.HandleMessages(ctx, []hub.Message{m}); err != nil {
			d.log("message handling error: " + err.Error())
		}
		for _, id := range m.CoalescedIDs {
			_ = d.Hub.MarkMessageDelivered(ctx, id)
		}
	}
	return nil
}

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
	_ = d.pollOnce(runCtx)
	for {
		select {
		case <-runCtx.Done():
			return nil
		case err := <-sseErr:
			if strings.Contains(err.Error(), "410") {
				return err
			}
		case <-poll.C:
			if err := d.pollOnce(runCtx); err != nil && runCtx.Err() == nil {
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
