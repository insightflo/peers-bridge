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
