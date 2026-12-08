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
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
)

type OpenBotApiError struct {
	Message             string
	Stale, Incompatible bool
}

func (e *OpenBotApiError) Error() string { return e.Message }

type OpenBotClient struct {
	CLIPath, NodeBin, AutomationDir, Transport string
	HTTP                                       *http.Client
	LastDeliveryID, LastDeliveryError          string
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
	return &OpenBotClient{CLIPath: cliPath, NodeBin: nodeBin, AutomationDir: automationDir, Transport: transport, HTTP: &http.Client{Timeout: 20 * time.Second}}
}

func (o *OpenBotClient) connection() (string, string, error) {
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
	req.Header.Set("Authorization", "Bearer "+token)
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
		if len(id) > 128 {
			id = id[:128]
		}
		if len(name) > 128 {
			name = name[:128]
		}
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
						o.LastDeliveryID = d.ID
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
	o.LastDeliveryError = obj.Error
	return strings.ToLower(strings.TrimSpace(obj.Status)), nil
}

type OpenBotAgent struct {
	Hub             *hub.Client
	Client          *OpenBotClient
	AgentRef, Alias string
}

func (a *OpenBotAgent) Interrupt(reason string) {}
func (a *OpenBotAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		text := m.Text
		_, _ = a.Hub.SetActivity(ctx, "working", "OpenBot agent로 전달중")
		id, err := a.Client.Send(ctx, a.AgentRef, text, fmt.Sprintf("peers-%d", m.ID))
		if err != nil {
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "OpenBot 전달에 실패했습니다: "+err.Error(), m.RoomID, m.ID, false, nil)
			continue
		}
		_ = id
		_, _ = a.Hub.SetActivity(ctx, "waiting", "OpenBot 응답 대기중")
	}
	return nil
}
