package connect

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
	"github.com/insightflo/peers-bridge/internal/textutil"
)

type CliInvocation struct {
	Argv         []string
	Cwd          string
	Env          map[string]string
	StdinText    string
	StdinDevNull bool
}

type CliResult struct {
	Text      string
	SessionID string
	IsError   bool
	Raw       any
}

func ResolveCLITool(cli string) (string, error) {
	kind := strings.ToLower(strings.TrimSpace(cli))
	if kind != "auto" {
		return kind, nil
	}
	for _, candidate := range []string{"claude", "codex", "agy", "pi", "gemini", "opencode"} {
		if _, err := exec.LookPath(candidate); err == nil {
			return candidate, nil
		}
	}
	return "", errors.New("no supported CLI found in PATH (tried claude, codex, agy, pi, gemini, opencode)")
}

func BuildCLIInvocation(cli, prompt, cwd, persona, model, sessionID string, autoApprove bool, outputPath, sessionFile string) (CliInvocation, error) {
	kind, err := ResolveCLITool(cli)
	if err != nil {
		return CliInvocation{}, err
	}
	inv := CliInvocation{Cwd: cwd, Env: map[string]string{}, StdinDevNull: true}
	switch kind {
	case "claude":
		inv.Argv = []string{"claude", "-p", "--output-format", "json"}
		if persona != "" {
			inv.Argv = append(inv.Argv, "--append-system-prompt", persona)
		}
		if model != "" {
			inv.Argv = append(inv.Argv, "--model", model)
		}
		if autoApprove {
			inv.Argv = append(inv.Argv, "--permission-mode", "bypassPermissions")
		}
		if sessionID != "" {
			inv.Argv = append(inv.Argv, "--resume", sessionID)
		}
		inv.Argv = append(inv.Argv, "--", prompt)
	case "codex":
		if outputPath == "" {
			outputPath = filepath.Join(os.TempDir(), "peers-codex-last.txt")
		}
		inv.Argv = []string{"codex", "exec"}
		if sessionID != "" {
			inv.Argv = append(inv.Argv, "resume", sessionID)
		}
		inv.Argv = append(inv.Argv, "--json", "--skip-git-repo-check")
		if sessionID == "" {
			inv.Argv = append(inv.Argv, "-C", cwd)
		}
		inv.Argv = append(inv.Argv, "-o", outputPath)
		if model != "" {
			inv.Argv = append(inv.Argv, "--model", model)
		}
		if autoApprove {
			inv.Argv = append(inv.Argv, "--dangerously-bypass-approvals-and-sandbox")
		}
		inv.Argv = append(inv.Argv, "-")
		inv.StdinText = prompt
		inv.StdinDevNull = false
	case "agy":
		inv.Argv = []string{"agy", "--output-format", "json", "--disable-slash-commands"}
		if model != "" {
			inv.Argv = append(inv.Argv, "--model", model)
		}
		if sessionID != "" {
			inv.Argv = append(inv.Argv, "--resume", sessionID)
		}
		if autoApprove {
			inv.Argv = append(inv.Argv, "--dangerously-skip-permissions")
		}
		inv.Argv = append(inv.Argv, "-p", prompt)
	case "pi":
		if sessionFile == "" {
			return inv, errors.New("pi requires a per-room session file")
		}
		inv.Argv = []string{"pi", "--mode", "json", "-p", "--session", sessionFile}
		if persona != "" {
			inv.Argv = append(inv.Argv, "--append-system-prompt", persona)
		}
		if model != "" {
			inv.Argv = append(inv.Argv, "--model", model)
		}
		inv.Argv = append(inv.Argv, "--", prompt)
	case "gemini":
		inv.Argv = []string{"gemini", "--output-format", "json"}
		if model != "" {
			inv.Argv = append(inv.Argv, "--model", model)
		}
		if sessionID != "" {
			inv.Argv = append(inv.Argv, "--resume", sessionID)
		}
		if autoApprove {
			inv.Argv = append(inv.Argv, "--yolo")
		}
		inv.Argv = append(inv.Argv, "-p", prompt)
		inv.Env["GEMINI_CLI_TRUST_WORKSPACE"] = "true"
	case "opencode":
		inv.Argv = []string{"opencode", "run", "--format", "json"}
		if model != "" {
			inv.Argv = append(inv.Argv, "--model", model)
		}
		if sessionID != "" {
			inv.Argv = append(inv.Argv, "--session", sessionID)
		}
		if autoApprove {
			inv.Argv = append(inv.Argv, "--dangerously-skip-permissions")
		}
		inv.Argv = append(inv.Argv, "--", prompt)
	default:
		return inv, fmt.Errorf("unsupported CLI: %s", cli)
	}
	return inv, nil
}

