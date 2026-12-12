package hub

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/textutil"
	"github.com/insightflo/peers-bridge/internal/version"
)

type HTTPError struct {
	StatusCode int
	Status     string
	Body       string
}

func (e *HTTPError) Error() string {
	return fmt.Sprintf("hub HTTP %d %s: %s", e.StatusCode, e.Status, e.Body)
}

func IsHTTPStatus(err error, code int) bool {
	var he *HTTPError
	return errors.As(err, &he) && he.StatusCode == code
}

type AgentSpec struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type Peer struct {
	ID          string `json:"id"`
	Alias       string `json:"alias"`
	LogicalName string `json:"logical_name"`
	DisplayName string `json:"display_name"`
	AgentName   string `json:"agent_name"`
	Kind        string `json:"kind"`
	Role        string `json:"role"`
	HostID      string `json:"host_id"`
	AgentID     string `json:"agent_id"`
	Status      string `json:"status"`
}

type Attachment struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Mime string `json:"mime"`
	Size int64  `json:"size"`
}

type SendMessageRequest struct {
	FromID      string   `json:"from_id"`
	FromPID     int      `json:"from_pid,omitempty"`
	ToID        string   `json:"to_id"`
	RoomID      string   `json:"room_id,omitempty"`
	Text        string   `json:"text"`
	BridgeMode  string   `json:"bridge_mode,omitempty"`
	ReplyToID   int64    `json:"reply_to_id,omitempty"`
	Attachments []string `json:"attachments,omitempty"`
	Proactive   bool     `json:"proactive,omitempty"`
}

type Message struct {
	ID              int64             `json:"id"`
	FromID          string            `json:"from_id"`
	FromAlias       string            `json:"from_alias"`
	FromDisplayName string            `json:"from_display_name"`
	FromRole        string            `json:"from_role"`
	FromKind        string            `json:"from_kind"`
	FromHostAlias   string            `json:"from_host_alias"`
	ToID            string            `json:"to_id"`
	RoomID          string            `json:"room_id"`
	RoomName        string            `json:"room_name,omitempty"`
	TaskID          int64             `json:"task_id,omitempty"`
	TaskTitle       string            `json:"task_title,omitempty"`
	Text            string            `json:"text"`
	SentAt          string            `json:"sent_at"`
	ReplyToID       int64             `json:"reply_to_id"`
	ReplyToText     string            `json:"reply_to_text"`
	ReplyToAlias    string            `json:"reply_to_alias"`
	Attachments     []Attachment      `json:"attachments"`
	LocalFiles      []string          `json:"local_files,omitempty"`
	LocalFileError  string            `json:"local_files_error,omitempty"`
	CoalescedIDs    []int64           `json:"coalesced_ids,omitempty"`
	Extra           map[string]string `json:"-"`
}

type HeartbeatResponse struct {
	OK                   bool         `json:"ok"`
	Reregister           bool         `json:"reregister"`
	BundleVersion        string       `json:"bundle_version"`
	UpdateRequested      bool         `json:"update_requested"`
	ServedPeers          []ServedPeer `json:"served_peers"`
	ReconnectRequested   bool         `json:"reconnect_requested,omitempty"`
	ReconnectMode        string       `json:"reconnect_mode,omitempty"`
	ReconnectSeq         int64        `json:"reconnect_seq,omitempty"`
	ReconnectRequestedAt string       `json:"reconnect_requested_at,omitempty"`
}

type ServedPeer struct {
	ID      string `json:"id"`
	Alias   string `json:"alias"`
	AgentID string `json:"agent_id"`
}

type PollResponse struct {
	Messages             []Message        `json:"messages"`
	Reregister           bool             `json:"reregister"`
	InterruptSeq         int64            `json:"interrupt_seq"`
	InterruptRequestedAt string           `json:"interrupt_requested_at"`
	Interrupts           map[string]int64 `json:"interrupts"`
}

type Task struct {
	ID           int64    `json:"id"`
	Title        string   `json:"title"`
	Description  string   `json:"description"`
	Status       string   `json:"status"`
	Priority     string   `json:"priority"`
	Assignees    []string `json:"assignees"`
	RoomID       string   `json:"room_id"`
	LatestUpdate string   `json:"latest_update"`
}

// ChatRoom mirrors the hub's public chat-room shape (list and create).
type ChatRoom struct {
	ID        string   `json:"id"`
	Name      string   `json:"name"`
	Members   []string `json:"members"`
	BotRelay  bool     `json:"bot_relay"`
	CreatedAt string   `json:"created_at"`
	UpdatedAt string   `json:"updated_at"`
}

// CreateRoomRequest is the payload accepted by room create routes.
type CreateRoomRequest struct {
	ID       string   `json:"id,omitempty"`
	Name     string   `json:"name"`
	Members  []string `json:"members"`
	BotRelay bool     `json:"bot_relay"`
}

var errRoomsLegacyResponse = errors.New("rooms route returned a legacy non-JSON response")

type BundleFile struct {
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
	URL    string `json:"url"`
}

type BundleManifest struct {
	Version  string                `json:"version"`
	Files    map[string]BundleFile `json:"files"`
	Binaries *BinaryManifest       `json:"binaries"`
}

type BinaryPlatforms struct {
	List []string
	Map  map[string]map[string]BundleFile
}

func (p *BinaryPlatforms) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		*p = BinaryPlatforms{}
		return nil
	}
	switch trimmed[0] {
	case '[':
		var list []string
		if err := json.Unmarshal(trimmed, &list); err != nil {
			return err
		}
		p.List = list
		p.Map = nil
		return nil
	case '{':
		var nested map[string]map[string]BundleFile
		if err := json.Unmarshal(trimmed, &nested); err != nil {
			return err
		}
		p.Map = nested
		p.List = nil
		return nil
	default:
		return fmt.Errorf("binaries.platforms must be an array or object")
	}
}

func (p BinaryPlatforms) HasAsset(asset string) bool {
	for _, item := range p.List {
		if item == asset {
			return true
		}
	}
	return false
}

type BinaryManifest struct {
	Version        string          `json:"version"`
	ReleaseBaseURL string          `json:"release_base_url"`
	ChecksumsURL   string          `json:"checksums_url"`
	Platforms      BinaryPlatforms `json:"platforms"`
}

type Event struct {
	Name string
	Data string
}

func (e Event) InterruptPayload() (peerID string, seq int64, typ string) {
	var obj struct {
		PeerID string `json:"peer_id"`
		Seq    int64  `json:"seq"`
		Type   string `json:"type"`
	}
	if json.Unmarshal([]byte(e.Data), &obj) == nil {
		return obj.PeerID, obj.Seq, strings.ToLower(obj.Type)
	}
	return "", 0, ""
}

