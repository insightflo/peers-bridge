package connect

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/version"
)

const (
	DefaultGrokBotHeartbeatSec    = 20 * time.Second
	DefaultGrokBotSafetyPollSec   = 15 * time.Second
	DefaultGrokBotFollowupPollSec = 2500 * time.Millisecond
	DefaultGrokBotAgentRefreshSec = 60 * time.Second
	DefaultGrokHumanRouteTTL      = 24 * time.Hour
	DefaultGrokTopicRouteFreshTTL = 10 * time.Minute
	DefaultGrokGroupFollowupTTL   = 10 * time.Minute
)

type GrokHumanRoute struct {
	ToID        string `json:"to_id"`
	RoomID      string `json:"room_id"`
	ReplyFromID string `json:"reply_from_id"`
	UpdatedAt   string `json:"updated_at"`
}

type GrokBridgeState struct {
	Alias            string                               `json:"alias"`
	PeerID           string                               `json:"peer_id"`
	Agents           []hub.AgentSpec                      `json:"agents"`
	SeenMessageIDs   []int64                              `json:"seen_message_ids"`
	HumanRoutes      map[string]GrokHumanRoute            `json:"human_routes"`
	PeerOriginRoutes map[string]map[string]GrokHumanRoute `json:"peer_origin_routes"`
	DeliveredKeys    map[string][]string                  `json:"delivered_keys"`
	UpdatedAt        string                               `json:"updated_at"`
}

func normalizeGrokBridgeState(st *GrokBridgeState, alias string) {
	if st.Alias == "" {
		st.Alias = alias
	}
	if st.Agents == nil {
		st.Agents = []hub.AgentSpec{}
	}
	if st.HumanRoutes == nil {
		st.HumanRoutes = map[string]GrokHumanRoute{}
	}
	if st.PeerOriginRoutes == nil {
		st.PeerOriginRoutes = map[string]map[string]GrokHumanRoute{}
	}
	for bot, byPeer := range st.PeerOriginRoutes {
		if byPeer == nil {
			delete(st.PeerOriginRoutes, bot)
			continue
		}
		clean := make(map[string]GrokHumanRoute, len(byPeer))
		for pid, route := range byPeer {
			pid = strings.TrimSpace(pid)
			if pid == "" || strings.TrimSpace(route.ToID) == "" {
				continue
			}
			clean[pid] = route
		}
		if len(clean) == 0 {
			delete(st.PeerOriginRoutes, bot)
			continue
		}
		st.PeerOriginRoutes[bot] = clean
	}
	if st.DeliveredKeys == nil {
		st.DeliveredKeys = map[string][]string{}
	}
	seen := append([]int64(nil), st.SeenMessageIDs...)
	sort.Slice(seen, func(i, j int) bool { return seen[i] < seen[j] })
	if len(seen) > 500 {
		seen = seen[len(seen)-500:]
	}
	st.SeenMessageIDs = seen
	for bot, keys := range st.DeliveredKeys {
		clean := make([]string, 0, len(keys))
		existing := map[string]bool{}
		for _, key := range keys {
			key = strings.TrimSpace(key)
			if key != "" && !existing[key] {
				existing[key] = true
				clean = append(clean, key)
			}
		}
		if len(clean) > 500 {
			clean = clean[len(clean)-500:]
		}
		st.DeliveredKeys[bot] = clean
	}
}

func loadGrokBridgeState(path, alias string) *GrokBridgeState {
	st := &GrokBridgeState{Alias: alias}
	b, err := os.ReadFile(path)
	if err == nil {
		_ = json.Unmarshal(b, st)
	}
	normalizeGrokBridgeState(st, alias)
	return st
}

func cloneGrokBridgeState(st GrokBridgeState) GrokBridgeState {
	out := st
	out.Agents = append([]hub.AgentSpec(nil), st.Agents...)
	out.SeenMessageIDs = append([]int64(nil), st.SeenMessageIDs...)
	out.HumanRoutes = make(map[string]GrokHumanRoute, len(st.HumanRoutes))
	for k, v := range st.HumanRoutes {
		out.HumanRoutes[k] = v
	}
	out.PeerOriginRoutes = make(map[string]map[string]GrokHumanRoute, len(st.PeerOriginRoutes))
	for bot, byPeer := range st.PeerOriginRoutes {
		if byPeer == nil {
			continue
		}
		inner := make(map[string]GrokHumanRoute, len(byPeer))
		for pid, route := range byPeer {
			inner[pid] = route
		}
		out.PeerOriginRoutes[bot] = inner
	}
	out.DeliveredKeys = make(map[string][]string, len(st.DeliveredKeys))
	for k, v := range st.DeliveredKeys {
		out.DeliveredKeys[k] = append([]string(nil), v...)
	}
	return out
}

func saveGrokBridgeState(path string, st GrokBridgeState) error {
	normalizeGrokBridgeState(&st, st.Alias)
	st.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	return config.WriteJSONAtomic(path, st, 0600)
}

func grokClientMeta() map[string]string {
	return map[string]string{
		"client_version": version.Version,
		"client_adapter": version.ClientAdapter(),
		"client_sha256":  version.ExecutableSHA256(),
	}
}

func mergeStringMap(dst map[string]any, src map[string]string) {
	for k, v := range src {
		if v != "" {
			dst[k] = v
		}
	}
}

type grokFollowupPending struct {
	Signature string
	ChangedAt time.Time
}

type DynamicGrokBotHost struct {
	Hub      *hub.Client
	Driver   GrokBotDriver
	Alias    string
	Logger   func(string)
	Activity *ActivityStreamer
	Async    AsyncReceptionConfig

	UpdateRequest           func()
	UpdateRequestWithClient func(*hub.Client)
	WakeCheckInterval       time.Duration
	WakeJumpThreshold       time.Duration
	OnWake                  func(jump time.Duration)

	nowFn          func() time.Time
	monoFn         func() time.Duration
	sseMinBackoff  time.Duration
	sseMaxBackoff  time.Duration
	streamEventsFn func(context.Context, string, func(hub.Event)) error

	mu               sync.RWMutex
	state            GrokBridgeState
	served           map[string]hub.ServedPeer
	lastHumanTurn    map[string]GrokHumanRoute
	roomTracker      *RoomContextTracker
	dispatcher       *AsyncDispatcher
	seededBots       map[string]bool
	followupPending  map[string]grokFollowupPending
	followupBusy     map[string]string
	interruptSeqs    map[string]int64
	mediaCache       map[string]string
	mediaCacheOrder  []string
	lastAgentRefresh time.Time
	updateRunning    bool

	interruptEvent *GrokInterruptEvent
	wakeCh         chan struct{}
}

func NewDynamicGrokBotHost(hc *hub.Client, driver GrokBotDriver, alias string) *DynamicGrokBotHost {
	alias = strings.TrimSpace(alias)
	if alias == "" && hc != nil {
		alias = strings.TrimSpace(hc.Name)
	}
	if alias == "" {
		alias = "GrokBot"
	}
	stateDir := ""
	if hc != nil {
		stateDir = hc.StateDir
	}
	st := loadGrokBridgeState(filepath.Join(stateDir, "bridge-state.json"), alias)
	h := &DynamicGrokBotHost{
		Hub: hc, Driver: driver, Alias: alias, Logger: func(string) {},
		state: *st, served: map[string]hub.ServedPeer{}, lastHumanTurn: map[string]GrokHumanRoute{},
		roomTracker: NewRoomContextTracker(),
		seededBots:  map[string]bool{}, followupPending: map[string]grokFollowupPending{},
		followupBusy: map[string]string{}, interruptSeqs: map[string]int64{},
		mediaCache: map[string]string{}, interruptEvent: NewGrokInterruptEvent(),
		wakeCh: make(chan struct{}, 1),
	}
	return h
}

func (h *DynamicGrokBotHost) now() time.Time {
	if h != nil && h.nowFn != nil {
		return h.nowFn().UTC()
	}
	return time.Now().UTC()
}

func (h *DynamicGrokBotHost) log(msg string) {
	if h != nil && h.Logger != nil {
		h.Logger(msg)
	}
}

func (h *DynamicGrokBotHost) statePath() string {
	if h == nil || h.Hub == nil {
		return "bridge-state.json"
	}
	return filepath.Join(h.Hub.StateDir, "bridge-state.json")
}

func (h *DynamicGrokBotHost) PeerID() string {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.state.PeerID
}

func (h *DynamicGrokBotHost) AgentsSnapshot() []hub.AgentSpec {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return append([]hub.AgentSpec(nil), h.state.Agents...)
}

func (h *DynamicGrokBotHost) ServedSnapshot() map[string]hub.ServedPeer {
	h.mu.RLock()
	defer h.mu.RUnlock()
	out := make(map[string]hub.ServedPeer, len(h.served))
	for k, v := range h.served {
		out[k] = v
	}
	return out
}

func (h *DynamicGrokBotHost) saveState() error {
	h.mu.RLock()
	st := cloneGrokBridgeState(h.state)
	h.mu.RUnlock()
	return saveGrokBridgeState(h.statePath(), st)
}

