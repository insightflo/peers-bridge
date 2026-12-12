package connect

import (
	"context"
	"fmt"
	"regexp"
	"sort"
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
	DefaultAsyncSplitDelay         = 60 * time.Second
	DefaultAsyncMaxConcurrentRooms = 6
	defaultAsyncAckHTTPTimeout     = 10 * time.Second
	defaultAsyncUpdateTaskTimeout  = 5 * time.Second
	// maxAutoSplitTitleRunes keeps auto-split task room titles compact: a title
	// reads like a work item, not like the raw spoken sentence that triggered it.
	maxAutoSplitTitleRunes = 28
	// autoSplitTitleMinCoreRunes is the shortest core left behind after trimming
	// conversational chatter (e.g. "수정해줘" -> "수정").
	autoSplitTitleMinCoreRunes = 2

	// DefaultAsyncSplitMinRunes is the minimum message length required before
	// auto-splitting a slow human request into a task:#N room by default. It keeps
	// one-word replies like "응" from spawning bogus task rooms on a slow turn.
	DefaultAsyncSplitMinRunes = 12

	// maxCasualQuestionRunes bounds the conversational-question guard: short
	// questions without an action keyword are chat, not task-board work items.
	maxCasualQuestionRunes = 80
)

// autoSplitWorkKeywords lists explicit work/action markers that make a short
// question eligible for auto-split (e.g. "이 버그 수정해줄 수 있어?").
var autoSplitWorkKeywords = []string{
	"구현", "수정", "고쳐", "배포", "만들어", "적용", "리팩", "빌드", "작성",
	"분석", "조사", "정리", "삭제", "추가",
	"implement", "fix", "deploy", "build", "create", "refactor", "write",
	"analyze", "investigate",
}

// autoSplitChromeGlyphs are terminal chrome/activity glyphs that must never be
// mistaken for a human work request.
var autoSplitChromeGlyphs = []string{
	"└", "⎿", "⢿", "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏",
}