type reconnectEventPayload struct {
	PeerID          string `json:"peer_id"`
	RequestedPeerID string `json:"requested_peer_id"`
	Mode            string `json:"mode"`
	Seq             int64  `json:"seq"`
	RequestedAt     string `json:"requested_at"`
}

func (e Event) reconnectPayload() (reconnectEventPayload, bool) {
	var obj reconnectEventPayload
	if err := json.Unmarshal([]byte(e.Data), &obj); err != nil {
		return reconnectEventPayload{}, false
	}
	return obj, true
}

func (e Event) ReconnectPayload() (peerID string, mode string, seq int64, ok bool) {
	obj, ok := e.reconnectPayload()
	if !ok {
		return "", "", 0, false
	}
	peerID = strings.TrimSpace(obj.RequestedPeerID)
	if peerID == "" {
		peerID = strings.TrimSpace(obj.PeerID)
	}
	return peerID, strings.ToLower(strings.TrimSpace(obj.Mode)), obj.Seq, true
}

func (e Event) ReconnectRequestedAt() string {
	obj, ok := e.reconnectPayload()
	if !ok {
		return ""
	}
	return strings.TrimSpace(obj.RequestedAt)
}

type Client struct {
	BaseURL       string
	Auth          string
	Name          string
	Summary       string
	StateDir      string
	Kind          string
	Role          string
	HostID        string
	AgentID       string
	Agents        []AgentSpec
	PID           int
	HTTP          *http.Client
	mu                sync.RWMutex
	peerID            string
	backendStatus     string
	backendError      string
	heartbeatObserver func(*HeartbeatResponse)
}

func New(cfg config.Config) *Client {
	name := strings.TrimSpace(cfg.Name)
	if name == "" {
		name = "peers"
	}
	return &Client{
		BaseURL: strings.TrimRight(cfg.BrokerURL, "/"), Auth: config.NormalizeAuth(cfg.BrokerAuth),
		Name: name, Summary: cfg.Summary, StateDir: cfg.StateDir, Kind: "peer", PID: os.Getpid(),
		HTTP: &http.Client{Timeout: 20 * time.Second},
	}
}

func (c *Client) headers(jsonBody bool) http.Header {
	h := http.Header{}
	h.Set("User-Agent", "peers-go/"+version.Version)
	if jsonBody {
		h.Set("Content-Type", "application/json")
	}
	if c.Auth != "" {
		h.Set("Authorization", c.Auth)
	}
	return h
}

func (c *Client) url(path string) string {
	if strings.HasPrefix(path, "http://") || strings.HasPrefix(path, "https://") {
		return path
	}
	return c.BaseURL + path
}

func sleepContext(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}

func (c *Client) do(ctx context.Context, method, path string, body any, headers http.Header) ([]byte, error) {
	var rdr io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		rdr = bytes.NewReader(b)
	}
	var last error
	for attempt := 0; attempt < 3; attempt++ {
		if attempt > 0 && rdr != nil {
			if rb, ok := rdr.(*bytes.Reader); ok {
				_, _ = rb.Seek(0, io.SeekStart)
			}
		}
		req, err := http.NewRequestWithContext(ctx, method, c.url(path), rdr)
		if err != nil {
			return nil, err
		}
		for k, vs := range headers {
			for _, v := range vs {
				req.Header.Add(k, v)
			}
		}
		if len(req.Header) == 0 {
			req.Header = c.headers(body != nil)
		}
		resp, err := c.http().Do(req)
		if err != nil {
			last = err
			if attempt < 2 {
				if !sleepContext(ctx, time.Duration(400*(attempt+1))*time.Millisecond) {
					return nil, ctx.Err()
				}
				continue
			}
			return nil, err
		}
		b, rerr := io.ReadAll(resp.Body)
		resp.Body.Close()
		if rerr != nil {
			return nil, rerr
		}
		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			return b, nil
		}
		he := &HTTPError{StatusCode: resp.StatusCode, Status: resp.Status, Body: strings.TrimSpace(string(b))}
		last = he
		if (resp.StatusCode == 502 || resp.StatusCode == 503 || resp.StatusCode == 504) && attempt < 2 {
			if !sleepContext(ctx, time.Duration(400*(attempt+1))*time.Millisecond) {
				return nil, ctx.Err()
			}
			continue
		}
		return nil, he
	}
	return nil, last
}

func (c *Client) http() *http.Client {
	if c.HTTP != nil {
		return c.HTTP
	}
	return http.DefaultClient
}

func (c *Client) JSON(ctx context.Context, method, path string, body any, out any) error {
	b, err := c.do(ctx, method, path, body, c.headers(body != nil))
	if err != nil {
		return err
	}
	return decodeJSONBody(b, out)
}

func decodeJSONBody(b []byte, out any) error {
	if out == nil || len(bytes.TrimSpace(b)) == 0 {
		return nil
	}
	return json.Unmarshal(b, out)
}

func zeroJSONTarget(out any) {
	if out == nil {
		return
	}
	v := reflect.ValueOf(out)
	if v.Kind() == reflect.Pointer && !v.IsNil() {
		v.Elem().Set(reflect.Zero(v.Elem().Type()))
	}
}

func (c *Client) jsonWithAPIFallback(ctx context.Context, method, primaryPath, fallbackPath string, body any, out any) error {
	headers := c.headers(body != nil)
	b, err := c.do(ctx, method, primaryPath, body, headers)
	if err == nil {
		err = decodeJSONBody(b, out)
		if err == nil {
			return nil
		}
		if method != "GET" {
			return err
		}
		zeroJSONTarget(out)
	} else if !IsHTTPStatus(err, 404) {
		return err
	}
	b, err = c.do(ctx, method, fallbackPath, body, headers)
	if err != nil {
		return err
	}
	return decodeJSONBody(b, out)
}

func (c *Client) doWithAPIFallback(ctx context.Context, method, primaryPath, fallbackPath string, body any, headers http.Header) ([]byte, error) {
	b, err := c.do(ctx, method, primaryPath, body, headers)
	if err == nil && bytes.Equal(bytes.TrimSpace(b), []byte("claude-peers broker")) {
		b, err = c.do(ctx, method, fallbackPath, body, headers)
	} else if err != nil && IsHTTPStatus(err, 404) {
		b, err = c.do(ctx, method, fallbackPath, body, headers)
	}
	return b, err
}

func (c *Client) statePath() string  { return filepath.Join(c.StateDir, "state.json") }
func (c *Client) routesPath() string { return filepath.Join(c.StateDir, "inbox_routes.json") }

