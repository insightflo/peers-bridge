package connect

import (
	"context"
	"strings"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

// CoreMiddlewareConfig configures WrapHandlerWithCommonCore.
type CoreMiddlewareConfig struct {
	Hub              *hub.Client
	Tracker          *RoomContextTracker
	Activity         *ActivityStreamer
	Async            AsyncReceptionConfig
	InjectRoomHeader bool
	IncludeReplyFlag bool
	DefaultPhase     string

	// AgentKey resolves the RoomContextTracker key for a message.
	// Defaults to ResponderID(m), Hub.PeerID(), or "default".
	AgentKey func(hub.Message) string
	// ResponderID resolves the peer ID for ActivityStreamer and AsyncDispatcher.
	// Defaults to m.ToID (when non-empty) or Hub.PeerID().
	ResponderID func(hub.Message) string
	Logger      func(string)
}

// AsyncReceptionConfigFromEnv resolves default AsyncReceptionConfig flags from
// PEERS_ASYNC_RECEPTION and PEERS_AUTO_SPLIT_TASK environment variables.
func AsyncReceptionConfigFromEnv() AsyncReceptionConfig {
	return AsyncReceptionConfig{
		Enabled:       config.ParseBoolEnv("PEERS_ASYNC_RECEPTION", false),
		AutoSplitTask: config.ParseBoolEnv("PEERS_AUTO_SPLIT_TASK", false),
	}
}

// CoreMiddleware composes RoomContextTracker, ActivityStreamer, and optional
// AsyncDispatcher around any connect.Handler without changing Handler or Daemon.
type CoreMiddleware struct {
	inner   Handler
	sync    *coreSyncHandler
	async   *AsyncDispatcher
	tracker *RoomContextTracker
}

var _ Handler = (*CoreMiddleware)(nil)

// WrapHandlerWithCommonCore composes RoomContextTracker + ActivityStreamer +
// optional AsyncDispatcher around inner.
func WrapHandlerWithCommonCore(inner Handler, cfg CoreMiddlewareConfig) Handler {
	if inner == nil {
		return nil
	}
	if cfg.Tracker == nil {
		cfg.Tracker = NewRoomContextTracker()
	}
	syncH := &coreSyncHandler{
		inner: inner,
		cfg:   cfg,
	}
	mw := &CoreMiddleware{
		inner:   inner,
		sync:    syncH,
		tracker: cfg.Tracker,
	}
	if cfg.Async.Enabled {
		asyncCfg := cfg.Async
		if asyncCfg.Hub == nil {
			asyncCfg.Hub = cfg.Hub
		}
		if asyncCfg.Activity == nil {
			asyncCfg.Activity = cfg.Activity
		}
		if asyncCfg.ResponderID == nil {
			asyncCfg.ResponderID = cfg.ResponderID
		}
		if asyncCfg.Logger == nil {
			asyncCfg.Logger = cfg.Logger
		}
		mw.async = NewAsyncDispatcher(syncH, asyncCfg)
	}
	return mw
}

// HandleMessages dispatches through AsyncDispatcher when enabled, or synchronously
// through the room-context + activity core wrapper otherwise.
func (m *CoreMiddleware) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	if m == nil {
		return nil
	}
	if m.async != nil {
		return m.async.HandleMessages(ctx, msgs)
	}
	return m.sync.HandleMessages(ctx, msgs)
}

// Interrupt cancels any active async turns and forwards the interrupt to inner.
func (m *CoreMiddleware) Interrupt(reason string) {
	if m == nil {
		return
	}
	if m.async != nil {
		m.async.Interrupt(reason)
		return
	}
	m.sync.Interrupt(reason)
}

// Wait drains any in-flight async turns when AsyncDispatcher is active.
func (m *CoreMiddleware) Wait() {
	if m != nil && m.async != nil {
		m.async.Wait()
	}
}

// Tracker returns the underlying RoomContextTracker.
func (m *CoreMiddleware) Tracker() *RoomContextTracker {
	if m == nil {
		return nil
	}
	return m.tracker
}

type coreSyncHandler struct {
	inner Handler
	cfg   CoreMiddlewareConfig
}

func (h *coreSyncHandler) Interrupt(reason string) {
	if h != nil && h.inner != nil {
		h.inner.Interrupt(reason)
	}
}

func (h *coreSyncHandler) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	if h == nil || h.inner == nil {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	for _, m := range msgs {
		if err := h.handleOne(ctx, m); err != nil {
			return err
		}
	}
	return nil
}

func (h *coreSyncHandler) handleOne(ctx context.Context, m hub.Message) error {
	currRef := RoomRefFromMessage(m, "")
	agentKey := h.resolveAgentKey(m)
	responderID := h.resolveResponderID(m)

	var (
		prevID   string
		switched bool
	)
	if h.cfg.Tracker != nil && currRef.ID != "" {
		prevID, switched = h.cfg.Tracker.Begin(agentKey, currRef.ID)
	}

	msgToPass := m
	if h.cfg.InjectRoomHeader && currRef.ID != "" && !hasRoomContextHeader(m.Text) {
		prevRef := RoomRef{ID: prevID}
		if prevID != "" {
			prevRef.Scope, prevRef.Label = ClassifyRoomScope(prevID)
		}
		if header := FormatRoomContextHeader(prevRef, currRef, switched, h.cfg.IncludeReplyFlag); header != "" {
			if strings.TrimSpace(msgToPass.Text) != "" {
				msgToPass.Text = header + "\n\n" + msgToPass.Text
			} else {
				msgToPass.Text = header
			}
		}
	}

	if h.cfg.Activity != nil && responderID != "" {
		phase := strings.TrimSpace(h.cfg.DefaultPhase)
		if phase == "" {
			phase = defaultWorkingPhase
		}
		lease := h.cfg.Activity.Begin(ctx, responderID, phase)
		defer h.cfg.Activity.End(context.Background(), lease)
	}

	err := h.inner.HandleMessages(ctx, []hub.Message{msgToPass})
	if err != nil {
		return err
	}
	if h.cfg.Tracker != nil && currRef.ID != "" {
		h.cfg.Tracker.Commit(agentKey, currRef.ID)
	}
	return nil
}

func (h *coreSyncHandler) resolveResponderID(m hub.Message) string {
	if h.cfg.ResponderID != nil {
		if id := strings.TrimSpace(h.cfg.ResponderID(m)); id != "" {
			return id
		}
	}
	if id := strings.TrimSpace(m.ToID); id != "" && !strings.EqualFold(id, "all") {
		return id
	}
	if h.cfg.Hub != nil {
		return strings.TrimSpace(h.cfg.Hub.PeerID())
	}
	return ""
}

func (h *coreSyncHandler) resolveAgentKey(m hub.Message) string {
	if h.cfg.AgentKey != nil {
		if key := strings.TrimSpace(h.cfg.AgentKey(m)); key != "" {
			return key
		}
	}
	if id := h.resolveResponderID(m); id != "" {
		return id
	}
	return "default"
}

func hasRoomContextHeader(text string) bool {
	trimmed := strings.TrimSpace(text)
	if strings.HasPrefix(trimmed, "[Room:") {
		return true
	}
	return strings.Contains(trimmed, "[ROOM SWITCH:")
}
