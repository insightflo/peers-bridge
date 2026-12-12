package connect

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
	"github.com/insightflo/peers-bridge/internal/textutil"
	"github.com/insightflo/peers-bridge/internal/version"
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

var SupportedCLITools = []string{"claude", "codex", "agy", "pi", "gemini", "opencode", "grok"}

const maxCLIBotCwdLength = 512

// cliActivityInterval throttles live headless CLI progress updates so the hub
// is not flooded while a subprocess streams NDJSON events.
const cliActivityInterval = 2 * time.Second

// maxCLIStreamToken bounds a single streamed stdout token (NDJSON line).
const maxCLIStreamToken = 2 << 20

type InstalledCLICapability struct {
	CLI        string `json:"cli"`
	Installed  bool   `json:"installed"`
	Version    string `json:"version"`
	DefaultCwd string `json:"default_cwd"`
}

type ManagedCLIBotState struct {
	AgentID     string `json:"agent_id"`
	Alias       string `json:"alias"`
	CLI         string `json:"cli"`
	Cwd         string `json:"cwd"`
	AutoApprove bool   `json:"auto_approve"`
	Enabled     bool   `json:"enabled"`
	Status      string `json:"status"`
}

type HostCapabilities struct {
	InstalledCLIs []InstalledCLICapability `json:"installed_clis"`
	ManagedBots   []ManagedCLIBotState     `json:"managed_bots"`
}

type DesiredCLIBot struct {
	AgentID     string `json:"agent_id"`
	Alias       string `json:"alias"`
	CLI         string `json:"cli"`
	Cwd         string `json:"cwd"`
	AutoApprove bool   `json:"auto_approve"`
	Enabled     bool   `json:"enabled"`
}

type ReconcileCallbacks struct {
	Start  func(bot DesiredCLIBot) error
	Stop   func(agentID string, current ManagedCLIBotState) error
	Update func(current ManagedCLIBotState, next DesiredCLIBot) error
}

type ReconcileResult struct {
	Started   []DesiredCLIBot
	Stopped   []string
	Updated   []DesiredCLIBot
	Unchanged []string
	Rejected  []string
}

var (
	cliVersionCacheMu sync.Mutex
	cliVersionCache   = map[string]string{}
)

func IsAllowedCLITool(cli string) bool {
	kind := strings.ToLower(strings.TrimSpace(cli))
	for _, candidate := range SupportedCLITools {
		if kind == candidate {
			return true
		}
	}
	return false
}

func ValidateCLIBotCwd(raw string) (string, error) {
	if strings.ContainsRune(raw, 0) {
		return "", errors.New("cwd must not contain NUL bytes")
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	if len(trimmed) > maxCLIBotCwdLength {
		return "", fmt.Errorf("cwd must be at most %d characters", maxCLIBotCwdLength)
	}
	for _, r := range trimmed {
		if r < 0x20 || r == 0x7f || strings.ContainsRune(";&|`$<>(){}[]*?'\"!\\", r) {
			return "", errors.New("cwd contains disallowed characters")
		}
	}
	for _, seg := range strings.Split(trimmed, "/") {
		if seg == ".." {
			return "", errors.New("cwd must not contain parent directory traversal segments")
		}
	}
	var normalized string
	if trimmed == "~" {
		normalized = "~"
	} else if strings.HasPrefix(trimmed, "~/") {
		rest := path.Clean(trimmed[2:])
		if rest == ".." || strings.HasPrefix(rest, "../") {
			return "", errors.New("cwd must not contain parent directory traversal segments")
		}
		if rest == "." {
			normalized = "~"
		} else {
			normalized = "~/" + strings.TrimRight(rest, "/")
		}
	} else {
		normalized = path.Clean(trimmed)
		for _, seg := range strings.Split(normalized, "/") {
			if seg == ".." {
				return "", errors.New("cwd must not contain parent directory traversal segments")
			}
		}
		if len(normalized) > 1 {
			normalized = strings.TrimRight(normalized, "/")
		}
	}
	if len(normalized) > maxCLIBotCwdLength {
		return "", fmt.Errorf("cwd must be at most %d characters", maxCLIBotCwdLength)
	}
	return normalized, nil
}

func probeCLIVersion(binary, resolvedPath string) string {
	cacheKey := binary + "\x00" + resolvedPath
	cliVersionCacheMu.Lock()
	if v, ok := cliVersionCache[cacheKey]; ok {
		cliVersionCacheMu.Unlock()
		return v
	}
	cliVersionCacheMu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, binary, "--version").CombinedOutput()
	ver := "installed"
	if err == nil || len(out) > 0 {
		for _, line := range strings.Split(string(out), "\n") {
			clean := strings.TrimSpace(line)
			if clean != "" {
				ver = textutil.TruncateRunes(clean, 120)
				break
			}
		}
	}
	cliVersionCacheMu.Lock()
	cliVersionCache[cacheKey] = ver
	cliVersionCacheMu.Unlock()
	return ver
}