func (c *Client) loadState() map[string]any {
	out := map[string]any{"sessions": map[string]any{}, "inbox_index": map[string]any{}}
	b, err := os.ReadFile(c.statePath())
	if err != nil {
		return out
	}
	var v map[string]any
	if json.Unmarshal(b, &v) == nil && v != nil {
		return v
	}
	return out
}

func (c *Client) loadPeerID() string {
	c.mu.RLock()
	if c.peerID != "" {
		id := c.peerID
		c.mu.RUnlock()
		return id
	}
	c.mu.RUnlock()
	st := c.loadState()
	if s, ok := st["peer_id"].(string); ok {
		alias, _ := st["alias"].(string)
		mismatchedAlias := strings.TrimSpace(alias) != "" && strings.TrimSpace(c.Name) != "" && !strings.EqualFold(strings.TrimSpace(alias), strings.TrimSpace(c.Name))
		if !mismatchedAlias {
			c.mu.Lock()
			c.peerID = s
			c.mu.Unlock()
		}
	}
	c.mu.RLock()
	id := c.peerID
	c.mu.RUnlock()
	return id
}

// Clone copies the immutable connection/identity configuration without
// copying locks or the persisted runtime peer ID.
func (c *Client) Clone() *Client {
	backendStatus, backendError := c.BackendHealth()
	clone := &Client{
		BaseURL: c.BaseURL, Auth: c.Auth, Name: c.Name, Summary: c.Summary,
		StateDir: c.StateDir, Kind: c.Kind, Role: c.Role, HostID: c.HostID,
		AgentID: c.AgentID, Agents: c.AgentsSnapshot(), PID: c.PID, HTTP: c.HTTP,
	}
	clone.backendStatus = backendStatus
	clone.backendError = backendError
	return clone
}

func cloneAgentSpecs(agents []AgentSpec) []AgentSpec {
	if agents == nil {
		return nil
	}
	out := make([]AgentSpec, len(agents))
	copy(out, agents)
	return out
}

func (c *Client) AgentsSnapshot() []AgentSpec {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return cloneAgentSpecs(c.Agents)
}

func (c *Client) SetAgents(agents []AgentSpec) {
	c.mu.Lock()
	c.Agents = cloneAgentSpecs(agents)
	c.mu.Unlock()
}

var (
	backendBearerPattern = regexp.MustCompile(`(?i)\bBearer\s+[^\s,;]+`)
	backendTokenPattern  = regexp.MustCompile(`(?i)\b((?:api[_-]?)?token|access[_-]?token|auth[_-]?token)(\s*[=:]\s*)[^\s&]+`)
)

func sanitizeBackendError(errMsg string) string {
	errMsg = strings.TrimSpace(errMsg)
	if errMsg == "" {
		return ""
	}
	errMsg = backendBearerPattern.ReplaceAllString(errMsg, "Bearer [redacted]")
	errMsg = backendTokenPattern.ReplaceAllString(errMsg, "${1}${2}[redacted]")
	return textutil.TruncateRunes(errMsg, 300)
}

func (c *Client) SetBackendHealth(status, errMsg string) {
	normalized := ""
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "ok", "degraded":
		normalized = strings.ToLower(strings.TrimSpace(status))
	}
	if normalized == "ok" {
		errMsg = ""
	} else if normalized == "degraded" {
		errMsg = sanitizeBackendError(errMsg)
	} else {
		errMsg = ""
	}
	c.mu.Lock()
	c.backendStatus = normalized
	c.backendError = errMsg
	c.mu.Unlock()
}

func (c *Client) BackendHealth() (string, string) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.backendStatus, c.backendError
}

func (c *Client) SetHeartbeatObserver(fn func(*HeartbeatResponse)) {
	c.mu.Lock()
	c.heartbeatObserver = fn
	c.mu.Unlock()
}

func (c *Client) SavePeerID(id string) error {
	c.mu.Lock()
	c.peerID = id
	c.mu.Unlock()
	st := c.loadState()
	st["peer_id"] = id
	st["alias"] = c.Name
	st["updated_at"] = time.Now().UTC().Format(time.RFC3339)
	return config.WriteJSONAtomic(c.statePath(), st, 0600)
}

func (c *Client) ClearPeerID() error { return c.SavePeerID("") }
func (c *Client) PeerID() string     { return c.loadPeerID() }

func clientMeta() map[string]string {
	return map[string]string{"client_version": version.Version, "client_adapter": version.ClientAdapter(), "client_sha256": version.ExecutableSHA256()}
}

func merge(dst map[string]any, src map[string]string) {
	for k, v := range src {
		if v != "" {
			dst[k] = v
		}
	}
}

func (c *Client) registerPayload(saved string) map[string]any {
	pid := c.PID
	if c.Kind == "openbot" || c.Kind == "openbot-host" {
		pid = 0
	}
	p := map[string]any{"logical_name": c.Name, "pid": pid, "cwd": c.StateDir, "summary": c.Summary, "bridge_mode": "cloud", "kind": c.Kind}
	if c.Role != "" {
		p["role"] = c.Role
	}
	if c.HostID != "" {
		p["host_id"] = c.HostID
	}
	if c.AgentID != "" {
		p["agent_id"] = c.AgentID
	}
	agents := c.AgentsSnapshot()
	if len(agents) > 0 || c.Kind == "openbot-host" {
		p["agents"] = agents
	}
	if saved != "" {
		p["peer_id"] = saved
	}
	if status, errMsg := c.BackendHealth(); status != "" {
		p["backend_status"] = status
		if status == "ok" || errMsg != "" {
			p["backend_error"] = errMsg
		}
	}
	merge(p, clientMeta())
	return p
}

func (c *Client) Register(ctx context.Context) (string, error) {
	saved := c.loadPeerID()
	payload := c.registerPayload(saved)
	var res struct {
		ID string `json:"id"`
	}
	err := c.JSON(ctx, "POST", "/register", payload, &res)
	if err != nil && IsHTTPStatus(err, 409) {
		if c.Kind == "openbot-host" {
			if adopted := c.adoptOpenBotHostAfterConflict(ctx, saved); adopted != "" {
				res.ID, err = adopted, nil
			}
		} else {
			if saved != "" {
				_, _ = c.Unregister(ctx, saved)
			}
			err = c.JSON(ctx, "POST", "/register", payload, &res)
			if err != nil && IsHTTPStatus(err, 409) {
				if adopted := c.AdoptPeerByAlias(ctx); adopted != "" {
					res.ID, err = adopted, nil
				}
			}
		}
	}
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(res.ID) == "" {
		return "", errors.New("register returned no peer id")
	}
	if err := c.SavePeerID(res.ID); err != nil {
		return "", err
	}
	return res.ID, nil
}