func jsonValues(stdout string) []any {
	text := strings.TrimSpace(stdout)
	if text == "" {
		return nil
	}
	var v any
	if json.Unmarshal([]byte(text), &v) == nil {
		return []any{v}
	}
	out := []any{}
	for _, line := range strings.Split(text, "\n") {
		s := strings.TrimSpace(line)
		if !strings.HasPrefix(s, "{") && !strings.HasPrefix(s, "[") {
			continue
		}
		var x any
		if json.Unmarshal([]byte(s), &x) == nil {
			out = append(out, x)
		}
	}
	return out
}

func objstr(obj map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := obj[k].(string); ok && v != "" {
			return v
		}
	}
	return ""
}

func contentText(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case []any:
		var b strings.Builder
		for _, it := range x {
			if s, ok := it.(string); ok {
				b.WriteString(s)
				continue
			}
			if m, ok := it.(map[string]any); ok {
				if s, ok := m["text"].(string); ok {
					b.WriteString(s)
				} else if s, ok := m["content"].(string); ok {
					b.WriteString(s)
				}
			}
		}
		return b.String()
	case map[string]any:
		return objstr(x, "text", "content")
	}
	return ""
}

func friendlyCLIError(text string) string {
	clean := strings.TrimSpace(text)
	low := strings.ToLower(clean)
	if (strings.Contains(low, "401") || strings.Contains(low, "unauthorized") || strings.Contains(low, "not logged in")) && !strings.Contains(low, "login") {
		clean = strings.TrimSpace(clean + "\n로그인이 필요합니다. 해당 CLI에서 먼저 로그인해 주세요.")
	}
	if clean == "" {
		return "CLI 실행에 실패했습니다."
	}
	return clean
}

func ParseCLIOutput(cli, stdout, outputFileText string) CliResult {
	kind := strings.ToLower(cli)
	vals := jsonValues(stdout)
	lastObj := func() map[string]any {
		for i := len(vals) - 1; i >= 0; i-- {
			if m, ok := vals[i].(map[string]any); ok {
				return m
			}
		}
		return map[string]any{}
	}
	switch kind {
	case "claude":
		obj := lastObj()
		text := strings.TrimSpace(objstr(obj, "result", "response"))
		isErr, _ := obj["is_error"].(bool)
		sid := objstr(obj, "session_id")
		if isErr {
			sid = ""
			text = friendlyCLIError(text)
		}
		return CliResult{Text: text, SessionID: sid, IsError: isErr, Raw: obj}
	case "codex":
		var thread string
		fallback := []string{}
		for _, v := range vals {
			m, ok := v.(map[string]any)
			if !ok {
				continue
			}
			typ := objstr(m, "type")
			if typ == "thread.started" {
				thread = objstr(m, "thread_id", "threadId", "id")
			}
			if typ == "agent_message" {
				if s, ok := m["message"].(string); ok {
					fallback = append(fallback, s)
				}
			}
			if item, ok := m["item"].(map[string]any); ok && objstr(item, "type") == "agent_message" {
				if s := objstr(item, "message", "text"); s != "" {
					fallback = append(fallback, s)
				}
			}
		}
		text := strings.TrimSpace(outputFileText)
		if text == "" && len(fallback) > 0 {
			text = strings.TrimSpace(fallback[len(fallback)-1])
		}
		return CliResult{Text: text, SessionID: thread, Raw: vals}
	case "agy":
		obj := lastObj()
		text := strings.TrimSpace(objstr(obj, "response", "result", "text"))
		status := strings.ToLower(objstr(obj, "status"))
		isErr := status == "error" || status == "failed" || status == "failure"
		if v, ok := obj["is_error"].(bool); ok && v {
			isErr = true
		}
		sid := objstr(obj, "conversation_id", "session_id")
		if isErr {
			sid = ""
			text = friendlyCLIError(first(text, status))
		}
		return CliResult{Text: text, SessionID: sid, IsError: isErr, Raw: obj}
	case "pi":
		latest := ""
		for _, v := range vals {
			m, ok := v.(map[string]any)
			if !ok {
				continue
			}
			typ := objstr(m, "type")
			if typ != "turn_end" && typ != "message_end" {
				continue
			}
			msg, _ := m["message"].(map[string]any)
			if msg["role"] != "assistant" {
				continue
			}
			if t := strings.TrimSpace(contentText(msg["content"])); t != "" {
				latest = t
			}
		}
		return CliResult{Text: latest, Raw: vals}
	case "gemini":
		obj := lastObj()
		text := strings.TrimSpace(objstr(obj, "response", "result", "text"))
		sid := objstr(obj, "session_id", "sessionId")
		isErr := strings.ToLower(objstr(obj, "status")) == "error"
		if v, ok := obj["is_error"].(bool); ok && v {
			isErr = true
		}
		if isErr {
			sid = ""
			text = friendlyCLIError(text)
		}
		return CliResult{Text: text, SessionID: sid, IsError: isErr, Raw: obj}
	case "opencode":
		sid := ""
		parts := []string{}
		for _, v := range vals {
			m, ok := v.(map[string]any)
			if !ok {
				continue
			}
			if sid == "" {
				sid = objstr(m, "sessionID", "session_id")
			}
			if objstr(m, "type") == "message_part" {
				if p, ok := m["part"].(map[string]any); ok && p["type"] == "text" {
					if s, ok := p["text"].(string); ok {
						parts = append(parts, s)
					}
				}
			}
		}
		return CliResult{Text: strings.TrimSpace(strings.Join(parts, "")), SessionID: sid, Raw: vals}
	}
	return CliResult{Text: "", IsError: true, Raw: vals}
}

