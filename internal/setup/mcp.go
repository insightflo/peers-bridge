package setup

import (
	"context"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

type MCPOptions struct {
	Target   string
	Broker   string
	Auth     string
	PeerID   string
	Alias    string
	DryRun   bool
	LookPath func(string) (string, error)
}

type MCPEntry struct {
	CLI    string `json:"cli"`
	Status string `json:"status"`
	Action string `json:"action"`
}

type MCPReport struct {
	DryRun  bool              `json:"dry_run,omitempty"`
	Target  string            `json:"target"`
	MCPURL  string            `json:"mcp_url"`
	Entries []MCPEntry        `json:"entries"`
	Results map[string]string `json:"results"`
}

func FormatMCPTable(entries []MCPEntry) string {
	cliWidth := len("CLI")
	statusWidth := len("Status")
	for _, e := range entries {
		if len(e.CLI) > cliWidth {
			cliWidth = len(e.CLI)
		}
		if len(e.Status) > statusWidth {
			statusWidth = len(e.Status)
		}
	}
	if cliWidth < 8 {
		cliWidth = 8
	}
	if statusWidth < 8 {
		statusWidth = 8
	}
	var b strings.Builder
	fmt.Fprintf(&b, "%-*s | %-*s | %s\n", cliWidth, "CLI", statusWidth, "Status", "Action / Manual Fallback")
	fmt.Fprintf(&b, "%s-+-%s-+-%s\n", strings.Repeat("-", cliWidth), strings.Repeat("-", statusWidth), strings.Repeat("-", 40))
	for _, e := range entries {
		fmt.Fprintf(&b, "%-*s | %-*s | %s\n", cliWidth, e.CLI, statusWidth, e.Status, e.Action)
	}
	return b.String()
}

func (r MCPReport) String() string {
	var b strings.Builder
	if r.DryRun {
		b.WriteString("peers setup-mcp (dry-run — no files modified, no external commands executed)\n")
	}
	b.WriteString(FormatMCPTable(r.Entries))
	return b.String()
}

func MCPURL(broker, peerID, alias string) string {
	base := strings.TrimRight(broker, "/") + "/mcp"
	if peerID != "" {
		return base + "?peer=" + url.QueryEscape(peerID)
	}
	return base + "?alias=" + url.QueryEscape(alias)
}

func redactOutput(s, auth string) string { return Redact(s, auth) }

func runCLI(ctx context.Context, auth string, args ...string) (string, error) {
	if len(args) == 0 {
		return "", fmt.Errorf("missing command")
	}
	cctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, args[0], args[1:]...)
	out, err := cmd.CombinedOutput()
	red := redactOutput(string(out), auth)
	if err != nil {
		return red, fmt.Errorf("%s failed: %s", args[0], strings.TrimSpace(red))
	}
	return red, nil
}

// stripTOMLSections removes exactly the named TOML tables and any content up
// to the next table header. It is deliberately line-oriented: this file only
// owns the peers-bridge table it writes and must not rewrite unrelated TOML.
func stripTOMLSections(text string, names ...string) string {
	want := map[string]bool{}
	for _, n := range names {
		want[n] = true
	}
	lines := strings.Split(text, "\n")
	out := make([]string, 0, len(lines))
	skipping := false
	for _, line := range lines {
		trim := strings.TrimSpace(line)
		if strings.HasPrefix(trim, "[") && strings.HasSuffix(trim, "]") {
			name := strings.TrimSpace(strings.TrimSuffix(strings.TrimPrefix(trim, "["), "]"))
			if want[name] {
				skipping = true
				continue
			}
			skipping = false
		}
		if !skipping {
			out = append(out, line)
		}
	}
	return strings.TrimRight(strings.Join(out, "\n"), "\n") + "\n"
}

func codexConfigPath() string {
	if h, err := os.UserHomeDir(); err == nil && h != "" {
		return filepath.Join(h, ".codex", "config.toml")
	}
	return "~/.codex/config.toml"
}

