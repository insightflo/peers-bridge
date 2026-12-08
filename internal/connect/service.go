package connect

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
)

type ChatCompletionRequest struct {
	Model    string                           `json:"model"`
	Messages []struct{ Role, Content string } `json:"messages"`
}

type ServiceBridgeConfig struct {
	Endpoint, APIKey, Model, Name string
	HTTP                          *http.Client
}

type OpenAIService struct{ cfg ServiceBridgeConfig }

func NewOpenAIService(cfg ServiceBridgeConfig) *OpenAIService { return &OpenAIService{cfg: cfg} }
func (s *OpenAIService) Complete(ctx context.Context, messages []map[string]string) (string, error) {
	if strings.TrimSpace(s.cfg.Endpoint) == "" {
		return "", errors.New("service endpoint is required")
	}
	msgs := make([]map[string]string, len(messages))
	copy(msgs, messages)
	payload := map[string]any{"model": s.cfg.Model, "messages": msgs}
	b, _ := json.Marshal(payload)
	req, err := http.NewRequestWithContext(ctx, "POST", s.cfg.Endpoint, bytes.NewReader(b))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	if s.cfg.APIKey != "" {
		req.Header.Set("Authorization", "Bearer "+s.cfg.APIKey)
	}
	hc := s.cfg.HTTP
	if hc == nil {
		hc = &http.Client{Timeout: 2 * time.Minute}
	}
	resp, err := hc.Do(req)
	if err != nil {
		return "", err
	}
	body, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil {
		return "", err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", fmt.Errorf("service HTTP %d", resp.StatusCode)
	}
	var out struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
		Error any `json:"error"`
	}
	if json.Unmarshal(body, &out) != nil {
		return "", errors.New("invalid service JSON")
	}
	if len(out.Choices) == 0 {
		return "", errors.New("service returned no choices")
	}
	return strings.TrimSpace(out.Choices[0].Message.Content), nil
}

type ServiceAgent struct {
	Hub          *hub.Client
	Service      *OpenAIService
	SystemPrompt string
}

func (a *ServiceAgent) Interrupt(reason string) {}
func (a *ServiceAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		msgspec := []map[string]string{}
		if a.SystemPrompt != "" {
			msgspec = append(msgspec, map[string]string{"role": "system", "content": a.SystemPrompt})
		}
		content := m.Text
		if len(m.LocalFiles) > 0 {
			content += "\n\nAttachments:\n" + strings.Join(m.LocalFiles, "\n")
		}
		msgspec = append(msgspec, map[string]string{"role": "user", "content": content})
		_, _ = a.Hub.SetActivity(ctx, "working", "service 응답 생성중")
		reply, err := a.Service.Complete(ctx, msgspec)
		if err != nil {
			reply = "service 호출에 실패했습니다: " + err.Error()
		}
		_, _ = a.Hub.SendMessage(ctx, m.FromID, reply, m.RoomID, m.ID, false, nil)
		_, _ = a.Hub.SetActivity(ctx, "idle", "")
	}
	return nil
}