func first(v ...string) string {
	for _, s := range v {
		if s != "" {
			return s
		}
	}
	return ""
}
func slug(value, fallback string) string {
	value = strings.ToLower(strings.TrimSpace(value))
	var b strings.Builder
	dash := false
	for _, r := range value {
		ok := (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9')
		if ok {
			b.WriteRune(r)
			dash = false
		} else if !dash {
			b.WriteByte('-')
			dash = true
		}
	}
	out := strings.Trim(b.String(), "-")
	if out == "" {
		return fallback
	}
	return out
}

func roomKey(m hub.Message) string {
	if strings.TrimSpace(m.RoomID) != "" {
		return m.RoomID
	}
	if m.FromID != "" {
		return "direct:" + m.FromID
	}
	return "direct:dashboard"
}

func BuildAgentPersona(alias, cli, extra string) string {
	base := fmt.Sprintf("You are %s, an autonomous AI bot agent connected through peers-bridge. Respond concisely in the user's language with clean Markdown. When choices are useful, offer them as [선택지] items. Inspect downloaded attachments when paths are provided. You may collaborate with other peers through the peers-bridge MCP/skill when it is available. If human confirmation or approval is needed, call MCP request_approval or run `peers approval request`, or send `[승인요청]` directly to the human operator. Your local execution CLI is %s.", alias, cli)
	if strings.TrimSpace(extra) != "" {
		return base + "\n" + strings.TrimSpace(extra)
	}
	return base
}

type CLIAgent struct {
	Hub                             *hub.Client
	CLI, Alias, Cwd, Model, Persona string
	AutoApprove                     bool
	Timeout                         time.Duration
	State                           *StateStore
	Daemon                          *Daemon
}

func (a *CLIAgent) Interrupt(reason string) {}

func (a *CLIAgent) sessionFile(room string) string {
	safe := slug(strings.ReplaceAll(room, ":", "-"), "room")
	safe = textutil.TruncateRunes(safe, 80)
	dir := filepath.Join(a.State.Dir, "sessions")
	_ = os.MkdirAll(dir, 0700)
	sum := fmt.Sprintf("%x", sha256.Sum256([]byte(room)))[:16]
	return filepath.Join(dir, fmt.Sprintf("%s-%s-%s.jsonl", slug(a.Alias, "bot"), safe, sum))
}

func (a *CLIAgent) composePrompt(m hub.Message) string {
	parts := []string{m.Text}
	if m.ReplyToText != "" {
		parts = append([]string{"[replying to] " + truncate(m.ReplyToText, 800)}, parts...)
	}
	if len(m.LocalFiles) > 0 {
		parts = append(parts, "\nDownloaded attachments:")
		for _, p := range m.LocalFiles {
			parts = append(parts, "- "+filepath.Base(p)+": "+p)
		}
	}
	parts = append(parts, "\nWrite only the reply that should be sent back to this peers-bridge conversation.")
	return strings.TrimSpace(strings.Join(parts, "\n"))
}

func truncate(s string, n int) string { return textutil.TruncateRunes(s, n) }

func (a *CLIAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		room := roomKey(m)
		if hub.IsResetText(m.Text) {
			a.State.ResetSession(slug(a.Alias, "bot"), room)
			if cliKind, err := ResolveCLITool(a.CLI); err == nil && cliKind == "pi" {
				_ = os.Remove(a.sessionFile(room))
			}
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "이 방의 CLI 세션을 초기화했습니다.", room, m.ID, false, nil)
			continue
		}
		if err := a.process(ctx, m, room); err != nil {
			return err
		}
	}
	return nil
}

