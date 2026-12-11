package connect

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/textutil"
)

const (
	DefaultAsyncAckDelay           = 15 * time.Second
	DefaultAsyncMaxConcurrentRooms = 6
	defaultAsyncAckHTTPTimeout     = 10 * time.Second
	defaultAsyncUpdateTaskTimeout  = 5 * time.Second
	maxAutoSplitTitleRunes         = 60

	// DefaultAsyncSplitMinRunes is the minimum message length required before
	// auto-splitting a slow human request into a task:#N room by default. It keeps
	// one-word replies like "응" from spawning bogus task rooms on a slow turn.
	DefaultAsyncSplitMinRunes = 12
)

// AsyncReceptionConfig configures AsyncDispatcher behavior.
// A zero-value config has Enabled=false, preserving 100% synchronous backwards compatibility.
type AsyncReceptionConfig struct {
	// Enabled turns on non-blocking instant reception and per-room parallel workers.
	Enabled bool
	// AckDelay is how long a turn may run before sending an instant ack (default 15s).
	AckDelay time.Duration
	// SilentAck keeps asynchronous dispatch (per-room FIFO, cross-room parallel,
	// live activity updates) but suppresses the instant "⏳ 접수했습니다" chat ack.
	SilentAck bool
	// MaxConcurrentRooms caps concurrent turns running across distinct rooms (default 6).
	MaxConcurrentRooms int
	// AutoSplitTask splits slow human requests in direct:/grp: rooms into task:#N topic rooms.
	AutoSplitTask bool
	// SplitMinRunes optionally requires at least this many runes before auto-splitting.
	// 0 applies DefaultAsyncSplitMinRunes; a negative value disables the minimum length.
	SplitMinRunes int

	// Hub is used to send instant acks, call SplitTaskFromRoom, and update split tasks.
	Hub *hub.Client
	// Activity optionally tracks live working status across concurrent rooms.
	Activity *ActivityStreamer
	// ResponderID resolves the acting peer ID for acks, task split assignees, and activity updates.
	// Defaults to m.ToID (when non-empty) or Hub.PeerID().
	ResponderID func(hub.Message) string
	// OnComplete is an optional callback invoked after inner.HandleMessages finishes for each message.
	OnComplete func(hub.Message, error)
	// Logger receives non-fatal diagnostics.
	Logger func(string)
}

// AsyncAckState records whether an instant ack was posted for one async turn.
// It is created once per turn in executeTurn and shared with the ack goroutine so
// downstream handlers can avoid posting a duplicate "⏳" status for the same turn.
type AsyncAckState struct {
	sent atomic.Bool
}

// MarkSent records that an instant ack was posted (or is being posted) for the turn.
func (s *AsyncAckState) MarkSent() {
	if s != nil {
		s.sent.Store(true)
	}
}

// WasSent reports whether an instant ack was posted for the turn.
func (s *AsyncAckState) WasSent() bool {
	return s != nil && s.sent.Load()
}

type asyncAckStateKey struct{}

// WithAsyncAckState attaches a fresh AsyncAckState to ctx and returns both the
// derived context and the state pointer so callers can share it directly.
func WithAsyncAckState(ctx context.Context) (context.Context, *AsyncAckState) {
	if ctx == nil {
		ctx = context.Background()
	}
	state := &AsyncAckState{}
	return context.WithValue(ctx, asyncAckStateKey{}, state), state
}

// AsyncAckWasSent reports whether an instant ack was already posted for the turn
// carried by ctx. It returns false for contexts without an async ack state.
func AsyncAckWasSent(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	state, ok := ctx.Value(asyncAckStateKey{}).(*AsyncAckState)
	return ok && state.WasSent()
}

type asyncQueuedItem struct {
	ctx context.Context
	msg hub.Message
}

type asyncRoomQueue struct {
	items   []asyncQueuedItem
	running bool
}

// AsyncDispatcher wraps any connect.Handler with per-room FIFO queues, bounded
// cross-room concurrency, slow-turn instant acks, and optional automatic task-topic splitting.
// It implements Handler without requiring any changes to Handler or Daemon.
type AsyncDispatcher struct {
	inner    Handler
	cfg      AsyncReceptionConfig
	activity *ActivityStreamer
	ackDelay time.Duration
	sem      chan struct{}

	mu            sync.Mutex
	queues        map[string]*asyncRoomQueue
	inflight      map[int64]bool
	activeSeq     uint64
	activeCancels map[uint64]context.CancelFunc

	wg sync.WaitGroup
}

var _ Handler = (*AsyncDispatcher)(nil)

