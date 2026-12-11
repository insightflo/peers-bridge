package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/connect"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestNormalizeArgsInterspersed(t *testing.T) {
	got := normalizeArgs([]string{"send", "target", "hello", "--file", "a.txt", "--room", "r"})
	joined := strings.Join(got, " ")
	if !(strings.Index(joined, "--file") < strings.Index(joined, "send")) {
		t.Fatalf("not normalized: %v", got)
	}
	if got[len(got)-3:] == nil {
		t.Fatal("impossible")
	}
}

func TestNormalizeArgsDashDashAndBool(t *testing.T) {
	got := normalizeArgs([]string{"doctor", "--json", "pos", "--", "--literal"})
	if strings.Join(got, " ") != "--json doctor pos -- --literal" {
		t.Fatalf("got=%v", got)
	}
}

func TestStdinOrPassthrough(t *testing.T) {
	if stdinOr("hello") != "hello" {
		t.Fatal("passthrough")
	}
}

func TestExtractGlobalArgsAfterSubcommand(t *testing.T) {
	gv, rest := extractGlobalArgs([]string{"send", "target", "hello", "--file", "a", "--broker-url", "http://hub", "--name", "bot"})
	if len(rest) == 0 || rest[0] != "send" {
		t.Fatalf("rest=%v", rest)
	}
	joined := strings.Join(gv, " ")
	if !strings.Contains(joined, "--broker-url") || !strings.Contains(joined, "--name") {
		t.Fatalf("gv=%v", gv)
	}
	for _, x := range rest {
		if x == "--broker-url" || x == "--name" {
			t.Fatalf("global leaked into rest=%v", rest)
		}
	}
}

func TestCmdSendFromZeroClobberAndToFlag(t *testing.T) {
	var mu sync.Mutex
	var sends []map[string]any
	var registerCalls, heartbeatCalls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			atomic.AddInt32(&registerCalls, 1)
			fmt.Fprint(w, `{"id":"registered"}`)
		case "/heartbeat":
			atomic.AddInt32(&heartbeatCalls, 1)
			fmt.Fprint(w, `{"ok":true}`)
		case "/list-peers":
			fmt.Fprint(w, `[{"id":"o53btbz5","alias":"시스","kind":"openbot"}]`)
		case "/send-message":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			mu.Lock()
			sends = append(sends, m)
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true,"id":77}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	stateDir := t.TempDir()
	statePath := filepath.Join(stateDir, "state.json")
	originalState := "{\"peer_id\":\"mgjqq5rv\",\"alias\":\"헌터\"}\n"
	if err := os.WriteFile(statePath, []byte(originalState), 0600); err != nil {
		t.Fatal(err)
	}
	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "헌터", StateDir: stateDir})

	var stdout, stderr bytes.Buffer
	code := cmdSendWithIO(context.Background(), hc, []string{
		"--from", "child-123", "70gey445", "hello direct", "--room", "peer:70gey445:child-123", "--reply-to", "50",
	}, false, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("send --from peer id failed code=%d stderr=%s", code, stderr.String())
	}

	stdout.Reset()
	stderr.Reset()
	code = cmdSendWithIO(context.Background(), hc, []string{
		"--from", "시스", "--to", "70gey445", "hello via to-flag", "--room", "direct:o53btbz5",
	}, false, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("send --from alias --to failed code=%d stderr=%s", code, stderr.String())
	}

	if atomic.LoadInt32(&registerCalls) != 0 || atomic.LoadInt32(&heartbeatCalls) != 0 {
		t.Fatalf("send --from unexpectedly called register=%d heartbeat=%d", registerCalls, heartbeatCalls)
	}
	gotState, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if string(gotState) != originalState {
		t.Fatalf("state.json was mutated:\ngot:  %q\nwant: %q", string(gotState), originalState)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(sends) != 2 {
		t.Fatalf("send count=%d want 2", len(sends))
	}
	if sends[0]["from_id"] != "child-123" || sends[0]["to_id"] != "70gey445" || sends[0]["room_id"] != "peer:70gey445:child-123" || sends[0]["reply_to_id"].(float64) != 50 {
		t.Fatalf("first send payload=%v", sends[0])
	}
	if sends[1]["from_id"] != "o53btbz5" || sends[1]["to_id"] != "70gey445" || sends[1]["text"] != "hello via to-flag" {
		t.Fatalf("second send payload=%v", sends[1])
	}
}