func ConfigureCodex(ctx context.Context, broker, auth, peerID, alias string) (string, error) {
	h, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	dir := filepath.Join(h, ".codex")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	path := filepath.Join(dir, "config.toml")
	b, _ := os.ReadFile(path)
	text := stripTOMLSections(string(b), "mcp_servers.peers-bridge", "mcp_servers.peers-bridge.http_headers")
	url := MCPURL(broker, peerID, alias)
	block := fmt.Sprintf("[mcp_servers.peers-bridge]\nurl = %q\n", url)
	if strings.TrimSpace(auth) != "" {
		tok := strings.TrimSpace(auth)
		if strings.HasPrefix(strings.ToLower(tok), "bearer ") {
			tok = strings.TrimSpace(tok[len("Bearer "):])
		}
		block += fmt.Sprintf("\n[mcp_servers.peers-bridge.http_headers]\nAuthorization = \"Bearer %s\"\n", tok)
	}
	if strings.TrimSpace(text) != "" {
		text = strings.TrimRight(text, "\n") + "\n\n"
	}
	text += block
	if err := os.WriteFile(path, []byte(text), 0600); err != nil {
		return "", err
	}
	_ = os.Chmod(path, 0600)
	return "codex configured", nil
}

func ConfigureClaude(ctx context.Context, broker, auth, peerID, alias string) (string, error) {
	url := MCPURL(broker, peerID, alias)
	_, _ = runCLI(ctx, auth, "claude", "mcp", "remove", "peers-bridge", "-s", "user")
	args := []string{"claude", "mcp", "add", "--scope", "user", "--transport", "http", "peers-bridge", url}
	if strings.TrimSpace(auth) != "" {
		args = append(args, "--header", "Authorization: "+auth)
	}
	return runCLI(ctx, auth, args...)
}

func ConfigureGemini(ctx context.Context, broker, auth, peerID, alias string) (string, error) {
	url := MCPURL(broker, peerID, alias)
	args := []string{"gemini", "mcp", "add", "--scope", "user", "--transport", "http", "peers-bridge", url}
	if strings.TrimSpace(auth) != "" {
		args = append(args, "-H", "Authorization: "+auth)
	}
	return runCLI(ctx, auth, args...)
}

func ConfigureAgy(ctx context.Context, broker, auth, peerID, alias string) (string, error) {
	url := MCPURL(broker, peerID, alias)
	args := []string{"agy", "mcp", "add"}
	if strings.TrimSpace(auth) != "" {
		args = append(args, "--header", "Authorization: "+auth)
	}
	args = append(args, "peers-bridge", url)
	return runCLI(ctx, auth, args...)
}

func plannedCommand(name, mcpURL string, hasAuth bool) string {
	switch name {
	case "claude":
		if hasAuth {
			return fmt.Sprintf("claude mcp add --scope user --transport http peers-bridge %s --header \"Authorization: [REDACTED]\"", mcpURL)
		}
		return fmt.Sprintf("claude mcp add --scope user --transport http peers-bridge %s", mcpURL)
	case "gemini":
		if hasAuth {
			return fmt.Sprintf("gemini mcp add --scope user --transport http peers-bridge %s -H \"Authorization: [REDACTED]\"", mcpURL)
		}
		return fmt.Sprintf("gemini mcp add --scope user --transport http peers-bridge %s", mcpURL)
	case "agy":
		if hasAuth {
			return fmt.Sprintf("agy mcp add --header \"Authorization: [REDACTED]\" peers-bridge %s", mcpURL)
		}
		return fmt.Sprintf("agy mcp add peers-bridge %s", mcpURL)
	default:
		return ""
	}
}

