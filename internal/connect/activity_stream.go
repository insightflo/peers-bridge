package connect

import (
	"context"
	"fmt"
	"log"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/textutil"
)

const (
	defaultActivityInterval = 25 * time.Second
	maxActivityDetailRunes  = 120
	defaultWorkingPhase     = "작업 중"
	defaultBackgroundPhase  = "백그라운드 작업 대기 중"

	// Broker activity states emitted by ActivityStreamer.
	// NOTE: Never emit "waiting" — broker transitions tasks to review on "waiting"
	// and expires it after 2 minutes. Always emit "working" or "idle".
	activityStateWorking = "working"
	activityStateIdle    = "idle"
)

// ActivitySender is the minimal activity transport interface, implemented directly by *hub.Client.
type ActivitySender interface {
	SetActivityAs(ctx context.Context, peerID, state, detail string) (map[string]any, error)
}

// ChildActivityBatchSender is an optional extension implemented by *hub.Client
// for batching host + child peer activity updates into a single POST /activity call.
type ChildActivityBatchSender interface {
	SetChildActivities(ctx context.Context, hostID, hostActivity, hostDetail string, children []hub.ChildActivityUpdate) error
}

var (
	_ ActivitySender           = (*hub.Client)(nil)
	_ ChildActivityBatchSender = (*hub.Client)(nil)
)

// ActivityStreamerConfig configures an ActivityStreamer.
type ActivityStreamerConfig struct {
	Sender   ActivitySender
	HostID   string        // Optional: when set and Sender implements ChildActivityBatchSender, flushes child activities in batch.
	Interval time.Duration // Refresh interval; defaults to 25s when <= 0.
	Clock    func() time.Time
	Logger   *log.Logger
}

// ActivityLease is an opaque handle for an active unit of work.
// Calling End (either on the lease or via ActivityStreamer.End) is idempotent.
type ActivityLease struct {
	streamer *ActivityStreamer
	peerID   string
	ended    atomic.Bool
}

// End idempotently releases this lease with a background context.
// Prefer ActivityStreamer.End(ctx, lease) when a caller context is available.
func (l *ActivityLease) End() {
	if l == nil || l.streamer == nil {
		return
	}
	l.streamer.End(context.Background(), l)
}

type peerActivityState struct {
	activeCount int
	startedAt   time.Time
	phase       string

	bgHeld      bool
	bgPhase     string
	bgUntil     time.Time
	bgStartedAt time.Time

	lastEmitted string
	lastDetail  string

	// emitMu serializes SetActivityAs emissions for this peerID.
	// Lock ordering: always acquire emitMu BEFORE ActivityStreamer.mu.
	emitMu sync.Mutex
}

// ActivityStreamer maintains refcounted active leases and background holds across peers,
// periodically refreshing "working" status with real elapsed duration in activity_detail
// and transitioning cleanly and idempotently to "idle" when all work finishes.
type ActivityStreamer struct {
	sender      ActivitySender
	batchSender ChildActivityBatchSender
	hostID      string
	interval    time.Duration
	clock       func() time.Time
	logger      *log.Logger

	// flushMu serializes batch FlushHost calls when hostID batch mode is active.
	// Lock ordering: always acquire flushMu BEFORE mu.
	flushMu sync.Mutex

	mu              sync.Mutex
	peers           map[string]*peerActivityState
	hostLastEmitted string
	hostLastDetail  string
}

// NewActivityStreamer constructs an ActivityStreamer from cfg.
func NewActivityStreamer(cfg ActivityStreamerConfig) *ActivityStreamer {
	interval := cfg.Interval
	if interval <= 0 {
		interval = defaultActivityInterval
	}
	clock := cfg.Clock
	if clock == nil {
		clock = time.Now
	}
	hostID := strings.TrimSpace(cfg.HostID)
	var batchSender ChildActivityBatchSender
	if hostID != "" && cfg.Sender != nil {
		if bs, ok := cfg.Sender.(ChildActivityBatchSender); ok {
			batchSender = bs
		}
	}
	return &ActivityStreamer{
		sender:      cfg.Sender,
		batchSender: batchSender,
		hostID:      hostID,
		interval:    interval,
		clock:       clock,
		logger:      cfg.Logger,
		peers:       make(map[string]*peerActivityState),
	}
}

func (s *ActivityStreamer) now() time.Time {
	if s == nil || s.clock == nil {
		return time.Now()
	}
	return s.clock()
}

func (s *ActivityStreamer) getOrCreatePeerLocked(peerID string) *peerActivityState {
	if s.peers == nil {
		s.peers = make(map[string]*peerActivityState)
	}
	p := s.peers[peerID]
	if p == nil {
		p = &peerActivityState{}
		s.peers[peerID] = p
	}
	return p
}

