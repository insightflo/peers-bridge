package connect

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/textutil"
)

type OpenBotApiError struct {
	Message             string
	Stale, Incompatible bool
}

func (e *OpenBotApiError) Error() string { return e.Message }

var ErrBridgeRestartRequested = errors.New("bridge restart requested")

type OpenBotClient struct {
	CLIPath, NodeBin, AutomationDir, Transport string
	APIURL, APIToken                           string
	HTTP                                       *http.Client
	LastDeliveryID, LastDeliveryError          string
	mu                                         sync.Mutex
	automationDirPinned                        bool
}

func DefaultAutomationDir() string {
	h, _ := os.UserHomeDir()
	return defaultAutomationDirFor(runtime.GOOS, h, os.Getenv)
}

func defaultAutomationDirFor(goos, home string, envLookup func(string) string) string {
	if envLookup == nil {
		envLookup = os.Getenv
	}
	var primary string
	switch goos {
	case "darwin":
		primary = filepath.Join(home, "Library", "Application Support", "OpenBot", "automation")
	case "windows":
		base := envLookup("APPDATA")
		if base == "" {
			base = filepath.Join(home, "AppData", "Roaming")
		}
		primary = filepath.Join(base, "OpenBot", "automation")
	default:
		base := envLookup("XDG_CONFIG_HOME")
		if base == "" {
			base = filepath.Join(home, ".config")
		}
		primary = filepath.Join(base, "OpenBot", "automation")
	}
	candidates := []string{
		primary,
		filepath.Join(home, ".openbot", "automation"),
		filepath.Join(home, ".config", "openclaw", "automation"),
		filepath.Join(home, ".openclaw", "automation"),
	}
	for _, p := range candidates {
		if st, err := os.Stat(p); err == nil && st.IsDir() {
			return p
		}
	}
	return primary
}

func DefaultOpenBotCLIPath() string {
	h, _ := os.UserHomeDir()
	return defaultCLIPathFor(runtime.GOOS, h, openBotCLIFileExists)
}

func openBotCLIFileExists(path string) bool {
	st, err := os.Stat(path)
	return err == nil && !st.IsDir()
}

func defaultCLIPathFor(goos, home string, existsFn func(string) bool) string {
	if existsFn == nil {
		existsFn = openBotCLIFileExists
	}
	legacy := filepath.Join(home, ".local", "share", "openclaw", "openbot-cli.mjs")
	var candidates []string
	switch goos {
	case "darwin":
		candidates = []string{"/Applications/OpenBot.app/Contents/Resources/cli/openbot-cli.mjs", legacy}
	case "windows":
		localAppData := os.Getenv("LOCALAPPDATA")
		if localAppData == "" {
			localAppData = filepath.Join(home, "AppData", "Local")
		}
		candidates = []string{filepath.Join(localAppData, "Programs", "OpenBot", "resources", "cli", "openbot-cli.mjs")}
		if programFiles := os.Getenv("ProgramFiles"); programFiles != "" {
			candidates = append(candidates, filepath.Join(programFiles, "OpenBot", "resources", "cli", "openbot-cli.mjs"))
		}
		candidates = append(candidates, legacy)
	default:
		candidates = []string{"/opt/OpenBot/app/resources/cli/openbot-cli.mjs", legacy}
	}
	for _, p := range candidates {
		if existsFn(p) {
			return p
		}
	}
	return candidates[0]
}

func NewOpenBotClient(cliPath, nodeBin, automationDir, transport string) *OpenBotClient {
	if cliPath == "" {
		cliPath = os.Getenv("OPENBOT_CLI_PATH")
	}
	if cliPath == "" {
		cliPath = DefaultOpenBotCLIPath()
	}
	if nodeBin == "" {
		nodeBin = os.Getenv("OPENBOT_NODE_BIN")
	}
	if nodeBin == "" {
		nodeBin = "node"
	}
	automationDirPinned := strings.TrimSpace(automationDir) != ""
	if automationDir == "" {
		if envDir := os.Getenv("OPENBOT_AUTOMATION_DIR"); envDir != "" {
			automationDir = envDir
			automationDirPinned = true
		}
	}
	if automationDir == "" {
		automationDir = DefaultAutomationDir()
	}
	if strings.TrimSpace(transport) == "" {
		transport = os.Getenv("OPENBOT_TRANSPORT")
	}
	transport = strings.ToLower(strings.TrimSpace(transport))
	if transport != "api" && transport != "cli" && transport != "auto" {
		transport = "auto"
	}
	c := &OpenBotClient{CLIPath: cliPath, NodeBin: nodeBin, AutomationDir: automationDir, Transport: transport, HTTP: &http.Client{Timeout: 20 * time.Second}, automationDirPinned: automationDirPinned}
	c.APIURL = strings.TrimSpace(os.Getenv("OPENBOT_API_URL"))
	c.APIToken = strings.TrimSpace(os.Getenv("OPENBOT_API_TOKEN"))
	return c
}

const defaultOpenBotAPIURL = "http://127.0.0.1:18789"

func (o *OpenBotClient) companionTokenLocked() string {
	if token := strings.TrimSpace(o.APIToken); token != "" {
		return token
	}
	if tb, err := os.ReadFile(filepath.Join(o.AutomationDir, "token")); err == nil {
		return strings.TrimSpace(string(tb))
	}
	return ""
}

func (o *OpenBotClient) companionToken() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.companionTokenLocked()
}

func (o *OpenBotClient) connection() (string, string, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	token := o.companionTokenLocked()
	if explicit := strings.TrimSpace(o.APIURL); explicit != "" {
		return strings.TrimRight(explicit, "/"), token, nil
	}
	if ub, err := os.ReadFile(filepath.Join(o.AutomationDir, "url")); err == nil {
		if u := strings.TrimSpace(string(ub)); u != "" {
			return strings.TrimRight(u, "/"), token, nil
		}
	}
	return defaultOpenBotAPIURL, token, nil
}

func (o *OpenBotClient) automationDirSnapshot() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.AutomationDir
}