func TestCmdReplyFromZeroClobber(t *testing.T) {
	var mu sync.Mutex
	var payload map[string]any
	var registerCalls, heartbeatCalls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			atomic.AddInt32(&registerCalls, 1)
			fmt.Fprint(w, `{"id":"registered"}`)
		case "/heartbeat":
			atomic.AddInt32(&heartbeatCalls, 1)
			fmt.Fprint(w, `{"ok":true}`)
		case "/list-peers":
			fmt.Fprint(w, `[{"id":"child-9","alias":"ChildNine"}]`)
		case "/send-message":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			mu.Lock()
			payload = m
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true,"id":88}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	stateDir := t.TempDir()
	statePath := filepath.Join(stateDir, "state.json")
	originalState := "{\"peer_id\":\"mgjqq5rv\",\"alias\":\"헌터\"}\n"
	if err := os.WriteFile(statePath, []byte(originalState), 0600); err != nil {
		t.Fatal(err)
	}
	routesPath := filepath.Join(stateDir, "inbox_routes.json")
	if err := os.WriteFile(routesPath, []byte(`{"55":{"from_id":"human-1","room_id":"room-55"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "헌터", StateDir: stateDir})

	var stdout, stderr bytes.Buffer
	code := cmdReplyWithIO(context.Background(), hc, []string{"--from", "ChildNine", "55", "ack"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("reply --from failed code=%d stderr=%s", code, stderr.String())
	}
	if atomic.LoadInt32(&registerCalls) != 0 || atomic.LoadInt32(&heartbeatCalls) != 0 {
		t.Fatalf("reply --from unexpectedly called register=%d heartbeat=%d", registerCalls, heartbeatCalls)
	}
	gotState, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if string(gotState) != originalState {
		t.Fatalf("state.json was mutated by reply --from: %q", string(gotState))
	}
	mu.Lock()
	defer mu.Unlock()
	if payload["from_id"] != "child-9" || payload["to_id"] != "human-1" || payload["room_id"] != "room-55" || payload["reply_to_id"].(float64) != 55 {
		t.Fatalf("reply payload=%v", payload)
	}
}

func TestResolveConnectCLISelection(t *testing.T) {
	tests := []struct {
		name             string
		cli              string
		headless         string
		headlessCmd      string
		cliCmd           string
		cliExplicit      bool
		headlessExplicit bool
		wantCLI          string
		wantCmd          string
		wantErr          bool
	}{
		{name: "default cli", cli: "claude", wantCLI: "claude"},
		{name: "headless selects tool", cli: "claude", headless: "codex", headlessExplicit: true, wantCLI: "codex"},
		{name: "headless grok", cli: "claude", headless: "grok", headlessExplicit: true, wantCLI: "grok"},
		{name: "cli and headless agree", cli: "codex", headless: "codex", cliExplicit: true, headlessExplicit: true, wantCLI: "codex"},
		{name: "cli and headless conflict", cli: "claude", headless: "codex", cliExplicit: true, headlessExplicit: true, wantErr: true},
		{name: "headless custom with cmd", cli: "claude", headless: "custom", headlessCmd: "my-agent --json {prompt}", headlessExplicit: true, wantCLI: "custom", wantCmd: "my-agent --json {prompt}"},
		{name: "custom cmd implies custom", cli: "claude", headlessCmd: "my-agent", wantCLI: "custom", wantCmd: "my-agent"},
		{name: "cli-cmd alias", cli: "claude", cliCmd: "my-agent {prompt}", wantCLI: "custom", wantCmd: "my-agent {prompt}"},
		{name: "custom without cmd", cli: "claude", headless: "custom", headlessExplicit: true, wantErr: true},
		{name: "conflicting cmd aliases", cli: "claude", headlessCmd: "a", cliCmd: "b", wantErr: true},
		{name: "cmd conflicts with explicit tool", cli: "claude", cliExplicit: true, headlessCmd: "my-agent", wantErr: true},
		{name: "auto with custom cmd", cli: "claude", headless: "auto", headlessCmd: "my-agent", headlessExplicit: true, wantCLI: "custom", wantCmd: "my-agent"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := resolveConnectCLISelection(tc.cli, tc.headless, tc.headlessCmd, tc.cliCmd, tc.cliExplicit, tc.headlessExplicit)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected conflict error, got %+v", got)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got.CLI != tc.wantCLI || got.CustomCmd != tc.wantCmd {
				t.Fatalf("selection=%+v want cli=%q cmd=%q", got, tc.wantCLI, tc.wantCmd)
			}
		})
	}
}

func TestHeadlessFlagEnvFallbacks(t *testing.T) {
	t.Setenv("PEERS_HEADLESS_CLI", "grok")
	t.Setenv("PEERS_HEADLESS_CMD", "my-agent --prompt {prompt}")
	headless, headlessCmd, cliCmd := "", "", ""
	applyHeadlessFlagEnvFallbacks(map[string]bool{}, &headless, &headlessCmd, &cliCmd)
	if headless != "grok" {
		t.Fatalf("headless env fallback=%q", headless)
	}
	if headlessCmd != "my-agent --prompt {prompt}" || cliCmd != headlessCmd {
		t.Fatalf("cmd env fallback headless=%q cli=%q", headlessCmd, cliCmd)
	}

	headless, headlessCmd, cliCmd = "explicit", "explicit-cmd", "explicit-cli-cmd"
	applyHeadlessFlagEnvFallbacks(map[string]bool{"headless": true, "headless-cmd": true, "cli-cmd": true}, &headless, &headlessCmd, &cliCmd)
	if headless != "explicit" || headlessCmd != "explicit-cmd" || cliCmd != "explicit-cli-cmd" {
		t.Fatalf("explicit flags overwritten by env: %q %q %q", headless, headlessCmd, cliCmd)
	}
}

func TestConnectHelpDocumentsThreeConnectionModes(t *testing.T) {
	var out, errBuf bytes.Buffer
	code := runCLI([]string{"help", "connect"}, &out, &errBuf)
	if code != 0 {
		t.Fatalf("help connect exited %d stderr=%q", code, errBuf.String())
	}
	text := out.String()
	for _, want := range []string{
		"Herdr Bridge",
		"Headless CLI",
		"ACP",
		"--headless",
		"--headless-cmd",
		"--cli-cmd",
		"grok",
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("connect help missing %q:\n%s", want, text)
		}
	}
}

func TestConnectRejectsConflictingCLISelectors(t *testing.T) {
	stateDir := t.TempDir()
	var out, errBuf bytes.Buffer
	code := runCLI([]string{
		"--broker-url", "http://127.0.0.1:7899",
		"--state-dir", stateDir,
		"connect", "--cli", "claude", "--headless", "codex",
	}, &out, &errBuf)
	if code != 1 {
		t.Fatalf("expected exit 1 for conflicting selectors, got %d stdout=%q stderr=%q", code, out.String(), errBuf.String())
	}
	if !strings.Contains(errBuf.String(), "conflict") {
		t.Fatalf("expected clear conflict error, got %q", errBuf.String())
	}
}

func TestHeadlessConnectWrapsCoreMiddleware(t *testing.T) {
	ag := &connect.CLIAgent{CLI: "custom", CustomCmd: "/bin/echo hi"}
	wrapped := wrapConnectHandler(nil, ag, nil, connect.AsyncReceptionConfig{
		Enabled:       true,
		AutoSplitTask: true,
		SplitDelay:    60 * time.Second,
	}, true)
	if _, ok := wrapped.(*connect.CoreMiddleware); !ok {
		t.Fatalf("headless CLI agent not wrapped in CoreMiddleware: %T", wrapped)
	}
}