// Begin increments the active refcount for peerID, records startedAt on the 0->1 transition,
// and immediately emits an initial "working" activity update.
func (s *ActivityStreamer) Begin(ctx context.Context, peerID, phase string) *ActivityLease {
	peerID = strings.TrimSpace(peerID)
	if s == nil || peerID == "" {
		return &ActivityLease{}
	}
	if ctx == nil {
		ctx = context.Background()
	}
	now := s.now()
	phase = normalizePhase(phase)

	s.mu.Lock()
	p := s.getOrCreatePeerLocked(peerID)
	if p.activeCount == 0 {
		p.startedAt = now
		if phase == "" {
			phase = defaultWorkingPhase
		}
		p.phase = phase
	} else if phase != "" {
		p.phase = phase
	}
	p.activeCount++
	s.mu.Unlock()

	lease := &ActivityLease{
		streamer: s,
		peerID:   peerID,
	}
	if s.batchSender != nil {
		_ = s.flushHost(ctx, false)
	} else {
		s.syncPeer(ctx, peerID, p, false)
	}
	return lease
}

// Update updates the current phase text for peerID without resetting its elapsed start time.
func (s *ActivityStreamer) Update(peerID, phase string) {
	if s == nil {
		return
	}
	peerID = strings.TrimSpace(peerID)
	phase = normalizePhase(phase)
	if peerID == "" || phase == "" {
		return
	}
	s.mu.Lock()
	if p := s.peers[peerID]; p != nil {
		if p.activeCount > 0 {
			p.phase = phase
		} else if p.bgHeld {
			p.bgPhase = phase
		}
	}
	s.mu.Unlock()
}

// End idempotently releases lease and decrements the peer's active refcount.
// It transitions the peer to "idle" ONLY when active refcount == 0 AND no active background hold exists.
func (s *ActivityStreamer) End(ctx context.Context, lease *ActivityLease) {
	if s == nil || lease == nil {
		return
	}
	if !lease.ended.CompareAndSwap(false, true) {
		return
	}
	if lease.streamer != nil && lease.streamer != s {
		return
	}
	peerID := strings.TrimSpace(lease.peerID)
	if peerID == "" {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}

	s.mu.Lock()
	p := s.peers[peerID]
	if p == nil {
		s.mu.Unlock()
		return
	}
	if p.activeCount > 0 {
		p.activeCount--
	}
	if p.activeCount == 0 {
		p.startedAt = time.Time{}
		p.phase = ""
	}
	s.mu.Unlock()

	if s.batchSender != nil {
		_ = s.flushHost(ctx, false)
	} else {
		s.syncPeer(ctx, peerID, p, false)
	}
}

// HoldBackground keeps peerID visibly "working" with elapsed duration and phase until
// ReleaseBackground is called or until expires (zero until holds until explicit release).
func (s *ActivityStreamer) HoldBackground(ctx context.Context, peerID, phase string, until time.Time) {
	if s == nil {
		return
	}
	peerID = strings.TrimSpace(peerID)
	if peerID == "" {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}
	now := s.now()
	phase = normalizePhase(phase)

	s.mu.Lock()
	p := s.getOrCreatePeerLocked(peerID)
	if !until.IsZero() && !now.Before(until) {
		// Already expired at call time; clear any existing hold rather than activating one.
		p.bgHeld = false
		p.bgPhase = ""
		p.bgUntil = time.Time{}
		p.bgStartedAt = time.Time{}
	} else {
		if !p.bgHeld {
			p.bgStartedAt = now
		}
		p.bgHeld = true
		if phase != "" {
			p.bgPhase = phase
		} else if p.bgPhase == "" {
			p.bgPhase = defaultBackgroundPhase
		}
		p.bgUntil = until
	}
	s.mu.Unlock()

	if s.batchSender != nil {
		_ = s.flushHost(ctx, false)
	} else {
		s.syncPeer(ctx, peerID, p, false)
	}
}

// ReleaseBackground clears any background hold for peerID and transitions to "idle"
// if active refcount == 0.
func (s *ActivityStreamer) ReleaseBackground(ctx context.Context, peerID string) {
	if s == nil {
		return
	}
	peerID = strings.TrimSpace(peerID)
	if peerID == "" {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}

	s.mu.Lock()
	p := s.peers[peerID]
	if p == nil {
		s.mu.Unlock()
		return
	}
	p.bgHeld = false
	p.bgPhase = ""
	p.bgUntil = time.Time{}
	p.bgStartedAt = time.Time{}
	s.mu.Unlock()

	if s.batchSender != nil {
		_ = s.flushHost(ctx, false)
	} else {
		s.syncPeer(ctx, peerID, p, false)
	}
}