func (o *OpenBotClient) ReprobeAutomationDir() string {
	if o == nil {
		return ""
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	if envDir := strings.TrimSpace(os.Getenv("OPENBOT_AUTOMATION_DIR")); envDir != "" {
		o.AutomationDir = envDir
		o.automationDirPinned = true
		return o.AutomationDir
	}
	if o.automationDirPinned {
		return o.AutomationDir
	}
	if candidate := DefaultAutomationDir(); strings.TrimSpace(candidate) != "" {
		o.AutomationDir = candidate
	}
	return o.AutomationDir
}

func (o *OpenBotClient) Clone() *OpenBotClient {
	o.mu.Lock()
	defer o.mu.Unlock()
	return &OpenBotClient{CLIPath: o.CLIPath, NodeBin: o.NodeBin, AutomationDir: o.AutomationDir, Transport: o.Transport, APIURL: o.APIURL, APIToken: o.APIToken, HTTP: o.HTTP, automationDirPinned: o.automationDirPinned}
}

func (o *OpenBotClient) LastError() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.LastDeliveryError
}

func (o *OpenBotClient) requestOnce(ctx context.Context, base, token, method, path string, body any) (json.RawMessage, error) {
	var r io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, strings.TrimRight(base, "/")+path, r)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "peers-openbot-go")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := o.http().Do(req)
	if err != nil {
		return nil, &OpenBotApiError{Message: "OpenBot API unreachable", Stale: true}
	}
	b, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil {
		return nil, err
	}
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		return b, nil
	}
	reason := fmt.Sprintf("HTTP %d", resp.StatusCode)
	var obj map[string]any
	if json.Unmarshal(b, &obj) == nil {
		if s, ok := obj["error"].(string); ok && s != "" {
			reason += " " + s
		}
	}
	return nil, &OpenBotApiError{Message: "OpenBot API " + method + " " + path + ": " + reason, Stale: resp.StatusCode == 401, Incompatible: resp.StatusCode == 400 || resp.StatusCode == 404 || resp.StatusCode == 405 || resp.StatusCode == 415 || resp.StatusCode == 422}
}

func (o *OpenBotClient) http() *http.Client {
	if o.HTTP != nil {
		return o.HTTP
	}
	return http.DefaultClient
}

func (o *OpenBotClient) Request(ctx context.Context, method, path string, body any) (json.RawMessage, error) {
	base, token, err := o.connection()
	if err != nil {
		return nil, err
	}
	raw, err := o.requestOnce(ctx, base, token, method, path, body)
	if err != nil {
		var ae *OpenBotApiError
		if errors.As(err, &ae) && ae.Stale {
			fu, ft, er := o.connection()
			if er == nil && (fu != base || ft != token) {
				return o.requestOnce(ctx, fu, ft, method, path, body)
			}
		}
		return nil, err
	}
	return raw, nil
}

func SanitiseAgents(raw json.RawMessage) []map[string]string {
	var arr []any
	var direct []any
	if json.Unmarshal(raw, &direct) == nil {
		arr = direct
	} else {
		var obj map[string]any
		if json.Unmarshal(raw, &obj) == nil {
			if v, ok := obj["agents"].([]any); ok {
				arr = v
			} else if v, ok := obj["value"].([]any); ok {
				arr = v
			}
		}
	}
	out := []map[string]string{}
	seen := map[string]bool{}
	for _, it := range arr {
		m, ok := it.(map[string]any)
		if !ok {
			continue
		}
		id := strings.TrimSpace(strv(m, "id", "agent_id", "agentId"))
		name := strings.TrimSpace(strv(m, "name", "display_name", "displayName"))
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		id = textutil.TruncateRunes(id, 128)
		name = textutil.TruncateRunes(name, 128)
		if name == "" {
			name = id
		}
		out = append(out, map[string]string{"id": id, "name": name})
		if len(out) >= 200 {
			break
		}
	}
	return out
}

func strv(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if s, ok := m[k].(string); ok {
			return s
		}
	}
	return ""
}

func FindAgent(raw json.RawMessage, ref string) (map[string]string, error) {
	agents := SanitiseAgents(raw)
	ref = strings.TrimSpace(ref)
	if ref == "" {
		return nil, errors.New("agent reference is empty")
	}
	for _, a := range agents {
		if a["id"] == ref {
			return a, nil
		}
	}
	low := strings.ToLower(ref)
	var found map[string]string
	for _, a := range agents {
		if strings.ToLower(a["name"]) == low {
			if found != nil {
				return nil, fmt.Errorf("agent name %q is ambiguous", ref)
			}
			found = a
		}
	}
	if found != nil {
		return found, nil
	}
	return nil, fmt.Errorf("OpenBot agent %q not found", ref)
}

func (o *OpenBotClient) ListAgents(ctx context.Context) ([]map[string]string, error) {
	if o.Transport != "cli" {
		raw, err := o.Request(ctx, "GET", "/v1/agents", nil)
		if err == nil {
			return SanitiseAgents(raw), nil
		}
		var ae *OpenBotApiError
		if !(errors.As(err, &ae) && ae.Incompatible && o.Transport == "auto") {
			return nil, err
		}
	}
	cmd := exec.CommandContext(ctx, o.NodeBin, o.CLIPath, "list", "--json")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("openbot-cli list failed: %w", err)
	}
	return SanitiseAgents(json.RawMessage(out)), nil
}

func (o *OpenBotClient) Send(ctx context.Context, agentRef, text, clientMessageID string) (string, error) {
	if o.Transport != "cli" {
		raw, err := o.Request(ctx, "GET", "/v1/agents", nil)
		if err == nil {
			agent, err := FindAgent(raw, agentRef)
			if err != nil {
				return "", err
			}
			path := "/v1/agents/" + url.PathEscape(agent["id"]) + "/messages"
			body, err := o.Request(ctx, "POST", path, map[string]any{"text": text, "clientMessageId": clientMessageID})
			if err == nil {
				var receipt struct {
					Deliveries []struct {
						ID               string `json:"id"`
						RecipientAgentID string `json:"recipientAgentId"`
					} `json:"deliveries"`
				}
				if json.Unmarshal(body, &receipt) != nil {
					return "", errors.New("OpenBot API returned invalid receipt")
				}
				for _, d := range receipt.Deliveries {
					if d.RecipientAgentID == agent["id"] {
						o.mu.Lock()
						o.LastDeliveryID = d.ID
						o.mu.Unlock()
						return agent["id"], nil
					}
				}
				return "", errors.New("OpenBot did not queue the message")
			}
			var ae *OpenBotApiError
			if !(errors.As(err, &ae) && ae.Incompatible && o.Transport == "auto") {
				return "", err
			}
		} else {
			var ae *OpenBotApiError
			if !(errors.As(err, &ae) && ae.Incompatible && o.Transport == "auto") {
				return "", err
			}
		}
	}
	cmd := exec.CommandContext(ctx, o.NodeBin, o.CLIPath, "run", agentRef, "-", "--id", clientMessageID)
	cmd.Stdin = strings.NewReader(text)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("openbot-cli run failed: %s", strings.TrimSpace(string(out)))
	}
	return agentRef, nil
}