// AsyncReceptionConfig configures AsyncDispatcher behavior.
// A zero-value config has Enabled=false, preserving 100% synchronous backwards compatibility.
type AsyncReceptionConfig struct {
	// Enabled turns on non-blocking instant reception and per-room parallel workers.
	Enabled bool
	// AckDelay is how long a turn may run before sending an instant ack (default 15s).
	AckDelay time.Duration
	// SplitDelay is how long a turn may run before auto-splitting it into a task:#N
	// room (default 60s). When zero it inherits an explicitly set AckDelay for
	// backward compatibility, otherwise DefaultAsyncSplitDelay applies.
	SplitDelay time.Duration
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

// AsyncSplitState records the task:#N room an async turn was split into while
// the turn is still running. It is created once per turn in executeTurn and
// shared with the split goroutine so in-flight handlers can route their final
// reply into the newly created task room instead of the source room.
type AsyncSplitState struct {
	mu     sync.RWMutex
	taskID int64
	roomID string
}

// Set records the split task and room for the turn.
func (s *AsyncSplitState) Set(taskID int64, roomID string) {
	if s == nil {
		return
	}
	s.mu.Lock()
	s.taskID = taskID
	s.roomID = strings.TrimSpace(roomID)
	s.mu.Unlock()
}

// Get returns the split task and room (zero values when the turn was not split).
func (s *AsyncSplitState) Get() (int64, string) {
	if s == nil {
		return 0, ""
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.taskID, s.roomID
}

type asyncSplitStateKey struct{}

// WithAsyncSplitState attaches a fresh AsyncSplitState to ctx and returns both the
// derived context and the state pointer so callers can share it directly.
func WithAsyncSplitState(ctx context.Context) (context.Context, *AsyncSplitState) {
	if ctx == nil {
		ctx = context.Background()
	}
	state := &AsyncSplitState{}
	return context.WithValue(ctx, asyncSplitStateKey{}, state), state
}

// AsyncSplitRoom returns the task:#N room the turn carried by ctx was split into,
// or "" when the turn has not been split (yet).
func AsyncSplitRoom(ctx context.Context) string {
	if ctx == nil {
		return ""
	}
	state, ok := ctx.Value(asyncSplitStateKey{}).(*AsyncSplitState)
	if !ok || state == nil {
		return ""
	}
	_, roomID := state.Get()
	return roomID
}

// AsyncReplyRoom returns the split task:#N room when the turn carried by ctx was
// split mid-flight, otherwise it returns fallbackRoom verbatim. Handlers use it
// for their final reply so an auto-split turn never leaves the task room empty.
func AsyncReplyRoom(ctx context.Context, fallbackRoom string) string {
	if roomID := AsyncSplitRoom(ctx); roomID != "" {
		return roomID
	}
	return fallbackRoom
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
	// splitDelay is deliberately decoupled from ackDelay so a short ack never
	// implies an aggressive task-board split on casual conversational turns.
	splitDelay time.Duration
	sem        chan struct{}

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
	splitDelay := cfg.SplitDelay
	if splitDelay <= 0 {
		// Backward compatibility: an explicit AckDelay (including --async-ack-delay)
		// keeps driving the split timer unless SplitDelay is set explicitly.
		if cfg.AckDelay > 0 {
			splitDelay = cfg.AckDelay
		} else {
			splitDelay = DefaultAsyncSplitDelay
		}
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
		splitDelay:    splitDelay,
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
	turnCtx, splitState := WithAsyncSplitState(turnCtx)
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
			// wait sleeps for dur and reports whether the turn already ended.
			wait := func(dur time.Duration) bool {
				if dur <= 0 {
					return false
				}
				timer := time.NewTimer(dur)
				defer timer.Stop()
				select {
				case <-doneCh:
					return true
				case <-turnCtx.Done():
					return true
				case <-timer.C:
					return false
				}
			}
			// stillRunning re-checks the turn after a timer fires, before any ack
			// or split is attempted, so a fast turn never posts stale chrome.
			stillRunning := func() bool {
				select {
				case <-doneCh:
					return false
				case <-turnCtx.Done():
					return false
				default:
					return true
				}
			}
			// recordSplit publishes the split task/room to executeTurn under splitMu.
			recordSplit := func(tid int64, trid string) {
				if tid <= 0 {
					return
				}
				splitState.Set(tid, trid)
				splitMu.Lock()
				splitTaskID = tid
				splitRoomID = trid
				splitMu.Unlock()
			}
			autoSplit := d.shouldAutoSplit(m, responderID)

			switch {
			case autoSplit && d.cfg.SilentAck:
				// Silent operators keep zero chat noise: wait the (longer) split delay,
				// then split quietly.
				if wait(d.splitDelay) || !stillRunning() {
					return
				}
				tid, trid := d.sendSlowAckOrSplit(turnCtx, ackState, m, room, responderID)
				recordSplit(tid, trid)
			case autoSplit && d.splitDelay > d.ackDelay:
				// Acknowledge quickly, then split later only if the turn is still running.
				if wait(d.ackDelay) || !stillRunning() {
					return
				}
				d.sendPlainAck(turnCtx, ackState, responderID, m, room)
				if wait(d.splitDelay-d.ackDelay) || !stillRunning() {
					return
				}
				tid, trid := d.splitAutoTask(turnCtx, ackState, m, room, responderID)
				recordSplit(tid, trid)
			default:
				// Split (when enabled) and/or plain ack share the single ack delay.
				if wait(d.ackDelay) || !stillRunning() {
					return
				}
				tid, trid := d.sendSlowAckOrSplit(turnCtx, ackState, m, room, responderID)
				recordSplit(tid, trid)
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
			// Background work finishing is NOT completion: the task stays
			// `in_progress` and only its heartbeat note is refreshed. A human owns
			// the `review`/`done` transition through an explicit status change.
			note := "백그라운드 응답 도착"
			if trid != "" {
				note = fmt.Sprintf("백그라운드 응답 도착 (%s)", trid)
			}
			_, updErr := d.cfg.Hub.UpdateTask(updCtx, tid, map[string]string{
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
	// Short conversational questions and terminal chrome echoes are chat, not
	// task-board work items; never spawn a task:#N room for them.
	if looksLikeCasualQuestion(m.Text) {
		return false
	}
	return true
}

// looksLikeCasualQuestion reports whether a message is a short conversational
// question or terminal chrome echo that must never auto-split into a task room.
// Real action requests ("허더 버그 수정해줄 수 있어?") stay eligible because they
// carry an explicit work/action keyword.
func looksLikeCasualQuestion(text string) bool {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return false
	}

	if first := firstMeaningfulLine(trimmed); first != "" {
		for _, glyph := range autoSplitChromeGlyphs {
			if strings.HasPrefix(first, glyph) {
				return true
			}
		}
	}

	isQuestion := strings.HasSuffix(trimmed, "?") || strings.HasSuffix(trimmed, "？")
	if !isQuestion || utf8.RuneCountInString(trimmed) >= maxCasualQuestionRunes {
		return false
	}
	lower := strings.ToLower(trimmed)
	for _, kw := range autoSplitWorkKeywords {
		if strings.Contains(lower, kw) {
			return false
		}
	}
	return true
}

// firstMeaningfulLine returns the first non-empty line that is not a room header
// prefix, trimmed of surrounding whitespace.
func firstMeaningfulLine(text string) string {
	for _, rawLine := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[Room:") || strings.HasPrefix(line, "[ROOM ") {
			continue
		}
		return line
	}
	return ""
}

func (d *AsyncDispatcher) sendSlowAckOrSplit(ctx context.Context, ackState *AsyncAckState, m hub.Message, room, responderID string) (int64, string) {
	if d.shouldAutoSplit(m, responderID) {
		taskID, taskRoomID := d.splitAutoTask(ctx, ackState, m, room, responderID)
		if taskID > 0 {
			if !d.cfg.SilentAck {
				ackCtx, cancel := context.WithTimeout(ctx, defaultAsyncAckHTTPTimeout)
				defer cancel()
				ackText := formatSplitAckText(taskID, taskRoomID)
				d.sendAckMessage(ackCtx, ackState, responderID, m, room, ackText)
			}
			return taskID, taskRoomID
		}
	}

	if d.cfg.SilentAck {
		// SilentAck operators want zero mechanical chat acks; never fall back to a
		// plain ⏳ message and never claim the turn was acknowledged.
		return 0, ""
	}

	d.sendPlainAck(ctx, ackState, responderID, m, room)
	return 0, ""
}

// formatSplitAckText renders the immediate split notice. It always names the
// dedicated task:#N room so the user knows where progress and the final reply
// will arrive, while keeping the "업무 #%d" wording other surfaces reference.
func formatSplitAckText(taskID int64, taskRoomID string) string {
	if room := strings.TrimSpace(taskRoomID); room != "" {
		return fmt.Sprintf("⏳ 접수했습니다 — 업무 #%d(%s) 전용 업무방으로 분리해 진행 중입니다. 진행 상황과 최종 답변은 해당 업무방으로 안내해 드릴게요. 다른 지시도 바로 주셔도 됩니다.", taskID, room)
	}
	return fmt.Sprintf("⏳ 접수했습니다 — 업무 #%d 전용 업무방으로 분리해 진행 중입니다. 진행 상황과 최종 답변은 해당 업무방으로 안내해 드릴게요. 다른 지시도 바로 주셔도 됩니다.", taskID)
}

// sendPlainAck posts the generic ⏳ instant ack for a slow turn.
func (d *AsyncDispatcher) sendPlainAck(ctx context.Context, ackState *AsyncAckState, responderID string, m hub.Message, room string) {
	ackCtx, cancel := context.WithTimeout(ctx, defaultAsyncAckHTTPTimeout)
	defer cancel()
	plainAck := "⏳ 접수했습니다 — 백그라운드에서 진행 중입니다. 완료되는 대로 바로 보고드리겠습니다."
	d.sendAckMessage(ackCtx, ackState, responderID, m, room, plainAck)
}

// splitAutoTask performs only the task-board split (no chat message) and returns
// the new task and room IDs, or (0, "") when the split did not happen.
func (d *AsyncDispatcher) splitAutoTask(ctx context.Context, ackState *AsyncAckState, m hub.Message, room, responderID string) (int64, string) {
	if !d.shouldAutoSplit(m, responderID) {
		return 0, ""
	}
	ackCtx, cancel := context.WithTimeout(ctx, defaultAsyncAckHTTPTimeout)
	defer cancel()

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
	if err != nil {
		d.logf("async_dispatch: SplitTaskFromRoom failed for room %s (falling back to plain ack): %v", room, err)
		return 0, ""
	}
	if res.Task.ID <= 0 {
		return 0, ""
	}
	taskID := res.Task.ID
	taskRoomID := strings.TrimSpace(res.Room.ID)
	if taskRoomID == "" {
		taskRoomID = fmt.Sprintf("task:%d", taskID)
	}
	if d.activity != nil && responderID != "" {
		d.activity.Update(responderID, fmt.Sprintf("업무 #%d 처리 중", taskID))
	}
	if d.cfg.SilentAck && ackState != nil {
		// The split itself already surfaced the task (source notice card, task board,
		// live activity badge), so stay silent in chat while still signalling the
		// handler that this long turn was acknowledged to avoid a duplicate ⏳ notice.
		ackState.MarkSent()
	}
	return taskID, taskRoomID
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

// autoSplitCutset is the punctuation every title-shaping step trims, so
// normalisation, chatter trimming and the word-boundary cap agree.
const autoSplitCutset = " \t\n\r.,!?…~·:;、。\"'()]"

// autoSplitURLRe matches inline URLs so they never leak into a task room title.
var autoSplitURLRe = regexp.MustCompile(`https?://\S+`)

// autoSplitHeaderPrefixes are transport/gateway header lines that carry no task
// intent (lower-cased prefix match).
var autoSplitHeaderPrefixes = []string{"[room:", "[room ", "[peers-bridge ", "[자동", "[시스템"}

// autoSplitLeadFillers are conversational / STT lead-in fillers stripped
// iteratively from the front of the candidate title. They are matched only on a
// word boundary, so "그" never eats the "그" of "그리고" or "그래서".
var autoSplitLeadFillers = normalizeAutoSplitTokens([]string{
	"아", "어", "음", "응", "네", "예", "그",
	"저기", "있잖아", "잠깐만", "근데", "그런데", "그리고", "그다음에",
	"일단", "혹시", "지금", "방금", "이거", "그거",
	"그니까", "그러니까", "그래서",
	"hey", "hi", "well", "so", "and", "also", "actually", "please",
})

// autoSplitTrailChatter are polite / filler endings trimmed from the end of the
// candidate title when a clear core survives.
var autoSplitTrailChatter = normalizeAutoSplitTokens([]string{
	"해줘요", "해주세요", "해줘", "해 줘", "부탁해요", "부탁해", "좀",
	"거든", "잖아", "같아", "같거든", "말이야", "보여주잖아", "있잖아",
})

// autoSplitConcreteMarkers are nouns that make a clause worth putting on the
// task board, as opposed to a vague lead-in such as "허브봇 좀 이상한데".
var autoSplitConcreteMarkers = []string{
	"점검", "미응답", "미완료", "완료", "버그", "오류", "에러", "로그",
	"목록", "화면", "서버", "데이터", "설정", "알림", "캐시", "테스트",
	"배포", "수정", "추가", "삭제", "정리", "확인", "api", "ttl", "db",
}

// autoSplitVagueMarkers weaken a clause: these are complaints / hedges without
// any actionable content of their own.
var autoSplitVagueMarkers = []string{"이상한데", "이상해", "이상하다", "뭔가", "어때", "어떻게", "좀"}

// autoSplitConnectives are Korean clause boundaries used only when the sentence
// candidates are still too long to fit a concise title.
var autoSplitConnectives = []string{"는데 ", "거든", "잖아", "니까 "}

// normalizeAutoSplitTokens trims trailing punctuation from filler tokens and
// sorts them longest-first so "그러니까" wins over "그".
func normalizeAutoSplitTokens(raw []string) []string {
	out := make([]string, 0, len(raw))
	for _, tok := range raw {
		tok = strings.TrimSpace(tok)
		tok = strings.TrimRight(tok, ".,!?…~·")
		if tok == "" {
			continue
		}
		out = append(out, tok)
	}
	sort.SliceStable(out, func(i, j int) bool {
		return utf8.RuneCountInString(out[i]) > utf8.RuneCountInString(out[j])
	})
	return out
}

// isAutoSplitTitleBoundary reports whether r separates a filler token from the
// meaningful text that follows it.
func isAutoSplitTitleBoundary(r rune) bool {
	switch r {
	case ' ', '\t', '\n', ',', '.', '!', '?', '~', '…', '·', ':', ';', '、', '。', ')', ']', '"', '\'', '\r':
		return true
	}
	return false
}

// stripAutoSplitLeadFillers removes conversational / STT lead-in fillers from the
// front of s, one token at a time, until no filler matches.
func stripAutoSplitLeadFillers(s string) string {
	for {
		trimmed := strings.TrimLeft(s, " \t\n\r,.!?…~·:;")
		low := strings.ToLower(trimmed)
		matched := false
		for _, filler := range autoSplitLeadFillers {
			fl := strings.ToLower(filler)
			if !strings.HasPrefix(low, fl) {
				continue
			}
			rest := trimmed[len(fl):]
			if rest != "" {
				r, _ := utf8.DecodeRuneInString(rest)
				if !isAutoSplitTitleBoundary(r) {
					continue
				}
			}
			s = strings.TrimLeft(rest, " \t\n\r,.!?…~·:;")
			matched = true
			break
		}
		if !matched {
			return trimmed
		}
	}
}

// trimAutoSplitTrailingChatter drops trailing punctuation and polite / filler
// endings while a clear core remains.
func trimAutoSplitTrailingChatter(s string) string {
	for {
		s = strings.TrimRight(s, autoSplitCutset)
		if s == "" {
			return ""
		}
		low := strings.ToLower(s)
		trimmed := false
		for _, chatter := range autoSplitTrailChatter {
			cl := strings.ToLower(chatter)
			if !strings.HasSuffix(low, cl) {
				continue
			}
			core := strings.TrimRight(s[:len(s)-len(cl)], autoSplitCutset)
			if utf8.RuneCountInString(core) < autoSplitTitleMinCoreRunes {
				continue
			}
			s = core
			trimmed = true
			break
		}
		if !trimmed {
			return s
		}
	}
}

// splitAutoSplitSentences splits on sentence terminators. A "." only ends a
// sentence when whitespace or the end of the text follows it, so dotted tokens
// such as hostnames survive intact.
func splitAutoSplitSentences(s string) []string {
	runes := []rune(s)
	var out []string
	var b strings.Builder
	flush := func() {
		segment := strings.Trim(b.String(), autoSplitCutset)
		b.Reset()
		if segment != "" {
			out = append(out, segment)
		}
	}
	for i, r := range runes {
		terminator := false
		switch r {
		case '\n', '\r', '。':
			terminator = true
		case '.', '!', '?', '！', '？':
			terminator = i == len(runes)-1 || runes[i+1] == ' ' || runes[i+1] == '\t' || runes[i+1] == '\n'
		}
		if terminator {
			flush()
			continue
		}
		b.WriteRune(r)
	}
	flush()
	return out
}

// firstAutoSplitConnective returns the earliest byte index of a Korean
// connective boundary in s (and its byte length), or (-1, 0).
func firstAutoSplitConnective(s string) (int, int) {
	bestIdx, bestLen := -1, 0
	for _, marker := range autoSplitConnectives {
		search := 0
		for search <= len(s)-len(marker) {
			rel := strings.Index(s[search:], marker)
			if rel < 0 {
				break
			}
			idx := search + rel
			if utf8.RuneStart(s[idx]) {
				if bestIdx < 0 || idx < bestIdx {
					bestIdx, bestLen = idx, len(marker)
				}
				break
			}
			search = idx + 1
		}
	}
	return bestIdx, bestLen
}

// splitAutoSplitConnectives splits s at Korean connective boundaries, keeping
// each boundary attached to the clause it closes.
func splitAutoSplitConnectives(s string) []string {
	var out []string
	rest := s
	for {
		idx, length := firstAutoSplitConnective(rest)
		if idx <= 0 {
			if seg := strings.TrimSpace(rest); seg != "" {
				out = append(out, seg)
			}
			return out
		}
		cut := idx + length
		if seg := strings.TrimSpace(rest[:cut]); seg != "" {
			out = append(out, seg)
		}
		rest = rest[cut:]
	}
}

// autoSplitClauseScore ranks how actionable / informative a clause is. Concrete
// details and work markers win over vague complaints.
func autoSplitClauseScore(clause string) int {
	low := strings.ToLower(clause)
	score := 0
	for _, kw := range autoSplitWorkKeywords {
		if strings.Contains(low, kw) {
			score += 4
			break
		}
	}
	for _, kw := range autoSplitConcreteMarkers {
		if strings.Contains(low, kw) {
			score += 3
		}
	}
	if strings.ContainsAny(clause, "0123456789") {
		score += 2
	}
	for _, kw := range autoSplitVagueMarkers {
		if strings.Contains(low, kw) {
			score -= 2
		}
	}
	if score < 0 {
		score = 0
	}
	return score
}

// bestAutoSplitClause cleans every candidate clause and returns the most
// informative one (earliest wins on a tie).
func bestAutoSplitClause(clauses []string) string {
	best := ""
	bestScore := -1
	for _, raw := range clauses {
		clause := trimAutoSplitTrailingChatter(stripAutoSplitLeadFillers(strings.TrimSpace(raw)))
		if clause == "" {
			continue
		}
		score := autoSplitClauseScore(clause)
		if score > bestScore {
			best, bestScore = clause, score
		}
	}
	return best
}

// selectAutoSplitClause picks the clause that best summarises the request,
// falling back to Korean connective boundaries when the sentence is still long.
func selectAutoSplitClause(text string) string {
	best := bestAutoSplitClause(splitAutoSplitSentences(text))
	if best == "" {
		return ""
	}
	if utf8.RuneCountInString(best) > maxAutoSplitTitleRunes {
		if sub := bestAutoSplitClause(splitAutoSplitConnectives(best)); sub != "" {
			return sub
		}
	}
	return best
}

// capAutoSplitTitleRunes trims a title to maxAutoSplitTitleRunes on a word
// boundary, appending "…" only when something was actually cut. Rune-safe.
func capAutoSplitTitleRunes(s string) string {
	runes := []rune(s)
	if len(runes) <= maxAutoSplitTitleRunes {
		return s
	}
	limit := maxAutoSplitTitleRunes - 1
	cut := -1
	for i := limit; i > 0; i-- {
		if runes[i] == ' ' || runes[i] == '\t' {
			cut = i
			break
		}
	}
	var head string
	if cut > 0 {
		head = strings.TrimRight(string(runes[:cut]), autoSplitCutset)
	} else {
		// A single token longer than the cap: the only case where a chop is fine.
		head = string(runes[:limit])
	}
	if head == "" {
		head = string(runes[:limit])
	}
	return head + "…"
}

// stripAutoSplitURLs drops inline URLs when meaningful words surround them and
// falls back to the bare hostname when the URL is all there is.
func stripAutoSplitURLs(line string) string {
	locs := autoSplitURLRe.FindAllStringIndex(line, -1)
	if len(locs) == 0 {
		return line
	}
	stripped := strings.Join(strings.Fields(autoSplitURLRe.ReplaceAllString(line, " ")), " ")
	if utf8.RuneCountInString(strings.Trim(stripped, autoSplitCutset)) >= 2 {
		return stripped
	}
	url := line[locs[0][0]:locs[0][1]]
	url = strings.TrimPrefix(url, "https://")
	url = strings.TrimPrefix(url, "http://")
	if idx := strings.IndexAny(url, "/?#"); idx >= 0 {
		url = url[:idx]
	}
	url = strings.TrimPrefix(url, "www.")
	url = strings.TrimSpace(url)
	if url == "" {
		return stripped
	}
	return url
}

// autoSplitTaskTitle derives a concise task room title from the raw human text
// that triggered the split. It is fully deterministic (no LLM, no network):
// normalize, strip STT fillers, pick the most informative clause, drop trailing
// chatter, then cap on a word boundary.
func autoSplitTaskTitle(text string) string {
	line := ""
	for _, rawLine := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		candidate := strings.Join(strings.Fields(rawLine), " ")
		if candidate == "" {
			continue
		}
		low := strings.ToLower(candidate)
		skip := false
		for _, prefix := range autoSplitHeaderPrefixes {
			if strings.HasPrefix(low, prefix) {
				skip = true
				break
			}
		}
		if skip {
			continue
		}
		line = candidate
		break
	}
	if line == "" {
		return "백그라운드 요청"
	}

	line = stripAutoSplitURLs(line)
	clause := selectAutoSplitClause(line)
	if clause == "" {
		clause = stripAutoSplitLeadFillers(line)
	}
	clause = trimAutoSplitTrailingChatter(clause)
	clause = strings.Join(strings.Fields(clause), " ")
	if clause == "" {
		return "백그라운드 요청"
	}
	return capAutoSplitTitleRunes(clause)
}