func (h *DynamicGrokBotHost) updateServed(peers []hub.ServedPeer) {
	next := map[string]hub.ServedPeer{}
	for _, peer := range peers {
		peer.ID = strings.TrimSpace(peer.ID)
		peer.AgentID = strings.TrimSpace(peer.AgentID)
		peer.Alias = strings.TrimSpace(peer.Alias)
		if peer.ID != "" {
			next[peer.ID] = peer
		}
	}
	h.mu.Lock()
	h.served = next
	h.mu.Unlock()
}

func uniqueGrokAgentSpecs(in []hub.AgentSpec) []hub.AgentSpec {
	out := make([]hub.AgentSpec, 0, len(in))
	seenIDs := map[string]bool{}
	seenNames := map[string]bool{}
	for _, item := range in {
		item.ID = strings.TrimSpace(item.ID)
		item.Name = normalizeGrokLabel(item.Name)
		if item.Name == "" {
			continue
		}
		if item.ID == "" {
			item.ID = BotNameToAgentID(item.Name)
		}
		key := strings.ToLower(item.Name)
		if seenIDs[item.ID] || seenNames[key] {
			continue
		}
		seenIDs[item.ID] = true
		seenNames[key] = true
		out = append(out, item)
	}
	return out
}

func grokAgentIDForNameFromSpecs(name string, specs []hub.AgentSpec) string {
	for _, item := range specs {
		if strings.EqualFold(normalizeGrokLabel(item.Name), normalizeGrokLabel(name)) && strings.TrimSpace(item.ID) != "" {
			return strings.TrimSpace(item.ID)
		}
	}
	return ""
}

func sameGrokAgentSpecs(a, b []hub.AgentSpec) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].ID != b[i].ID || a[i].Name != b[i].Name {
			return false
		}
	}
	return true
}

func resolveGrokAgentName(agentID string, specs []hub.AgentSpec) string {
	return normalizeGrokLabel(AgentIDToBotName(agentID, specs))
}

func (h *DynamicGrokBotHost) reconcileAgentSpecs(discovered []hub.AgentSpec, peers []hub.Peer, served []hub.ServedPeer) []hub.AgentSpec {
	h.mu.RLock()
	hostID := h.state.PeerID
	h.mu.RUnlock()
	return h.reconcileAgentSpecsForHost(discovered, peers, served, hostID)
}

func (h *DynamicGrokBotHost) reconcileAgentSpecsForHost(discovered []hub.AgentSpec, peers []hub.Peer, served []hub.ServedPeer, hostID string) []hub.AgentSpec {
	h.mu.RLock()
	saved := append([]hub.AgentSpec(nil), h.state.Agents...)
	h.mu.RUnlock()
	known := append(append([]hub.AgentSpec(nil), discovered...), saved...)
	type candidate struct {
		id     string
		legacy bool
	}
	candidates := map[string][]candidate{}
	addCandidate := func(agentID, peerHostID string) {
		agentID = strings.TrimSpace(agentID)
		if agentID == "" {
			return
		}
		if hostID != "" && peerHostID != "" && peerHostID != hostID {
			return
		}
		name := resolveGrokAgentName(agentID, known)
		if name == "" {
			return
		}
		key := strings.ToLower(name)
		cand := candidate{id: agentID, legacy: strings.HasPrefix(agentID, "grokbot:")}
		for _, existing := range candidates[key] {
			if existing.id == cand.id {
				return
			}
		}
		candidates[key] = append(candidates[key], cand)
	}
	for _, peer := range peers {
		addCandidate(peer.AgentID, peer.HostID)
	}
	for _, peer := range served {
		addCandidate(peer.AgentID, hostID)
	}
	out := make([]hub.AgentSpec, 0, len(discovered))
	for _, item := range discovered {
		name := normalizeGrokLabel(item.Name)
		if name == "" {
			continue
		}
		key := strings.ToLower(name)
		chosen := ""
		for _, cand := range candidates[key] {
			if cand.legacy {
				chosen = cand.id
				break
			}
		}
		if chosen == "" {
			for _, cand := range candidates[key] {
				chosen = cand.id
				break
			}
		}
		if chosen == "" {
			chosen = grokAgentIDForNameFromSpecs(name, saved)
		}
		if chosen == "" {
			chosen = strings.TrimSpace(item.ID)
		}
		if chosen == "" {
			chosen = BotNameToAgentID(name)
		}
		out = append(out, hub.AgentSpec{ID: chosen, Name: name})
	}
	return uniqueGrokAgentSpecs(out)
}

func (h *DynamicGrokBotHost) listMachinePeers(ctx context.Context) []hub.Peer {
	peers, err := h.Hub.ListPeers(ctx)
	if err != nil {
		return nil
	}
	return peers
}

func (h *DynamicGrokBotHost) refreshAgentsWithPeers(ctx context.Context, requireNonEmpty bool) error {
	fresh, err := h.Driver.ListBots(ctx)
	if err != nil {
		h.mu.Lock()
		h.lastAgentRefresh = time.Now()
		h.mu.Unlock()
		return err
	}
	if requireNonEmpty && len(fresh) == 0 {
		return nil
	}
	peers := h.listMachinePeers(ctx)
	servedMap := h.ServedSnapshot()
	served := make([]hub.ServedPeer, 0, len(servedMap))
	for _, peer := range servedMap {
		served = append(served, peer)
	}
	specs := h.reconcileAgentSpecs(fresh, peers, served)
	h.mu.Lock()
	changed := !sameGrokAgentSpecs(h.state.Agents, specs)
	h.state.Agents = specs
	h.lastAgentRefresh = time.Now()
	h.mu.Unlock()
	h.Hub.SetAgents(specs)
	if changed {
		_ = h.saveState()
	}
	return nil
}

func (h *DynamicGrokBotHost) RefreshAgents(ctx context.Context) error {
	return h.refreshAgentsWithPeers(ctx, false)
}

func (h *DynamicGrokBotHost) heartbeatWithID(ctx context.Context, id string) (*hub.HeartbeatResponse, error) {
	body := map[string]any{"id": id, "bridge_mode": "cloud", "agents": h.AgentsSnapshot()}
	mergeStringMap(body, grokClientMeta())
	var out hub.HeartbeatResponse
	if err := h.Hub.JSON(ctx, "POST", "/heartbeat", body, &out); err != nil {
		return nil, err
	}
	h.updateServed(out.ServedPeers)
	return &out, nil
}

func (h *DynamicGrokBotHost) prepareAgentsForAdoption(ctx context.Context, hostID string) {
	hostID = strings.TrimSpace(hostID)
	if hostID == "" {
		return
	}
	h.mu.RLock()
	current := append([]hub.AgentSpec(nil), h.state.Agents...)
	servedMap := make(map[string]hub.ServedPeer, len(h.served))
	for k, v := range h.served {
		servedMap[k] = v
	}
	h.mu.RUnlock()
	if len(current) == 0 {
		return
	}
	peers := h.listMachinePeers(ctx)
	served := make([]hub.ServedPeer, 0, len(servedMap))
	for _, peer := range servedMap {
		served = append(served, peer)
	}
	specs := h.reconcileAgentSpecsForHost(current, peers, served, hostID)
	h.mu.Lock()
	changed := !sameGrokAgentSpecs(h.state.Agents, specs)
	if changed {
		h.state.Agents = specs
	}
	h.mu.Unlock()
	if changed {
		h.Hub.SetAgents(specs)
	}
}

func (h *DynamicGrokBotHost) adoptHost(ctx context.Context, id string) error {
	// Reconcile legacy child agent IDs before the very first adoption heartbeat.
	// Heartbeating unreconciled slug IDs can make the hub mint duplicate child
	// peers (notably orphaning the legacy grokbot:Grok Bot child 70gey445).
	h.prepareAgentsForAdoption(ctx, id)
	hb, err := h.heartbeatWithID(ctx, id)
	if err != nil {
		return err
	}
	if !hb.OK || hb.Reregister {
		return errors.New("heartbeat did not adopt existing GrokBot host")
	}
	h.mu.Lock()
	h.state.PeerID = id
	h.mu.Unlock()
	if h.Hub != nil {
		_ = h.Hub.SavePeerID(id)
	}
	if err := h.reconcileCurrentAgents(ctx); err != nil {
		h.log("grokbot agent reconciliation warning: " + err.Error())
	}
	if err := h.saveState(); err != nil {
		return err
	}
	return nil
}

func (h *DynamicGrokBotHost) reconcileCurrentAgents(ctx context.Context) error {
	h.mu.RLock()
	current := append([]hub.AgentSpec(nil), h.state.Agents...)
	hostID := h.state.PeerID
	servedMap := make(map[string]hub.ServedPeer, len(h.served))
	for k, v := range h.served {
		servedMap[k] = v
	}
	h.mu.RUnlock()
	if len(current) == 0 {
		return nil
	}
	peers := h.listMachinePeers(ctx)
	if hostID != "" {
		filtered := peers[:0]
		for _, peer := range peers {
			if peer.HostID == "" || peer.HostID == hostID {
				filtered = append(filtered, peer)
			}
		}
		peers = filtered
	}
	served := make([]hub.ServedPeer, 0, len(servedMap))
	for _, peer := range servedMap {
		served = append(served, peer)
	}
	specs := h.reconcileAgentSpecs(current, peers, served)
	h.mu.Lock()
	changed := !sameGrokAgentSpecs(h.state.Agents, specs)
	if changed {
		h.state.Agents = specs
	}
	h.mu.Unlock()
	if changed {
		h.Hub.SetAgents(specs)
		_, err := h.heartbeatWithID(ctx, hostID)
		return err
	}
	return nil
}