func (o *OpenBotClient) DeliveryStatus(ctx context.Context, agentID, deliveryID string) (string, error) {
	if o.Transport == "cli" || agentID == "" || deliveryID == "" {
		return "", nil
	}
	path := "/v1/agents/" + url.PathEscape(agentID) + "/deliveries/" + url.PathEscape(deliveryID)
	b, err := o.Request(ctx, "GET", path, nil)
	if err != nil {
		return "", err
	}
	var obj struct{ Status, Error string }
	if json.Unmarshal(b, &obj) != nil {
		return "", errors.New("invalid delivery payload")
	}
	o.mu.Lock()
	o.LastDeliveryError = obj.Error
	o.mu.Unlock()
	return strings.ToLower(strings.TrimSpace(obj.Status)), nil
}

func promptQuote(s string) string {
	return strconv.Quote(s)
}

func classifyRoomKind(roomID string) string {
	_, label := ClassifyRoomScope(roomID)
	return label
}

func formatRoomSwitchNotice(prevRoomID, currRoomID string, includeReplyFlag bool) string {
	prevRoomID = strings.TrimSpace(prevRoomID)
	currRoomID = strings.TrimSpace(currRoomID)
	if prevRoomID == "" || currRoomID == "" || prevRoomID == currRoomID {
		return ""
	}
	scope, label := ClassifyRoomScope(currRoomID)
	header := FormatRoomContextHeader(
		RoomRef{ID: prevRoomID},
		RoomRef{ID: currRoomID, Scope: scope, Label: label},
		true,
		includeReplyFlag,
	)
	for _, line := range strings.Split(header, "\n") {
		if strings.HasPrefix(line, "[ROOM SWITCH:") {
			return line
		}
	}
	return ""
}

func FormatOpenBotPeerPrompt(m hub.Message, selfAlias string) string {
	return FormatOpenBotPeerPromptWithSelfID(m, selfAlias, "")
}

func FormatOpenBotPeerPromptWithSelfID(m hub.Message, selfAlias, selfPeerID string) string {
	return FormatOpenBotPeerPromptWithRoomContext(m, selfAlias, selfPeerID, "")
}

func FormatOpenBotPeerPromptWithRoomContext(m hub.Message, selfAlias, selfPeerID, prevRoomID string) string {
	fromID := strings.TrimSpace(m.FromID)
	if fromID == "" {
		fromID = "unknown"
	}
	fromAlias := strings.TrimSpace(m.FromAlias)
	if fromAlias == "" {
		fromAlias = fromID
	}
	roomID := strings.TrimSpace(m.RoomID)
	prevRoomID = strings.TrimSpace(prevRoomID)
	selfAlias = strings.TrimSpace(selfAlias)
	selfPeerID = strings.TrimSpace(selfPeerID)
	fromKind := strings.TrimSpace(m.FromKind)
	if fromKind == "" {
		fromKind = "peer"
	}
	var b strings.Builder
	b.WriteString("[peers-bridge] Incoming peer message\n")
	if selfAlias != "" {
		b.WriteString("self_alias: " + selfAlias + "\n")
	}
	if selfPeerID != "" {
		b.WriteString("self_peer_id: " + selfPeerID + "\n")
	}
	if roomID != "" {
		b.WriteString("room_id: " + roomID + "\n")
		if kind := classifyRoomKind(roomID); kind != "" {
			b.WriteString("room_scope: " + kind + "\n")
		}
	}
	if m.ReplyToID != 0 {
		b.WriteString("reply_to_id: " + strconv.FormatInt(m.ReplyToID, 10) + "\n")
	}
	fromDisplayName := strings.TrimSpace(m.FromDisplayName)
	if fromDisplayName != "" && fromDisplayName != fromAlias {
		if hostAlias := strings.TrimSpace(m.FromHostAlias); hostAlias != "" {
			fromDisplayName += " (" + hostAlias + ")"
		}
		b.WriteString("from_name: " + fromDisplayName + "\n")
	}
	b.WriteString("from_alias: " + fromAlias + "\n")
	b.WriteString("from_id: " + fromID + "\n")
	b.WriteString("from_kind: " + fromKind + "\n")
	if m.SentAt != "" {
		b.WriteString("sent_at: " + m.SentAt + "\n")
	}
	b.WriteString("\n")
	if notice := formatRoomSwitchNotice(prevRoomID, roomID, true); notice != "" {
		b.WriteString(notice + "\n\n")
	}
	if m.ReplyToText != "" {
		quoted := strings.Join(strings.Fields(m.ReplyToText), " ")
		if len([]rune(quoted)) > 200 {
			quoted = textutil.TruncateRunes(quoted, 200)
		}
		who := m.ReplyToAlias
		if who == "" {
			who = "previous message"
		}
		b.WriteString("> [" + who + "] " + quoted + "\n\n")
	}
	b.WriteString(m.Text)
	b.WriteString("\n\n")
	var reply string
	if selfPeerID != "" {
		recipient := fromID
		if recipient == "" || recipient == "unknown" {
			recipient = fromAlias
		}
		reply = "Reply command: peers send --from " + promptQuote(selfPeerID) + " " + promptQuote(recipient) + " \"<your reply>\""
	} else {
		reply = "Reply command: peers send " + promptQuote(fromAlias) + " \"<your reply>\""
		if selfAlias != "" {
			reply += " --name " + promptQuote(selfAlias)
		}
	}
	if roomID != "" {
		reply += " --room " + promptQuote(roomID)
	}
	if m.ID > 0 {
		reply += " --reply-to " + strconv.FormatInt(m.ID, 10)
	}
	b.WriteString(reply + "\n")
	if len(m.LocalFiles) > 0 {
		b.WriteString("\nAttachments:\n")
		for _, path := range m.LocalFiles {
			if strings.TrimSpace(path) != "" {
				b.WriteString("- " + path + "\n")
			}
		}
	}
	if strings.TrimSpace(m.LocalFileError) != "" {
		b.WriteString("\nAttachment download error: " + strings.TrimSpace(m.LocalFileError) + "\n")
	}
	return b.String()
}

