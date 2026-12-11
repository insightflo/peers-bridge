package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/connect"
	"github.com/insightflo/peers-bridge/internal/hub"
)

const envACPCLIWantHelper = "GO_WANT_ACP_CLI_HELPER"

// TestACPCLIHelperProcess serves a minimal deterministic ACP stdio server when
// invoked by CLI integration tests with GO_WANT_ACP_CLI_HELPER=1.
func TestACPCLIHelperProcess(t *testing.T) {
	if os.Getenv(envACPCLIWantHelper) != "1" {
		return
	}
	reader := bufio.NewReader(os.Stdin)
	seq := 0
	for {
		line, err := reader.ReadBytes('\n')
		trimmed := strings.TrimSpace(string(line))
		if trimmed != "" {
			var msg struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
				Params json.RawMessage `json:"params"`
			}
			if json.Unmarshal([]byte(trimmed), &msg) == nil {
				switch msg.Method {
				case "initialize":
					resp, _ := json.Marshal(map[string]any{
						"jsonrpc": "2.0",
						"id":      msg.ID,
						"result":  map[string]any{"protocolVersion": 1},
					})
					fmt.Fprintln(os.Stdout, string(resp))
				case "session/new":
					seq++
					resp, _ := json.Marshal(map[string]any{
						"jsonrpc": "2.0",
						"id":      msg.ID,
						"result":  map[string]any{"sessionId": fmt.Sprintf("cli-sess-%d", seq)},
					})
					fmt.Fprintln(os.Stdout, string(resp))
				case "session/prompt":
					var p struct {
						SessionID string `json:"sessionId"`
						Prompt    []struct {
							Text string `json:"text"`
						} `json:"prompt"`
					}
					_ = json.Unmarshal(msg.Params, &p)
					text := ""
					for _, item := range p.Prompt {
						text += item.Text
					}
					note, _ := json.Marshal(map[string]any{
						"jsonrpc": "2.0",
						"method":  "session/update",
						"params": map[string]any{
							"sessionId": p.SessionID,
							"update": map[string]any{
								"sessionUpdate": "agent_message_chunk",
								"content": map[string]any{
									"type": "text",
									"text": "cli-acp-reply:" + text,
								},
							},
						},
					})
					fmt.Fprintln(os.Stdout, string(note))
					resp, _ := json.Marshal(map[string]any{
						"jsonrpc": "2.0",
						"id":      msg.ID,
						"result":  map[string]any{"stopReason": "end_turn"},
					})
					fmt.Fprintln(os.Stdout, string(resp))
				}
			}
		}
		if err != nil {
			break
		}
	}
	os.Exit(0)
}

func TestACPBoolFlagIsNormalized(t *testing.T) {
	if !boolFlags["acp"] {
		t.Fatal("expected boolFlags[\"acp\"] to be true")
	}
	norm := normalizeArgs([]string{"connect", "--acp", "--acp-cmd", "opencode", "--acp-args", "acp --stdio"})
	joined := strings.Join(norm, " ")
	for _, want := range []string{"--acp", "--acp-cmd opencode", "--acp-args acp --stdio"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("normalized args missing %q: %v", want, norm)
		}
	}
}

func TestACPConnectFlagsParsingAndEnvFallbacks(t *testing.T) {
	t.Setenv("PEERS_ACP_CMD", "/usr/local/bin/env-acp")
	t.Setenv("PEERS_ACP_ARGS", "acp --model fast")
	t.Setenv("PEERS_ACP_TIMEOUT", "90s")

	// 1. Env fallback when flags are omitted.
	var af acpConnectFlags
	fs := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	registerACPConnectFlags(fs, &af)
	if err := fs.Parse(normalizeArgsForFlagSet(nil, fs)); err != nil {
		t.Fatal(err)
	}
	explicit := map[string]bool{}
	fs.Visit(func(f *flag.Flag) { explicit[f.Name] = true })
	if err := applyACPFlagEnvFallbacks(explicit, &af); err != nil {
		t.Fatalf("applyACPFlagEnvFallbacks(env): %v", err)
	}
	if af.cmd != "/usr/local/bin/env-acp" || af.args != "acp --model fast" || af.timeout != 90*time.Second {
		t.Fatalf("env fallbacks mismatch: %+v", af)
	}

	// 2. Explicit flags override environment variables.
	var af2 acpConnectFlags
	fs2 := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs2.SetOutput(io.Discard)
	registerACPConnectFlags(fs2, &af2)
	args := []string{
		"--acp-cmd", "my-acp-cli",
		"--acp-args", "--serve --quiet",
		"--acp-timeout", "2m",
	}
	if err := fs2.Parse(normalizeArgsForFlagSet(args, fs2)); err != nil {
		t.Fatal(err)
	}
	explicit2 := map[string]bool{}
	fs2.Visit(func(f *flag.Flag) { explicit2[f.Name] = true })
	if err := applyACPFlagEnvFallbacks(explicit2, &af2); err != nil {
		t.Fatalf("applyACPFlagEnvFallbacks(explicit): %v", err)
	}
	if af2.cmd != "my-acp-cli" || af2.args != "--serve --quiet" || af2.timeout != 2*time.Minute {
		t.Fatalf("explicit flags mismatch: %+v", af2)
	}

	// 3. Default timeout when neither flag nor env is set.
	t.Setenv("PEERS_ACP_CMD", "")
	t.Setenv("PEERS_ACP_ARGS", "")
	t.Setenv("PEERS_ACP_TIMEOUT", "")
	var af3 acpConnectFlags
	fs3 := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs3.SetOutput(io.Discard)
	registerACPConnectFlags(fs3, &af3)
	if err := fs3.Parse(nil); err != nil {
		t.Fatal(err)
	}
	if err := applyACPFlagEnvFallbacks(map[string]bool{}, &af3); err != nil {
		t.Fatalf("applyACPFlagEnvFallbacks(default): %v", err)
	}
	if af3.timeout != connect.DefaultACPTimeout {
		t.Fatalf("default timeout = %v, want %v", af3.timeout, connect.DefaultACPTimeout)
	}

	// 4. Invalid PEERS_ACP_TIMEOUT returns a clear error.
	t.Setenv("PEERS_ACP_TIMEOUT", "not-a-duration")
	var af4 acpConnectFlags
	fs4 := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs4.SetOutput(io.Discard)
	registerACPConnectFlags(fs4, &af4)
	_ = fs4.Parse(nil)
	if err := applyACPFlagEnvFallbacks(map[string]bool{}, &af4); err == nil {
		t.Fatal("expected error for invalid PEERS_ACP_TIMEOUT")
	}
}