func (h *DynamicGrokBotHost) findExistingHostByAlias(ctx context.Context) string {
	peers, err := h.Hub.ListPeers(ctx)
	if err != nil {
		return ""
	}
	want := strings.ToLower(strings.TrimSpace(h.Alias))
	if want == "" {
		return ""
	}
	matches := []string{}
	seen := map[string]bool{}
	for _, peer := range peers {
		pid := strings.TrimSpace(peer.ID)
		if pid == "" || seen[pid] {
			continue
		}
		if !strings.EqualFold(strings.TrimSpace(peer.Kind), "openbot-host") {
			continue
		}
		alias := strings.ToLower(strings.TrimSpace(firstNonEmptyString(peer.Alias, peer.LogicalName, peer.DisplayName, peer.AgentName)))
		if alias != want {
			continue
		}
		seen[pid] = true
		matches = append(matches, pid)
	}
	if len(matches) == 0 {
		return ""
	}
	if len(matches) == 1 {
		return matches[0]
	}
	savedID := strings.TrimSpace(h.PeerID())
	if savedID != "" {
		for _, id := range matches {
			if id == savedID {
				return id
			}
		}
	}
	h.log(fmt.Sprintf("refusing ambiguous host adoption for alias %q: %d openbot-host peers match", h.Alias, len(matches)))
	return ""
}

func (h *DynamicGrokBotHost) Register(ctx context.Context) error {
	return h.register(ctx, true)
}

func (h *DynamicGrokBotHost) register(ctx context.Context, refreshAgents bool) error {
	if h.Hub == nil {
		return errors.New("hub client is required")
	}
	if h.Driver == nil {
		return errors.New("grokbot CDP driver is required")
	}
	if err := config.SecureDir(h.Hub.StateDir); err != nil {
		return err
	}
	if refreshAgents {
		if err := h.RefreshAgents(ctx); err != nil {
			h.log("grokbot CDP unavailable at startup; retaining saved bot roster and retrying lazily: " + err.Error())
		}
	}
	savedID := h.PeerID()
	if savedID != "" {
		if err := h.adoptHost(ctx, savedID); err == nil {
			return nil
		}
	}
	agents := h.AgentsSnapshot()
	payload := map[string]any{
		"logical_name": h.Alias,
		"kind":         "openbot-host",
		"role":         "grokbot",
		"bridge_mode":  "cloud",
		"agents":       agents,
		"pid":          0,
		"cwd":          h.Hub.StateDir,
		"summary":      fmt.Sprintf("Grok Bot synced terminal host (%d bots)", len(agents)),
	}
	if savedID != "" {
		payload["peer_id"] = savedID
	}
	mergeStringMap(payload, grokClientMeta())
	var res struct {
		ID          string           `json:"id"`
		ServedPeers []hub.ServedPeer `json:"served_peers"`
	}
	err := h.Hub.JSON(ctx, "POST", "/register", payload, &res)
	if err != nil && hub.IsHTTPStatus(err, 409) {
		existingID := savedID
		if existingID == "" {
			existingID = h.findExistingHostByAlias(ctx)
		}
		if existingID == "" {
			return fmt.Errorf("register grokbot host: %w (refusing unsafe unregister-on-409 path)", err)
		}
		if adoptErr := h.adoptHost(ctx, existingID); adoptErr != nil {
			return fmt.Errorf("adopt existing grokbot host %q after 409: %w", existingID, adoptErr)
		}
		return nil
	}
	if err != nil {
		return fmt.Errorf("register grokbot host: %w", err)
	}
	res.ID = strings.TrimSpace(res.ID)
	if res.ID == "" {
		return errors.New("register grokbot host returned no peer id")
	}
	h.mu.Lock()
	h.state.PeerID = res.ID
	h.mu.Unlock()
	_ = h.Hub.SavePeerID(res.ID)
	h.updateServed(res.ServedPeers)
	if err := h.reconcileCurrentAgents(ctx); err != nil {
		h.log("grokbot agent reconciliation warning: " + err.Error())
	}
	return h.saveState()
}

func (h *DynamicGrokBotHost) reportActivity(peerID, state, detail string) {
	peerID = strings.TrimSpace(peerID)
	if peerID == "" {
		return
	}
	if len([]rune(detail)) > 120 {
		r := []rune(detail)
		detail = string(r[:120])
	}
	_ = h.Hub.JSON(context.Background(), "POST", "/activity", map[string]any{
		"id": peerID, "activity": state, "activity_detail": detail,
	}, nil)
}

func (h *DynamicGrokBotHost) recordDeliveredKeys(botName string, keys []string) {
	botName = normalizeGrokLabel(botName)
	if botName == "" || len(keys) == 0 {
		return
	}
	h.mu.Lock()
	cur := append([]string(nil), h.state.DeliveredKeys[botName]...)
	existing := map[string]bool{}
	for _, key := range cur {
		existing[key] = true
	}
	for _, key := range keys {
		key = strings.TrimSpace(key)
		if key != "" && !existing[key] {
			existing[key] = true
			cur = append(cur, key)
		}
	}
	if len(cur) > 500 {
		cur = cur[len(cur)-500:]
	}
	h.state.DeliveredKeys[botName] = cur
	h.mu.Unlock()
}

func parseGrokRouteTime(raw string) (time.Time, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return time.Time{}, false
	}
	if ts, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return ts.UTC(), true
	}
	if ts, err := time.Parse(time.RFC3339, raw); err == nil {
		return ts.UTC(), true
	}
	return time.Time{}, false
}

func isGrokRouteWithinTTL(route GrokHumanRoute, now time.Time, ttl time.Duration) bool {
	if ttl <= 0 {
		return false
	}
	ts, ok := parseGrokRouteTime(route.UpdatedAt)
	if !ok {
		return false
	}
	return now.UTC().Sub(ts) <= ttl
}

func isASCIIWordRune(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_'
}

func isPureASCII(s string) bool {
	for _, r := range s {
		if r > 127 {
			return false
		}
	}
	return true
}

func textContainsPeerToken(haystackLower, needle string) bool {
	needleLower := strings.ToLower(strings.TrimSpace(needle))
	if needleLower == "" || haystackLower == "" {
		return false
	}
	if !isPureASCII(needleLower) {
		return len([]rune(needleLower)) >= 2 && strings.Contains(haystackLower, needleLower)
	}
	if len(needleLower) < 3 {
		return false
	}
	start := 0
	for {
		idx := strings.Index(haystackLower[start:], needleLower)
		if idx < 0 {
			return false
		}
		abs := start + idx
		leftOK := true
		if abs > 0 {
			prev := []rune(haystackLower[:abs])
			if len(prev) > 0 && isASCIIWordRune(prev[len(prev)-1]) {
				leftOK = false
			}
		}
		rightOK := true
		end := abs + len(needleLower)
		if end < len(haystackLower) {
			next := []rune(haystackLower[end:])
			if len(next) > 0 && isASCIIWordRune(next[0]) {
				rightOK = false
			}
		}
		if leftOK && rightOK {
			return true
		}
		start = abs + 1
	}
}

func textMentionsPeer(haystackLower string, peer hub.Peer) bool {
	for _, candidate := range []string{peer.ID, peer.Alias, peer.LogicalName, peer.DisplayName, peer.AgentName} {
		if textContainsPeerToken(haystackLower, candidate) {
			return true
		}
	}
	return false
}

func (h *DynamicGrokBotHost) rememberHumanRoute(botName, toID, roomID, replyFromID string) {
	botName = normalizeGrokLabel(botName)
	toID = strings.TrimSpace(toID)
	roomID = strings.TrimSpace(roomID)
	replyFromID = strings.TrimSpace(replyFromID)
	if botName == "" || toID == "" {
		return
	}
	if roomID == "" {
		roomID = "direct:" + replyFromID
	}
	h.mu.Lock()
	if h.state.HumanRoutes == nil {
		h.state.HumanRoutes = map[string]GrokHumanRoute{}
	}
	h.state.HumanRoutes[botName] = GrokHumanRoute{
		ToID: toID, RoomID: roomID, ReplyFromID: replyFromID,
		UpdatedAt: h.now().Format(time.RFC3339),
	}
	h.mu.Unlock()
}

func (h *DynamicGrokBotHost) recordHumanTurn(botName, toID, roomID, replyFromID string) GrokHumanRoute {
	botName = normalizeGrokLabel(botName)
	toID = strings.TrimSpace(toID)
	roomID = strings.TrimSpace(roomID)
	replyFromID = strings.TrimSpace(replyFromID)
	if botName == "" || toID == "" {
		return GrokHumanRoute{}
	}
	if roomID == "" {
		roomID = "direct:" + replyFromID
	}
	route := GrokHumanRoute{
		ToID: toID, RoomID: roomID, ReplyFromID: replyFromID,
		UpdatedAt: h.now().Format(time.RFC3339),
	}
	h.mu.Lock()
	if h.state.HumanRoutes == nil {
		h.state.HumanRoutes = map[string]GrokHumanRoute{}
	}
	if h.lastHumanTurn == nil {
		h.lastHumanTurn = map[string]GrokHumanRoute{}
	}
	h.state.HumanRoutes[botName] = route
	h.lastHumanTurn[botName] = route
	h.mu.Unlock()
	return route
}