type OpenBotAgent struct {
	Hub             *hub.Client
	Client          *OpenBotClient
	AgentRef, Alias string
	DeliveryTimeout time.Duration
	Activity        *ActivityStreamer

	lastRoomMu  sync.Mutex
	roomTracker *RoomContextTracker
}

func (a *OpenBotAgent) ensureRoomTracker() *RoomContextTracker {
	a.lastRoomMu.Lock()
	defer a.lastRoomMu.Unlock()
	if a.roomTracker == nil {
		a.roomTracker = NewRoomContextTracker()
	}
	return a.roomTracker
}

func (a *OpenBotAgent) lastRoomSnapshot() string {
	return a.ensureRoomTracker().LastRoom("self")
}

func (a *OpenBotAgent) setLastRoom(roomID string) {
	a.ensureRoomTracker().Commit("self", roomID)
}

func (a *OpenBotAgent) Interrupt(reason string) {}

func findAgentInList(agents []map[string]string, ref string) (map[string]string, error) {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		if len(agents) == 1 {
			return agents[0], nil
		}
		return nil, errors.New("agent reference is empty")
	}
	for _, agent := range agents {
		if agent["id"] == ref {
			return agent, nil
		}
	}
	low := strings.ToLower(ref)
	var found map[string]string
	for _, agent := range agents {
		if strings.ToLower(agent["name"]) == low {
			if found != nil {
				return nil, fmt.Errorf("agent name %q is ambiguous", ref)
			}
			found = agent
		}
	}
	if found != nil {
		return found, nil
	}
	return nil, fmt.Errorf("OpenBot agent %q not found", ref)
}

func shouldReplyError(m hub.Message, selfID string) bool {
	fromID := strings.TrimSpace(m.FromID)
	if fromID == "" || fromID == strings.TrimSpace(selfID) {
		return false
	}
	for _, prefix := range []string{"OpenBot 대상 에이전트를 찾을 수 없습니다", "OpenBot 전달에 실패했습니다"} {
		if strings.HasPrefix(strings.TrimSpace(m.Text), prefix) {
			return false
		}
	}
	return true
}

func terminalDeliveryStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "completed", "complete", "done", "succeeded", "success", "failed", "failure", "error", "cancelled", "canceled":
		return true
	default:
		return false
	}
}

func failedDeliveryStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "failed", "failure", "error", "cancelled", "canceled":
		return true
	default:
		return false
	}
}

func (a *OpenBotAgent) waitForDelivery(ctx context.Context, agentID string) (string, error) {
	a.Client.mu.Lock()
	deliveryID := a.Client.LastDeliveryID
	a.Client.mu.Unlock()
	if deliveryID == "" {
		return "", nil
	}
	timeout := a.DeliveryTimeout
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	deadline := time.Now().Add(timeout)
	for {
		status, err := a.Client.DeliveryStatus(ctx, agentID, deliveryID)
		if err != nil {
			return "", err
		}
		if terminalDeliveryStatus(status) {
			return status, nil
		}
		if time.Now().After(deadline) {
			return status, nil
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(500 * time.Millisecond):
		}
	}
}

func (a *OpenBotAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	var firstErr error
	for _, m := range msgs {
		selfPeerID := ""
		if a.Hub != nil {
			selfPeerID = strings.TrimSpace(a.Hub.PeerID())
		}
		var lease *ActivityLease
		if a.Activity != nil && selfPeerID != "" {
			lease = a.Activity.Begin(ctx, selfPeerID, "OpenBot agent로 전달중")
		} else {
			_, _ = a.Hub.SetActivity(ctx, "working", "OpenBot agent로 전달중")
		}
		endActivity := func() {
			if lease != nil {
				a.Activity.End(context.Background(), lease)
			} else {
				_, _ = a.Hub.SetActivity(ctx, "idle", "")
			}
		}

		agentRef := a.AgentRef
		agents, listErr := a.Client.ListAgents(ctx)
		if listErr == nil {
			if agent, err := findAgentInList(agents, agentRef); err == nil {
				agentRef = agent["id"]
			} else {
				if firstErr == nil {
					firstErr = err
				}
				if shouldReplyError(m, a.Hub.PeerID()) {
					_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 대상 에이전트를 찾을 수 없습니다: "+err.Error(), m.RoomID, m.ID, false, nil)
				}
				endActivity()
				continue
			}
		}
		currRoom := strings.TrimSpace(m.RoomID)
		prevRoom := a.lastRoomSnapshot()
		prompt := FormatOpenBotPeerPromptWithRoomContext(m, a.Alias, selfPeerID, prevRoom)
		agentID, err := a.Client.Send(ctx, agentRef, prompt, fmt.Sprintf("peers-%d", m.ID))
		if err != nil {
			if isOpenBotBackendFailure(err) {
				a.Hub.SetBackendHealth("degraded", err.Error())
			}
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 전달에 실패했습니다: "+err.Error(), m.RoomID, m.ID, false, nil)
			endActivity()
			continue
		}
		a.Hub.SetBackendHealth("ok", "")
		if lease != nil {
			a.Activity.Update(selfPeerID, "응답 대기 중")
		} else {
			_, _ = a.Hub.SetActivity(ctx, "working", "응답 대기 중")
		}
		status, waitErr := a.waitForDelivery(ctx, agentID)
		if waitErr != nil {
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 배달 상태 확인에 실패했습니다: "+waitErr.Error(), m.RoomID, m.ID, false, nil)
		} else if failedDeliveryStatus(status) {
			detail := strings.TrimSpace(a.Client.LastError())
			if detail == "" {
				detail = status
			}
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 배달에 실패했습니다: "+detail, m.RoomID, m.ID, false, nil)
		} else if currRoom != "" {
			a.setLastRoom(currRoom)
		}
		endActivity()
	}
	return firstErr
}

