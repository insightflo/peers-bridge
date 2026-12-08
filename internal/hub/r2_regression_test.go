package hub

import (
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
)

func TestR2PeerIDConcurrentAccess(t *testing.T) {
	c := testClient("http://example.invalid")
	defer c.close()
	done := make(chan struct{})
	for i := 0; i < 4; i++ {
		go func(i int) {
			for j := 0; j < 100; j++ {
				_ = c.SavePeerID(fmt.Sprintf("p-%d-%d", i, j))
			}
			done <- struct{}{}
		}(i)
	}
	for i := 0; i < 4; i++ {
		go func() {
			for j := 0; j < 200; j++ {
				_ = c.PeerID()
			}
			done <- struct{}{}
		}()
	}
	for i := 0; i < 8; i++ {
		<-done
	}
}

func TestR2SSE410ClearsPersistedPeerID(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(410)
		fmt.Fprint(w, "peer_revoked")
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	if err := c.SavePeerID("revoked-peer"); err != nil {
		t.Fatal(err)
	}
	err := c.StreamEvents(context.Background(), "revoked-peer", func(Event) {})
	if !IsHTTPStatus(err, 410) {
		t.Fatalf("stream err=%v", err)
	}
	if got := c.PeerID(); got != "" {
		t.Fatalf("410 did not clear persisted peer id, got %q", got)
	}
}

func TestR2SSEReconnectUsesCurrentPeerID(t *testing.T) {
	var mu sync.Mutex
	var ids []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		ids = append(ids, r.URL.Query().Get("id"))
		mu.Unlock()
		// Close the SSE response immediately so StreamEvents exercises its
		// reconnect path rather than a single long-lived connection.
		w.Header().Set("Content-Type", "text/event-stream")
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	if err := c.SavePeerID("old-peer"); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- c.StreamEvents(ctx, "hint-peer", func(Event) {}) }()
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(ids)
		mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := c.SavePeerID("new-peer"); err != nil {
		t.Fatal(err)
	}
	for time.Now().Before(deadline) {
		mu.Lock()
		seenNew := len(ids) >= 2 && ids[len(ids)-1] == "new-peer"
		copyIDs := append([]string(nil), ids...)
		mu.Unlock()
		if seenNew {
			cancel()
			<-done
			return
		}
		_ = copyIDs
		time.Sleep(20 * time.Millisecond)
	}
	mu.Lock()
	defer mu.Unlock()
	t.Fatalf("reconnect did not use current peer id; ids=%v", ids)
}

func TestR2OpenBotHostRegistersPIDZero(t *testing.T) {
	var payload map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/register" {
			w.WriteHeader(404)
			return
		}
		b, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(b, &payload)
		fmt.Fprint(w, `{"id":"host"}`)
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	c.Kind = "openbot-host"
	c.PID = 12345
	if _, err := c.Register(context.Background()); err != nil {
		t.Fatal(err)
	}
	if payload["kind"] != "openbot-host" || payload["pid"].(float64) != 0 {
		t.Fatalf("openbot-host registration payload=%v", payload)
	}
}

func TestR2UpdateTaskAssigneesArray(t *testing.T) {
	var payload map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(b, &payload)
		fmt.Fprint(w, `{"ok":true}`)
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	if _, err := c.UpdateTaskWithAssignees(context.Background(), 7, map[string]string{"status": "done"}, []string{"a", "b"}); err != nil {
		t.Fatal(err)
	}
	arr, ok := payload["assignees"].([]any)
	if !ok || len(arr) != 2 || arr[0] != "a" || arr[1] != "b" {
		t.Fatalf("assignees payload=%v", payload)
	}
}

