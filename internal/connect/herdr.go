package connect

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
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

type HcRunnerInterface interface {
	Find(context.Context, string) (HcTerminal, error)
	Read(context.Context, string, int) (string, error)
	Send(context.Context, string, string) error
}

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

func normalizeReplyWhitespace(s string) string { return strings.Join(strings.Fields(s), " ") }

// StripAlreadySentReply removes reply text that is only a repeat of a reply
// already sent to peers. It accepts several recent replies; the variadic form
// keeps the old one-string call sites source-compatible. Matching is tolerant
// to terminal whitespace reflow and to the beginning of an earlier reply having
// scrolled out of the visible terminal buffer.
func StripAlreadySentReply(reply string, recentSent ...string) string {
	r := strings.TrimSpace(reply)
	if r == "" {
		return ""
	}
	for _, sent := range recentSent {
		r = stripOneAlreadySent(r, strings.TrimSpace(sent))
		if r == "" {
			return ""
		}
	}
	return strings.TrimSpace(r)
}

type replyWordSpan struct {
	text       string
	start, end int
}

func replyWordSpans(s string) []replyWordSpan {
	out := []replyWordSpan{}
	start := -1
	for i, r := range s {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			if start >= 0 {
				out = append(out, replyWordSpan{text: s[start:i], start: start, end: i})
				start = -1
			}
			continue
		}
		if start < 0 {
			start = i
		}
	}
	if start >= 0 {
		out = append(out, replyWordSpan{text: s[start:], start: start, end: len(s)})
	}
	return out
}

func sameWordSlice(a, b []replyWordSpan, ai, bi, n int) bool {
	if ai+n > len(a) || bi+n > len(b) {
		return false
	}
	for j := 0; j < n; j++ {
		if a[ai+j].text != b[bi+j].text {
			return false
		}
	}
	return true
}

func cutAfterWord(s string, spans []replyWordSpan, idx int) string {
	if idx < 0 || idx >= len(spans) {
		return ""
	}
	return strings.TrimSpace(s[spans[idx].end:])
}

func stripWordSequence(reply string, rws, sws []replyWordSpan, sentWords int, sentStart int) string {
	if sentWords <= 0 || sentStart+sentWords > len(sws) || len(rws) < sentWords {
		return reply
	}
	// Prefer the last occurrence: terminal output can quote or echo the same
	// text earlier, while the already-sent prefix is the latest full block.
	for i := len(rws) - sentWords; i >= 0; i-- {
		if sameWordSlice(rws, sws, i, sentStart, sentWords) {
			return cutAfterWord(reply, rws, i+sentWords-1)
		}
	}
	return reply
}

func stripOneAlreadySent(reply, sent string) string {
	r := strings.TrimSpace(reply)
	if sent == "" || r == "" {
		return r
	}
	if r == sent {
		return ""
	}
	if idx := strings.LastIndex(r, sent); idx >= 0 {
		return strings.TrimSpace(r[idx+len(sent):])
	}
	rws, sws := replyWordSpans(r), replyWordSpans(sent)
	if len(rws) == 0 || len(sws) == 0 {
		return r
	}
	if len(rws) == len(sws) && sameWordSlice(rws, sws, 0, 0, len(sws)) {
		return ""
	}
	if out := stripWordSequence(r, rws, sws, len(sws), 0); out != r {
		return out
	}
	// If the terminal buffer scrolled, only the tail of the previously sent
	// reply remains visible. Try long-to-short trailing word anchors, mirroring
	// the Python bridge's 160/100/60/36-character anchor behavior without
	// depending on byte offsets.
	for _, n := range []int{12, 8, 5, 3} {
		if len(sws) < n {
			continue
		}
		if out := stripWordSequence(r, rws, sws, n, len(sws)-n); out != r {
			return out
		}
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
	Runner          HcRunnerInterface
	Terminal, Alias string
	ReplyWait       time.Duration
	mu              sync.Mutex
	recentReplies   []string
}

func (a *HerdrAgent) Interrupt(reason string) {}

func (a *HerdrAgent) recentReplySnapshot() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.recentReplies...)
}

func (a *HerdrAgent) rememberReply(reply string) {
	a.mu.Lock()
	a.recentReplies = append(a.recentReplies, reply)
	if len(a.recentReplies) > 8 {
		a.recentReplies = append([]string(nil), a.recentReplies[len(a.recentReplies)-8:]...)
	}
	a.mu.Unlock()
}

func (a *HerdrAgent) waitForReply(ctx context.Context, terminal, before string) (string, error) {
	wait := a.ReplyWait
	if wait <= 0 {
		wait = 30 * time.Second
	}
	deadline := time.Now().Add(wait)
	last := ""
	stableReads := 0
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(500 * time.Millisecond):
		}
		term, termErr := a.Runner.Find(ctx, terminal)
		busy := termErr == nil && IsBusyTerminal(term)
		after, readErr := a.Runner.Read(ctx, terminal, 300)
		if readErr != nil {
			continue
		}
		raw := ExtractHcReply(before, after)
		reply := StripAlreadySentReply(raw, a.recentReplySnapshot()...)
		if reply == "" || busy {
			stableReads = 0
			last = reply
			continue
		}
		if reply == last {
			stableReads++
		} else {
			stableReads = 0
			last = reply
		}
		// Require the same idle output on two consecutive reads so a partial
		// streaming answer is not returned as final.
		if stableReads >= 1 {
			return reply, nil
		}
	}
	return "", nil
}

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
		reply, err := a.waitForReply(ctx, t.Address, before)
		if err != nil {
			return err
		}
		reply = StripAlreadySentReply(reply, a.recentReplySnapshot()...)
		if strings.TrimSpace(reply) == "" {
			continue
		}
		if _, err := a.Hub.SendMessage(ctx, m.FromID, reply, m.RoomID, m.ID, false, nil); err != nil {
			return err
		}
		a.rememberReply(reply)
	}
	return nil
}