// NewAsyncDispatcher constructs an AsyncDispatcher wrapping inner.
func NewAsyncDispatcher(inner Handler, cfg AsyncReceptionConfig) *AsyncDispatcher {
	ackDelay := cfg.AckDelay
	if ackDelay <= 0 {
		ackDelay = DefaultAsyncAckDelay
	}
	maxConc := cfg.MaxConcurrentRooms
	if maxConc <= 0 {
		maxConc = DefaultAsyncMaxConcurrentRooms
	}
	if cfg.SplitMinRunes == 0 {
		cfg.SplitMinRunes = DefaultAsyncSplitMinRunes
	}
	return &AsyncDispatcher{
		inner:         inner,
		cfg:           cfg,
		activity:      cfg.Activity,
		ackDelay:      ackDelay,
		sem:           make(chan struct{}, maxConc),
		queues:        make(map[string]*asyncRoomQueue),
		inflight:      make(map[int64]bool),
		activeCancels: make(map[uint64]context.CancelFunc),
	}
}

// Enabled reports whether asynchronous non-blocking dispatch is enabled.
func (d *AsyncDispatcher) Enabled() bool {
	return d != nil && d.cfg.Enabled
}

// Wait blocks until all currently queued and running async turns finish.
func (d *AsyncDispatcher) Wait() {
	if d == nil {
		return
	}
	d.wg.Wait()
}

func (d *AsyncDispatcher) logf(format string, args ...any) {
	if d != nil && d.cfg.Logger != nil {
		d.cfg.Logger(fmt.Sprintf(format, args...))
	}
}

// HandleMessages claims each message, routes it to its per-room FIFO queue, starts
// a room worker if needed, and returns nil immediately when Enabled is true.
// When Enabled is false, it delegates synchronously to inner.HandleMessages.
func (d *AsyncDispatcher) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	if d == nil || d.inner == nil {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if !d.cfg.Enabled {
		return d.inner.HandleMessages(ctx, msgs)
	}
	for _, m := range msgs {
		if !d.claimMessage(m) {
			continue
		}
		rKey := roomKey(m)
		d.mu.Lock()
		q := d.queues[rKey]
		if q == nil {
			q = &asyncRoomQueue{}
			d.queues[rKey] = q
		}
		q.items = append(q.items, asyncQueuedItem{ctx: ctx, msg: m})
		if !q.running {
			q.running = true
			d.wg.Add(1)
			go d.runRoomWorker(rKey, q)
		}
		d.mu.Unlock()
	}
	return nil
}

// Interrupt cancels all active worker turn contexts and forwards the interrupt to inner.
func (d *AsyncDispatcher) Interrupt(reason string) {
	if d == nil {
		return
	}
	d.mu.Lock()
	cancels := make([]context.CancelFunc, 0, len(d.activeCancels))
	for _, cancel := range d.activeCancels {
		cancels = append(cancels, cancel)
	}
	d.mu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
	if d.inner != nil {
		d.inner.Interrupt(reason)
	}
}