func (c *Client) adoptOpenBotHostAfterConflict(ctx context.Context, saved string) string {
	if saved != "" {
		if hb, err := c.Heartbeat(ctx, saved, "", ""); err == nil && hb != nil && !hb.Reregister {
			return saved
		}
	}
	return c.AdoptPeerByAlias(ctx)
}

func (c *Client) AdoptPeerByAlias(ctx context.Context) string {
	peers, err := c.ListPeers(ctx)
	if err != nil {
		return ""
	}
	want := strings.ToLower(strings.TrimSpace(c.Name))
	if want == "" {
		return ""
	}
	wantKind := strings.ToLower(strings.TrimSpace(c.Kind))
	var exactKindMatches []Peer
	var compatMatches []Peer
	seen := map[string]bool{}
	for _, p := range peers {
		id := strings.TrimSpace(p.ID)
		if id == "" || seen[id] {
			continue
		}
		alias := strings.ToLower(strings.TrimSpace(firstNonEmpty(p.Alias, p.LogicalName, p.DisplayName, p.AgentName)))
		if alias != want {
			continue
		}
		peerKind := strings.ToLower(strings.TrimSpace(p.Kind))
		if wantKind != "" && peerKind != "" && peerKind != wantKind {
			continue
		}
		if wantKind == "openbot" && (p.HostID != c.HostID || p.AgentID != c.AgentID) {
			continue
		}
		seen[id] = true
		if wantKind != "" && peerKind == wantKind {
			exactKindMatches = append(exactKindMatches, p)
		} else {
			compatMatches = append(compatMatches, p)
		}
	}
	candidates := exactKindMatches
	if len(candidates) == 0 {
		candidates = compatMatches
	}
	if len(candidates) != 1 {
		return ""
	}
	p := candidates[0]
	if hb, err := c.Heartbeat(ctx, p.ID, "", ""); err == nil && hb != nil && hb.OK && !hb.Reregister {
		return p.ID
	}
	return ""
}

func firstNonEmpty(v ...string) string {
	for _, x := range v {
		if x != "" {
			return x
		}
	}
	return ""
}

func (c *Client) EnsureOnline(ctx context.Context) (string, error) {
	if id := c.loadPeerID(); id != "" {
		if hb, err := c.Heartbeat(ctx, id, "", ""); err == nil && hb.OK && !hb.Reregister {
			return id, nil
		}
	}
	return c.Register(ctx)
}

func (c *Client) Heartbeat(ctx context.Context, id, updateStatus, updateDetail string) (*HeartbeatResponse, error) {
	if id == "" {
		id = c.PeerID()
	}
	body := map[string]any{"id": id, "bridge_mode": "cloud"}
	merge(body, clientMeta())
	agents := c.AgentsSnapshot()
	if agents != nil {
		body["agents"] = agents
	}
	if updateStatus != "" {
		body["update_status"] = updateStatus
	}
	if updateDetail != "" {
		body["update_detail"] = updateDetail
	}
	if status, errMsg := c.BackendHealth(); status != "" {
		body["backend_status"] = status
		if status == "ok" || errMsg != "" {
			body["backend_error"] = errMsg
		}
	}
	var out HeartbeatResponse
	if err := c.JSON(ctx, "POST", "/heartbeat", body, &out); err != nil {
		if IsHTTPStatus(err, 410) {
			_ = c.ClearPeerID()
		}
		return nil, err
	}
	c.mu.RLock()
	observer := c.heartbeatObserver
	ownPeerID := c.peerID
	c.mu.RUnlock()
	if observer != nil && (ownPeerID == "" || id == ownPeerID) {
		hbCopy := out
		observer(&hbCopy)
	}
	return &out, nil
}

func (c *Client) Unregister(ctx context.Context, id string) (map[string]any, error) {
	if id == "" {
		id = c.PeerID()
	}
	var out map[string]any
	err := c.JSON(ctx, "POST", "/unregister", map[string]any{"id": id, "bridge_mode": "cloud"}, &out)
	return out, err
}

func (c *Client) SetActivity(ctx context.Context, state, detail string) (map[string]any, error) {
	detail = textutil.TruncateRunes(detail, 120)
	if _, err := c.EnsureOnline(ctx); err != nil {
		return nil, err
	}
	var out map[string]any
	err := c.JSON(ctx, "POST", "/activity", map[string]any{"id": c.PeerID(), "activity": state, "activity_detail": detail}, &out)
	return out, err
}

// SetActivityAs reports activity for an arbitrary peer owned by this client
// (most commonly a child peer of a dynamic host) without changing this
// client's own registration state.
func (c *Client) SetActivityAs(ctx context.Context, peerID, state, detail string) (map[string]any, error) {
	peerID = strings.TrimSpace(peerID)
	if peerID == "" {
		return nil, errors.New("peer id is required")
	}
	detail = textutil.TruncateRunes(detail, 120)
	var out map[string]any
	err := c.JSON(ctx, "POST", "/activity", map[string]any{"id": peerID, "activity": state, "activity_detail": detail}, &out)
	return out, err
}

func (c *Client) ListPeers(ctx context.Context) ([]Peer, error) {
	b, err := c.do(ctx, "POST", "/list-peers", map[string]any{"scope": "machine", "cwd": "/"}, c.headers(true))
	if err != nil {
		return nil, err
	}
	var arr []Peer
	if json.Unmarshal(b, &arr) == nil {
		return arr, nil
	}
	var obj struct {
		Peers []Peer `json:"peers"`
		Value []Peer `json:"value"`
	}
	if err := json.Unmarshal(b, &obj); err != nil {
		return nil, err
	}
	if obj.Peers != nil {
		return obj.Peers, nil
	}
	return obj.Value, nil
}

func (c *Client) ResolvePeerID(ctx context.Context, target string) string {
	clean := strings.TrimSpace(target)
	if clean == "" {
		return ""
	}
	peers, err := c.ListPeers(ctx)
	if err != nil {
		return clean
	}
	for _, p := range peers {
		if p.ID == clean {
			return clean
		}
	}
	want := strings.ToLower(clean)
	for _, p := range peers {
		for _, f := range []string{p.Alias, p.LogicalName, p.DisplayName, p.AgentName} {
			if strings.ToLower(strings.TrimSpace(f)) == want && p.ID != "" {
				return p.ID
			}
		}
	}
	return clean
}