func CollectInstalledCLIs(defaultCwd ...string) []InstalledCLICapability {
	cwd := ""
	if len(defaultCwd) > 0 {
		cwd = strings.TrimSpace(defaultCwd[0])
	}
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	out := make([]InstalledCLICapability, len(SupportedCLITools))
	var wg sync.WaitGroup
	for i, candidate := range SupportedCLITools {
		i, candidate := i, candidate
		resolved, err := exec.LookPath(candidate)
		if err != nil || resolved == "" {
			out[i] = InstalledCLICapability{
				CLI:        candidate,
				Installed:  false,
				Version:    "",
				DefaultCwd: cwd,
			}
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			out[i] = InstalledCLICapability{
				CLI:        candidate,
				Installed:  true,
				Version:    probeCLIVersion(candidate, resolved),
				DefaultCwd: cwd,
			}
		}()
	}
	wg.Wait()
	return out
}

func collectInstalledCLIsFast(defaultCwd string) []InstalledCLICapability {
	cwd := strings.TrimSpace(defaultCwd)
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	out := make([]InstalledCLICapability, 0, len(SupportedCLITools))
	for _, candidate := range SupportedCLITools {
		resolved, err := exec.LookPath(candidate)
		if err != nil || resolved == "" {
			out = append(out, InstalledCLICapability{
				CLI:        candidate,
				Installed:  false,
				Version:    "",
				DefaultCwd: cwd,
			})
			continue
		}
		cacheKey := candidate + "\x00" + resolved
		cliVersionCacheMu.Lock()
		ver := cliVersionCache[cacheKey]
		cliVersionCacheMu.Unlock()
		if ver == "" {
			ver = "installed"
		}
		out = append(out, InstalledCLICapability{
			CLI:        candidate,
			Installed:  true,
			Version:    ver,
			DefaultCwd: cwd,
		})
	}
	return out
}

func BuildHostCapabilities(managed []ManagedCLIBotState, defaultCwd string) HostCapabilities {
	bots := managed
	if bots == nil {
		bots = []ManagedCLIBotState{}
	}
	return HostCapabilities{
		InstalledCLIs: CollectInstalledCLIs(defaultCwd),
		ManagedBots:   bots,
	}
}

func buildHostCapabilitiesFast(managed []ManagedCLIBotState, defaultCwd string) HostCapabilities {
	bots := managed
	if bots == nil {
		bots = []ManagedCLIBotState{}
	}
	return HostCapabilities{
		InstalledCLIs: collectInstalledCLIsFast(defaultCwd),
		ManagedBots:   bots,
	}
}