func (h *DynamicGrokBotHost) rememberPeerOriginRoute(botName, remotePeerID string, route GrokHumanRoute) {
	botName = normalizeGrokLabel(botName)
	remotePeerID = strings.TrimSpace(remotePeerID)
	route.ToID = strings.TrimSpace(route.ToID)
	route.RoomID = strings.TrimSpace(route.RoomID)
	route.ReplyFromID = strings.TrimSpace(route.ReplyFromID)
	if botName == "" || remotePeerID == "" || route.ToID == "" {
		return
	}
	if route.RoomID == "" && route.ReplyFromID != "" {
		route.RoomID = "direct:" + route.ReplyFromID
	}
	if strings.TrimSpace(route.UpdatedAt) == "" {
		route.UpdatedAt = h.now().Format(time.RFC3339)
	}
	h.mu.Lock()
	if h.state.PeerOriginRoutes == nil {
		h.state.PeerOriginRoutes = map[string]map[string]GrokHumanRoute{}
	}
	if h.state.PeerOriginRoutes[botName] == nil {
		h.state.PeerOriginRoutes[botName] = map[string]GrokHumanRoute{}
	}
	h.state.PeerOriginRoutes[botName][remotePeerID] = route
	h.mu.Unlock()
}

func (h *DynamicGrokBotHost) recordPeerOriginForActiveTurn(ctx context.Context, botName, replyFromID string, route GrokHumanRoute, texts ...string) {
	if h.Hub == nil || strings.TrimSpace(route.ToID) == "" {
		return
	}
	joined := strings.ToLower(strings.TrimSpace(strings.Join(texts, "\n")))
	if joined == "" {
		return
	}
	peers := h.listMachinePeers(ctx)
	if len(peers) == 0 {
		return
	}
	hostID := strings.TrimSpace(h.PeerID())
	replyFromID = strings.TrimSpace(replyFromID)
	for _, peer := range peers {
		pid := strings.TrimSpace(peer.ID)
		if pid == "" || pid == replyFromID || pid == hostID {
			continue
		}
		if strings.EqualFold(strings.TrimSpace(peer.Role), "human") || strings.EqualFold(strings.TrimSpace(peer.Kind), "human") {
			continue
		}
		if textMentionsPeer(joined, peer) {
			h.rememberPeerOriginRoute(botName, pid, route)
		}
	}
}

func (h *DynamicGrokBotHost) resolveHumanRouteWithMeta(ctx context.Context, botName, replyFromID string) (string, string, GrokHumanRoute) {
	botName = normalizeGrokLabel(botName)
	now := h.now()
	h.mu.RLock()
	saved, ok := h.state.HumanRoutes[botName]
	h.mu.RUnlock()
	if ok && strings.TrimSpace(saved.ToID) != "" && isGrokRouteWithinTTL(saved, now, DefaultGrokHumanRouteTTL) {
		room := strings.TrimSpace(saved.RoomID)
		if room == "" {
			room = "direct:" + replyFromID
		}
		return strings.TrimSpace(saved.ToID), room, saved
	}
	if h.Hub != nil {
		peers, err := h.Hub.ListPeers(ctx)
		if err == nil {
			for _, peer := range peers {
				if strings.EqualFold(strings.TrimSpace(peer.Role), "human") && strings.TrimSpace(peer.ID) != "" {
					room := "direct:" + replyFromID
					h.rememberHumanRoute(botName, peer.ID, room, replyFromID)
					_ = h.saveState()
					return peer.ID, room, GrokHumanRoute{
						ToID:        peer.ID,
						RoomID:      room,
						ReplyFromID: replyFromID,
						UpdatedAt:   now.Format(time.RFC3339),
					}
				}
			}
		}
	}
	return "", "", GrokHumanRoute{}
}

func (h *DynamicGrokBotHost) resolveHumanRoute(ctx context.Context, botName, replyFromID string) (string, string) {
	toID, roomID, _ := h.resolveHumanRouteWithMeta(ctx, botName, replyFromID)
	return toID, roomID
}

func (h *DynamicGrokBotHost) resolveBotDMRoute(ctx context.Context, botName, remotePeerID, replyFromID string) (string, string) {
	botKey := normalizeGrokLabel(botName)
	remotePeerID = strings.TrimSpace(remotePeerID)
	now := h.now()
	if botKey != "" && remotePeerID != "" {
		h.mu.RLock()
		var origin GrokHumanRoute
		var ok bool
		if byPeer := h.state.PeerOriginRoutes[botKey]; byPeer != nil {
			origin, ok = byPeer[remotePeerID]
		}
		h.mu.RUnlock()
		if ok && strings.TrimSpace(origin.ToID) != "" && isGrokRouteWithinTTL(origin, now, DefaultGrokHumanRouteTTL) {
			room := strings.TrimSpace(origin.RoomID)
			if room == "" {
				room = "direct:" + replyFromID
			}
			return strings.TrimSpace(origin.ToID), room
		}
	}
	humanTo, humanRoom, route := h.resolveHumanRouteWithMeta(ctx, botName, replyFromID)
	if humanTo != "" {
		if strings.HasPrefix(humanRoom, "grp:") {
			// Never leak unrelated peer:* bot-to-bot DMs into grp:* rooms.
			return humanTo, "direct:" + replyFromID
		}
		if strings.HasPrefix(humanRoom, "task:") {
			if !isGrokRouteWithinTTL(route, now, DefaultGrokTopicRouteFreshTTL) {
				return humanTo, "direct:" + replyFromID
			}
			return humanTo, humanRoom
		}
		if humanRoom == "" {
			humanRoom = "direct:" + replyFromID
		}
		return humanTo, humanRoom
	}
	return "human", "direct:" + replyFromID
}

func (h *DynamicGrokBotHost) resolveFollowupRoute(ctx context.Context, botName, replyFromID string) (string, string) {
	toID, roomID, savedRoute := h.resolveHumanRouteWithMeta(ctx, botName, replyFromID)
	if toID == "" {
		return "", ""
	}
	if strings.HasPrefix(roomID, "grp:") {
		botKey := normalizeGrokLabel(botName)
		now := h.now()
		h.mu.RLock()
		lastTurn, hasLastTurn := h.lastHumanTurn[botKey]
		h.mu.RUnlock()
		allowGroup := isGrokRouteWithinTTL(savedRoute, now, DefaultGrokGroupFollowupTTL)
		if allowGroup && hasLastTurn {
			allowGroup = strings.TrimSpace(lastTurn.RoomID) == roomID && isGrokRouteWithinTTL(lastTurn, now, DefaultGrokGroupFollowupTTL)
		}
		if !allowGroup {
			roomID = "direct:" + replyFromID
		}
	}
	return toID, roomID
}

func (h *DynamicGrokBotHost) resolvePeerForBot(botName string) string {
	target := strings.ToLower(normalizeGrokLabel(botName))
	if target == "" {
		target = "grok bot"
	}
	agents := h.AgentsSnapshot()
	served := h.ServedSnapshot()
	pids := make([]string, 0, len(served))
	for pid := range served {
		pids = append(pids, pid)
	}
	sort.Strings(pids)
	for _, pid := range pids {
		info := served[pid]
		resolved := strings.ToLower(resolveGrokAgentName(firstNonEmptyString(info.AgentID, info.Alias), agents))
		if resolved == target || strings.ToLower(normalizeGrokLabel(info.Alias)) == target {
			return pid
		}
	}
	if len(served) == 1 {
		return pids[0]
	}
	return ""
}

func (h *DynamicGrokBotHost) resolveTargetBot(ctx context.Context, toID string) (string, string, error) {
	toID = strings.TrimSpace(toID)
	hostID := strings.TrimSpace(h.PeerID())
	lookupServed := func(id string) (string, string, bool) {
		served := h.ServedSnapshot()
		info, ok := served[id]
		if !ok {
			return "", "", false
		}
		agents := h.AgentsSnapshot()
		name := resolveGrokAgentName(firstNonEmptyString(info.AgentID, info.Alias, "Grok Bot"), agents)
		if name == "" {
			name = "Grok Bot"
		}
		return id, name, true
	}
	singleServed := func() (string, string, bool) {
		served := h.ServedSnapshot()
		if len(served) != 1 {
			return "", "", false
		}
		agents := h.AgentsSnapshot()
		for pid, info := range served {
			name := resolveGrokAgentName(firstNonEmptyString(info.AgentID, info.Alias, "Grok Bot"), agents)
			if name == "" {
				name = "Grok Bot"
			}
			return pid, name, true
		}
		return "", "", false
	}

	if toID != "" && toID != hostID {
		if pid, name, ok := lookupServed(toID); ok {
			return pid, name, nil
		}
		if hostID != "" {
			if _, err := h.heartbeatWithID(ctx, hostID); err == nil {
				if pid, name, ok := lookupServed(toID); ok {
					return pid, name, nil
				}
			}
		}
		return "", "", fmt.Errorf("target peer %q is not served by grokbot host %q", toID, hostID)
	}

	if pid, name, ok := singleServed(); ok {
		return pid, name, nil
	}
	if len(h.ServedSnapshot()) == 0 && hostID != "" {
		if _, err := h.heartbeatWithID(ctx, hostID); err == nil {
			if pid, name, ok := singleServed(); ok {
				return pid, name, nil
			}
		}
	}
	servedCount := len(h.ServedSnapshot())
	if servedCount > 1 {
		return "", "", fmt.Errorf("host-addressed target %q is ambiguous across %d served grokbot peers", firstNonEmptyString(toID, hostID), servedCount)
	}
	return "", "", fmt.Errorf("no served grokbot peer available for target %q on host %q", firstNonEmptyString(toID, hostID), hostID)
}