func (c *Client) PollInbox(ctx context.Context, peek, noDownload, coalesce bool) (*PollResponse, error) {
	if _, err := c.EnsureOnline(ctx); err != nil {
		return nil, err
	}
	body := map[string]any{"id": c.PeerID(), "mark_delivered": !peek, "bridge_mode": "cloud"}
	var out PollResponse
	if err := c.JSON(ctx, "POST", "/poll-messages", body, &out); err != nil {
		if IsHTTPStatus(err, 410) {
			_ = c.ClearPeerID()
		}
		return nil, err
	}
	if !noDownload {
		_ = CleanupAttachmentDirs(c.attachmentBaseDir(), AttachmentKeepHours())
	}
	routes := c.loadRoutes()
	for i := range out.Messages {
		m := &out.Messages[i]
		if !noDownload && len(m.Attachments) > 0 {
			files, err := c.DownloadAttachments(ctx, *m)
			if err != nil {
				m.LocalFileError = err.Error()
			} else {
				m.LocalFiles = files
			}
		}
		routes[strconv.FormatInt(m.ID, 10)] = map[string]string{"from_id": m.FromID, "from_alias": m.FromAlias, "room_id": m.RoomID, "sent_at": m.SentAt}
	}
	if len(out.Messages) > 0 {
		_ = config.WriteJSONAtomic(c.routesPath(), routes, 0600)
	}
	if coalesce {
		out.Messages = CoalesceMessages(out.Messages)
	}
	return &out, nil
}

func (c *Client) loadRoutes() map[string]any {
	out := map[string]any{}
	b, err := os.ReadFile(c.routesPath())
	if err != nil {
		return out
	}
	_ = json.Unmarshal(b, &out)
	if out == nil {
		out = map[string]any{}
	}
	return out
}

func CoalesceMessages(messages []Message) []Message {
	var out []Message
	for _, m := range messages {
		if len(out) == 0 || IsInterruptText(m.Text) || IsInterruptText(out[len(out)-1].Text) {
			if m.ID != 0 && len(m.CoalescedIDs) == 0 {
				m.CoalescedIDs = []int64{m.ID}
			}
			out = append(out, m)
			continue
		}
		p := &out[len(out)-1]
		if p.FromID == m.FromID && p.RoomID == m.RoomID && p.ToID == m.ToID {
			p.Text = strings.TrimSpace(p.Text + "\n\n" + m.Text)
			p.Attachments = append(p.Attachments, m.Attachments...)
			p.LocalFiles = append(p.LocalFiles, m.LocalFiles...)
			ids := append([]int64{}, p.CoalescedIDs...)
			if len(ids) == 0 && p.ID != 0 {
				ids = append(ids, p.ID)
			}
			if m.ID != 0 {
				ids = append(ids, m.ID)
				p.ID = m.ID
			}
			p.CoalescedIDs = ids
			if m.SentAt != "" {
				p.SentAt = m.SentAt
			}
			continue
		}
		if m.ID != 0 {
			m.CoalescedIDs = []int64{m.ID}
		}
		out = append(out, m)
	}
	return out
}

func IsInterruptText(text string) bool {
	s := strings.ToLower(strings.TrimSpace(text))
	return s == "!중단" || s == "!멈춰" || s == "!stop" || s == "/stop" || s == "/cancel" || s == "/interrupt"
}

func IsResetText(text string) bool {
	s := strings.ToLower(strings.TrimSpace(text))
	return s == "!초기화" || s == "!reset" || s == "/new"
}