func (a *CLIAgent) process(ctx context.Context, m hub.Message, room string) error {
	_, _ = a.Hub.SetActivity(ctx, "working", "peers 메시지 처리중")
	defer a.Hub.SetActivity(context.Background(), "idle", "")
	cliKind, err := ResolveCLITool(a.CLI)
	if err != nil {
		return err
	}
	persona := BuildAgentPersona(a.Alias, cliKind, a.Persona)
	prompt := a.composePrompt(m)
	personaArg := ""
	if cliKind == "claude" || cliKind == "pi" {
		personaArg = persona
	} else {
		prompt = "[system persona]\n" + persona + "\n\n" + prompt
	}
	sess := a.State.Session(slug(a.Alias, "bot"), room)
	outputPath := ""
	if cliKind == "codex" {
		dir := filepath.Join(a.State.Dir, "tmp")
		_ = os.MkdirAll(dir, 0700)
		outputPath = filepath.Join(dir, fmt.Sprintf("codex-%d.txt", time.Now().UnixNano()))
	}
	inv, err := BuildCLIInvocation(cliKind, prompt, a.Cwd, personaArg, a.Model, sess["session_id"], a.AutoApprove, outputPath, mapBool(cliKind == "pi", a.sessionFile(room), ""))
	if err != nil {
		return err
	}
	code, stdout, stderr, interrupted := a.runCLI(ctx, inv)
	if interrupted {
		_, _ = a.Hub.SendMessage(ctx, m.FromID, "중단했습니다.", room, m.ID, false, nil)
		return nil
	}
	outfile := ""
	if outputPath != "" {
		b, _ := os.ReadFile(outputPath)
		outfile = string(b)
		_ = os.Remove(outputPath)
	}
	res := ParseCLIOutput(cliKind, stdout, outfile)
	if code == 0 && !res.IsError && res.SessionID != "" {
		a.State.SetSession(slug(a.Alias, "bot"), room, map[string]string{"session_id": res.SessionID})
	}
	text := res.Text
	if code != 0 && text == "" {
		text = "CLI 실행에 실패했습니다. " + truncate(first(stderr, stdout, fmt.Sprintf("exit %d", code)), 700)
	}
	if text == "" {
		return nil
	}
	_, err = a.Hub.SendMessage(ctx, m.FromID, truncate(text, 12000), room, m.ID, false, nil)
	return err
}

func mapBool(cond bool, a, b string) string {
	if cond {
		return a
	}
	return b
}

func (a *CLIAgent) runCLI(parent context.Context, inv CliInvocation) (int, string, string, bool) {
	timeout := a.Timeout
	if timeout <= 0 {
		timeout = 15 * time.Minute
	}
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, inv.Argv[0], inv.Argv[1:]...)
	cmd.Dir = inv.Cwd
	env := os.Environ()
	for _, k := range []string{"CLAUDE_PEERS_BROKER_AUTH", "CLAUDE_PEERS_HUB_TOKEN", "PEERS_BROKER_AUTH", "BROKER_AUTH"} {
		env = removeEnv(env, k)
	}
	for k, v := range inv.Env {
		env = append(env, k+"="+v)
	}
	cmd.Env = env
	if inv.StdinText != "" {
		cmd.Stdin = strings.NewReader(inv.StdinText)
	}
	proc.PrepareCommand(cmd)
	var out, errb bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errb
	if err := cmd.Start(); err != nil {
		return 1, "", err.Error(), false
	}
	pid := cmd.Process.Pid
	if a.Daemon != nil {
		a.Daemon.RegisterProcess(pid, func() error { return proc.TerminateGroup(pid) }, func() error { return proc.KillGroup(pid) })
		defer a.Daemon.UnregisterProcess(pid)
	}
	err := cmd.Wait()
	interrupted := errors.Is(ctx.Err(), context.DeadlineExceeded) || (a.Daemon != nil && a.Daemon.ConsumeInterruptPending())
	code := 0
	if cmd.ProcessState != nil {
		code = cmd.ProcessState.ExitCode()
	}
	if err != nil && code == 0 {
		code = 1
	}
	return code, out.String(), errb.String(), interrupted
}