func grokCoalescedMessageIDs(m hub.Message) []int64 {
	ids := append([]int64(nil), m.CoalescedIDs...)
	if len(ids) == 0 && m.ID != 0 {
		ids = []int64{m.ID}
	}
	return ids
}

func coalesceGrokBotMessages(messages []hub.Message, defaultToID string) []hub.Message {
	normalized := make([]hub.Message, 0, len(messages))
	for _, m := range messages {
		if strings.TrimSpace(m.ToID) == "" {
			m.ToID = defaultToID
		}
		normalized = append(normalized, m)
	}
	return hub.CoalesceMessages(normalized)
}

func FormatGrokPrompt(m hub.Message, localFiles []string, downloadErr string) string {
	lines := []string{}
	fromID := strings.TrimSpace(m.FromID)
	fromRole := strings.ToLower(strings.TrimSpace(m.FromRole))
	fromDisplay := strings.TrimSpace(m.FromAlias)
	if fromDisplay == "" {
		fromDisplay = fromID
	}
	fromHost := strings.TrimSpace(m.FromHostAlias)
	roomID := strings.TrimSpace(m.RoomID)
	isHuman := fromRole == "human" || fromID == "dashboard" || IsHumanSender(m)
	if !isHuman && fromID != "" && (fromRole != "" || roomID == "" || strings.HasPrefix(roomID, "peer:")) {
		hostPart := ""
		if fromHost != "" && !strings.EqualFold(fromHost, fromDisplay) {
			hostPart = " · " + fromHost
		}
		lines = append(lines, fmt.Sprintf("[발신: %s%s (ID: %s)]", fromDisplay, hostPart, fromID))
		if roomID == "" || strings.HasPrefix(roomID, "peer:") {
			lines = append(lines, "(이 대화창의 답장은 사용자(대시보드)에게 전달됩니다. 발신 봇에게 회신이 필요하면 peers 스킬로 직접 보내세요.)")
		}
	}
	if reply := strings.TrimSpace(m.ReplyToText); reply != "" {
		who := strings.TrimSpace(m.ReplyToAlias)
		if who == "" {
			who = "이전 메시지"
		}
		lines = append(lines, "> ["+who+"] "+reply)
	}
	if body := strings.TrimSpace(m.Text); body != "" {
		lines = append(lines, body)
	}
	if len(m.Attachments) > 0 || len(localFiles) > 0 || downloadErr != "" {
		lines = append(lines, "[첨부파일]")
		for i, att := range m.Attachments {
			name := att.Name
			if name == "" {
				name = fmt.Sprintf("file-%d", i)
			}
			mimeType := att.Mime
			if mimeType == "" {
				mimeType = "file"
			}
			if i < len(localFiles) && strings.TrimSpace(localFiles[i]) != "" {
				lines = append(lines, fmt.Sprintf("- %s (%s, %dB): %s", name, mimeType, att.Size, localFiles[i]))
				continue
			}
			if downloadErr != "" {
				lines = append(lines, fmt.Sprintf("- %s (다운로드 실패: %s)", name, downloadErr))
			} else {
				lines = append(lines, fmt.Sprintf("- %s (%s, %dB)", name, mimeType, att.Size))
			}
		}
	}
	out := strings.TrimSpace(strings.Join(lines, "\n"))
	if out == "" {
		return "(empty)"
	}
	return out
}

func grokBotRoomKey(botName string) string {
	return strings.ToLower(normalizeGrokLabel(botName))
}

func (h *DynamicGrokBotHost) ensureRoomTracker() *RoomContextTracker {
	h.mu.RLock()
	tr := h.roomTracker
	h.mu.RUnlock()
	if tr != nil {
		return tr
	}
	h.mu.Lock()
	if h.roomTracker == nil {
		h.roomTracker = NewRoomContextTracker()
	}
	tr = h.roomTracker
	h.mu.Unlock()
	return tr
}

func (h *DynamicGrokBotHost) lastRoomForBot(botName string) string {
	botKey := grokBotRoomKey(botName)
	if botKey == "" {
		return ""
	}
	return h.ensureRoomTracker().LastRoom(botKey)
}

func (h *DynamicGrokBotHost) setLastRoomForBot(botName, roomID string) {
	botKey := grokBotRoomKey(botName)
	if botKey == "" {
		return
	}
	h.ensureRoomTracker().Commit(botKey, roomID)
}

func FormatGrokPromptWithRoomContext(m hub.Message, localFiles []string, downloadErr, currRoomID, prevRoomID string) string {
	base := FormatGrokPrompt(m, localFiles, downloadErr)
	currRoomID = strings.TrimSpace(currRoomID)
	prevRoomID = strings.TrimSpace(prevRoomID)
	if currRoomID == "" {
		return base
	}
	prefix := []string{}
	if notice := formatRoomSwitchNotice(prevRoomID, currRoomID, false); notice != "" {
		prefix = append(prefix, notice)
	}
	roomHeader := "[Room: " + currRoomID + "]"
	if kind := classifyRoomKind(currRoomID); kind != "" {
		roomHeader += " (" + kind + ")"
	}
	prefix = append(prefix, roomHeader)
	return strings.Join(prefix, "\n") + "\n" + base
}

func (h *DynamicGrokBotHost) uploadAttachmentBytes(ctx context.Context, data []byte, filename, mimeType, fromID string) (string, error) {
	if len(data) == 0 {
		return "", errors.New("empty media data")
	}
	filename = strings.TrimSpace(filename)
	if filename == "" {
		filename = "media.bin"
	}
	filename = strings.NewReplacer("\r", "_", "\n", "_", "\"", "_", "/", "_", "\\", "_").Replace(filename)
	if mimeType == "" {
		mimeType = "application/octet-stream"
	}
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	if strings.TrimSpace(fromID) != "" {
		if err := mw.WriteField("from_id", fromID); err != nil {
			return "", err
		}
	}
	header := make(textproto.MIMEHeader)
	header.Set("Content-Disposition", fmt.Sprintf(`form-data; name="file"; filename="%s"`, filename))
	header.Set("Content-Type", mimeType)
	fw, err := mw.CreatePart(header)
	if err != nil {
		return "", err
	}
	if _, err := fw.Write(data); err != nil {
		return "", err
	}
	if err := mw.Close(); err != nil {
		return "", err
	}
	base := strings.TrimRight(h.Hub.BaseURL, "/")
	req, err := http.NewRequestWithContext(ctx, "POST", base+"/attachments", &buf)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "peers-go/"+version.Version)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	if auth := config.NormalizeAuth(h.Hub.Auth); auth != "" {
		req.Header.Set("Authorization", auth)
	}
	hc := h.Hub.HTTP
	if hc == nil {
		hc = http.DefaultClient
	}
	resp, err := hc.Do(req)
	if err != nil {
		return "", err
	}
	b, readErr := io.ReadAll(resp.Body)
	resp.Body.Close()
	if readErr != nil {
		return "", readErr
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", &hub.HTTPError{StatusCode: resp.StatusCode, Status: resp.Status, Body: strings.TrimSpace(string(b))}
	}
	var out struct {
		ID           string `json:"id"`
		AttachmentID string `json:"attachment_id"`
	}
	if err := json.Unmarshal(b, &out); err != nil {
		return "", err
	}
	if out.ID != "" {
		return out.ID, nil
	}
	if out.AttachmentID != "" {
		return out.AttachmentID, nil
	}
	return "", errors.New("attachments upload response did not include id")
}