func SanitizeAttachmentName(raw string) string {
	name := filepath.Base(strings.ReplaceAll(raw, "\\", "/"))
	var b strings.Builder
	for _, r := range name {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || strings.ContainsRune("._-()[] +", r) || r >= 128 {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	out := strings.Trim(strings.Trim(b.String(), " "), ".")
	if out == "" || out == "." || out == ".." {
		out = "attachment"
	}
	if len([]rune(out)) > 120 {
		ext := filepath.Ext(out)
		keep := 120 - len([]rune(ext))
		if keep < 1 {
			keep = 1
		}
		out = textutil.TruncateRunes(out, keep) + ext
	}
	return out
}

func (c *Client) attachmentBaseDir() string {
	if override := strings.TrimSpace(os.Getenv("PEERS_BRIDGE_ATTACHMENT_DIR")); override != "" {
		return config.ExpandPath(override)
	}
	return filepath.Join(c.StateDir, "attachments")
}

func AttachmentKeepHours() float64 {
	const defaultKeepHours = 168.0
	raw := strings.TrimSpace(os.Getenv("PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS"))
	if raw == "" {
		return defaultKeepHours
	}
	v, err := strconv.ParseFloat(raw, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return defaultKeepHours
	}
	return v
}

func CleanupAttachmentDirs(baseDir string, keepHours float64) error {
	if keepHours < 0 || strings.TrimSpace(baseDir) == "" {
		return nil
	}
	entries, err := os.ReadDir(baseDir)
	if err != nil {
		return nil
	}
	cutoff := time.Now().Add(-time.Duration(keepHours * float64(time.Hour)))
	var firstErr error
	for _, entry := range entries {
		if entry.Type()&os.ModeSymlink != 0 {
			continue
		}
		info, err := entry.Info()
		if err != nil || !info.IsDir() || info.ModTime().After(cutoff) {
			continue
		}
		if err := os.RemoveAll(filepath.Join(baseDir, entry.Name())); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func writeAttachmentAtomic(dest string, data []byte) error {
	part := dest + ".part"
	f, err := os.OpenFile(part, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0600)
	if err != nil {
		return err
	}
	n, writeErr := f.Write(data)
	closeErr := f.Close()
	if writeErr == nil && n != len(data) {
		writeErr = io.ErrShortWrite
	}
	if writeErr == nil {
		writeErr = closeErr
	}
	if writeErr != nil {
		_ = os.Remove(part)
		return writeErr
	}
	if err := os.Rename(part, dest); err != nil {
		_ = os.Remove(part)
		return err
	}
	return nil
}

func (c *Client) DownloadAttachments(ctx context.Context, msg Message) ([]string, error) {
	if len(msg.Attachments) == 0 {
		return nil, nil
	}
	dir := filepath.Join(c.attachmentBaseDir(), strconv.FormatInt(msg.ID, 10))
	if err := config.SecureDir(dir); err != nil {
		return nil, err
	}
	var paths []string
	for _, att := range msg.Attachments {
		if att.ID == "" {
			continue
		}
		name := SanitizeAttachmentName(att.Name)
		dest := filepath.Join(dir, name)
		if st, err := os.Stat(dest); err == nil && att.Size > 0 && st.Size() == att.Size {
			paths = append(paths, dest)
			continue
		}
		req, err := http.NewRequestWithContext(ctx, "GET", c.url("/attachments/"+url.PathEscape(att.ID)), nil)
		if err != nil {
			return paths, err
		}
		req.Header = c.headers(false)
		resp, err := c.http().Do(req)
		if err != nil {
			return paths, err
		}
		b, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			return paths, err
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return paths, &HTTPError{StatusCode: resp.StatusCode, Status: resp.Status, Body: string(b)}
		}
		if err := writeAttachmentAtomic(dest, b); err != nil {
			return paths, err
		}
		paths = append(paths, dest)
	}
	return paths, nil
}

func (c *Client) MarkMessageDelivered(ctx context.Context, id int64) error {
	return c.JSON(ctx, "POST", "/mark-message-delivered", map[string]any{"id": id}, nil)
}

func (c *Client) uploadAttachmentStream(ctx context.Context, fromID, filename, mimeType string, r io.Reader) (string, error) {
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	if strings.TrimSpace(fromID) != "" {
		_ = mw.WriteField("from_id", strings.TrimSpace(fromID))
	}
	safeName := filepath.Base(strings.ReplaceAll(filename, "\\", "/"))
	safeName = strings.NewReplacer("\"", "_", "\r", "_", "\n", "_").Replace(safeName)
	if safeName == "" || safeName == "." || safeName == string(filepath.Separator) {
		safeName = "attachment"
	}
	header := make(textproto.MIMEHeader)
	header.Set("Content-Disposition", fmt.Sprintf(`form-data; name="file"; filename="%s"`, safeName))
	if strings.TrimSpace(mimeType) == "" {
		mimeType = "application/octet-stream"
	}
	header.Set("Content-Type", strings.TrimSpace(mimeType))
	fw, err := mw.CreatePart(header)
	if err != nil {
		return "", err
	}
	if _, err := io.Copy(fw, r); err != nil {
		return "", err
	}
	if err := mw.Close(); err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, "POST", c.url("/attachments"), &buf)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "peers-go/"+version.Version)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	if c.Auth != "" {
		req.Header.Set("Authorization", c.Auth)
	}
	resp, err := c.http().Do(req)
	if err != nil {
		return "", err
	}
	b, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil {
		return "", err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", &HTTPError{StatusCode: resp.StatusCode, Status: resp.Status, Body: string(b)}
	}
	var out struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(b, &out); err != nil {
		return "", err
	}
	return out.ID, nil
}

func (c *Client) UploadAttachment(ctx context.Context, path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	return c.uploadAttachmentStream(ctx, c.PeerID(), filepath.Base(path), "", f)
}

func (c *Client) uploadAttachmentAs(ctx context.Context, fromID, path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	return c.uploadAttachmentStream(ctx, fromID, filepath.Base(path), "", f)
}

func (c *Client) UploadAttachmentBytesAs(ctx context.Context, fromID, filename, mimeType string, data []byte) (string, error) {
	return c.uploadAttachmentStream(ctx, fromID, filename, mimeType, bytes.NewReader(data))
}

func (c *Client) postSendMessage(ctx context.Context, body SendMessageRequest) (map[string]any, error) {
	var out map[string]any
	err := c.JSON(ctx, "POST", "/send-message", body, &out)
	return out, err
}

func (c *Client) SendMessageAs(ctx context.Context, fromID, toID, roomID, text string, proactive bool, attachments []string) (map[string]any, error) {
	body := SendMessageRequest{FromID: strings.TrimSpace(fromID), ToID: toID, RoomID: roomID, Text: text, Proactive: proactive}
	if len(attachments) > 0 {
		body.Attachments = append([]string(nil), attachments...)
	}
	return c.postSendMessage(ctx, body)
}

// SendMessageAsReply uploads any local files as the given sender and then
// sends a threaded reply from that peer. The attachments argument contains
// local file paths (unlike SendMessageAs, which accepts already-uploaded
// attachment IDs); the uploaded IDs are what is sent to the hub.
func (c *Client) SendMessageAsReply(ctx context.Context, fromID, toID, roomID string, replyToID int64, text string, proactive bool, files []string) (map[string]any, error) {
	fromID = strings.TrimSpace(fromID)
	if fromID == "" {
		return nil, errors.New("from peer id is required")
	}
	atts := []string{}
	for _, path := range files {
		if strings.TrimSpace(path) == "" {
			continue
		}
		id, err := c.uploadAttachmentAs(ctx, fromID, path)
		if err != nil {
			return nil, err
		}
		atts = append(atts, id)
	}
	body := SendMessageRequest{
		FromID: fromID, ToID: toID, RoomID: roomID, Text: text,
		ReplyToID: replyToID, Proactive: proactive,
	}
	if len(atts) > 0 {
		body.Attachments = atts
	}
	return c.postSendMessage(ctx, body)
}

func (c *Client) SendMessage(ctx context.Context, to, text, roomID string, replyToID int64, proactive bool, files []string) (map[string]any, error) {
	if _, err := c.EnsureOnline(ctx); err != nil {
		return nil, err
	}
	atts := []string{}
	for _, f := range files {
		id, err := c.UploadAttachment(ctx, f)
		if err != nil {
			return nil, err
		}
		atts = append(atts, id)
	}
	body := SendMessageRequest{
		FromID: c.PeerID(), FromPID: os.Getpid(), ToID: to, Text: text, BridgeMode: "cloud",
		RoomID: roomID, ReplyToID: replyToID, Proactive: proactive,
	}
	if len(atts) > 0 {
		body.Attachments = atts
	}
	return c.postSendMessage(ctx, body)
}

func (c *Client) NotifyHuman(ctx context.Context, to, text, roomID string, files []string) (map[string]any, error) {
	if to == "" {
		to = "human"
	}
	return c.SendMessage(ctx, to, text, roomID, 0, true, files)
}

func (c *Client) lookupReplyRoute(msgID int64) (string, string, error) {
	routes := c.loadRoutes()
	rv, ok := routes[strconv.FormatInt(msgID, 10)]
	if !ok {
		return "", "", fmt.Errorf("message ID %d not found in local inbox index; run inbox first", msgID)
	}
	m, _ := rv.(map[string]any)
	from, _ := m["from_id"].(string)
	if from == "" {
		if mm, ok2 := rv.(map[string]string); ok2 {
			from = mm["from_id"]
		}
	}
	room, _ := m["room_id"].(string)
	if room == "" {
		if mm, ok2 := rv.(map[string]string); ok2 {
			room = mm["room_id"]
		}
	}
	if from == "" {
		return "", "", fmt.Errorf("message ID %d has no sender route", msgID)
	}
	return from, room, nil
}

func (c *Client) ReplyTo(ctx context.Context, msgID int64, text string, files []string) (map[string]any, error) {
	from, room, err := c.lookupReplyRoute(msgID)
	if err != nil {
		return nil, err
	}
	return c.SendMessage(ctx, from, text, room, msgID, false, files)
}

func (c *Client) ReplyToAs(ctx context.Context, fromID string, msgID int64, text string, files []string) (map[string]any, error) {
	toID, room, err := c.lookupReplyRoute(msgID)
	if err != nil {
		return nil, err
	}
	resolvedFrom := c.ResolvePeerID(ctx, fromID)
	return c.SendMessageAsReply(ctx, resolvedFrom, toID, room, msgID, text, false, files)
}

func (c *Client) RequestApproval(ctx context.Context, title, summary, sourceRoomID, requesterID string) (map[string]any, error) {
	if strings.TrimSpace(requesterID) == "" {
		if _, err := c.EnsureOnline(ctx); err != nil {
			return nil, err
		}
		requesterID = c.PeerID()
	}
	body := map[string]any{"requester_id": requesterID, "title": title}
	if summary != "" {
		body["summary"] = summary
	}
	if sourceRoomID != "" {
		body["source_room_id"] = sourceRoomID
	}
	var out map[string]any
	err := c.jsonWithAPIFallback(ctx, "POST", "/approvals", "/api/approvals", body, &out)
	return out, err
}

func (c *Client) InterruptPeer(ctx context.Context, target, roomID, reason string) (map[string]any, error) {
	resolved := c.ResolvePeerID(ctx, target)
	if resolved == "" {
		return nil, errors.New("target peer ID or alias is required")
	}
	if reason == "" {
		reason = "user_stop"
	}
	body := map[string]any{"reason": reason}
	if roomID != "" {
		body["room_id"] = roomID
	}
	var out map[string]any
	escaped := url.PathEscape(resolved)
	err := c.jsonWithAPIFallback(ctx, "POST", "/peers/"+escaped+"/interrupt", "/api/peers/"+escaped+"/interrupt", body, &out)
	return out, err
}

func (c *Client) ListTasks(ctx context.Context, status, assignee string, limit int) (map[string]any, error) {
	q := url.Values{}
	q.Set("limit", strconv.Itoa(limit))
	if status != "" {
		q.Set("status", status)
	}
	if assignee != "" {
		q.Set("assignee", assignee)
	}
	query := q.Encode()
	var out map[string]any
	err := c.jsonWithAPIFallback(ctx, "GET", "/tasks?"+query, "/api/tasks?"+query, nil, &out)
	if err != nil && IsHTTPStatus(err, 404) {
		body := map[string]any{"limit": limit}
		if status != "" {
			body["status"] = status
		}
		if assignee != "" {
			body["assignee"] = assignee
		}
		err = c.JSON(ctx, "POST", "/list-tasks", body, &out)
	}
	return out, err
}

func (c *Client) CreateTask(ctx context.Context, title, description string, assignees []string, status, priority, roomID, latestUpdate string) (map[string]any, error) {
	if status == "" {
		status = "in_progress"
	}
	if priority == "" {
		priority = "normal"
	}
	if _, err := c.EnsureOnline(ctx); err != nil {
		return nil, err
	}
	body := map[string]any{"from_id": c.PeerID(), "created_by": c.PeerID(), "title": title, "description": description, "status": status, "priority": priority}
	if len(assignees) > 0 {
		body["assignees"] = assignees
	}
	if roomID != "" {
		body["room_id"] = roomID
	}
	if latestUpdate != "" {
		body["latest_update"] = latestUpdate
	}
	var out map[string]any
	err := c.JSON(ctx, "POST", "/create-task", body, &out)
	return out, err
}

func (c *Client) UpdateTask(ctx context.Context, id int64, fields map[string]string) (map[string]any, error) {
	return c.UpdateTaskWithAssignees(ctx, id, fields, nil)
}

func (c *Client) UpdateTaskWithAssignees(ctx context.Context, id int64, fields map[string]string, assignees []string) (map[string]any, error) {
	body := map[string]any{"id": id}
	for k, v := range fields {
		if v != "" {
			body[k] = v
		}
	}
	if len(assignees) != 0 {
		body["assignees"] = assignees
	}
	var out map[string]any
	err := c.JSON(ctx, "POST", "/update-task", body, &out)
	return out, err
}

// RoomsKindMatches reports whether a room ID belongs to the requested kind
// ("grp", "task", or "all"). Unknown kinds are treated as "all".
func RoomsKindMatches(id, kind string) bool {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "grp":
		return strings.HasPrefix(id, "grp:")
	case "task":
		return strings.HasPrefix(id, "task:")
	}
	return true
}

