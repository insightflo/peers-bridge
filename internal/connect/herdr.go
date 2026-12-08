package connect

import (
	"context"
	"encoding/json"
	"errors"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
)

type HcRunner struct{ HcBin string }

func NewHcRunner(bin string) HcRunner {
	if bin == "" {
		bin = "hc"
	}
	return HcRunner{HcBin: bin}
}
func (h HcRunner) run(ctx context.Context, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, h.HcBin, args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", errors.New(strings.TrimSpace(string(out)))
	}
	return string(out), nil
}

type HcTerminal struct{ Address, Name, Status, State string }

func (h HcRunner) List(ctx context.Context) ([]HcTerminal, error) {
	out, err := h.run(ctx, "ls", "--json")
	if err != nil {
		return nil, err
	}
	var arr []map[string]any
	if json.Unmarshal([]byte(out), &arr) != nil {
		var obj map[string]any
		if json.Unmarshal([]byte(out), &obj) != nil {
			return nil, errors.New("invalid hc ls JSON")
		}
		arr, _ = obj["terminals"].([]map[string]any)
		if arr == nil {
			if raw, ok := obj["terminals"].([]any); ok {
				arr = []map[string]any{}
				for _, x := range raw {
					if m, ok := x.(map[string]any); ok {
						arr = append(arr, m)
					}
				}
			}
		}
	}
	out2 := []HcTerminal{}
	for _, m := range arr {
		out2 = append(out2, HcTerminal{Address: strv(m, "address", "id"), Name: strv(m, "name", "title"), Status: strv(m, "status"), State: strv(m, "state")})
	}
	return out2, nil
}
func (h HcRunner) Find(ctx context.Context, ref string) (HcTerminal, error) {
	list, err := h.List(ctx)
	if err != nil {
		return HcTerminal{}, err
	}
	for _, t := range list {
		if t.Address == ref {
			return t, nil
		}
	}
	for _, t := range list {
		if t.Name == ref {
			return t, nil
		}
	}
	return HcTerminal{}, errors.New("terminal not found")
}
func (h HcRunner) Read(ctx context.Context, terminal string, lines int) (string, error) {
	return h.run(ctx, "read", terminal, "--lines", itoa(lines))
}
func (h HcRunner) Send(ctx context.Context, terminal, prompt string) error {
	_, err := h.run(ctx, "send", terminal, prompt)
	return err
}
func itoa(n int) string {
	if n <= 0 {
		n = 200
	}
	return strings.TrimSpace(jsonNumber(n))
}
func jsonNumber(n int) string { b, _ := json.Marshal(n); return string(b) }

var forceRe = regexp.MustCompile(`(?i)^(!!|!강제|!force|/force|/queue)\s*`)

func IsLiveTerminal(t HcTerminal) bool { return strings.EqualFold(t.State, "live") }
func IsBusyTerminal(t HcTerminal) bool {
	s := strings.ToLower(t.Status)
	return s == "working" || s == "running" || s == "busy"
}

func StripAlreadySentReply(reply, sent string) string {
	r := strings.TrimSpace(reply)
	s := strings.TrimSpace(sent)
	if s == "" {
		return r
	}
	if strings.Contains(r, s) {
		parts := strings.Split(r, s)
		return strings.TrimSpace(parts[len(parts)-1])
	}
	return r
}

func ExtractHcReply(before, after string) string {
	b := strings.TrimSpace(before)
	a := strings.TrimSpace(after)
	if b == "" {
		return a
	}
	if strings.HasPrefix(a, b) {
		return strings.TrimSpace(strings.TrimPrefix(a, b))
	}
	linesA := strings.Split(a, "\n")
	linesB := strings.Split(b, "\n")
	if len(linesA) > len(linesB) {
		return strings.TrimSpace(strings.Join(linesA[len(linesB):], "\n"))
	}
	return a
}

type HerdrAgent struct {
	Hub             *hub.Client
	Runner          HcRunner
	Terminal, Alias string
	ReplyWait       time.Duration
}

func (a *HerdrAgent) Interrupt(reason string) {}
func (a *HerdrAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		t, err := a.Runner.Find(ctx, a.Terminal)
		if err != nil {
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "터미널을 찾지 못했습니다.", m.RoomID, m.ID, false, nil)
			continue
		}
		if IsBusyTerminal(t) && !forceRe.MatchString(strings.TrimSpace(m.Text)) {
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "터미널이 아직 작업 중입니다. 강제로 보내려면 `!!` 또는 `!force`로 시작하세요.", m.RoomID, m.ID, false, nil)
			continue
		}
		text := forceRe.ReplaceAllString(m.Text, "")
		before, _ := a.Runner.Read(ctx, t.Address, 200)
		if err := a.Runner.Send(ctx, t.Address, text); err != nil {
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "터미널 전송에 실패했습니다.", m.RoomID, m.ID, false, nil)
			continue
		}
		wait := a.ReplyWait
		if wait <= 0 {
			wait = 30 * time.Second
		}
		deadline := time.Now().Add(wait)
		reply := ""
		for time.Now().Before(deadline) {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(2 * time.Second):
			}
			after, _ := a.Runner.Read(ctx, t.Address, 300)
			reply = ExtractHcReply(before, after)
			if strings.TrimSpace(reply) != "" {
				break
			}
		}
		if strings.TrimSpace(reply) == "" {
			continue
		}
		_, _ = a.Hub.SendMessage(ctx, m.FromID, reply, m.RoomID, m.ID, false, nil)
	}
	return nil
}
