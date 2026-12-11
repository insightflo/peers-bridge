package connect

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

// cliTestHub is a minimal hub double that records activity updates and outgoing
// messages for headless CLI tests.
type cliTestHub struct {
	mu         sync.Mutex
	activities []string
	messages   []string
	server     *httptest.Server
}

func newCLITestHub(t *testing.T) *cliTestHub {
	t.Helper()
	h := &cliTestHub{}
	h.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"peer-test"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/activity":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			detail, _ := body["activity_detail"].(string)
			h.mu.Lock()
			h.activities = append(h.activities, detail)
			h.mu.Unlock()
			fmt.Fprint(w, `{"ok":true}`)
		case "/send-message":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			text, _ := body["text"].(string)
			h.mu.Lock()
			h.messages = append(h.messages, text)
			h.mu.Unlock()
			fmt.Fprint(w, `{"ok":true,"id":1}`)
		default:
			fmt.Fprint(w, `{"ok":true}`)
		}
	}))
	t.Cleanup(h.server.Close)
	return h
}

func (h *cliTestHub) client(t *testing.T) *hub.Client {
	t.Helper()
	return hub.New(config.Config{
		BrokerURL:  h.server.URL,
		BrokerAuth: "tok",
		Name:       "cli-test",
		StateDir:   filepath.Join(t.TempDir(), "state"),
	})
}

func (h *cliTestHub) activityDetails() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]string, len(h.activities))
	copy(out, h.activities)
	return out
}

func (h *cliTestHub) sentMessages() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]string, len(h.messages))
	copy(out, h.messages)
	return out
}

func writeCLITestScript(t *testing.T, body string) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("POSIX shell fixture")
	}
	path := filepath.Join(t.TempDir(), "headless-cli.sh")
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body+"\n"), 0700); err != nil {
		t.Fatalf("write script: %v", err)
	}
	return path
}

func TestGrokSupportedAndInvocation(t *testing.T) {
	if !IsAllowedCLITool("grok") {
		t.Fatal("grok must be an allowed CLI tool")
	}
	found := false
	for _, tool := range SupportedCLITools {
		if tool == "grok" {
			found = true
		}
	}
	if !found {
		t.Fatalf("grok missing from SupportedCLITools: %v", SupportedCLITools)
	}

	inv, err := BuildCLIInvocation("grok", "prompt", "/tmp", "", "", "", false, "", "")
	if err != nil {
		t.Fatalf("grok invocation: %v", err)
	}
	if got, want := strings.Join(inv.Argv, "\x00"), strings.Join([]string{"grok", "-p", "prompt"}, "\x00"); got != want {
		t.Fatalf("grok argv=%v want %v", inv.Argv, want)
	}

	inv, err = BuildCLIInvocation("grok", "prompt", "/tmp", "persona", "m", "s", false, "", "")
	if err != nil {
		t.Fatalf("grok invocation with model/session: %v", err)
	}
	if got, want := strings.Join(inv.Argv, "\x00"), strings.Join([]string{"grok", "--model", "m", "--session", "s", "-p", "prompt"}, "\x00"); got != want {
		t.Fatalf("grok argv=%v want model/session shape", inv.Argv)
	}
	if inv.StdinText != "" || !inv.StdinDevNull {
		t.Fatalf("grok should pass prompt via argv, not stdin: %+v", inv)
	}

	if _, err := BuildCLIInvocation("custom", "prompt", "/tmp", "", "", "", false, "", ""); err == nil {
		t.Fatal("custom CLI without a command template must fail")
	}
}

func TestParseCLIOutputGrokAndCustom(t *testing.T) {
	r := ParseCLIOutput("grok", `{"result":"grok answer","session_id":"g-1"}`, "")
	if r.Text != "grok answer" || r.SessionID != "g-1" || r.IsError {
		t.Fatalf("grok json: %+v", r)
	}
	r = ParseCLIOutput("grok", "plain grok answer\n", "")
	if r.Text != "plain grok answer" || r.IsError {
		t.Fatalf("grok plain fallback: %+v", r)
	}
	r = ParseCLIOutput("grok", `{"status":"error","result":"quota exceeded"}`, "")
	if !r.IsError || !strings.Contains(r.Text, "quota exceeded") {
		t.Fatalf("grok error: %+v", r)
	}

	r = ParseCLIOutput("custom", "custom plain reply\n", "")
	if r.Text != "custom plain reply" || r.IsError {
		t.Fatalf("custom plain: %+v", r)
	}
	r = ParseCLIOutput("custom", `{"response":"custom json reply","session_id":"c-1"}`, "")
	if r.Text != "custom json reply" || r.SessionID != "c-1" || r.IsError {
		t.Fatalf("custom json: %+v", r)
	}
}