// filterRooms applies the idempotent client-side kind/query filter so legacy
// hubs (which ignore kind/q) behave exactly like upgraded hubs.
func filterRooms(rooms []ChatRoom, kind, query string) []ChatRoom {
	q := strings.ToLower(strings.TrimSpace(query))
	out := make([]ChatRoom, 0, len(rooms))
	for _, room := range rooms {
		if !RoomsKindMatches(room.ID, kind) {
			continue
		}
		if q != "" && !strings.Contains(strings.ToLower(room.ID), q) && !strings.Contains(strings.ToLower(room.Name), q) {
			continue
		}
		out = append(out, room)
	}
	return out
}

func decodeRooms(b []byte) ([]ChatRoom, error) {
	trimmed := bytes.TrimSpace(b)
	if len(trimmed) == 0 {
		return nil, nil
	}
	if trimmed[0] == '[' {
		var arr []ChatRoom
		if err := json.Unmarshal(trimmed, &arr); err != nil {
			return nil, err
		}
		return arr, nil
	}
	var wrapper struct {
		Rooms []ChatRoom `json:"rooms"`
		Value []ChatRoom `json:"value"`
	}
	if err := json.Unmarshal(trimmed, &wrapper); err != nil {
		return nil, err
	}
	if wrapper.Rooms != nil {
		return wrapper.Rooms, nil
	}
	return wrapper.Value, nil
}

func (c *Client) fetchRooms(ctx context.Context, method, path string, body any) ([]ChatRoom, error) {
	headers := c.headers(body != nil)
	b, err := c.do(ctx, method, path, body, headers)
	if err != nil {
		return nil, err
	}
	if bytes.Equal(bytes.TrimSpace(b), []byte("claude-peers broker")) {
		return nil, errRoomsLegacyResponse
	}
	rooms, derr := decodeRooms(b)
	if derr != nil {
		return nil, fmt.Errorf("%w: %v", errRoomsLegacyResponse, derr)
	}
	return rooms, nil
}

