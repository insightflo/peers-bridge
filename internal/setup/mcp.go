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

func SetupMCP(ctx context.Context, target, broker, auth, peerID, alias string) (map[string]string, error) {
	target = strings.ToLower(strings.TrimSpace(target))
	if target == "" {
		target = "auto"
	}
	valid := map[string]bool{"auto": true, "codex": true, "claude": true, "gemini": true, "agy": true, "pi": true, "opencode": true}
	out := map[string]string{}
	if !valid[target] {
		return out, fmt.Errorf("unsupported MCP target %q", target)
	}
	var errs []string
	do := func(name string, fn func() (string, error)) {
		res, err := fn()
		if err != nil {
			out[name] = "error: " + err.Error()
			errs = append(errs, name+": "+err.Error())
		} else {
			out[name] = strings.TrimSpace(res)
		}
	}
	if target == "auto" || target == "codex" {
		do("codex", func() (string, error) { return ConfigureCodex(ctx, broker, auth, peerID, alias) })
	}
	if target == "auto" || target == "claude" {
		do("claude", func() (string, error) { return ConfigureClaude(ctx, broker, auth, peerID, alias) })
	}
	if target == "auto" || target == "gemini" {
		do("gemini", func() (string, error) { return ConfigureGemini(ctx, broker, auth, peerID, alias) })
	}
	if target == "auto" || target == "agy" {
		do("agy", func() (string, error) { return ConfigureAgy(ctx, broker, auth, peerID, alias) })
	}
	if target == "auto" || target == "pi" {
		out["pi"] = "skipped: pi has no supported HTTP MCP setup in this binary"
	}
	if target == "auto" || target == "opencode" {
		out["opencode"] = "skipped: opencode has no supported HTTP MCP setup in this binary"
	}
	if len(errs) != 0 && target != "auto" {
		return out, fmt.Errorf("MCP setup failed: %s", strings.Join(errs, "; "))
	}
	return out, nil
}