func TestParseCommandArgvSafety(t *testing.T) {
	args, err := ParseCommandArgv(`my-agent --flag "hello world" 'single quoted' bare`)
	if err != nil {
		t.Fatalf("parse quoted args: %v", err)
	}
	want := []string{"my-agent", "--flag", "hello world", "single quoted", "bare"}
	if strings.Join(args, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("args=%v want %v", args, want)
	}

	// Shell metacharacters must be plain argv tokens, never interpreted.
	args, err = ParseCommandArgv(`echo hi; rm -rf /tmp/peers-never-deleted`)
	if err != nil {
		t.Fatalf("parse shell metacharacters: %v", err)
	}
	want = []string{"echo", "hi;", "rm", "-rf", "/tmp/peers-never-deleted"}
	if strings.Join(args, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("metachar args=%v want %v", args, want)
	}

	args, err = ParseCommandArgv(`agent "" --empty`)
	if err != nil {
		t.Fatalf("empty quoted arg: %v", err)
	}
	if len(args) != 3 || args[1] != "" {
		t.Fatalf("empty quoted arg not preserved: %v", args)
	}

	for _, bad := range []string{"", "   ", `agent "unterminated`, `agent trailing\`} {
		if _, err := ParseCommandArgv(bad); err == nil {
			t.Fatalf("expected error for %q", bad)
		}
	}
}

func TestBuildCustomCLIInvocation(t *testing.T) {
	inv, err := BuildCustomCLIInvocation(`my-agent --channel peers`, "the prompt", "/tmp/work")
	if err != nil {
		t.Fatalf("build custom invocation: %v", err)
	}
	want := []string{"my-agent", "--channel", "peers", "the prompt"}
	if strings.Join(inv.Argv, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("argv=%v want %v", inv.Argv, want)
	}
	if inv.Cwd != "/tmp/work" || !inv.StdinDevNull {
		t.Fatalf("invocation metadata: %+v", inv)
	}

	inv, err = BuildCustomCLIInvocation(`my-agent --prompt={prompt} --json`, "the prompt", "/tmp")
	if err != nil {
		t.Fatalf("build custom {prompt}: %v", err)
	}
	want = []string{"my-agent", "--prompt=the prompt", "--json"}
	if strings.Join(inv.Argv, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("argv=%v want %v", inv.Argv, want)
	}

	if _, err := BuildCustomCLIInvocation("   ", "p", "/tmp"); err == nil {
		t.Fatal("empty command template must fail")
	}
	if _, err := BuildCustomCLIInvocation(`"" --flag`, "p", "/tmp"); err == nil {
		t.Fatal("empty binary token must fail")
	}
}

func TestCustomCommandDoesNotInterpretShell(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX fixture")
	}
	sentinel := filepath.Join(t.TempDir(), "sentinel")
	if err := os.WriteFile(sentinel, []byte("safe"), 0600); err != nil {
		t.Fatal(err)
	}
	inv, err := BuildCustomCLIInvocation("echo keep; rm -f "+sentinel, "prompt", t.TempDir())
	if err != nil {
		t.Fatalf("build invocation: %v", err)
	}
	a := &CLIAgent{}
	code, stdout, _, _ := a.runCLI(context.Background(), inv)
	if code != 0 {
		t.Fatalf("echo exit=%d stdout=%q", code, stdout)
	}
	if _, err := os.Stat(sentinel); err != nil {
		t.Fatalf("sentinel was removed; shell was interpreted: %v", err)
	}
	if !strings.Contains(stdout, "keep;") || !strings.Contains(stdout, "rm") {
		t.Fatalf("metacharacters not passed verbatim: %q", stdout)
	}
}

func TestCLIProgressReporterThrottleAndExtraction(t *testing.T) {
	now := time.Unix(1000, 0)
	var emitted []string
	r := newCLIProgressReporter(func(detail string) { emitted = append(emitted, detail) })
	r.interval = 2 * time.Second
	r.now = func() time.Time { return now }

	r.observe(`{"type":"assistant","message":{"content":[{"type":"text","text":"step one"}]}}`)
	r.observe(`{"type":"assistant","message":{"content":[{"type":"text","text":"step two"}]}}`)
	now = now.Add(500 * time.Millisecond)
	r.observe(`{"type":"tool_use","name":"Bash"}`)
	if len(emitted) != 1 || emitted[0] != "step one" {
		t.Fatalf("throttle failed: %v", emitted)
	}
	now = now.Add(1600 * time.Millisecond) // > 2s since first emit
	r.observe(`{"type":"tool_use","name":"Bash"}`)
	if len(emitted) != 2 || emitted[1] != "tool: Bash" {
		t.Fatalf("second emit failed: %v", emitted)
	}
	now = now.Add(2 * time.Second)
	r.observe("plain progress line")
	if len(emitted) != 3 || emitted[2] != "plain progress line" {
		t.Fatalf("plain line emit failed: %v", emitted)
	}
	if detail := cliProgressDetail("   "); detail != "" {
		t.Fatalf("blank line should produce no detail: %q", detail)
	}
}

func TestCLIAgentInterruptCancelsRunningSubprocess(t *testing.T) {
	script := writeCLITestScript(t, "sleep 30 &\nwait")
	a := &CLIAgent{}
	inv := CliInvocation{Argv: []string{script}, Cwd: t.TempDir(), Env: map[string]string{}, StdinDevNull: true}

	type result struct {
		code        int
		interrupted bool
		elapsed     time.Duration
	}
	done := make(chan result, 1)
	start := time.Now()
	go func() {
		code, _, _, interrupted := a.runCLI(context.Background(), inv, "room:interrupt")
		done <- result{code: code, interrupted: interrupted, elapsed: time.Since(start)}
	}()

	deadline := time.Now().Add(5 * time.Second)
	for {
		a.cancelMu.Lock()
		active := len(a.activeCancels)
		a.cancelMu.Unlock()
		if active == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("subprocess never registered its cancel func")
		}
		time.Sleep(10 * time.Millisecond)
	}
	a.Interrupt("stop")

	select {
	case res := <-done:
		if res.elapsed > 2*time.Second {
			t.Fatalf("interrupt took too long: %v", res.elapsed)
		}
		if !res.interrupted {
			t.Fatal("interrupted run was not reported as interrupted")
		}
		if res.code == 0 {
			t.Fatalf("cancelled subprocess should not exit 0, got %d", res.code)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Interrupt did not stop the running subprocess")
	}

	a.cancelMu.Lock()
	left := len(a.activeCancels)
	a.cancelMu.Unlock()
	if left != 0 {
		t.Fatalf("cancel map not cleaned up: %d entries", left)
	}
}

func TestRunCLIStreamsProgressAndPreservesFinalReply(t *testing.T) {
	testHub := newCLITestHub(t)
	hc := testHub.client(t)
	script := writeCLITestScript(t, strings.Join([]string{
		`printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"step one"}]}}'`,
		`sleep 0.03`,
		`printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"step two"}]}}'`,
		`printf '%s\n' '{"type":"result","subtype":"success","result":"final answer","session_id":"sess-1"}'`,
	}, "\n"))

	a := &CLIAgent{Hub: hc, CLI: "claude", Alias: "bot", State: NewStateStore(t.TempDir()), activityInterval: time.Millisecond}
	inv := CliInvocation{Argv: []string{script}, Cwd: t.TempDir(), Env: map[string]string{}, StdinDevNull: true}
	code, stdout, stderr, _ := a.runCLI(context.Background(), inv, "direct:human")
	if code != 0 {
		t.Fatalf("stream script exit=%d stderr=%q", code, stderr)
	}
	res := ParseCLIOutput("claude", stdout, "")
	if res.Text != "final answer" || res.SessionID != "sess-1" || res.IsError {
		t.Fatalf("final parse broken by streaming: %+v", res)
	}

	deadline := time.Now().Add(2 * time.Second)
	for len(testHub.activityDetails()) == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	details := testHub.activityDetails()
	if len(details) == 0 {
		t.Fatal("no live progress activity was reported while streaming")
	}
	joined := strings.Join(details, "\n")
	if !strings.Contains(joined, "step one") && !strings.Contains(joined, "step two") {
		t.Fatalf("activity details missing streamed text: %v", details)
	}
}

