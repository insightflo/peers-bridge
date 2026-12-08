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
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/textutil"
)

type OpenBotApiError struct {
	Message             string
	Stale, Incompatible bool
}

func (e *OpenBotApiError) Error() string { return e.Message }

type OpenBotClient struct {
	CLIPath, NodeBin, AutomationDir, Transport string
	APIURL, APIToken                           string
	HTTP                                       *http.Client
	LastDeliveryID, LastDeliveryError          string
	mu                                         sync.Mutex
}

func DefaultAutomationDir() string {
	h, _ := os.UserHomeDir()
	for _, p := range []string{filepath.Join(h, ".openbot", "automation"), filepath.Join(h, ".config", "openclaw", "automation"), filepath.Join(h, ".openclaw", "automation")} {
		if st, err := os.Stat(p); err == nil && st.IsDir() {
			return p
		}
	}
	return filepath.Join(h, ".openbot", "automation")
}

func NewOpenBotClient(cliPath, nodeBin, automationDir, transport string) *OpenBotClient {
	if cliPath == "" {
		cliPath = os.Getenv("OPENBOT_CLI_PATH")
	}
	if cliPath == "" {
		h, _ := os.UserHomeDir()
		cliPath = filepath.Join(h, ".local", "share", "openclaw", "openbot-cli.mjs")
	}
	if nodeBin == "" {
		nodeBin = os.Getenv("OPENBOT_NODE_BIN")
	}
	if nodeBin == "" {
		nodeBin = "node"
	}
	if automationDir == "" {
		automationDir = os.Getenv("OPENBOT_AUTOMATION_DIR")
	}
	if automationDir == "" {
		automationDir = DefaultAutomationDir()
	}
	transport = strings.ToLower(strings.TrimSpace(transport))
	if transport != "api" && transport != "cli" {
		transport = "auto"
	}
	c := &OpenBotClient{CLIPath: cliPath, NodeBin: nodeBin, AutomationDir: automationDir, Transport: transport, HTTP: &http.Client{Timeout: 20 * time.Second}}
	c.APIURL = strings.TrimSpace(os.Getenv("OPENBOT_API_URL"))
	c.APIToken = strings.TrimSpace(os.Getenv("OPENBOT_API_TOKEN"))
	return c
}

func (o *OpenBotClient) connection() (string, string, error) {
	if strings.TrimSpace(o.APIURL) != "" {
		token := strings.TrimSpace(o.APIToken)
		if token == "" {
			if tb, err := os.ReadFile(filepath.Join(o.AutomationDir, "token")); err == nil {
				token = strings.TrimSpace(string(tb))
			}
		}
		return strings.TrimRight(strings.TrimSpace(o.APIURL), "/"), token, nil
	}
	ub, err1 := os.ReadFile(filepath.Join(o.AutomationDir, "url"))
	tb, err2 := os.ReadFile(filepath.Join(o.AutomationDir, "token"))
	if err1 != nil || err2 != nil {
		return "", "", &OpenBotApiError{Message: "OpenBot automation folder unreadable"}
	}
	u, t := strings.TrimSpace(string(ub)), strings.TrimSpace(string(tb))
	if u == "" || t == "" {
		return "", "", &OpenBotApiError{Message: "OpenBot automation folder has no url/token yet"}
	}
	return u, t, nil
}

func (o *OpenBotClient) Clone() *OpenBotClient {
	return &OpenBotClient{CLIPath: o.CLIPath, NodeBin: o.NodeBin, AutomationDir: o.AutomationDir, Transport: o.Transport, APIURL: o.APIURL, APIToken: o.APIToken, HTTP: o.HTTP}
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

type OpenBotAgent struct {
	Hub             *hub.Client
	Client          *OpenBotClient
	AgentRef, Alias string
	DeliveryTimeout time.Duration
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
	for _, m := range msgs {
		_, _ = a.Hub.SetActivity(ctx, "working", "OpenBot agent로 전달중")
		agentRef := a.AgentRef
		agents, listErr := a.Client.ListAgents(ctx)
		if listErr == nil {
			if agent, err := findAgentInList(agents, agentRef); err == nil {
				agentRef = agent["id"]
			} else if a.AgentRef != "" {
				_, _ = a.Hub.SetActivity(ctx, "idle", "")
				return err
			}
		}
		agentID, err := a.Client.Send(ctx, agentRef, m.Text, fmt.Sprintf("peers-%d", m.ID))
		if err != nil {
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 전달에 실패했습니다: "+err.Error(), m.RoomID, m.ID, false, nil)
			_, _ = a.Hub.SetActivity(ctx, "idle", "")
			continue
		}
		_, _ = a.Hub.SetActivity(ctx, "waiting", "OpenBot 응답 대기중")
		status, waitErr := a.waitForDelivery(ctx, agentID)
		if waitErr != nil {
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 배달 상태 확인에 실패했습니다: "+waitErr.Error(), m.RoomID, m.ID, false, nil)
		} else if failedDeliveryStatus(status) {
			detail := strings.TrimSpace(a.Client.LastError())
			if detail == "" {
				detail = status
			}
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 배달에 실패했습니다: "+detail, m.RoomID, m.ID, false, nil)
		}
		_, _ = a.Hub.SetActivity(ctx, "idle", "")
	}
	return nil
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
		ag := &OpenBotAgent{Hub: child, Client: client, AgentRef: firstNonEmptyString(specCfg.Agent, specCfg.Alias), Alias: specCfg.Alias}
		d := NewDaemon(child, ag)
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