func (h *DynamicGrokBotHost) uploadRowMedia(ctx context.Context, fromPeerID string, media []GrokMedia) []string {
	if len(media) == 0 {
		return nil
	}
	out := []string{}
	for _, item := range media {
		if len(out) >= 5 {
			break
		}
		src := strings.TrimSpace(item.Src)
		if src == "" {
			continue
		}
		h.mu.RLock()
		cached := h.mediaCache[src]
		h.mu.RUnlock()
		if cached != "" {
			out = append(out, cached)
			continue
		}
		data, filename, mimeType, err := h.Driver.FetchMediaBytes(ctx, src, firstNonEmptyString(item.Kind, "image"))
		if err != nil || len(data) == 0 {
			if err != nil {
				h.log("outbound media fetch failed: " + err.Error())
			}
			continue
		}
		aid, err := h.uploadAttachmentBytes(ctx, data, filename, mimeType, fromPeerID)
		if err != nil || aid == "" {
			if err != nil {
				h.log("outbound media upload failed: " + err.Error())
			}
			continue
		}
		h.mu.Lock()
		h.mediaCache[src] = aid
		h.mediaCacheOrder = append(h.mediaCacheOrder, src)
		for len(h.mediaCacheOrder) > 200 {
			old := h.mediaCacheOrder[0]
			h.mediaCacheOrder = h.mediaCacheOrder[1:]
			delete(h.mediaCache, old)
		}
		h.mu.Unlock()
		out = append(out, aid)
	}
	return out
}

func (h *DynamicGrokBotHost) sendGrokMessage(ctx context.Context, fromID, toID, text, roomID string, replyToID int64, attachmentIDs []string) error {
	body := map[string]any{"from_id": fromID, "to_id": toID, "text": text}
	if roomID != "" {
		body["room_id"] = roomID
	}
	if replyToID != 0 {
		body["reply_to_id"] = replyToID
	}
	if len(attachmentIDs) > 0 {
		body["attachments"] = attachmentIDs
	}
	return h.Hub.JSON(ctx, "POST", "/send-message", body, nil)
}

func isBotPeerDMMessage(m hub.Message) bool {
	return IsBotPeerDM(m)
}

func (h *DynamicGrokBotHost) processMessage(ctx context.Context, m hub.Message) {
	toID := strings.TrimSpace(m.ToID)
	if toID == "" {
		toID = h.PeerID()
	}
	fromID := strings.TrimSpace(m.FromID)
	roomID := strings.TrimSpace(m.RoomID)
	replyFromID, botName, resolveErr := h.resolveTargetBot(ctx, toID)
	if resolveErr != nil {
		h.log(fmt.Sprintf("ignoring message %d for unserved target %q: %v", m.ID, toID, resolveErr))
		return
	}
	if botName == "" {
		botName = "Grok Bot"
	}
	isHuman := IsHumanSender(m)
	var activeHumanRoute GrokHumanRoute
	if isHuman && fromID != "" {
		activeHumanRoute = h.recordHumanTurn(botName, fromID, roomID, replyFromID)
	}

	if hub.IsInterruptText(m.Text) {
		_ = h.Driver.SelectBot(ctx, botName)
		h.Driver.Interrupt(ctx)
		h.interruptEvent.Clear()
		h.reportActivity(replyFromID, "idle", "")
		_ = h.sendGrokMessage(ctx, replyFromID, fromID, fmt.Sprintf("⏹ [%s] 현재 작업을 중단했습니다.", botName), roomID, m.ID, nil)
		_ = h.saveState()
		return
	}
	if isHuman && fromID != "" {
		h.recordPeerOriginForActiveTurn(ctx, botName, replyFromID, activeHumanRoute, m.Text)
	}

	localFiles := []string{}
	downloadErr := ""
	if len(m.Attachments) > 0 {
		files, err := h.Hub.DownloadAttachments(ctx, m)
		localFiles = files
		if err != nil {
			downloadErr = err.Error()
			h.log("incoming attachment download failed: " + err.Error())
		}
	}
	currRoom := roomID
	if currRoom == "" && strings.TrimSpace(replyFromID) != "" {
		currRoom = "direct:" + strings.TrimSpace(replyFromID)
	}
	prevRoom := h.lastRoomForBot(botName)
	prompt := FormatGrokPromptWithRoomContext(m, localFiles, downloadErr, currRoom, prevRoom)

	botDM := isBotPeerDMMessage(m)
	if botDM && fromID != "" {
		raw := strings.TrimSpace(m.Text)
		if ShouldSuppressBotAlert(raw) || !AntiLoopAllow(BotAntiLoopKey(fromID, raw), 180*time.Second) {
			h.log(fmt.Sprintf("suppressed bot-to-bot alert/duplicate from %s to prevent loop", fromID))
			_ = h.saveState()
			return
		}
	}

	targetToID := fromID
	targetRoomID := roomID
	attachReplyTo := m.ID
	if botDM {
		targetToID, targetRoomID = h.resolveBotDMRoute(ctx, botName, fromID, replyFromID)
		attachReplyTo = 0
	}

	streamedCount := 0
	var streamedTexts []string
	var emitBubbleErr error
	emitBubble := func(rowKey, text string, media []GrokMedia) {
		clean := strings.TrimSpace(text)
		if clean != "" {
			streamedTexts = append(streamedTexts, clean)
		}
		attIDs := h.uploadRowMedia(ctx, replyFromID, media)
		if clean == "" && len(attIDs) == 0 {
			return
		}
		replyTo := int64(0)
		if streamedCount == 0 && attachReplyTo != 0 {
			replyTo = attachReplyTo
		}
		if err := h.sendGrokMessage(ctx, replyFromID, targetToID, clean, targetRoomID, replyTo, attIDs); err != nil && emitBubbleErr == nil {
			emitBubbleErr = err
		}
		streamedCount++
		h.recordDeliveredKeys(botName, []string{rowKey})
		_ = h.saveState()
	}

	h.interruptEvent.Clear()
	var activityLease *ActivityLease
	if h.Activity != nil && strings.TrimSpace(replyFromID) != "" {
		activityLease = h.Activity.Begin(ctx, replyFromID, botName+" 처리 중…")
		defer h.Activity.End(context.Background(), activityLease)
	} else {
		h.reportActivity(replyFromID, "working", botName+" 처리 중…")
	}
	res, err := h.Driver.SendAndWait(ctx, botName, prompt, GrokSendOptions{
		OnProgress: func(detail string) {
			if activityLease != nil {
				h.Activity.Update(replyFromID, detail)
			} else {
				h.reportActivity(replyFromID, "working", detail)
			}
		},
		OnBubble:       emitBubble,
		FilePaths:      append([]string(nil), localFiles...),
		InterruptEvent: h.interruptEvent,
	})
	if err != nil {
		if activityLease == nil {
			h.reportActivity(replyFromID, "idle", "")
		}
		_ = h.sendGrokMessage(ctx, replyFromID, targetToID, fmt.Sprintf("⚠️ [%s] 처리 중 오류: %v", botName, err), targetRoomID, attachReplyTo, nil)
		_ = h.saveState()
		return
	}
	if currRoom != "" {
		h.setLastRoomForBot(botName, currRoom)
	}
	if emitBubbleErr != nil {
		h.log("streamed bubble delivery warning: " + emitBubbleErr.Error())
	}
	if res == nil {
		res = &GrokSendResult{}
	}
	if isHuman && fromID != "" {
		turnOutputs := append([]string(nil), streamedTexts...)
		if txt := strings.TrimSpace(res.Text); txt != "" {
			turnOutputs = append(turnOutputs, txt)
		}
		if len(turnOutputs) > 0 {
			h.recordPeerOriginForActiveTurn(ctx, botName, replyFromID, activeHumanRoute, turnOutputs...)
		}
	}
	wasInterrupted := res.Interrupted || h.interruptEvent.IsSet()
	if wasInterrupted {
		h.interruptEvent.Clear()
	}
	h.recordDeliveredKeys(botName, res.BeforeKeys)
	h.recordDeliveredKeys(botName, res.DeliveredKeys)
	h.mu.Lock()
	h.seededBots[botName] = true
	h.mu.Unlock()

	if wasInterrupted {
		if streamedCount == 0 && (strings.TrimSpace(res.Text) != "" || len(res.Media) > 0) {
			attIDs := h.uploadRowMedia(ctx, replyFromID, res.Media)
			if strings.TrimSpace(res.Text) != "" || len(attIDs) > 0 {
				_ = h.sendGrokMessage(ctx, replyFromID, targetToID, strings.TrimSpace(res.Text), targetRoomID, attachReplyTo, attIDs)
			}
		}
		stopReply := int64(0)
		if streamedCount == 0 && strings.TrimSpace(res.Text) == "" && len(res.Media) == 0 {
			stopReply = attachReplyTo
		}
		_ = h.sendGrokMessage(ctx, replyFromID, targetToID, fmt.Sprintf("⏹ [%s] 현재 작업을 중단했습니다.", botName), targetRoomID, stopReply, nil)
	} else if res.IsReactionOnly && botDM {
		h.log(fmt.Sprintf("reaction-only ack (%s) to bot %s — closed cleanly without echo", res.Text, fromID))
	} else if streamedCount == 0 && (strings.TrimSpace(res.Text) != "" || len(res.Media) > 0) {
		attIDs := h.uploadRowMedia(ctx, replyFromID, res.Media)
		if strings.TrimSpace(res.Text) != "" || len(attIDs) > 0 {
			_ = h.sendGrokMessage(ctx, replyFromID, targetToID, strings.TrimSpace(res.Text), targetRoomID, attachReplyTo, attIDs)
		}
	}
	if activityLease == nil {
		h.reportActivity(replyFromID, "idle", "")
	}
	_ = h.saveState()
}

type grokSyncMessageHandler struct {
	host *DynamicGrokBotHost
}