func SetupMCPWithOptions(ctx context.Context, opts MCPOptions) (MCPReport, error) {
	target := strings.ToLower(strings.TrimSpace(opts.Target))
	if target == "" {
		target = "auto"
	}
	valid := map[string]bool{"auto": true, "codex": true, "claude": true, "gemini": true, "agy": true, "pi": true, "opencode": true}
	mcpURL := MCPURL(opts.Broker, opts.PeerID, opts.Alias)
	rep := MCPReport{
		DryRun:  opts.DryRun,
		Target:  target,
		MCPURL:  mcpURL,
		Entries: []MCPEntry{},
		Results: map[string]string{},
	}
	if !valid[target] {
		return rep, fmt.Errorf("unsupported MCP target %q", target)
	}

	lookPath := opts.LookPath
	if lookPath == nil {
		lookPath = exec.LookPath
	}
	hasAuth := strings.TrimSpace(opts.Auth) != ""
	var errs []string

	record := func(cli, status, action string) {
		safeAction := redactOutput(strings.TrimSpace(action), opts.Auth)
		rep.Entries = append(rep.Entries, MCPEntry{
			CLI:    cli,
			Status: status,
			Action: safeAction,
		})
		if status == "ok" {
			rep.Results[cli] = safeAction
		} else {
			rep.Results[cli] = status + ": " + safeAction
		}
	}

	if target == "auto" || target == "codex" {
		cfgPath := codexConfigPath()
		_, lpErr := lookPath("codex")
		switch {
		case lpErr != nil && target == "auto":
			record("codex", "missing", fmt.Sprintf("binary \"codex\" not found in PATH; manual: add [mcp_servers.peers-bridge] url = %q in %s", mcpURL, cfgPath))
		case opts.DryRun:
			record("codex", "dry-run", fmt.Sprintf("would write [mcp_servers.peers-bridge] (%s) to %s", mcpURL, cfgPath))
		default:
			res, err := ConfigureCodex(ctx, opts.Broker, opts.Auth, opts.PeerID, opts.Alias)
			if err != nil {
				record("codex", "error", err.Error())
				errs = append(errs, "codex: "+err.Error())
			} else {
				detail := strings.TrimSpace(res)
				if detail == "" {
					detail = "codex configured"
				}
				record("codex", "ok", fmt.Sprintf("%s (%s)", detail, cfgPath))
			}
		}
	}

	handleCLITarget := func(name string, fn func(context.Context, string, string, string, string) (string, error)) {
		if target != "auto" && target != name {
			return
		}
		planned := plannedCommand(name, mcpURL, hasAuth)
		if _, lpErr := lookPath(name); lpErr != nil {
			record(name, "missing", fmt.Sprintf("binary %q not found in PATH; manual: %s", name, planned))
			if !opts.DryRun && target != "auto" {
				errs = append(errs, fmt.Sprintf("%s: binary %q not found in PATH", name, name))
			}
			return
		}
		if opts.DryRun {
			record(name, "dry-run", "would run: "+planned)
			return
		}
		res, err := fn(ctx, opts.Broker, opts.Auth, opts.PeerID, opts.Alias)
		if err != nil {
			record(name, "error", err.Error())
			errs = append(errs, name+": "+err.Error())
			return
		}
		detail := strings.TrimSpace(res)
		if detail == "" {
			detail = name + " configured"
		}
		record(name, "ok", detail)
	}

	handleCLITarget("claude", ConfigureClaude)
	handleCLITarget("gemini", ConfigureGemini)
	handleCLITarget("agy", ConfigureAgy)

	if target == "auto" || target == "pi" {
		record("pi", "skipped", fmt.Sprintf("manual-only: configure HTTP MCP url %q in ~/.pi/agent/mcp.json", mcpURL))
	}
	if target == "auto" || target == "opencode" {
		record("opencode", "skipped", fmt.Sprintf("manual-only: add peers-bridge HTTP MCP url %q in ~/.config/opencode/opencode.json", mcpURL))
	}

	if len(errs) != 0 && target != "auto" {
		return rep, fmt.Errorf("MCP setup failed: %s", strings.Join(errs, "; "))
	}
	return rep, nil
}

func SetupMCP(ctx context.Context, target, broker, auth, peerID, alias string) (map[string]string, error) {
	rep, err := SetupMCPWithOptions(ctx, MCPOptions{
		Target: target,
		Broker: broker,
		Auth:   auth,
		PeerID: peerID,
		Alias:  alias,
	})
	return rep.Results, err
}