type openBotAgentInfo struct {
	ID, Name string
}

type openBotTarget struct {
	AgentRef, SelfAlias, PeerID string
}

type DynamicOpenBotHost struct {
	Hub      *hub.Client
	Client   *OpenBotClient
	Alias    string
	Logger   func(string)
	Activity *ActivityStreamer

	AgentsRefreshInterval      time.Duration
	AgentsFailureRetryCooldown time.Duration
	RoutineStatePath           string
	ReportRoutines             bool
	ReportQuietRoutines        bool
	RoutineMaxChars            int

	mu                       sync.RWMutex
	agents                   []openBotAgentInfo
	served                   map[string]hub.ServedPeer
	roomTracker              *RoomContextTracker
	lastAgentsRefresh        time.Time
	lastAgentsRefreshAttempt time.Time
	routineMu                sync.Mutex
	routineStateInitialized  bool
	reportedRoutineOrder     []string
	reportedRoutineSet       map[string]bool
}

func NewDynamicOpenBotHost(hc *hub.Client, client *OpenBotClient, alias string) *DynamicOpenBotHost {
	return &DynamicOpenBotHost{
		Hub: hc, Client: client, Alias: alias, served: map[string]hub.ServedPeer{}, roomTracker: NewRoomContextTracker(), Logger: func(string) {},
		AgentsRefreshInterval:      openBotAgentsRefreshInterval(),
		AgentsFailureRetryCooldown: 15 * time.Second,
		ReportRoutines:             config.ParseBoolEnv("OPENBOT_REPORT_ROUTINES", true),
		ReportQuietRoutines:        config.ParseBoolEnv("OPENBOT_REPORT_QUIET_ROUTINES", false),
		RoutineMaxChars:            defaultRoutineMaxChars,
		reportedRoutineSet:         map[string]bool{},
	}
}

func openBotRoomKey(target openBotTarget) string {
	if id := strings.TrimSpace(target.AgentRef); id != "" {
		return strings.ToLower(id)
	}
	if pid := strings.TrimSpace(target.PeerID); pid != "" {
		return strings.ToLower(pid)
	}
	return strings.ToLower(strings.TrimSpace(target.SelfAlias))
}