// Run periodically refreshes "working" activity details with updated elapsed duration
// and expires overdue background holds until ctx is cancelled.
func (s *ActivityStreamer) Run(ctx context.Context) {
	if s == nil {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}
	ticker := time.NewTicker(s.interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.tick(ctx)
		}
	}
}

// FlushHost sends a single batched POST /activity update when HostID batch mode is configured.
// In non-batch mode it refreshes all tracked peers via SetActivityAs.
func (s *ActivityStreamer) FlushHost(ctx context.Context) error {
	if s == nil {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if s.batchSender != nil {
		return s.flushHost(ctx, true)
	}
	s.tick(ctx)
	return nil
}

func (s *ActivityStreamer) tick(ctx context.Context) {
	if s.batchSender != nil {
		_ = s.flushHost(ctx, true)
		return
	}
	type peerEntry struct {
		id string
		st *peerActivityState
	}
	s.mu.Lock()
	entries := make([]peerEntry, 0, len(s.peers))
	for id, st := range s.peers {
		entries = append(entries, peerEntry{id: id, st: st})
	}
	s.mu.Unlock()

	sort.Slice(entries, func(i, j int) bool { return entries[i].id < entries[j].id })
	for _, entry := range entries {
		if ctx.Err() != nil {
			return
		}
		s.syncPeer(ctx, entry.id, entry.st, true)
	}
}

func computeDesiredPeerActivityLocked(p *peerActivityState, now time.Time) (state, detail string, elapsed time.Duration) {
	if p.bgHeld && !p.bgUntil.IsZero() && !now.Before(p.bgUntil) {
		p.bgHeld = false
		p.bgPhase = ""
		p.bgUntil = time.Time{}
		p.bgStartedAt = time.Time{}
	}
	if p.activeCount > 0 {
		phase := p.phase
		if phase == "" {
			phase = defaultWorkingPhase
		}
		elapsed = nonNegativeElapsed(now, p.startedAt)
		return activityStateWorking, FormatActivityDetail(phase, elapsed), elapsed
	}
	if p.bgHeld {
		phase := p.bgPhase
		if phase == "" {
			phase = defaultBackgroundPhase
		}
		elapsed = nonNegativeElapsed(now, p.bgStartedAt)
		return activityStateWorking, FormatActivityDetail(phase, elapsed), elapsed
	}
	return activityStateIdle, "", 0
}

func nonNegativeElapsed(now, started time.Time) time.Duration {
	if started.IsZero() {
		return 0
	}
	d := now.Sub(started)
	if d < 0 {
		return 0
	}
	return d
}

func (s *ActivityStreamer) syncPeer(ctx context.Context, peerID string, p *peerActivityState, forceWorkingRefresh bool) {
	if s.sender == nil || p == nil {
		return
	}

	p.emitMu.Lock()
	defer p.emitMu.Unlock()

	s.mu.Lock()
	state, detail, _ := computeDesiredPeerActivityLocked(p, s.now())
	shouldEmit := false
	switch state {
	case activityStateWorking:
		shouldEmit = forceWorkingRefresh || p.lastEmitted != activityStateWorking || p.lastDetail != detail
	case activityStateIdle:
		shouldEmit = p.lastEmitted == activityStateWorking
	}
	s.mu.Unlock()

	if !shouldEmit {
		return
	}

	_, err := s.sender.SetActivityAs(ctx, peerID, state, detail)
	if err != nil {
		if s.logger != nil {
			s.logger.Printf("activity_stream: set activity (%s=%s) failed: %v", peerID, state, err)
		}
		return
	}

	s.mu.Lock()
	p.lastEmitted = state
	p.lastDetail = detail
	s.mu.Unlock()
}

func (s *ActivityStreamer) flushHost(ctx context.Context, forceWorkingRefresh bool) error {
	if s.batchSender == nil {
		return nil
	}

	s.flushMu.Lock()
	defer s.flushMu.Unlock()

	type childSnap struct {
		id     string
		st     *peerActivityState
		state  string
		detail string
	}

	s.mu.Lock()
	now := s.now()
	ids := make([]string, 0, len(s.peers))
	for id := range s.peers {
		ids = append(ids, id)
	}
	sort.Strings(ids)

	var (
		children         []hub.ChildActivityUpdate
		snaps            []childSnap
		anyNeedsEmit     bool
		workingChildCnt  int
		maxChildElapsed  time.Duration
		hostDirectState  string
		hostDirectDetail string
		hostDirectPeer   *peerActivityState
	)

	for _, id := range ids {
		p := s.peers[id]
		state, detail, elapsed := computeDesiredPeerActivityLocked(p, now)
		if id == s.hostID {
			hostDirectPeer = p
			hostDirectState = state
			hostDirectDetail = detail
			if (state == activityStateWorking && (forceWorkingRefresh || p.lastEmitted != activityStateWorking || p.lastDetail != detail)) ||
				(state == activityStateIdle && p.lastEmitted == activityStateWorking) {
				anyNeedsEmit = true
			}
			continue
		}

		if state == activityStateWorking {
			workingChildCnt++
			if elapsed > maxChildElapsed {
				maxChildElapsed = elapsed
			}
			if forceWorkingRefresh || p.lastEmitted != activityStateWorking || p.lastDetail != detail {
				anyNeedsEmit = true
			}
			children = append(children, hub.ChildActivityUpdate{
				ID:       id,
				Activity: activityStateWorking,
				Detail:   detail,
			})
			snaps = append(snaps, childSnap{id: id, st: p, state: activityStateWorking, detail: detail})
		} else if p.lastEmitted == activityStateWorking {
			anyNeedsEmit = true
			children = append(children, hub.ChildActivityUpdate{
				ID:       id,
				Activity: activityStateIdle,
				Detail:   "",
			})
			snaps = append(snaps, childSnap{id: id, st: p, state: activityStateIdle, detail: ""})
		}
	}

	hostState := activityStateIdle
	hostDetail := ""
	if hostDirectState == activityStateWorking {
		hostState = activityStateWorking
		hostDetail = hostDirectDetail
	} else if workingChildCnt > 0 {
		hostState = activityStateWorking
		hostDetail = FormatActivityDetail(fmt.Sprintf("하위 워커 %d개 작업 중", workingChildCnt), maxChildElapsed)
	}

	if hostState == activityStateWorking && (forceWorkingRefresh || s.hostLastEmitted != activityStateWorking || s.hostLastDetail != hostDetail) {
		anyNeedsEmit = true
	} else if hostState == activityStateIdle && s.hostLastEmitted == activityStateWorking {
		anyNeedsEmit = true
	}
	s.mu.Unlock()

	if !anyNeedsEmit {
		return nil
	}

	err := s.batchSender.SetChildActivities(ctx, s.hostID, hostState, hostDetail, children)
	if err != nil {
		if s.logger != nil {
			s.logger.Printf("activity_stream: flush host (%s) failed: %v", s.hostID, err)
		}
		return err
	}

	s.mu.Lock()
	s.hostLastEmitted = hostState
	s.hostLastDetail = hostDetail
	if hostDirectPeer != nil {
		hostDirectPeer.lastEmitted = hostDirectState
		hostDirectPeer.lastDetail = hostDirectDetail
	}
	for _, snap := range snaps {
		snap.st.lastEmitted = snap.state
		snap.st.lastDetail = snap.detail
	}
	s.mu.Unlock()
	return nil
}

func normalizePhase(phase string) string {
	return strings.Join(strings.Fields(phase), " ")
}

// FormatActivityDetail formats a Korean-friendly elapsed duration alongside phase,
// preserving the elapsed suffix and truncating safely to at most 120 runes.
func FormatActivityDetail(phase string, elapsed time.Duration) string {
	if elapsed < 0 {
		elapsed = 0
	}
	phase = normalizePhase(phase)
	if phase == "" {
		phase = defaultWorkingPhase
	}
	dur := formatElapsedKorean(elapsed)
	suffix := " (" + dur + ")"
	suffixRunes := len([]rune(suffix))
	maxPhaseRunes := maxActivityDetailRunes - suffixRunes
	if maxPhaseRunes <= 0 {
		return textutil.TruncateRunes(dur, maxActivityDetailRunes)
	}
	phaseRunes := []rune(phase)
	if len(phaseRunes) > maxPhaseRunes {
		if maxPhaseRunes > 1 {
			phase = strings.TrimSpace(string(phaseRunes[:maxPhaseRunes-1])) + "…"
		} else {
			phase = string(phaseRunes[:maxPhaseRunes])
		}
	}
	return textutil.TruncateRunes(phase+suffix, maxActivityDetailRunes)
}

func formatElapsedKorean(elapsed time.Duration) string {
	if elapsed < 0 {
		elapsed = 0
	}
	secs := int64(elapsed / time.Second)
	if secs < 60 {
		return fmt.Sprintf("%d초", secs)
	}
	if secs < 3600 {
		m := secs / 60
		s := secs % 60
		if s == 0 {
			return fmt.Sprintf("%d분", m)
		}
		return fmt.Sprintf("%d분 %d초", m, s)
	}
	h := secs / 3600
	m := (secs % 3600) / 60
	if m == 0 {
		return fmt.Sprintf("%d시간", h)
	}
	return fmt.Sprintf("%d시간 %d분", h, m)
}