func ReconcileDesiredBots(desired []DesiredCLIBot, current map[string]ManagedCLIBotState, defaultCwd string, cb ReconcileCallbacks) (ReconcileResult, error) {
	res := ReconcileResult{}
	fallbackCwd := strings.TrimSpace(defaultCwd)
	if fallbackCwd == "" {
		fallbackCwd, _ = os.Getwd()
	}
	desiredByID := make(map[string]DesiredCLIBot, len(desired))
	order := make([]string, 0, len(desired))
	for idx, raw := range desired {
		alias := strings.TrimSpace(raw.Alias)
		cliKind := strings.ToLower(strings.TrimSpace(raw.CLI))
		if alias == "" || !IsAllowedCLITool(cliKind) {
			res.Rejected = append(res.Rejected, first(strings.TrimSpace(raw.AgentID), alias, fmt.Sprintf("bot-%d", idx+1)))
			continue
		}
		normCwd, err := ValidateCLIBotCwd(raw.Cwd)
		if err != nil {
			res.Rejected = append(res.Rejected, first(strings.TrimSpace(raw.AgentID), alias))
			continue
		}
		if normCwd == "" {
			normCwd = fallbackCwd
		}
		agentID := strings.ToLower(strings.TrimSpace(raw.AgentID))
		if agentID == "" {
			agentID = slug(alias, fmt.Sprintf("bot-%d", idx+1))
		}
		if _, seen := desiredByID[agentID]; !seen {
			order = append(order, agentID)
		}
		desiredByID[agentID] = DesiredCLIBot{
			AgentID:     agentID,
			Alias:       alias,
			CLI:         cliKind,
			Cwd:         normCwd,
			AutoApprove: raw.AutoApprove,
			Enabled:     raw.Enabled,
		}
	}

	var firstErr error
	recordErr := func(err error) {
		if err != nil && firstErr == nil {
			firstErr = err
		}
	}

	for _, agentID := range order {
		spec := desiredByID[agentID]
		existing, exists := current[agentID]
		running := exists && existing.Enabled
		if !spec.Enabled {
			if running {
				if cb.Stop != nil {
					recordErr(cb.Stop(agentID, existing))
				}
				res.Stopped = append(res.Stopped, agentID)
			} else {
				res.Unchanged = append(res.Unchanged, agentID)
			}
			continue
		}
		if !running {
			if cb.Start != nil {
				recordErr(cb.Start(spec))
			}
			res.Started = append(res.Started, spec)
			continue
		}
		existingCwd := firstNonEmptyString(existing.Cwd, fallbackCwd)
		changed := existing.Alias != spec.Alias ||
			strings.ToLower(strings.TrimSpace(existing.CLI)) != spec.CLI ||
			existingCwd != spec.Cwd ||
			existing.AutoApprove != spec.AutoApprove
		if changed {
			if cb.Update != nil {
				recordErr(cb.Update(existing, spec))
			} else {
				if cb.Stop != nil {
					recordErr(cb.Stop(agentID, existing))
				}
				if cb.Start != nil {
					recordErr(cb.Start(spec))
				}
			}
			res.Updated = append(res.Updated, spec)
		} else {
			res.Unchanged = append(res.Unchanged, agentID)
		}
	}

	for agentID, existing := range current {
		if _, wanted := desiredByID[agentID]; wanted {
			continue
		}
		if existing.Enabled {
			if cb.Stop != nil {
				recordErr(cb.Stop(agentID, existing))
			}
			res.Stopped = append(res.Stopped, agentID)
		}
	}
	return res, firstErr
}