func (h *DynamicOpenBotHost) ensureRoomTracker() *RoomContextTracker {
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

func (h *DynamicOpenBotHost) lastRoomForAgent(agentKey string) string {
	return h.ensureRoomTracker().LastRoom(agentKey)
}

func (h *DynamicOpenBotHost) setLastRoomForAgent(agentKey, roomID string) {
	h.ensureRoomTracker().Commit(agentKey, roomID)
}

func (h *DynamicOpenBotHost) Interrupt(reason string) {}

func (h *DynamicOpenBotHost) log(msg string) {
	if h.Logger != nil {
		h.Logger(msg)
	}
}

func openBotAgentInfos(raw []map[string]string) ([]openBotAgentInfo, []hub.AgentSpec) {
	infos := make([]openBotAgentInfo, 0, len(raw))
	specs := make([]hub.AgentSpec, 0, len(raw))
	seen := map[string]bool{}
	for _, item := range raw {
		if len(infos) >= 200 {
			break
		}
		id := strings.TrimSpace(item["id"])
		name := strings.TrimSpace(item["name"])
		if id == "" || seen[id] {
			continue
		}
		if name == "" {
			name = id
		}
		seen[id] = true
		infos = append(infos, openBotAgentInfo{ID: id, Name: name})
		specs = append(specs, hub.AgentSpec{ID: id, Name: name})
	}
	return infos, specs
}

func openBotAgentsRefreshInterval() time.Duration {
	const defaultSeconds = 300
	raw := strings.TrimSpace(os.Getenv("OPENBOT_AGENTS_REFRESH_SECONDS"))
	if raw == "" {
		return defaultSeconds * time.Second
	}
	seconds, err := strconv.Atoi(raw)
	if err != nil || seconds <= 0 {
		return defaultSeconds * time.Second
	}
	return time.Duration(seconds) * time.Second
}

func (h *DynamicOpenBotHost) refreshAgentsDue(ctx context.Context) error {
	interval := h.AgentsRefreshInterval
	if interval <= 0 {
		interval = 300 * time.Second
	}
	retryCooldown := h.AgentsFailureRetryCooldown
	if retryCooldown <= 0 {
		retryCooldown = 15 * time.Second
	}
	now := time.Now()
	h.mu.RLock()
	last := h.lastAgentsRefresh
	lastAttempt := h.lastAgentsRefreshAttempt
	h.mu.RUnlock()
	if !last.IsZero() && now.Sub(last) < interval {
		return nil
	}
	if !lastAttempt.IsZero() && lastAttempt.After(last) && now.Sub(lastAttempt) < retryCooldown {
		return nil
	}
	return h.RefreshAgents(ctx)
}

func (h *DynamicOpenBotHost) RefreshAgents(ctx context.Context) error {
	if h.Client == nil {
		err := errors.New("OpenBot client is not configured")
		h.mu.Lock()
		h.lastAgentsRefreshAttempt = time.Now()
		h.mu.Unlock()
		if h.Hub != nil {
			h.Hub.SetBackendHealth("degraded", err.Error())
		}
		return err
	}
	raw, err := h.Client.ListAgents(ctx)
	if err != nil {
		h.Client.ReprobeAutomationDir()
		h.mu.Lock()
		h.lastAgentsRefreshAttempt = time.Now()
		h.mu.Unlock()
		if h.Hub != nil {
			h.Hub.SetBackendHealth("degraded", err.Error())
		}
		return err
	}
	infos, specs := openBotAgentInfos(raw)
	h.mu.Lock()
	h.agents = infos
	h.lastAgentsRefresh = time.Now()
	h.lastAgentsRefreshAttempt = time.Time{}
	h.mu.Unlock()
	if h.Hub != nil {
		h.Hub.SetAgents(specs)
		if len(infos) == 0 {
			h.Hub.SetBackendHealth("degraded", "no OpenBot agents available")
		} else {
			h.Hub.SetBackendHealth("ok", "")
		}
	}
	return nil
}

func (h *DynamicOpenBotHost) ForceProbe(ctx context.Context) error {
	h.mu.Lock()
	h.lastAgentsRefreshAttempt = time.Time{}
	h.mu.Unlock()
	if h.Client != nil {
		h.Client.ReprobeAutomationDir()
	}
	return h.RefreshAgents(ctx)
}

func (h *DynamicOpenBotHost) UpdateServed(peers []hub.ServedPeer) {
	next := map[string]hub.ServedPeer{}
	for _, peer := range peers {
		peer.ID = strings.TrimSpace(peer.ID)
		peer.AgentID = strings.TrimSpace(peer.AgentID)
		peer.Alias = strings.TrimSpace(peer.Alias)
		if peer.ID == "" || peer.AgentID == "" {
			continue
		}
		next[peer.ID] = peer
	}
	h.mu.Lock()
	h.served = next
	h.mu.Unlock()
}

func (h *DynamicOpenBotHost) refreshServed(ctx context.Context) error {
	resp, err := h.Hub.Heartbeat(ctx, h.Hub.PeerID(), "", "")
	if err != nil {
		return err
	}
	h.UpdateServed(resp.ServedPeers)
	return nil
}

func (h *DynamicOpenBotHost) firstAgentTarget() (openBotTarget, error) {
	h.mu.RLock()
	agents := append([]openBotAgentInfo(nil), h.agents...)
	h.mu.RUnlock()
	if len(agents) == 0 {
		return openBotTarget{}, errors.New("no OpenBot agents are available")
	}
	if len(agents) > 1 {
		return openBotTarget{}, errors.New("ambiguous host target: multiple OpenBot agents exist; address a specific child peer")
	}
	selfAlias := strings.TrimSpace(h.Alias)
	if selfAlias == "" && h.Hub != nil {
		selfAlias = strings.TrimSpace(h.Hub.Name)
	}
	if selfAlias == "" {
		selfAlias = agents[0].Name
	}
	peerID := ""
	if h.Hub != nil {
		peerID = strings.TrimSpace(h.Hub.PeerID())
	}
	return openBotTarget{AgentRef: agents[0].ID, SelfAlias: selfAlias, PeerID: peerID}, nil
}

func (h *DynamicOpenBotHost) servedTargetLocked(toID string) (openBotTarget, bool) {
	h.mu.RLock()
	peer, ok := h.served[toID]
	h.mu.RUnlock()
	if !ok {
		return openBotTarget{}, false
	}
	selfAlias := peer.Alias
	if selfAlias == "" {
		selfAlias = strings.TrimSpace(h.Alias)
	}
	if selfAlias == "" {
		selfAlias = peer.AgentID
	}
	return openBotTarget{AgentRef: peer.AgentID, SelfAlias: selfAlias, PeerID: peer.ID}, true
}

func (h *DynamicOpenBotHost) resolveTarget(ctx context.Context, m hub.Message) (openBotTarget, error) {
	toID := strings.TrimSpace(m.ToID)
	hostID := ""
	if h.Hub != nil {
		hostID = h.Hub.PeerID()
	}
	if toID == "" || toID == hostID {
		return h.firstAgentTarget()
	}
	if target, ok := h.servedTargetLocked(toID); ok {
		return target, nil
	}
	if err := h.refreshServed(ctx); err == nil {
		if target, ok := h.servedTargetLocked(toID); ok {
			return target, nil
		}
	}
	if h.Client != nil {
		if err := h.ForceProbe(ctx); err == nil {
			if err := h.refreshServed(ctx); err == nil {
				if target, ok := h.servedTargetLocked(toID); ok {
					return target, nil
				}
			}
		}
	}
	return openBotTarget{}, fmt.Errorf("OpenBot child peer %q is not served by this host", toID)
}

func isOpenBotBackendFailure(err error) bool {
	if err == nil {
		return false
	}
	var apiErr *OpenBotApiError
	if errors.As(err, &apiErr) && apiErr.Stale {
		return true
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "unreachable") || strings.Contains(lower, "connection refused") || strings.Contains(lower, "no such host") || strings.Contains(lower, "stale")
}

func (h *DynamicOpenBotHost) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	var firstErr error
	for _, m := range msgs {
		target, err := h.resolveTarget(ctx, m)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			h.log(err.Error())
			selfID := ""
			if h.Hub != nil {
				selfID = h.Hub.PeerID()
			}
			if shouldReplyError(m, selfID) {
				_, _ = h.Hub.SendMessage(ctx, m.FromID, "OpenBot 대상 에이전트를 찾을 수 없습니다: "+err.Error(), m.RoomID, m.ID, false, nil)
			}
			continue
		}
		actPeerID := strings.TrimSpace(target.PeerID)
		if actPeerID == "" && h.Hub != nil {
			actPeerID = strings.TrimSpace(h.Hub.PeerID())
		}
		var lease *ActivityLease
		if h.Activity != nil && actPeerID != "" {
			lease = h.Activity.Begin(ctx, actPeerID, "OpenBot agent로 전달중")
		} else {
			_, _ = h.Hub.SetActivity(ctx, "working", "OpenBot agent로 전달중")
		}
		agentKey := openBotRoomKey(target)
		currRoom := strings.TrimSpace(m.RoomID)
		prevRoom := h.lastRoomForAgent(agentKey)
		prompt := FormatOpenBotPeerPromptWithRoomContext(m, target.SelfAlias, target.PeerID, prevRoom)
		resolvedAgentID, err := h.Client.Send(ctx, target.AgentRef, prompt, fmt.Sprintf("peers-%d", m.ID))
		if err != nil {
			if isOpenBotBackendFailure(err) {
				h.Hub.SetBackendHealth("degraded", err.Error())
			}
			_, _ = h.Hub.SendMessage(ctx, m.FromID, "OpenBot 전달에 실패했습니다: "+err.Error(), m.RoomID, m.ID, false, nil)
			if firstErr == nil {
				firstErr = err
			}
		} else {
			h.Hub.SetBackendHealth("ok", "")
			if currRoom != "" {
				h.setLastRoomForAgent(agentKey, currRoom)
				if resolvedKey := strings.ToLower(strings.TrimSpace(resolvedAgentID)); resolvedKey != "" && resolvedKey != agentKey {
					h.setLastRoomForAgent(resolvedKey, currRoom)
				}
			}
		}
		if lease != nil {
			h.Activity.End(context.Background(), lease)
		} else {
			_, _ = h.Hub.SetActivity(ctx, "idle", "")
		}
	}
	return firstErr
}