func TestCLIAgentBackendHealthFlips(t *testing.T) {
	testHub := newCLITestHub(t)
	hc := testHub.client(t)
	a := &CLIAgent{
		Hub:       hc,
		CLI:       "custom",
		CustomCmd: "/bin/echo healthy turn",
		Alias:     "bot",
		Cwd:       t.TempDir(),
		Timeout:   30 * time.Second,
		State:     NewStateStore(t.TempDir()),
	}
	msg := hub.Message{ID: 1, FromID: "human-1", FromKind: "human", Text: "hello"}
	if err := a.process(context.Background(), msg, "direct:human-1"); err != nil {
		t.Fatalf("healthy process: %v", err)
	}
	if status, _ := hc.BackendHealth(); status != "ok" {
		t.Fatalf("backend status after success=%q want ok", status)
	}

	a.CustomCmd = filepath.Join(t.TempDir(), "definitely-missing-cli") + " {prompt}"
	if err := a.process(context.Background(), msg, "direct:human-1"); err != nil {
		t.Fatalf("failing process: %v", err)
	}
	status, errMsg := hc.BackendHealth()
	if status != "degraded" || strings.TrimSpace(errMsg) == "" {
		t.Fatalf("backend status after failure=%q err=%q want degraded", status, errMsg)
	}

	a.CustomCmd = "/bin/echo recovered turn"
	if err := a.process(context.Background(), msg, "direct:human-1"); err != nil {
		t.Fatalf("recovery process: %v", err)
	}
	if status, errMsg := hc.BackendHealth(); status != "ok" || errMsg != "" {
		t.Fatalf("backend status after recovery=%q err=%q want ok", status, errMsg)
	}

	sent := strings.Join(testHub.sentMessages(), "\n")
	if !strings.Contains(sent, "healthy turn") || !strings.Contains(sent, "recovered turn") {
		t.Fatalf("replies not delivered: %q", sent)
	}
	if strings.Contains(sent, "중단했습니다") {
		t.Fatalf("unexpected interrupt reply: %q", sent)
	}
}

