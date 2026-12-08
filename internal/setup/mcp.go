package setup

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

func MCPURL(broker, peerID, alias string) string {
	base := strings.TrimRight(broker, "/") + "/mcp"
	if peerID != "" {
		return base + "?peer=" + peerID
	}
	return base + "?alias=" + alias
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
	text := string(b)
	start := strings.Index(text, "[mcp_servers.peers-bridge]")
	if start >= 0 {
		end := strings.Index(text[start+1:], "\n[")
		if end < 0 {
			text = text[:start]
		} else {
			text = text[:start] + text[start+1+end:]
		}
		text = strings.TrimRight(text, "\n") + "\n"
	}
	url := MCPURL(broker, peerID, alias)
	block := fmt.Sprintf("[mcp_servers.peers-bridge]\nurl = %q\n", url)
	if strings.TrimSpace(auth) != "" {
		tok := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(auth), "Bearer "))
		block += fmt.Sprintf("headers = { Authorization = \"Bearer %s\" }\n", tok)
	}
	text += "\n" + block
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
	out := map[string]string{}
	do := func(name string, fn func() (string, error)) {
		res, err := fn()
		if err != nil {
			out[name] = "error: " + err.Error()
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
	return out, nil
}