func TestR2ActivityDetailRuneSafe(t *testing.T) {
	var payload map[string]any
	var registerCount int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			atomic.AddInt32(&registerCount, 1)
			fmt.Fprint(w, `{"id":"me"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/activity":
			b, _ := io.ReadAll(r.Body)
			_ = json.Unmarshal(b, &payload)
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	long := strings.Repeat("한", 130)
	if _, err := c.SetActivity(context.Background(), "working", long); err != nil {
		t.Fatal(err)
	}
	detail, _ := payload["activity_detail"].(string)
	if len([]rune(detail)) != 120 {
		t.Fatalf("detail rune length=%d", len([]rune(detail)))
	}
	for _, r := range detail {
		if r != '한' {
			t.Fatalf("invalid utf8 truncation produced replacement/other rune: %q", detail)
		}
	}
}

func TestR2LoadPeerIDValidatesStateAlias(t *testing.T) {
	writeState := func(t *testing.T, dir, body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, "state.json"), []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	peerIDWithState := func(t *testing.T, body string) string {
		t.Helper()
		c := testClient("http://example.invalid")
		defer c.close()
		writeState(t, c.dir, body)
		return c.PeerID()
	}

	if got := peerIDWithState(t, `{"peer_id":"shared-peer","alias":"other-bot"}`); got != "" {
		t.Fatalf("mismatched state alias loaded peer id %q", got)
	}
	if got := peerIDWithState(t, `{"peer_id":"matching-peer","alias":"TESTER"}`); got != "matching-peer" {
		t.Fatalf("case-insensitive matching state alias got %q", got)
	}
	if got := peerIDWithState(t, `{"peer_id":"legacy-peer"}`); got != "legacy-peer" {
		t.Fatalf("legacy state without alias got %q", got)
	}

	c := testClient("http://example.invalid")
	defer c.close()
	if err := c.SavePeerID("saved-peer"); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(c.dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	var state map[string]any
	if err := json.Unmarshal(b, &state); err != nil {
		t.Fatal(err)
	}
	if state["alias"] != "tester" {
		t.Fatalf("saved state alias=%v", state["alias"])
	}
}

func TestR2HeartbeatPreservesExplicitEmptyAgents(t *testing.T) {
	var mu sync.Mutex
	var bodies []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/heartbeat" {
			w.WriteHeader(404)
			return
		}
		b, _ := io.ReadAll(r.Body)
		mu.Lock()
		bodies = append(bodies, string(b))
		mu.Unlock()
		fmt.Fprint(w, `{"ok":true}`)
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	c.SetAgents(nil)
	if _, err := c.Heartbeat(context.Background(), "peer-1", "", ""); err != nil {
		t.Fatal(err)
	}
	c.SetAgents([]AgentSpec{})
	if snapshot := c.AgentsSnapshot(); snapshot == nil {
		t.Fatal("AgentsSnapshot turned an explicitly empty agents slice into nil")
	}
	if _, err := c.Heartbeat(context.Background(), "peer-1", "", ""); err != nil {
		t.Fatal(err)
	}

	mu.Lock()
	if len(bodies) != 2 {
		mu.Unlock()
		t.Fatalf("heartbeat body count=%d", len(bodies))
	}
	nilBody, emptyBody := bodies[0], bodies[1]
	mu.Unlock()

	var nilPayload map[string]any
	if err := json.Unmarshal([]byte(nilBody), &nilPayload); err != nil {
		t.Fatal(err)
	}
	if value, exists := nilPayload["agents"]; exists {
		t.Fatalf("nil agents should omit heartbeat agents field, got %v in %s", value, nilBody)
	}
	if !strings.Contains(emptyBody, `"agents":[]`) {
		t.Fatalf("explicit empty agents should marshal as agents:[], body=%s", emptyBody)
	}
	if strings.Contains(emptyBody, `"agents":null`) {
		t.Fatalf("explicit empty agents marshaled as null, body=%s", emptyBody)
	}
	var emptyPayload map[string]any
	if err := json.Unmarshal([]byte(emptyBody), &emptyPayload); err != nil {
		t.Fatal(err)
	}
	agents, exists := emptyPayload["agents"].([]any)
	if !exists || len(agents) != 0 {
		t.Fatalf("heartbeat agents payload=%v body=%s", emptyPayload["agents"], emptyBody)
	}
}