func TestCLIAgentPerRoomSessionIsolation(t *testing.T) {
	a := &CLIAgent{Alias: "bot", State: NewStateStore(t.TempDir())}
	f1 := a.sessionFile("direct:human-a")
	f2 := a.sessionFile("direct:human-b")
	if f1 == f2 {
		t.Fatalf("rooms share a session file: %q", f1)
	}
	if !strings.Contains(f1, slug("bot", "bot")) {
		t.Fatalf("session file not scoped to alias: %q", f1)
	}

	agentKey := slug(a.Alias, "bot")
	a.State.SetSession(agentKey, "direct:human-a", map[string]string{"session_id": "sess-a"})
	a.State.SetSession(agentKey, "direct:human-b", map[string]string{"session_id": "sess-b"})
	if got := a.State.Session(agentKey, "direct:human-a")["session_id"]; got != "sess-a" {
		t.Fatalf("room a session=%q", got)
	}
	if got := a.State.Session(agentKey, "direct:human-b")["session_id"]; got != "sess-b" {
		t.Fatalf("room b session=%q", got)
	}
	a.State.ResetSession(agentKey, "direct:human-a")
	if got := a.State.Session(agentKey, "direct:human-b")["session_id"]; got != "sess-b" {
		t.Fatalf("resetting room a leaked into room b: %q", got)
	}
}

func TestHeadlessAgentCoreMiddlewareAsyncWiring(t *testing.T) {
	ag := &CLIAgent{CLI: "claude", Alias: "bot"}
	cfg := CoreMiddlewareConfig{
		Async: AsyncReceptionConfig{
			Enabled:       true,
			AutoSplitTask: true,
			SplitDelay:    60 * time.Second,
		},
		InjectRoomHeader: true,
	}
	h := WrapHandlerWithCommonCore(ag, cfg)
	mw, ok := h.(*CoreMiddleware)
	if !ok {
		t.Fatalf("expected *CoreMiddleware, got %T", h)
	}
	if mw.async == nil || !mw.async.Enabled() {
		t.Fatal("async dispatch was not wired for headless CLI turns")
	}
	if !mw.async.cfg.AutoSplitTask {
		t.Fatal("auto-split task flag lost in wiring")
	}
	if mw.async.splitDelay != 60*time.Second {
		t.Fatalf("auto-split delay=%v want 60s", mw.async.splitDelay)
	}
	if mw.async.inner == nil {
		t.Fatal("async dispatcher has no inner handler")
	}
}

func TestVerifyCLIBackend(t *testing.T) {
	if err := VerifyCLIBackend("custom", "/bin/echo {prompt}"); err != nil {
		t.Fatalf("echo custom backend should resolve: %v", err)
	}
	if err := VerifyCLIBackend("custom", "   "); err == nil {
		t.Fatal("empty custom command must fail verification")
	}
	if err := VerifyCLIBackend("claude-not-a-real-tool", ""); err == nil {
		t.Fatal("missing binary must fail verification")
	}
}