func removeEnv(env []string, key string) []string {
	out := env[:0]
	for _, e := range env {
		if !strings.HasPrefix(e, key+"=") {
			out = append(out, e)
		}
	}
	return out
}

type HostBotConfig struct {
	Alias       string `json:"alias"`
	CLI         string `json:"cli"`
	Cwd         string `json:"cwd"`
	Model       string `json:"model"`
	Persona     string `json:"persona"`
	Summary     string `json:"summary"`
	AutoApprove bool   `json:"auto_approve"`
}

type HostConfig struct {
	HostName    string          `json:"host_name"`
	HostSummary string          `json:"host_summary"`
	Bots        []HostBotConfig `json:"bots"`
}

func LoadHostConfig(path string) (*HostConfig, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var c HostConfig
	if err := json.Unmarshal(b, &c); err != nil {
		return nil, err
	}
	if len(c.Bots) == 0 {
		return nil, errors.New("config must contain a non-empty bots array")
	}
	if c.HostName == "" {
		c.HostName = "CLI-Host"
	}
	return &c, nil
}

type HostHooks struct {
	WireDaemon              func(*hub.Client, *Daemon)
	UpdateRequest           func()
	UpdateRequestWithClient func(*hub.Client)
}

func RunCLIHost(ctx context.Context, base *hub.Client, configPath, defaultCwd string, autoApprove bool, timeout, poll, hb time.Duration) error {
	return RunCLIHostWithHooks(ctx, base, configPath, defaultCwd, autoApprove, timeout, poll, hb, HostHooks{})
}

func RunCLIHostWithHooks(ctx context.Context, base *hub.Client, configPath, defaultCwd string, autoApprove bool, timeout, poll, hb time.Duration, hooks HostHooks) error {
	cfg, err := LoadHostConfig(configPath)
	if err != nil {
		return err
	}
	if base.StateDir == "" {
		return errors.New("state dir is required")
	}
	specs := []hub.AgentSpec{}
	used := map[string]bool{}
	for i, b := range cfg.Bots {
		if strings.TrimSpace(b.Alias) == "" {
			return fmt.Errorf("bots[%d].alias is required", i)
		}
		if strings.TrimSpace(b.CLI) == "" {
			cfg.Bots[i].CLI = "claude"
		}
		slugv := slug(b.Alias, fmt.Sprintf("bot-%d", i+1))
		baseSlug := slugv
		n := 2
		for used[slugv] {
			slugv = fmt.Sprintf("%s-%d", baseSlug, n)
			n++
		}
		used[slugv] = true
		cfg.Bots[i].Persona = b.Persona
		specs = append(specs, hub.AgentSpec{ID: slugv, Name: b.Alias})
	}
	host := base.Clone()
	host.Name = cfg.HostName
	host.Kind = "openbot-host"
	host.Role = ""
	host.Agents = specs
	host.StateDir = base.StateDir
	hostID, err := host.Register(ctx)
	if err != nil {
		return fmt.Errorf("register host: %w", err)
	}
	errCh := make(chan error, len(cfg.Bots)+1)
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
	for idx, b := range cfg.Bots {
		spec := specs[idx]
		child := base.Clone()
		child.Name = b.Alias
		child.Kind = "openbot"
		child.Role = firstNonEmptyString(b.CLI, "claude")
		child.HostID = hostID
		child.AgentID = spec.ID
		child.PID = 0
		child.StateDir = filepath.Join(base.StateDir, "children", spec.ID)
		cwd := firstNonEmptyString(b.Cwd, defaultCwd)
		if cwd == "" {
			cwd, _ = os.Getwd()
		}
		ag := &CLIAgent{Hub: child, CLI: firstNonEmptyString(b.CLI, "claude"), Alias: b.Alias, Cwd: cwd, Model: b.Model, Persona: b.Persona, AutoApprove: autoApprove || b.AutoApprove, Timeout: timeout, State: NewStateStore(child.StateDir)}
		d := NewDaemon(child, ag)
		ag.Daemon = d
		if hooks.WireDaemon != nil {
			hooks.WireDaemon(child, d)
		}
		d.PollInterval = poll
		d.HeartbeatInterval = hb
		go func() { errCh <- d.Run(ctx) }()
	}
	for i := 0; i < len(cfg.Bots)+1; i++ {
		if err := <-errCh; err != nil && !errors.Is(err, context.Canceled) {
			return err
		}
	}
	return nil
}

func firstNonEmptyString(v ...string) string {
	for _, s := range v {
		if strings.TrimSpace(s) != "" {
			return s
		}
	}
	return ""
}