func (d *AsyncDispatcher) claimMessage(m hub.Message) bool {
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

func (d *AsyncDispatcher) releaseMessage(m hub.Message) {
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

func (d *AsyncDispatcher) runRoomWorker(rKey string, q *asyncRoomQueue) {
	defer d.wg.Done()
	for {
		d.mu.Lock()
		if len(q.items) == 0 {
			q.running = false
			delete(d.queues, rKey)
			d.mu.Unlock()
			return
		}
		item := q.items[0]
		q.items = q.items[1:]
		d.mu.Unlock()

		if item.ctx.Err() != nil {
			d.releaseMessage(item.msg)
			continue
		}

		// Acquire cross-room concurrency slot while preserving strict per-room FIFO ordering.
		select {
		case d.sem <- struct{}{}:
			d.executeTurn(item)
		case <-item.ctx.Done():
			d.releaseMessage(item.msg)
		}
	}
}

func (d *AsyncDispatcher) executeTurn(item asyncQueuedItem) {
	defer func() { <-d.sem }()
	defer d.releaseMessage(item.msg)

	m := item.msg
	room := roomKey(m)
	responderID := d.resolveResponderID(m)

	turnCtx, turnCancel := context.WithCancel(item.ctx)
	turnCtx, ackState := WithAsyncAckState(turnCtx)
	d.mu.Lock()
	d.activeSeq++
	seq := d.activeSeq
	d.activeCancels[seq] = turnCancel
	d.mu.Unlock()
	defer func() {
		turnCancel()
		d.mu.Lock()
		delete(d.activeCancels, seq)
		d.mu.Unlock()
	}()

	var lease *ActivityLease
	if d.activity != nil && responderID != "" {
		lease = d.activity.Begin(turnCtx, responderID, defaultWorkingPhase)
		defer d.activity.End(context.Background(), lease)
	}

	doneCh := make(chan struct{})
	ackDoneCh := make(chan struct{})
	var (
		splitMu     sync.Mutex
		splitTaskID int64
		splitRoomID string
	)

	if d.cfg.Hub != nil && (!d.cfg.SilentAck || d.shouldAutoSplit(m, responderID)) && isHumanAsyncMessage(m, responderID) {
		go func() {
			defer close(ackDoneCh)
			timer := time.NewTimer(d.ackDelay)
			defer timer.Stop()
			select {
			case <-doneCh:
				return
			case <-turnCtx.Done():
				return
			case <-timer.C:
			}
			select {
			case <-doneCh:
				return
			case <-turnCtx.Done():
				return
			default:
			}
			tid, trid := d.sendSlowAckOrSplit(turnCtx, ackState, m, room, responderID)
			if tid > 0 {
				splitMu.Lock()
				splitTaskID = tid
				splitRoomID = trid
				splitMu.Unlock()
			}
		}()
	} else {
		close(ackDoneCh)
	}

	err := d.inner.HandleMessages(turnCtx, []hub.Message{m})
	close(doneCh)
	<-ackDoneCh

	splitMu.Lock()
	tid := splitTaskID
	trid := splitRoomID
	splitMu.Unlock()

	if tid > 0 && d.cfg.Hub != nil {
		updCtx, updCancel := context.WithTimeout(context.Background(), defaultAsyncUpdateTaskTimeout)
		if err != nil {
			_, updErr := d.cfg.Hub.UpdateTask(updCtx, tid, map[string]string{
				"latest_update": textutil.TruncateRunes("처리 중 오류: "+err.Error(), 300),
			})
			if updErr != nil {
				d.logf("async_dispatch: update split task #%d on error failed: %v", tid, updErr)
			}
		} else {
			note := "백그라운드 처리 완료"
			if trid != "" {
				note = fmt.Sprintf("백그라운드 처리 완료 (%s)", trid)
			}
			_, updErr := d.cfg.Hub.UpdateTask(updCtx, tid, map[string]string{
				"status":        "done",
				"latest_update": note,
			})
			if updErr != nil {
				d.logf("async_dispatch: update split task #%d on completion failed: %v", tid, updErr)
			}
		}
		updCancel()
	}

	if d.cfg.OnComplete != nil {
		d.cfg.OnComplete(m, err)
	}
	if err != nil {
		d.logf("async_dispatch: room=%s msg=%d error: %v", room, m.ID, err)
	}
}

func (d *AsyncDispatcher) resolveResponderID(m hub.Message) string {
	if d.cfg.ResponderID != nil {
		if id := strings.TrimSpace(d.cfg.ResponderID(m)); id != "" {
			return id
		}
	}
	if id := strings.TrimSpace(m.ToID); id != "" && !strings.EqualFold(id, "all") {
		return id
	}
	if d.cfg.Hub != nil {
		return strings.TrimSpace(d.cfg.Hub.PeerID())
	}
	return ""
}

func (d *AsyncDispatcher) shouldAutoSplit(m hub.Message, responderID string) bool {
	if !d.cfg.AutoSplitTask || d.cfg.Hub == nil {
		return false
	}
	if !isHumanAsyncMessage(m, responderID) {
		return false
	}
	// Never split empty, task:*, peer:*, broadcast (all), or unknown rooms.
	rawRoom := strings.TrimSpace(m.RoomID)
	scope, _ := ClassifyRoomScope(rawRoom)
	if scope != RoomScopeDirect && scope != RoomScopeGroup {
		return false
	}
	if d.cfg.SplitMinRunes > 0 && utf8.RuneCountInString(strings.TrimSpace(m.Text)) < d.cfg.SplitMinRunes {
		return false
	}
	return true
}

func (d *AsyncDispatcher) sendSlowAckOrSplit(ctx context.Context, ackState *AsyncAckState, m hub.Message, room, responderID string) (int64, string) {
	ackCtx, cancel := context.WithTimeout(ctx, defaultAsyncAckHTTPTimeout)
	defer cancel()

	if d.shouldAutoSplit(m, responderID) {
		sourceRoom := strings.TrimSpace(m.RoomID)
		notifyBots := false
		postSourceNotice := true
		var assignees []string
		if responderID != "" {
			assignees = []string{responderID}
		}
		res, err := d.cfg.Hub.SplitTaskFromRoom(ackCtx, hub.SplitTaskFromRoomRequest{
			SourceRoomID:         sourceRoom,
			Title:                autoSplitTaskTitle(m.Text),
			Assignees:            assignees,
			ContextMode:          "from_message",
			AnchorMessageID:      m.ID,
			NotifyBots:           &notifyBots,
			SkipRequesterTrigger: true,
			PostSourceNotice:     &postSourceNotice,
			FromID:               responderID,
		})
		if err == nil && res.Task.ID > 0 {
			taskID := res.Task.ID
			taskRoomID := strings.TrimSpace(res.Room.ID)
			if taskRoomID == "" {
				taskRoomID = fmt.Sprintf("task:%d", taskID)
			}
			if d.activity != nil && responderID != "" {
				d.activity.Update(responderID, fmt.Sprintf("업무 #%d 처리 중", taskID))
			}
			if !d.cfg.SilentAck {
				ackText := fmt.Sprintf("⏳ 접수했습니다 — 업무 #%d로 분리해 백그라운드에서 진행 중입니다. 다른 지시도 바로 주셔도 됩니다.", taskID)
				d.sendAckMessage(ackCtx, ackState, responderID, m, room, ackText)
			} else if ackState != nil {
				// The split itself already surfaced the task (source notice card, task board,
				// live activity badge), so stay silent in chat while still signalling the
				// handler that this long turn was acknowledged to avoid a duplicate ⏳ notice.
				ackState.MarkSent()
			}
			return taskID, taskRoomID
		}
		if err != nil {
			d.logf("async_dispatch: SplitTaskFromRoom failed for room %s (falling back to plain ack): %v", room, err)
		}
	}

	if d.cfg.SilentAck {
		// SilentAck operators want zero mechanical chat acks; never fall back to a
		// plain ⏳ message and never claim the turn was acknowledged.
		return 0, ""
	}

	plainAck := "⏳ 접수했습니다 — 백그라운드에서 진행 중입니다. 완료되는 대로 바로 보고드리겠습니다."
	d.sendAckMessage(ackCtx, ackState, responderID, m, room, plainAck)
	return 0, ""
}

func (d *AsyncDispatcher) sendAckMessage(ctx context.Context, ackState *AsyncAckState, responderID string, m hub.Message, room, text string) {
	if d.cfg.Hub == nil || strings.TrimSpace(text) == "" {
		return
	}
	// Mark before the HTTP call returns so a fast handler can never race the ack
	// goroutine and post a duplicate ⏳ fallback for the same turn.
	ackState.MarkSent()
	toID := strings.TrimSpace(m.FromID)
	if toID == "" {
		toID = "human"
	}
	var err error
	if responderID != "" {
		_, err = d.cfg.Hub.SendMessageAsReply(ctx, responderID, toID, room, m.ID, text, false, nil)
	} else {
		_, err = d.cfg.Hub.SendMessage(ctx, toID, text, room, m.ID, false, nil)
	}
	if err != nil {
		d.logf("async_dispatch: send ack failed (room=%s msg=%d): %v", room, m.ID, err)
	}
}

func isHumanAsyncMessage(m hub.Message, responderID string) bool {
	fromID := strings.TrimSpace(m.FromID)
	if fromID == "" {
		return false
	}
	if responderID != "" && fromID == strings.TrimSpace(responderID) {
		return false
	}
	fromKind := strings.ToLower(strings.TrimSpace(m.FromKind))
	if fromKind == "openbot" || fromKind == "openbot-host" || fromKind == "bot" || fromKind == "system" {
		return false
	}
	if strings.HasPrefix(strings.TrimSpace(m.RoomID), "peer:") {
		return false
	}
	if !IsHumanSender(m) {
		return false
	}
	trimmed := strings.TrimSpace(m.Text)
	if trimmed == "" || hub.IsInterruptText(trimmed) || hub.IsResetText(trimmed) {
		return false
	}
	for _, prefix := range []string{"⏳", "📨", "⏹", "[ROOM ", "[자동", "[시스템"} {
		if strings.HasPrefix(trimmed, prefix) {
			return false
		}
	}
	return true
}

func autoSplitTaskTitle(text string) string {
	for _, rawLine := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		line := strings.Join(strings.Fields(rawLine), " ")
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[Room:") || strings.HasPrefix(line, "[ROOM ") {
			continue
		}
		return textutil.TruncateRunes(line, maxAutoSplitTitleRunes)
	}
	return "백그라운드 요청"
}