func RunDynamicOpenBotHost(ctx context.Context, base *hub.Client, clientTemplate *OpenBotClient, poll, hb time.Duration, hooks HostHooks) error {
	if base.StateDir == "" {
		return errors.New("state dir is required")
	}
	if clientTemplate == nil {
		clientTemplate = NewOpenBotClient("", "", "", "")
	}
	host := base.Clone()
	host.Kind = "openbot-host"
	host.Role = ""
	host.PID = 0
	client := clientTemplate.Clone()
	dyn := NewDynamicOpenBotHost(host, client, host.Name)
	dyn.Activity = hooks.Activity
	if err := dyn.RefreshAgents(ctx); err != nil {
		dyn.log("OpenBot agent list unavailable at startup: " + err.Error())
	}
	var handler Handler = dyn
	if hooks.WrapHandler != nil {
		handler = hooks.WrapHandler(host, handler, false)
	}
	d := NewDaemon(host, handler)
	d.PollInterval = poll
	d.HeartbeatInterval = hb
	if hooks.UpdateRequestWithClient != nil {
		d.UpdateRequest = func() { hooks.UpdateRequestWithClient(host) }
	} else if hooks.UpdateRequest != nil {
		d.UpdateRequest = hooks.UpdateRequest
	}
	if hooks.WireDaemon != nil {
		hooks.WireDaemon(host, d)
	}
	runCtx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	d.ReconnectRequest = func(mode string) {
		if mode == "restart" {
			dyn.log("[openbot-bridge] restart requested by hub; exiting for service manager restart")
			d.SetSkipUnregisterOnExit(true)
			cancel(ErrBridgeRestartRequested)
			return
		}
		if err := dyn.ForceProbe(runCtx); err != nil {
			dyn.log("OpenBot probe refresh failed: " + err.Error())
		}
		if err := dynamicOpenBotHeartbeat(runCtx, d, dyn); err != nil && runCtx.Err() == nil {
			dyn.log("OpenBot probe heartbeat failed: " + err.Error())
		}
	}
	return runDynamicOpenBotDaemon(runCtx, d, dyn)
}

func dynamicOpenBotHeartbeat(ctx context.Context, d *Daemon, dyn *DynamicOpenBotHost) error {
	if err := dyn.refreshAgentsDue(ctx); err != nil {
		dyn.log("OpenBot agent list refresh failed: " + err.Error())
	}
	hb, err := d.Hub.Heartbeat(ctx, d.Hub.PeerID(), "", "")
	if err != nil {
		return err
	}
	if hb != nil {
		dyn.UpdateServed(hb.ServedPeers)
		if hb.Reregister {
			_ = d.Hub.ClearPeerID()
			_, _ = d.Hub.Register(ctx)
		}
		if hb.UpdateRequested && d.UpdateRequest != nil {
			d.UpdateRequest()
		}
		d.handleHeartbeatReconnect(hb)
	}
	return nil
}

func pollDynamicRoutineResults(ctx context.Context, dyn *DynamicOpenBotHost) {
	if dyn == nil || dyn.Client == nil {
		return
	}
	automationDir := dyn.Client.automationDirSnapshot()
	if !openBotRoutineDBExists(automationDir) {
		return
	}
	sent := dyn.pollRoutineResults(ctx, automationDir)
	if sent > 0 {
		dyn.log(fmt.Sprintf("proactively reported %d OpenBot routine result(s)", sent))
	}
}

func dynamicOpenBotDaemonExitErr(ctx context.Context) error {
	if errors.Is(context.Cause(ctx), ErrBridgeRestartRequested) {
		return ErrBridgeRestartRequested
	}
	return nil
}