func ResolveCLITool(cli string) (string, error) {
	kind := strings.ToLower(strings.TrimSpace(cli))
	if kind != "auto" {
		return kind, nil
	}
	for _, candidate := range SupportedCLITools {
		if _, err := exec.LookPath(candidate); err == nil {
			return candidate, nil
		}
	}
	return "", errors.New("no supported CLI found in PATH (tried claude, codex, agy, pi, gemini, opencode, grok)")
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
	case "grok":
		inv.Argv = []string{"grok"}
		if model != "" {
			inv.Argv = append(inv.Argv, "--model", model)
		}
		if sessionID != "" {
			inv.Argv = append(inv.Argv, "--session", sessionID)
		}
		inv.Argv = append(inv.Argv, "-p", prompt)
	case "custom":
		return inv, errors.New("custom headless CLI requires a command template (--headless-cmd)")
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

// ParseCommandArgv splits a headless CLI command template into an argv slice
// with quote-aware tokenization. It never invokes a shell: characters such as
// ';', '|', '$', '`', '>' and '*' are passed through to the child process
// verbatim instead of being interpreted.
func ParseCommandArgv(raw string) ([]string, error) {
	template := strings.TrimSpace(raw)
	if template == "" {
		return nil, errors.New("headless CLI command template is empty")
	}
	args := make([]string, 0, 8)
	var cur strings.Builder
	inSingle, inDouble, escaped, hasToken := false, false, false, false
	flush := func() {
		if hasToken {
			args = append(args, cur.String())
			cur.Reset()
			hasToken = false
		}
	}
	for _, r := range template {
		if escaped {
			cur.WriteRune(r)
			hasToken = true
			escaped = false
			continue
		}
		switch {
		case r == '\\' && !inSingle:
			escaped = true
		case r == '\'' && !inDouble:
			inSingle = !inSingle
			hasToken = true
		case r == '"' && !inSingle:
			inDouble = !inDouble
			hasToken = true
		case (r == ' ' || r == '\t' || r == '\n' || r == '\r') && !inSingle && !inDouble:
			flush()
		default:
			cur.WriteRune(r)
			hasToken = true
		}
	}
	if escaped {
		return nil, errors.New("headless CLI command template ends with a dangling escape")
	}
	if inSingle || inDouble {
		return nil, errors.New("headless CLI command template has an unterminated quote")
	}
	flush()
	if len(args) == 0 {
		return nil, errors.New("headless CLI command template is empty")
	}
	return args, nil
}

// BuildCustomCLIInvocation builds a safe argv invocation for an arbitrary
// headless CLI command template. Every {prompt} placeholder (as a whole token
// or embedded in one) is replaced with the prompt; when no placeholder is
// present the prompt is appended as the trailing argument.
func BuildCustomCLIInvocation(template, prompt, cwd string) (CliInvocation, error) {
	argv, err := ParseCommandArgv(template)
	if err != nil {
		return CliInvocation{}, err
	}
	if strings.TrimSpace(argv[0]) == "" {
		return CliInvocation{}, errors.New("headless CLI command binary is empty")
	}
	out := make([]string, len(argv))
	replaced := false
	for i, arg := range argv {
		if strings.Contains(arg, "{prompt}") {
			out[i] = strings.ReplaceAll(arg, "{prompt}", prompt)
			replaced = true
			continue
		}
		out[i] = arg
	}
	if !replaced {
		out = append(out, prompt)
	}
	return CliInvocation{Argv: out, Cwd: cwd, Env: map[string]string{}, StdinDevNull: true}, nil
}

// VerifyCLIBackend checks that the configured headless CLI (or custom command
// binary) can be resolved before the first turn runs. It is used to report
// honest backend_status health instead of failing on every message.
func VerifyCLIBackend(cli, customCmd string) error {
	kind := strings.ToLower(strings.TrimSpace(cli))
	if kind == "custom" {
		argv, err := ParseCommandArgv(customCmd)
		if err != nil {
			return err
		}
		return verifyCLIBinary(argv[0])
	}
	resolved, err := ResolveCLITool(kind)
	if err != nil {
		return err
	}
	return verifyCLIBinary(resolved)
}

func verifyCLIBinary(bin string) error {
	bin = strings.TrimSpace(bin)
	if bin == "" {
		return errors.New("headless CLI binary is empty")
	}
	if _, err := exec.LookPath(bin); err != nil {
		return fmt.Errorf("headless CLI %q not found in PATH: %w", bin, err)
	}
	return nil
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
	case "grok":
		obj := lastObj()
		text := strings.TrimSpace(objstr(obj, "result", "response", "text", "content", "message"))
		sid := objstr(obj, "session_id", "sessionId", "conversation_id")
		isErr := strings.ToLower(objstr(obj, "status")) == "error"
		if v, ok := obj["is_error"].(bool); ok && v {
			isErr = true
		}
		if strings.TrimSpace(text) == "" && !isErr {
			text = strings.TrimSpace(stdout)
		}
		if isErr {
			sid = ""
			text = friendlyCLIError(text)
		}
		return CliResult{Text: text, SessionID: sid, IsError: isErr, Raw: obj}
	case "custom":
		obj := lastObj()
		text := strings.TrimSpace(objstr(obj, "result", "response", "text", "content", "message"))
		if strings.TrimSpace(text) == "" {
			text = strings.TrimSpace(stdout)
		}
		isErr := false
		if v, ok := obj["is_error"].(bool); ok && v {
			isErr = true
		}
		if isErr {
			text = friendlyCLIError(text)
		}
		return CliResult{Text: text, SessionID: objstr(obj, "session_id", "sessionId"), IsError: isErr, Raw: vals}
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
	// CustomCmd is the argv template used when CLI is "custom" (headless
	// mode). It is parsed without a shell and supports {prompt} substitution.
	CustomCmd   string
	AutoApprove bool
	Timeout     time.Duration
	State       *StateStore
	Daemon      *Daemon
	Activity    *ActivityStreamer

	cancelMu      sync.Mutex
	activeCancels map[string]context.CancelFunc
	// activityInterval overrides cliActivityInterval in tests.
	activityInterval time.Duration
}

// Interrupt cancels every in-flight headless CLI subprocess, mirroring the
// cancel-map pattern used by AsyncDispatcher and the Hermes host. process() may
// run concurrently per room under async dispatch, so the map is mutex guarded.
func (a *CLIAgent) Interrupt(reason string) {
	if a == nil {
		return
	}
	a.cancelMu.Lock()
	cancels := make([]context.CancelFunc, 0, len(a.activeCancels))
	for _, cancel := range a.activeCancels {
		cancels = append(cancels, cancel)
	}
	a.activeCancels = nil
	a.cancelMu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
}

func (a *CLIAgent) registerCancel(room string, cancel context.CancelFunc) {
	a.cancelMu.Lock()
	if a.activeCancels == nil {
		a.activeCancels = map[string]context.CancelFunc{}
	}
	a.activeCancels[room] = cancel
	a.cancelMu.Unlock()
}

func (a *CLIAgent) deregisterCancel(room string) {
	a.cancelMu.Lock()
	delete(a.activeCancels, room)
	a.cancelMu.Unlock()
}

func (a *CLIAgent) setBackendHealth(status, errMsg string) {
	if a == nil || a.Hub == nil {
		return
	}
	a.Hub.SetBackendHealth(status, errMsg)
}

func (a *CLIAgent) resolvedCLIKind() (string, error) {
	if strings.EqualFold(strings.TrimSpace(a.CLI), "custom") {
		return "custom", nil
	}
	return ResolveCLITool(a.CLI)
}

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
	if a.Activity != nil && a.Hub != nil && strings.TrimSpace(a.Hub.PeerID()) != "" {
		lease := a.Activity.Begin(ctx, a.Hub.PeerID(), "peers 메시지 처리중")
		defer a.Activity.End(context.Background(), lease)
	} else {
		_, _ = a.Hub.SetActivity(ctx, "working", "peers 메시지 처리중")
		defer a.Hub.SetActivity(context.Background(), "idle", "")
	}
	cliKind, err := a.resolvedCLIKind()
	if err != nil {
		a.setBackendHealth("degraded", err.Error())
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
	if verr := VerifyCLIBackend(cliKind, a.CustomCmd); verr != nil {
		a.setBackendHealth("degraded", verr.Error())
	} else {
		a.setBackendHealth("ok", "")
	}
	sess := a.State.Session(slug(a.Alias, "bot"), room)
	outputPath := ""
	if cliKind == "codex" {
		dir := filepath.Join(a.State.Dir, "tmp")
		_ = os.MkdirAll(dir, 0700)
		outputPath = filepath.Join(dir, fmt.Sprintf("codex-%d.txt", time.Now().UnixNano()))
	}
	var inv CliInvocation
	if cliKind == "custom" {
		inv, err = BuildCustomCLIInvocation(a.CustomCmd, prompt, a.Cwd)
	} else {
		inv, err = BuildCLIInvocation(cliKind, prompt, a.Cwd, personaArg, a.Model, sess["session_id"], a.AutoApprove, outputPath, mapBool(cliKind == "pi", a.sessionFile(room), ""))
	}
	if err != nil {
		a.setBackendHealth("degraded", err.Error())
		return err
	}
	code, stdout, stderr, interrupted := a.runCLI(ctx, inv, room)
	if interrupted {
		a.setBackendHealth("ok", "")
		_, _ = a.Hub.SendMessage(ctx, m.FromID, "중단했습니다.", AsyncReplyRoom(ctx, room), m.ID, false, nil)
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
	if code != 0 || res.IsError {
		a.setBackendHealth("degraded", first(friendlyCLIError(first(stderr, text)), fmt.Sprintf("exit %d", code)))
	} else {
		a.setBackendHealth("ok", "")
	}
	if code != 0 && text == "" {
		text = "CLI 실행에 실패했습니다. " + truncate(first(stderr, stdout, fmt.Sprintf("exit %d", code)), 700)
	}
	if text == "" {
		return nil
	}
	_, err = a.Hub.SendMessage(ctx, m.FromID, truncate(text, 12000), AsyncReplyRoom(ctx, room), m.ID, false, nil)
	return err
}

func mapBool(cond bool, a, b string) string {
	if cond {
		return a
	}
	return b
}

func (a *CLIAgent) runCLI(parent context.Context, inv CliInvocation, rooms ...string) (int, string, string, bool) {
	room := ""
	if len(rooms) > 0 {
		room = rooms[0]
	}
	timeout := a.Timeout
	if timeout <= 0 {
		timeout = 15 * time.Minute
	}
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	if room != "" {
		a.registerCancel(room, cancel)
		defer a.deregisterCancel(room)
	}
	if len(inv.Argv) == 0 {
		return 1, "", "empty CLI argv", false
	}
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
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		if err := proc.KillGroup(cmd.Process.Pid); err != nil {
			return cmd.Process.Kill()
		}
		return nil
	}
	cmd.WaitDelay = 500 * time.Millisecond
	progress := newCLIProgressReporter(a.progressEmitter(ctx))
	if a.activityInterval > 0 {
		progress.interval = a.activityInterval
	}
	pr, pw := io.Pipe()
	var errb bytes.Buffer
	cmd.Stdout = pw
	cmd.Stderr = &errb
	if err := cmd.Start(); err != nil {
		_ = pw.Close()
		_ = pr.Close()
		return 1, "", err.Error(), false
	}
	pid := cmd.Process.Pid
	if a.Daemon != nil {
		a.Daemon.RegisterProcess(pid, func() error { return proc.TerminateGroup(pid) }, func() error { return proc.KillGroup(pid) })
		defer a.Daemon.UnregisterProcess(pid)
	}
	// Drain stdout line-by-line so live NDJSON progress reaches the hub while the
	// full output is still accumulated for ParseCLIOutput.
	var stdout strings.Builder
	scanDone := make(chan struct{})
	go func() {
		defer close(scanDone)
		scanner := bufio.NewScanner(pr)
		scanner.Buffer(make([]byte, 0, 64*1024), maxCLIStreamToken)
		for scanner.Scan() {
			line := strings.TrimSuffix(scanner.Text(), "\r")
			stdout.WriteString(line)
			stdout.WriteString("\n")
			progress.observe(line)
		}
		if err := scanner.Err(); err != nil {
			// An over-long token stops the scanner; drain the rest so the
			// subprocess stdout copy never blocks and Wait can complete.
			rest, _ := io.ReadAll(pr)
			stdout.Write(rest)
		}
	}()
	err := cmd.Wait()
	_ = pw.Close()
	<-scanDone
	interrupted := (ctx.Err() != nil && parent.Err() == nil) || (a.Daemon != nil && a.Daemon.ConsumeInterruptPending())
	code := 0
	if cmd.ProcessState != nil {
		code = cmd.ProcessState.ExitCode()
	}
	if err != nil && code == 0 {
		code = 1
	}
	return code, stdout.String(), errb.String(), interrupted
}

// progressEmitter returns a callback that reports live headless CLI progress to
// the hub. Emits are asynchronous so a slow hub never blocks stdout draining.
func (a *CLIAgent) progressEmitter(ctx context.Context) func(string) {
	if a == nil || a.Hub == nil {
		return nil
	}
	return func(detail string) {
		detail = textutil.TruncateRunes(strings.TrimSpace(detail), 120)
		if detail == "" {
			return
		}
		go func() {
			_, _ = a.Hub.SetActivity(ctx, "working", detail)
		}()
	}
}

// cliProgressReporter extracts human-readable progress from streamed CLI
// output and throttles hub updates to at most once per interval.
type cliProgressReporter struct {
	emit     func(string)
	interval time.Duration
	now      func() time.Time
	last     time.Time
}

func newCLIProgressReporter(emit func(string)) *cliProgressReporter {
	return &cliProgressReporter{emit: emit, interval: cliActivityInterval, now: time.Now}
}

func (r *cliProgressReporter) observe(line string) {
	if r == nil || r.emit == nil {
		return
	}
	detail := cliProgressDetail(line)
	if detail == "" {
		return
	}
	now := r.now()
	if !r.last.IsZero() && now.Sub(r.last) < r.interval {
		return
	}
	r.last = now
	r.emit(detail)
}

func cliProgressDetail(line string) string {
	s := strings.TrimSpace(line)
	if s == "" {
		return ""
	}
	if strings.HasPrefix(s, "{") && strings.HasSuffix(s, "}") {
		var obj map[string]any
		if json.Unmarshal([]byte(s), &obj) == nil {
			if d := cliJSONProgress(obj); d != "" {
				return d
			}
			return ""
		}
	}
	return textutil.TruncateRunes(s, 120)
}

func cliJSONProgress(obj map[string]any) string {
	typ := strings.ToLower(objstr(obj, "type", "event"))
	trim := func(s string) string { return textutil.TruncateRunes(strings.TrimSpace(s), 120) }
	if strings.Contains(typ, "tool") {
		name := objstr(obj, "name", "tool_name", "tool")
		if name == "" {
			if item, ok := obj["item"].(map[string]any); ok {
				name = objstr(item, "name", "tool_name", "tool")
			}
		}
		if name != "" {
			return trim("tool: " + name)
		}
	}
	if text := objstr(obj, "result", "response", "text", "delta", "content"); text != "" {
		return trim(text)
	}
	if msg, ok := obj["message"].(map[string]any); ok {
		if t := contentText(msg["content"]); strings.TrimSpace(t) != "" {
			return trim(t)
		}
		if t := objstr(msg, "text", "content"); t != "" {
			return trim(t)
		}
	}
	if item, ok := obj["item"].(map[string]any); ok {
		if t := objstr(item, "text", "message", "content"); t != "" {
			return trim(t)
		}
	}
	if strings.Contains(typ, "thinking") || strings.Contains(typ, "step") || strings.Contains(typ, "status") {
		if status := objstr(obj, "status", "detail"); status != "" {
			return trim(status)
		}
		if typ != "" {
			return trim(typ)
		}
	}
	return ""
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
	WrapHandler             func(*hub.Client, Handler, bool) Handler
	Activity                *ActivityStreamer
	Async                   AsyncReceptionConfig
	UpdateRequest           func()
	UpdateRequestWithClient func(*hub.Client)
	ReconcileDesiredBots    func([]DesiredCLIBot)
}

type hostHeartbeatResponse struct {
	OK              bool             `json:"ok"`
	Reregister      bool             `json:"reregister"`
	BundleVersion   string           `json:"bundle_version"`
	UpdateRequested bool             `json:"update_requested"`
	ServedPeers     []hub.ServedPeer `json:"served_peers"`
	DesiredCLIBots  []DesiredCLIBot  `json:"desired_cli_bots"`
}

func hostClientMetaFields() map[string]string {
	return map[string]string{
		"client_version": version.Version,
		"client_adapter": version.ClientAdapter(),
		"client_sha256":  version.ExecutableSHA256(),
	}
}

func registerCLIHostWithCapabilities(ctx context.Context, host *hub.Client, caps HostCapabilities) (string, error) {
	saved := host.PeerID()
	payload := map[string]any{
		"logical_name":      host.Name,
		"pid":               0,
		"cwd":               host.StateDir,
		"summary":           host.Summary,
		"bridge_mode":       "cloud",
		"kind":              "openbot-host",
		"agents":            host.AgentsSnapshot(),
		"host_capabilities": caps,
	}
	if host.Role != "" {
		payload["role"] = host.Role
	}
	if saved != "" {
		payload["peer_id"] = saved
	}
	for k, v := range hostClientMetaFields() {
		if v != "" {
			payload[k] = v
		}
	}
	var res struct {
		ID string `json:"id"`
	}
	err := host.JSON(ctx, "POST", "/register", payload, &res)
	if err != nil && hub.IsHTTPStatus(err, 409) {
		if saved != "" {
			if hb, hbErr := heartbeatCLIHostWithCapabilities(ctx, host, saved, caps); hbErr == nil && hb != nil && hb.OK && !hb.Reregister {
				res.ID, err = saved, nil
			}
		}
		if err != nil {
			if adopted := host.AdoptPeerByAlias(ctx); adopted != "" {
				_, _ = heartbeatCLIHostWithCapabilities(ctx, host, adopted, caps)
				res.ID, err = adopted, nil
			}
		}
	}
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(res.ID) == "" {
		return "", errors.New("register returned no peer id")
	}
	if err := host.SavePeerID(res.ID); err != nil {
		return "", err
	}
	return res.ID, nil
}

func heartbeatCLIHostWithCapabilities(ctx context.Context, host *hub.Client, hostID string, caps HostCapabilities) (*hostHeartbeatResponse, error) {
	if hostID == "" {
		hostID = host.PeerID()
	}
	body := map[string]any{
		"id":                hostID,
		"bridge_mode":       "cloud",
		"host_capabilities": caps,
	}
	if agents := host.AgentsSnapshot(); agents != nil {
		body["agents"] = agents
	}
	for k, v := range hostClientMetaFields() {
		if v != "" {
			body[k] = v
		}
	}
	var out hostHeartbeatResponse
	if err := host.JSON(ctx, "POST", "/heartbeat", body, &out); err != nil {
		if hub.IsHTTPStatus(err, 410) {
			_ = host.ClearPeerID()
		}
		return nil, err
	}
	return &out, nil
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
	managed := make([]ManagedCLIBotState, 0, len(cfg.Bots))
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
		botCwd := firstNonEmptyString(b.Cwd, defaultCwd)
		if botCwd == "" {
			botCwd, _ = os.Getwd()
		}
		managed = append(managed, ManagedCLIBotState{
			AgentID:     slugv,
			Alias:       b.Alias,
			CLI:         firstNonEmptyString(cfg.Bots[i].CLI, "claude"),
			Cwd:         botCwd,
			AutoApprove: autoApprove || b.AutoApprove,
			Enabled:     true,
			Status:      "online",
		})
	}
	host := base.Clone()
	host.Name = cfg.HostName
	host.Kind = "openbot-host"
	host.Role = ""
	host.Agents = specs
	host.StateDir = base.StateDir
	caps := buildHostCapabilitiesFast(managed, defaultCwd)
	go CollectInstalledCLIs(defaultCwd)
	hostID, err := registerCLIHostWithCapabilities(ctx, host, caps)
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
				curCaps := buildHostCapabilitiesFast(managed, defaultCwd)
				resp, err := heartbeatCLIHostWithCapabilities(ctx, host, hostID, curCaps)
				if err != nil {
					continue
				}
				if resp.Reregister {
					_ = host.ClearPeerID()
					if id, err := registerCLIHostWithCapabilities(ctx, host, curCaps); err == nil && id != "" {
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
				if resp.DesiredCLIBots != nil && hooks.ReconcileDesiredBots != nil {
					hooks.ReconcileDesiredBots(resp.DesiredCLIBots)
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
		ag := &CLIAgent{Hub: child, CLI: firstNonEmptyString(b.CLI, "claude"), Alias: b.Alias, Cwd: cwd, Model: b.Model, Persona: b.Persona, AutoApprove: autoApprove || b.AutoApprove, Timeout: timeout, State: NewStateStore(child.StateDir), Activity: hooks.Activity}
		var handler Handler = ag
		if hooks.WrapHandler != nil {
			handler = hooks.WrapHandler(child, handler, true)
		}
		d := NewDaemon(child, handler)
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