// roomsFallbackAllowed reports whether a failed rooms request warrants trying
// the next (older) route: a missing route (404) or a legacy non-JSON response
// such as the broker's plain-text/HTML terminal fallback.
func roomsFallbackAllowed(err error) bool {
	if err == nil {
		return false
	}
	return IsHTTPStatus(err, 404) || errors.Is(err, errRoomsLegacyResponse)
}

// ListChatRooms lists chat rooms with optional kind/query filtering, preferring
// the CF-Access-compatible GET /rooms route, then POST /list-rooms, then the
// legacy GET /api/rooms. The client-side kind/query filter is always applied so
// legacy hubs that ignore kind/q behave identically.
//
// It is named ListChatRooms (not ListRooms) because client_tasks.go already
// exposes the older unfiltered ListRooms(ctx) returning []ChatRoomSummary from
// GET /api/rooms only; that legacy helper is left untouched so existing callers
// and CLI behavior stay stable.
func (c *Client) ListChatRooms(ctx context.Context, kind, query string) ([]ChatRoom, error) {
	kind = strings.TrimSpace(kind)
	query = strings.TrimSpace(query)
	params := url.Values{}
	if kind != "" {
		params.Set("kind", kind)
	}
	if query != "" {
		params.Set("q", query)
	}
	qs := params.Encode()
	getPath := "/rooms"
	legacyPath := "/api/rooms"
	if qs != "" {
		getPath += "?" + qs
		legacyPath += "?" + qs
	}
	listBody := map[string]any{}
	if kind != "" {
		listBody["kind"] = kind
	}
	if query != "" {
		listBody["q"] = query
	}

	rooms, err := c.fetchRooms(ctx, "GET", getPath, nil)
	if roomsFallbackAllowed(err) {
		rooms, err = c.fetchRooms(ctx, "POST", "/list-rooms", listBody)
	}
	if roomsFallbackAllowed(err) {
		rooms, err = c.fetchRooms(ctx, "GET", legacyPath, nil)
	}
	if err != nil {
		return nil, err
	}
	return filterRooms(rooms, kind, query), nil
}

func decodeRoom(b []byte) (*ChatRoom, error) {
	trimmed := bytes.TrimSpace(b)
	if len(trimmed) == 0 {
		return nil, errors.New("empty room response")
	}
	var wrapper struct {
		Room *ChatRoom `json:"room"`
	}
	if err := json.Unmarshal(trimmed, &wrapper); err == nil && wrapper.Room != nil {
		return wrapper.Room, nil
	}
	var direct ChatRoom
	if err := json.Unmarshal(trimmed, &direct); err != nil {
		return nil, err
	}
	return &direct, nil
}

// CreateRoom creates or upserts a chat room, preferring POST /create-room, then
// POST /rooms, then the legacy POST /api/rooms. Both the {room: ...} wrapper and
// the direct top-level room JSON shapes are accepted.
func (c *Client) CreateRoom(ctx context.Context, req CreateRoomRequest) (*ChatRoom, error) {
	body := map[string]any{
		"name":      strings.TrimSpace(req.Name),
		"members":   append([]string{}, req.Members...),
		"bot_relay": req.BotRelay,
	}
	if id := strings.TrimSpace(req.ID); id != "" {
		body["id"] = id
	}
	paths := []string{"/create-room", "/rooms", "/api/rooms"}
	var lastErr error
	for _, path := range paths {
		b, err := c.do(ctx, "POST", path, body, c.headers(true))
		if err != nil {
			if !IsHTTPStatus(err, 404) {
				return nil, err
			}
			lastErr = err
			continue
		}
		room, derr := decodeRoom(b)
		if derr != nil {
			return nil, derr
		}
		return room, nil
	}
	return nil, lastErr
}

func (c *Client) StreamEvents(ctx context.Context, peerID string, onEvent func(Event)) error {
	backoff := time.Second
	hint := peerID
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		current := c.PeerID()
		if current != "" {
			hint = current
		}
		id := current
		if id == "" {
			id = hint
		}
		u := c.url("/events?id=" + url.QueryEscape(id))
		req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
		if err != nil {
			return err
		}
		req.Header = c.headers(false)
		req.Header.Set("Accept", "text/event-stream")
		hc := &http.Client{}
		resp, err := hc.Do(req)
		if err == nil && resp.StatusCode == 410 {
			resp.Body.Close()
			_ = c.ClearPeerID()
			return &HTTPError{StatusCode: 410, Status: resp.Status, Body: "peer_revoked"}
		}
		if err == nil && resp.StatusCode >= 200 && resp.StatusCode < 300 {
			backoff = time.Second
			err = readSSE(ctx, resp.Body, onEvent)
			resp.Body.Close()
		} else if err == nil {
			b, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			err = &HTTPError{StatusCode: resp.StatusCode, Status: resp.Status, Body: string(b)}
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		t := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			t.Stop()
			return ctx.Err()
		case <-t.C:
		}
		if backoff < 30*time.Second {
			backoff *= 2
			if backoff > 30*time.Second {
				backoff = 30 * time.Second
			}
		}
	}
}

func readSSE(ctx context.Context, r io.Reader, onEvent func(Event)) error {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 4096), 1024*1024)
	name, data := "", []string{}
	flush := func() {
		if name != "" || len(data) > 0 {
			onEvent(Event{Name: name, Data: strings.Join(data, "\n")})
		}
		name, data = "", nil
	}
	for sc.Scan() {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		line := strings.TrimRight(sc.Text(), "\r")
		if line == "" {
			flush()
			continue
		}
		if strings.HasPrefix(line, ":") {
			continue
		}
		if strings.HasPrefix(line, "event:") {
			name = strings.TrimSpace(line[6:])
			continue
		}
		if strings.HasPrefix(line, "data:") {
			data = append(data, strings.TrimSpace(line[5:]))
		}
	}
	flush()
	return sc.Err()
}

func (c *Client) FetchBundleManifest(ctx context.Context) (*BundleManifest, error) {
	var out BundleManifest
	if err := c.jsonWithAPIFallback(ctx, "GET", "/bundle/manifest", "/api/bundle/manifest", nil, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

func (c *Client) FetchBundleFile(ctx context.Context, name string) ([]byte, error) {
	escaped := url.PathEscape(name)
	return c.doWithAPIFallback(ctx, "GET", "/bundle/"+escaped, "/api/bundle/"+escaped, nil, c.headers(false))
}

func (c *Client) Health(ctx context.Context) error {
	_, err := c.do(ctx, "GET", "/health", nil, c.headers(false))
	if err != nil && IsHTTPStatus(err, 404) {
		_, err = c.do(ctx, "GET", "/api/version", nil, c.headers(false))
	}
	return err
}