func (g *grokSyncMessageHandler) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		g.host.processMessage(ctx, m)
	}
	return nil
}

func (g *grokSyncMessageHandler) Interrupt(reason string) {
	g.host.interruptEvent.Set()
}

func (h *DynamicGrokBotHost) ensureAsyncDispatcher() *AsyncDispatcher {
	if !h.Async.Enabled {
		return nil
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.dispatcher == nil {
		cfg := h.Async
		cfg.Enabled = true
		// CDP drives a single browser tab; keep async non-blocking reception + ack/split
		// while serializing actual browser tab turns unless explicitly overridden.
		if cfg.MaxConcurrentRooms <= 0 {
			cfg.MaxConcurrentRooms = 1
		}
		if cfg.Hub == nil {
			cfg.Hub = h.Hub
		}
		if cfg.Activity == nil {
			cfg.Activity = h.Activity
		}
		if cfg.Logger == nil {
			cfg.Logger = h.Logger
		}
		if cfg.ResponderID == nil {
			cfg.ResponderID = func(m hub.Message) string {
				if id := strings.TrimSpace(m.ToID); id != "" && !strings.EqualFold(id, "all") {
					return id
				}
				return h.PeerID()
			}
		}
		h.dispatcher = NewAsyncDispatcher(&grokSyncMessageHandler{host: h}, cfg)
	}
	return h.dispatcher
}

func (h *DynamicGrokBotHost) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	if disp := h.ensureAsyncDispatcher(); disp != nil {
		return disp.HandleMessages(ctx, msgs)
	}
	for _, m := range msgs {
		h.processMessage(ctx, m)
	}
	return nil
}

func (h *DynamicGrokBotHost) Interrupt(reason string) {
	h.mu.RLock()
	disp := h.dispatcher
	h.mu.RUnlock()
	if disp != nil {
		disp.Interrupt(reason)
		return
	}
	h.interruptEvent.Set()
}

func (h *DynamicGrokBotHost) seenIDsSnapshot() map[int64]bool {
	h.mu.RLock()
	defer h.mu.RUnlock()
	out := make(map[int64]bool, len(h.state.SeenMessageIDs))
	for _, id := range h.state.SeenMessageIDs {
		out[id] = true
	}
	return out
}

func (h *DynamicGrokBotHost) markSeen(ids ...int64) {
	h.mu.Lock()
	seen := map[int64]bool{}
	for _, id := range h.state.SeenMessageIDs {
		seen[id] = true
	}
	for _, id := range ids {
		if id != 0 {
			seen[id] = true
		}
	}
	vals := make([]int64, 0, len(seen))
	for id := range seen {
		vals = append(vals, id)
	}
	sort.Slice(vals, func(i, j int) bool { return vals[i] < vals[j] })
	if len(vals) > 500 {
		vals = vals[len(vals)-500:]
	}
	h.state.SeenMessageIDs = vals
	h.mu.Unlock()
}

func (h *DynamicGrokBotHost) processInterruptSeq(peerID string, seq int64) bool {
	if seq <= 0 {
		return false
	}
	if peerID == "" {
		peerID = h.PeerID()
	}
	h.mu.Lock()
	if seq <= h.interruptSeqs[peerID] {
		h.mu.Unlock()
		return false
	}
	h.interruptSeqs[peerID] = seq
	h.mu.Unlock()
	h.interruptEvent.Set()
	return true
}

func (h *DynamicGrokBotHost) handleHubInterrupts(resp *hub.PollResponse) {
	if resp == nil {
		return
	}
	interrupted := false
	if resp.InterruptSeq > 0 {
		interrupted = h.processInterruptSeq(h.PeerID(), resp.InterruptSeq) || interrupted
	}
	for pid, seq := range resp.Interrupts {
		interrupted = h.processInterruptSeq(pid, seq) || interrupted
	}
	if interrupted || h.interruptEvent.IsSet() {
		h.Driver.Interrupt(context.Background())
		h.interruptEvent.Clear()
		h.reportActivity(h.PeerID(), "idle", "")
	}
}

func (h *DynamicGrokBotHost) PollOnce(ctx context.Context) (int, error) {
	hostID := h.PeerID()
	if hostID == "" {
		return 0, errors.New("grokbot host is not registered")
	}
	h.mu.RLock()
	lastRefresh := h.lastAgentRefresh
	h.mu.RUnlock()
	if time.Since(lastRefresh) >= DefaultGrokBotAgentRefreshSec {
		if err := h.refreshAgentsWithPeers(ctx, true); err == nil {
			if hb, err := h.heartbeatWithID(ctx, hostID); err == nil && hb.UpdateRequested {
				h.triggerUpdate()
			}
		}
	}
	var resp hub.PollResponse
	body := map[string]any{"id": hostID, "mark_delivered": false, "bridge_mode": "cloud"}
	if err := h.Hub.JSON(ctx, "POST", "/poll-messages", body, &resp); err != nil {
		return 0, err
	}
	h.handleHubInterrupts(&resp)
	seen := h.seenIDsSnapshot()
	unseen := []hub.Message{}
	newIDs := []int64{}
	for _, msg := range resp.Messages {
		if msg.ID != 0 && seen[msg.ID] {
			_ = h.Hub.MarkMessageDelivered(ctx, msg.ID)
			continue
		}
		unseen = append(unseen, msg)
		if msg.ID != 0 {
			newIDs = append(newIDs, msg.ID)
		}
	}
	if len(newIDs) > 0 {
		h.markSeen(newIDs...)
	}
	coalesced := coalesceGrokBotMessages(unseen, hostID)
	handled := 0
	disp := h.ensureAsyncDispatcher()
	for _, msg := range coalesced {
		if disp != nil {
			_ = disp.HandleMessages(ctx, []hub.Message{msg})
		} else {
			h.processMessage(ctx, msg)
		}
		for _, id := range grokCoalescedMessageIDs(msg) {
			_ = h.Hub.MarkMessageDelivered(ctx, id)
		}
		handled++
	}
	_ = h.saveState()
	return handled, nil
}

func grokAssistantSignature(row GrokAssistantRow) string {
	media := make([]string, 0, len(row.Media))
	for _, item := range row.Media {
		media = append(media, item.Src)
	}
	return strings.TrimSpace(row.Text) + "|" + strings.Join(media, "|")
}

func (h *DynamicGrokBotHost) SeedActiveBot(ctx context.Context) {
	if h.Driver == nil {
		return
	}
	botName, assistants, _, _, err := h.Driver.SnapshotActiveBot(ctx)
	if err != nil {
		return
	}
	keys := []string{}
	for _, row := range assistants {
		if row.Key != "" {
			keys = append(keys, row.Key)
		}
	}
	h.recordDeliveredKeys(botName, keys)
	h.mu.Lock()
	h.seededBots[botName] = true
	h.mu.Unlock()
	_ = h.saveState()
}

func (h *DynamicGrokBotHost) PollFollowups(ctx context.Context, stable time.Duration) int {
	if h.PeerID() == "" || h.Driver == nil {
		return 0
	}
	if stable <= 0 {
		stable = 2200 * time.Millisecond
	}
	botName, assistants, busy, busyLabel, err := h.Driver.SnapshotActiveBot(ctx)
	if err != nil {
		return 0
	}
	h.mu.RLock()
	seeded := h.seededBots[botName]
	h.mu.RUnlock()
	if !seeded {
		keys := []string{}
		for _, row := range assistants {
			if row.Key != "" {
				keys = append(keys, row.Key)
			}
		}
		h.recordDeliveredKeys(botName, keys)
		h.mu.Lock()
		h.seededBots[botName] = true
		h.mu.Unlock()
		_ = h.saveState()
		return 0
	}
	peerID := h.resolvePeerForBot(botName)
	if peerID != "" {
		if busy {
			detail := botName + " 작업 실행 중…"
			if busyLabel != "" {
				detail = botName + ": " + busyLabel
			}
			h.mu.RLock()
			prev := h.followupBusy[botName]
			h.mu.RUnlock()
			if prev != detail {
				h.mu.Lock()
				h.followupBusy[botName] = detail
				h.mu.Unlock()
				h.reportActivity(peerID, "working", detail)
			}
		} else {
			h.mu.Lock()
			_, wasBusy := h.followupBusy[botName]
			delete(h.followupBusy, botName)
			h.mu.Unlock()
			if wasBusy {
				h.reportActivity(peerID, "idle", "")
			}
		}
	}
	h.mu.RLock()
	delivered := map[string]bool{}
	for _, key := range h.state.DeliveredKeys[botName] {
		delivered[key] = true
	}
	h.mu.RUnlock()
	now := h.now()
	maxIdx := -1
	for _, row := range assistants {
		if row.Idx > maxIdx {
			maxIdx = row.Idx
		}
	}
	sent := 0
	for _, row := range assistants {
		key := strings.TrimSpace(row.Key)
		txt := strings.TrimSpace(row.Text)
		if key == "" || (txt == "" && len(row.Media) == 0) || delivered[key] {
			continue
		}
		sig := grokAssistantSignature(row)
		pkey := botName + "\x00" + key
		h.mu.Lock()
		prev, ok := h.followupPending[pkey]
		if !ok || prev.Signature != sig {
			h.followupPending[pkey] = grokFollowupPending{Signature: sig, ChangedAt: now}
			h.mu.Unlock()
			continue
		}
		h.mu.Unlock()
		elapsed := now.Sub(prev.ChangedAt)
		hasNewer := row.Idx < maxIdx
		ready := (!busy && elapsed >= stable) || (hasNewer && elapsed >= time.Second) || (busy && elapsed >= maxDuration(stable, 2500*time.Millisecond))
		if !ready {
			continue
		}
		if peerID == "" {
			h.log(fmt.Sprintf("follow-up deferred for %s/%s: no resolved served peer", botName, key))
			continue
		}
		toID, roomID := h.resolveFollowupRoute(ctx, botName, peerID)
		if toID == "" {
			h.log(fmt.Sprintf("follow-up deferred for %s/%s: no human route resolved", botName, key))
			continue
		}
		attIDs := h.uploadRowMedia(ctx, peerID, row.Media)
		if txt != "" || len(attIDs) > 0 {
			if err := h.sendGrokMessage(ctx, peerID, toID, txt, roomID, 0, attIDs); err != nil {
				h.log("follow-up delivery error: " + err.Error())
				continue
			}
			sent++
		}
		h.mu.Lock()
		delete(h.followupPending, pkey)
		h.mu.Unlock()
		h.recordDeliveredKeys(botName, []string{key})
		delivered[key] = true
		_ = h.saveState()
	}
	visible := map[string]bool{}
	for _, row := range assistants {
		visible[row.Key] = true
	}
	h.mu.Lock()
	for pkey := range h.followupPending {
		parts := strings.SplitN(pkey, "\x00", 2)
		if len(parts) == 2 && parts[0] == botName && !visible[parts[1]] {
			delete(h.followupPending, pkey)
		}
	}
	h.mu.Unlock()
	return sent
}