func TestACPConnectMissingCmdReturnsErrorExitOne(t *testing.T) {
	t.Setenv("PEERS_ACP_CMD", "")
	t.Setenv("PEERS_ACP_ARGS", "")
	t.Setenv("PEERS_ACP_TIMEOUT", "")

	var out, errBuf bytes.Buffer
	code := cmdConnectWithIO(
		context.Background(),
		nil,
		config.Config{Name: "acp-missing", StateDir: t.TempDir()},
		[]string{"--acp"},
		&out,
		&errBuf,
	)
	if code != 1 {
		t.Fatalf("expected exit code 1 when --acp-cmd is missing, got %d (stderr=%q)", code, errBuf.String())
	}
	if !strings.Contains(errBuf.String(), "--acp-cmd") || !strings.Contains(errBuf.String(), "PEERS_ACP_CMD") {
		t.Fatalf("expected error mentioning --acp-cmd and PEERS_ACP_CMD, got %q", errBuf.String())
	}
}

func TestACPConnectOnceEndToEndCLIWiring(t *testing.T) {
	t.Setenv(envACPCLIWantHelper, "1")
	t.Setenv("PEERS_ACP_CMD", "")
	t.Setenv("PEERS_ACP_ARGS", "")
	t.Setenv("PEERS_ACP_TIMEOUT", "")

	var mu sync.Mutex
	var sent []map[string]any
	polled := false

	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "acp-cli-peer"})
		case "/heartbeat", "/activity":
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case "/poll-messages":
			mu.Lock()
			firstPoll := !polled
			polled = true
			mu.Unlock()
			if firstPoll {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"messages": []map[string]any{
						{
							"id":      77,
							"from_id": "human",
							"to_id":   "acp-cli-peer",
							"room_id": "direct:human",
							"text":    "ping via cli",
						},
					},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"messages": []any{}})
		case "/send-message":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			sent = append(sent, body)
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	}))
	defer hubSrv.Close()

	cfg := config.Config{
		BrokerURL:  hubSrv.URL,
		BrokerAuth: "Bearer test",
		Name:       "acp-cli",
		StateDir:   t.TempDir(),
	}
	hc := hub.New(cfg)

	var out, errBuf bytes.Buffer
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	code := cmdConnectWithIO(
		ctx,
		hc,
		cfg,
		[]string{
			"--acp",
			"--once",
			"--acp-cmd", os.Args[0],
			"--acp-args", "-test.run=^TestACPCLIHelperProcess$",
			"--acp-timeout", "10s",
			"--cwd", t.TempDir(),
		},
		&out,
		&errBuf,
	)
	if code != 0 {
		t.Fatalf("cmdConnectWithIO(--acp --once) exited %d, stderr=%q", code, errBuf.String())
	}

	mu.Lock()
	defer mu.Unlock()
	if len(sent) != 1 {
		t.Fatalf("expected 1 reply posted to hub, got %d: %+v", len(sent), sent)
	}
	if sent[0]["room_id"] != "direct:human" || sent[0]["to_id"] != "human" {
		t.Fatalf("unexpected reply routing: %+v", sent[0])
	}
	text, _ := sent[0]["text"].(string)
	if !strings.Contains(text, "cli-acp-reply:") || !strings.Contains(text, "ping via cli") {
		t.Fatalf("unexpected reply text: %q", text)
	}
}