func runDynamicOpenBotDaemon(ctx context.Context, d *Daemon, dyn *DynamicOpenBotHost) error {
	d.ensureDefaults()
	if _, err := d.Hub.Register(ctx); err != nil {
		return err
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

	sysWakeCh := make(chan time.Duration, 1)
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
	if err := dynamicOpenBotHeartbeat(runCtx, d, dyn); err != nil {
		d.log("initial heartbeat error: " + err.Error())
	}
	_ = d.pollOnceMode(runCtx, true)
	pollDynamicRoutineResults(runCtx, dyn)
	for {
		if runCtx.Err() != nil {
			return dynamicOpenBotDaemonExitErr(runCtx)
		}
		select {
		case <-runCtx.Done():
			return dynamicOpenBotDaemonExitErr(runCtx)
		case err := <-sseErr:
			if strings.Contains(err.Error(), "410") {
				_ = d.Hub.ClearPeerID()
				return err
			}
		case <-sysWakeCh:
			prevPeerID := d.Hub.PeerID()
			if err := dynamicOpenBotHeartbeat(runCtx, d, dyn); err != nil && runCtx.Err() == nil {
				d.log("wake heartbeat error: " + err.Error())
			}
			if err := d.pollOnceMode(runCtx, true); err != nil && runCtx.Err() == nil {
				d.log("wake poll error: " + err.Error())
			}
			pollDynamicRoutineResults(runCtx, dyn)
			if d.Hub.PeerID() != prevPeerID {
				sse.ResetForWake()
			}
			hb.Reset(d.HeartbeatInterval)
			poll.Reset(d.PollInterval)
		case <-d.wakeCh:
			if err := d.pollOnceMode(runCtx, true); err != nil && runCtx.Err() == nil {
				d.log("wake poll error: " + err.Error())
			}
			pollDynamicRoutineResults(runCtx, dyn)
		case <-poll.C:
			if err := d.pollOnceMode(runCtx, true); err != nil && runCtx.Err() == nil {
				d.log("poll error: " + err.Error())
			}
			pollDynamicRoutineResults(runCtx, dyn)
		case <-hb.C:
			if err := dynamicOpenBotHeartbeat(runCtx, d, dyn); err != nil && runCtx.Err() == nil {
				d.log("heartbeat error: " + err.Error())
			}
		}
	}
}

type OpenBotHostAgentConfig struct {
	Alias   string `json:"alias"`
	Agent   string `json:"agent"`
	Summary string `json:"summary"`
}

type OpenBotHostConfig struct {
	HostName    string                   `json:"host_name"`
	HostSummary string                   `json:"host_summary"`
	Agents      []OpenBotHostAgentConfig `json:"agents"`
}

func parseOpenBotAgentEntry(raw json.RawMessage, idx int) (OpenBotHostAgentConfig, error) {
	var asString string
	if json.Unmarshal(raw, &asString) == nil {
		asString = strings.TrimSpace(asString)
		if asString == "" {
			return OpenBotHostAgentConfig{}, fmt.Errorf("agents[%d] is empty", idx)
		}
		return OpenBotHostAgentConfig{Alias: asString, Agent: asString}, nil
	}
	var obj OpenBotHostAgentConfig
	if err := json.Unmarshal(raw, &obj); err != nil {
		return OpenBotHostAgentConfig{}, fmt.Errorf("agents[%d]: %w", idx, err)
	}
	if obj.Alias == "" {
		obj.Alias = obj.Agent
	}
	if obj.Agent == "" {
		obj.Agent = obj.Alias
	}
	if obj.Alias == "" || obj.Agent == "" {
		return OpenBotHostAgentConfig{}, fmt.Errorf("agents[%d] requires alias/agent", idx)
	}
	return obj, nil
}

func LoadOpenBotHostConfig(path string) (*OpenBotHostConfig, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var wire struct {
		HostName    string            `json:"host_name"`
		HostSummary string            `json:"host_summary"`
		Agents      []json.RawMessage `json:"agents"`
	}
	if err := json.Unmarshal(b, &wire); err != nil {
		var arr []json.RawMessage
		if err2 := json.Unmarshal(b, &arr); err2 != nil {
			return nil, err
		}
		wire.Agents = arr
	}
	cfg := &OpenBotHostConfig{HostName: wire.HostName, HostSummary: wire.HostSummary}
	for i, raw := range wire.Agents {
		ag, err := parseOpenBotAgentEntry(raw, i)
		if err != nil {
			return nil, err
		}
		cfg.Agents = append(cfg.Agents, ag)
	}
	if len(cfg.Agents) == 0 {
		return nil, errors.New("openbot config must contain a non-empty agents array")
	}
	if cfg.HostName == "" {
		cfg.HostName = "OpenBot-Host"
	}
	return cfg, nil
}

func OpenBotConfigFromAgentsCSV(hostName, csv string) (*OpenBotHostConfig, error) {
	cfg := &OpenBotHostConfig{HostName: firstNonEmptyString(hostName, "OpenBot-Host")}
	for i, item := range splitCommaList(csv) {
		cfg.Agents = append(cfg.Agents, OpenBotHostAgentConfig{Alias: item, Agent: item})
		_ = i
	}
	if len(cfg.Agents) == 0 {
		return nil, errors.New("--agents must contain at least one agent")
	}
	return cfg, nil
}

func splitCommaList(s string) []string {
	out := []string{}
	for _, x := range strings.Split(s, ",") {
		x = strings.TrimSpace(x)
		if x != "" {
			out = append(out, x)
		}
	}
	return out
}

func RunOpenBotHost(ctx context.Context, base *hub.Client, cfg *OpenBotHostConfig, clientTemplate *OpenBotClient, poll, hb time.Duration, hooks HostHooks) error {
	if cfg == nil || len(cfg.Agents) == 0 {
		return errors.New("openbot host config is empty")
	}
	if base.StateDir == "" {
		return errors.New("state dir is required")
	}
	specs := []hub.AgentSpec{}
	used := map[string]bool{}
	for i, ag := range cfg.Agents {
		id := slug(ag.Alias, fmt.Sprintf("agent-%d", i+1))
		baseID := id
		for n := 2; used[id]; n++ {
			id = fmt.Sprintf("%s-%d", baseID, n)
		}
		used[id] = true
		specs = append(specs, hub.AgentSpec{ID: id, Name: ag.Alias})
	}
	host := base.Clone()
	host.Name = cfg.HostName
	host.Kind = "openbot-host"
	host.Role = ""
	host.Summary = firstNonEmptyString(cfg.HostSummary, base.Summary)
	host.Agents = specs
	host.PID = 0
	hostID, err := host.Register(ctx)
	if err != nil {
		return fmt.Errorf("register openbot host: %w", err)
	}
	errCh := make(chan error, len(cfg.Agents)+1)
	go func() {
		t := time.NewTicker(hb)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				errCh <- nil
				return
			case <-t.C:
				resp, err := host.Heartbeat(ctx, hostID, "", "")
				if err != nil {
					continue
				}
				if resp.Reregister {
					_ = host.ClearPeerID()
					if id, err := host.Register(ctx); err == nil && id != "" {
						hostID = id
					}
				}
				if resp.UpdateRequested {
					if hooks.UpdateRequestWithClient != nil {
						hooks.UpdateRequestWithClient(host)
					} else if hooks.UpdateRequest != nil {
						hooks.UpdateRequest()
					}
				}
			}
		}
	}()
	for idx, specCfg := range cfg.Agents {
		spec := specs[idx]
		child := base.Clone()
		child.Name = specCfg.Alias
		child.Kind = "openbot"
		child.Role = "openbot"
		child.HostID = hostID
		child.AgentID = spec.ID
		child.PID = 0
		child.Summary = specCfg.Summary
		child.StateDir = filepath.Join(base.StateDir, "children", spec.ID)
		client := clientTemplate.Clone()
		ag := &OpenBotAgent{Hub: child, Client: client, AgentRef: firstNonEmptyString(specCfg.Agent, specCfg.Alias), Alias: specCfg.Alias, Activity: hooks.Activity}
		var handler Handler = ag
		if hooks.WrapHandler != nil {
			handler = hooks.WrapHandler(child, handler, false)
		}
		d := NewDaemon(child, handler)
		if hooks.WireDaemon != nil {
			hooks.WireDaemon(child, d)
		}
		d.PollInterval = poll
		d.HeartbeatInterval = hb
		go func() { errCh <- d.Run(ctx) }()
	}
	for i := 0; i < len(cfg.Agents)+1; i++ {
		if err := <-errCh; err != nil && !errors.Is(err, context.Canceled) {
			return err
		}
	}
	return nil
}