func maxDuration(a, b time.Duration) time.Duration {
	if a > b {
		return a
	}
	return b
}

func (h *DynamicGrokBotHost) Heartbeat(ctx context.Context) error {
	hostID := h.PeerID()
	if hostID == "" {
		return errors.New("grokbot host is not registered")
	}
	resp, err := h.heartbeatWithID(ctx, hostID)
	if err != nil {
		return err
	}
	if resp.Reregister {
		return h.register(ctx, false)
	}
	if resp.UpdateRequested {
		h.triggerUpdate()
	}
	return nil
}

func (h *DynamicGrokBotHost) triggerUpdate() {
	h.mu.Lock()
	if h.updateRunning {
		h.mu.Unlock()
		return
	}
	h.updateRunning = true
	h.mu.Unlock()
	go func() {
		defer func() {
			h.mu.Lock()
			h.updateRunning = false
			h.mu.Unlock()
		}()
		if h.UpdateRequestWithClient != nil {
			h.UpdateRequestWithClient(h.Hub)
		} else if h.UpdateRequest != nil {
			h.UpdateRequest()
		}
	}()
}

func (h *DynamicGrokBotHost) wake() {
	select {
	case h.wakeCh <- struct{}{}:
	default:
	}
}

func (h *DynamicGrokBotHost) handleEvent(ev hub.Event) bool {
	pid, seq, typ := ev.InterruptPayload()
	if ev.Name == "wake" && typ != "interrupt" {
		h.wake()
	}
	switch ev.Name {
	case "revoked":
		return false
	case "peer_update_requested":
		h.triggerUpdate()
		h.wake()
	case "interrupt":
		if seq > 0 {
			h.processInterruptSeq(pid, seq)
		} else {
			h.interruptEvent.Set()
		}
		h.wake()
	case "wake":
		if typ == "interrupt" {
			if seq > 0 {
				h.processInterruptSeq(pid, seq)
			} else {
				h.interruptEvent.Set()
			}
		}
	}
	return true
}

func (h *DynamicGrokBotHost) Run(ctx context.Context, poll, hbInterval time.Duration) error {
	if poll <= 0 {
		poll = DefaultGrokBotSafetyPollSec
	}
	if hbInterval <= 0 {
		hbInterval = DefaultGrokBotHeartbeatSec
	}
	if err := h.Register(ctx); err != nil {
		return err
	}
	h.SeedActiveBot(ctx)
	runCtx, cancel := context.WithCancel(ctx)
	streamFn := h.streamEventsFn
	if streamFn == nil {
		streamFn = h.Hub.StreamEvents
	}
	sse := newSSESupervisor(streamFn, h.sseMinBackoff, h.sseMaxBackoff)
	var bgWG sync.WaitGroup
	sseErr := make(chan error, 1)
	bgWG.Add(1)
	go func() {
		defer bgWG.Done()
		err := sse.Run(runCtx, h.PeerID, h.handleEvent, cancel)
		if err != nil && !errors.Is(err, context.Canceled) {
			select {
			case sseErr <- err:
			default:
			}
		}
	}()
	defer func() {
		if id := h.PeerID(); id != "" {
			_, _ = h.Hub.Unregister(context.Background(), id)
		}
		if h.Driver != nil {
			h.Driver.Close()
		}
	}()
	pollTicker := time.NewTicker(poll)
	hbTicker := time.NewTicker(hbInterval)
	followTicker := time.NewTicker(DefaultGrokBotFollowupPollSec)
	defer pollTicker.Stop()
	defer hbTicker.Stop()
	defer followTicker.Stop()
	heartbeatErr := make(chan error, 1)
	heartbeatErrOrNil := func() error {
		select {
		case err := <-heartbeatErr:
			return err
		default:
			return nil
		}
	}
	hbWakeCh := make(chan struct{}, 1)
	sysWakeCh := make(chan time.Duration, 1)
	var heartbeatWG sync.WaitGroup
	heartbeatWG.Add(1)
	go func() {
		defer heartbeatWG.Done()
		runHeartbeat := func() bool {
			prevPeerID := h.PeerID()
			if err := h.Heartbeat(runCtx); err != nil && runCtx.Err() == nil {
				if hub.IsHTTPStatus(err, 410) {
					select {
					case heartbeatErr <- err:
					default:
					}
					cancel()
					return false
				}
				h.log("heartbeat error: " + err.Error())
			}
			if h.PeerID() != prevPeerID {
				sse.ResetForWake()
			}
			return true
		}
		for {
			select {
			case <-runCtx.Done():
				return
			case <-hbWakeCh:
				if !runHeartbeat() {
					return
				}
				hbTicker.Reset(hbInterval)
			case <-hbTicker.C:
				if !runHeartbeat() {
					return
				}
			}
		}
	}()
	ww := NewWakeWatch(h.WakeCheckInterval, h.WakeJumpThreshold, h.nowFn, h.monoFn)
	bgWG.Add(1)
	go func() {
		defer bgWG.Done()
		ww.Run(runCtx, func(jump time.Duration) {
			h.log(formatWakeLog(jump))
			sse.ResetForWake()
			select {
			case hbWakeCh <- struct{}{}:
			default:
			}
			select {
			case sysWakeCh <- jump:
			default:
			}
			if h.OnWake != nil {
				h.OnWake(jump)
			}
		})
	}()
	defer func() {
		cancel()
		h.Interrupt("shutdown")
		h.mu.RLock()
		disp := h.dispatcher
		h.mu.RUnlock()
		if disp != nil {
			disp.Wait()
		}
		heartbeatWG.Wait()
		bgWG.Wait()
	}()
	if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
		h.log("initial grokbot poll error: " + err.Error())
	}
	for {
		if runCtx.Err() != nil {
			if err := heartbeatErrOrNil(); err != nil {
				return err
			}
			return nil
		}
		select {
		case <-runCtx.Done():
			if err := heartbeatErrOrNil(); err != nil {
				return err
			}
			return nil
		case err := <-heartbeatErr:
			return err
		case err := <-sseErr:
			if hub.IsHTTPStatus(err, 410) || strings.Contains(err.Error(), "410") {
				return err
			}
		case <-sysWakeCh:
			if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
				h.log("wake poll error: " + err.Error())
			}
			pollTicker.Reset(poll)
		case <-h.wakeCh:
			if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
				h.log("wake poll error: " + err.Error())
			}
		case <-pollTicker.C:
			if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
				h.log("poll error: " + err.Error())
			}
		case <-followTicker.C:
			h.PollFollowups(runCtx, 2200*time.Millisecond)
		}
	}
}

func RunDynamicGrokBotHost(ctx context.Context, base *hub.Client, driver GrokBotDriver, poll, hbInterval time.Duration, hooks HostHooks) error {
	if base == nil {
		return errors.New("hub client is required")
	}
	hostClient := base.Clone()
	hostClient.Kind = "openbot-host"
	hostClient.Role = "grokbot"
	hostClient.PID = 0
	host := NewDynamicGrokBotHost(hostClient, driver, hostClient.Name)
	host.Activity = hooks.Activity
	host.Async = hooks.Async
	host.UpdateRequest = hooks.UpdateRequest
	host.UpdateRequestWithClient = hooks.UpdateRequestWithClient
	return host.Run(ctx, poll, hbInterval)
}