type HerdrHostSessionConfig struct {
	Alias    string `json:"alias"`
	Terminal string `json:"terminal"`
	Summary  string `json:"summary"`
}

type HerdrHostConfig struct {
	HostName    string                   `json:"host_name"`
	HostSummary string                   `json:"host_summary"`
	Sessions    []HerdrHostSessionConfig `json:"sessions"`
}

func parseHerdrSessionEntry(raw json.RawMessage, idx int) (HerdrHostSessionConfig, error) {
	var asString string
	if json.Unmarshal(raw, &asString) == nil {
		asString = strings.TrimSpace(asString)
		if asString == "" {
			return HerdrHostSessionConfig{}, fmt.Errorf("sessions[%d] is empty", idx)
		}
		return HerdrHostSessionConfig{Alias: asString, Terminal: asString}, nil
	}
	var obj HerdrHostSessionConfig
	if err := json.Unmarshal(raw, &obj); err != nil {
		return HerdrHostSessionConfig{}, fmt.Errorf("sessions[%d]: %w", idx, err)
	}
	if obj.Alias == "" {
		obj.Alias = obj.Terminal
	}
	if obj.Terminal == "" {
		obj.Terminal = obj.Alias
	}
	if obj.Alias == "" || obj.Terminal == "" {
		return HerdrHostSessionConfig{}, fmt.Errorf("sessions[%d] requires alias/terminal", idx)
	}
	return obj, nil
}

func LoadHerdrHostConfig(path string) (*HerdrHostConfig, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var wire struct {
		HostName    string            `json:"host_name"`
		HostSummary string            `json:"host_summary"`
		Sessions    []json.RawMessage `json:"sessions"`
		Agents      []json.RawMessage `json:"agents"`
	}
	if err := json.Unmarshal(b, &wire); err != nil {
		var arr []json.RawMessage
		if err2 := json.Unmarshal(b, &arr); err2 != nil {
			return nil, err
		}
		wire.Sessions = arr
	}
	if len(wire.Sessions) == 0 {
		wire.Sessions = wire.Agents
	}
	cfg := &HerdrHostConfig{HostName: wire.HostName, HostSummary: wire.HostSummary}
	for i, raw := range wire.Sessions {
		sess, err := parseHerdrSessionEntry(raw, i)
		if err != nil {
			return nil, err
		}
		cfg.Sessions = append(cfg.Sessions, sess)
	}
	if len(cfg.Sessions) == 0 {
		return nil, errors.New("herdr config must contain a non-empty sessions array")
	}
	if cfg.HostName == "" {
		cfg.HostName = "Herdr-Host"
	}
	return cfg, nil
}

func RunHerdrHost(ctx context.Context, base *hub.Client, cfg *HerdrHostConfig, runner HcRunnerInterface, replyWait, poll, hb time.Duration, hooks HostHooks) error {
	if cfg == nil || len(cfg.Sessions) == 0 {
		return errors.New("herdr host config is empty")
	}
	if base.StateDir == "" {
		return errors.New("state dir is required")
	}
	specs := []hub.AgentSpec{}
	for i, sess := range cfg.Sessions {
		specs = append(specs, hub.AgentSpec{ID: slug(sess.Terminal, fmt.Sprintf("terminal-%d", i+1)), Name: sess.Alias})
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
		return fmt.Errorf("register herdr host: %w", err)
	}
	errCh := make(chan error, len(cfg.Sessions)+1)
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
	for idx, sess := range cfg.Sessions {
		spec := specs[idx]
		child := base.Clone()
		child.Name = sess.Alias
		child.Kind = "openbot"
		child.Role = "herdr"
		child.HostID = hostID
		child.AgentID = spec.ID
		child.PID = 0
		child.Summary = sess.Summary
		child.StateDir = filepath.Join(base.StateDir, "children", spec.ID)
		ag := &HerdrAgent{Hub: child, Runner: runner, Terminal: sess.Terminal, Alias: sess.Alias, ReplyWait: replyWait}
		d := NewDaemon(child, ag)
		if hooks.WireDaemon != nil {
			hooks.WireDaemon(child, d)
		}
		d.PollInterval = poll
		d.HeartbeatInterval = hb
		go func() { errCh <- d.Run(ctx) }()
	}
	for i := 0; i < len(cfg.Sessions)+1; i++ {
		if err := <-errCh; err != nil && !errors.Is(err, context.Canceled) {
			return err
		}
	}
	return nil
}
