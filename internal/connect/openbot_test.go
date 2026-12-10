package connect

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestOpenBotTransportEnvSelection(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("OPENBOT_TRANSPORT", "api")
	if got := NewOpenBotClient("", "", dir, "").Transport; got != "api" {
		t.Fatalf("env api transport=%q", got)
	}
	t.Setenv("OPENBOT_TRANSPORT", " CLI ")
	if got := NewOpenBotClient("", "", dir, "").Transport; got != "cli" {
		t.Fatalf("env cli transport=%q", got)
	}
	t.Setenv("OPENBOT_TRANSPORT", "unexpected")
	if got := NewOpenBotClient("", "", dir, "").Transport; got != "auto" {
		t.Fatalf("invalid env transport=%q", got)
	}
	t.Setenv("OPENBOT_TRANSPORT", "api")
	if got := NewOpenBotClient("", "", dir, "cli").Transport; got != "cli" {
		t.Fatalf("explicit transport=%q", got)
	}
}

func TestOpenBotAgentsRefreshIntervalEnv(t *testing.T) {
	t.Setenv("OPENBOT_AGENTS_REFRESH_SECONDS", "1")
	if got := openBotAgentsRefreshInterval(); got != time.Second {
		t.Fatalf("one second interval=%v", got)
	}
	t.Setenv("OPENBOT_AGENTS_REFRESH_SECONDS", "invalid")
	if got := openBotAgentsRefreshInterval(); got != 300*time.Second {
		t.Fatalf("invalid interval=%v", got)
	}
	t.Setenv("OPENBOT_AGENTS_REFRESH_SECONDS", "0")
	if got := openBotAgentsRefreshInterval(); got != 300*time.Second {
		t.Fatalf("zero interval=%v", got)
	}
}

func TestDynamicOpenBotAgentsRefreshThrottleAndFailurePreservesAgents(t *testing.T) {
	var calls int32
	var fail int32
	openbotTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/agents" {
			w.WriteHeader(404)
			return
		}
		atomic.AddInt32(&calls, 1)
		if atomic.LoadInt32(&fail) != 0 {
			w.WriteHeader(500)
			fmt.Fprint(w, `{"error":"openbot unavailable"}`)
			return
		}
		fmt.Fprint(w, `[{"id":"agent-a","name":"Alpha"}]`)
	}))
	defer openbotTS.Close()

	hc := hub.New(config.Config{BrokerURL: "http://127.0.0.1:1", Name: "OpenBot-Mac", StateDir: t.TempDir()})
	ob := NewOpenBotClient("", "", t.TempDir(), "api")
	ob.APIURL = openbotTS.URL
	host := NewDynamicOpenBotHost(hc, ob, "OpenBot-Mac")
	host.AgentsRefreshInterval = time.Hour
	host.AgentsFailureRetryCooldown = 5 * time.Millisecond

	if err := host.refreshAgentsDue(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("initial calls=%d", got)
	}
	if err := host.refreshAgentsDue(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("throttled calls=%d", got)
	}

	atomic.StoreInt32(&fail, 1)
	host.mu.Lock()
	host.lastAgentsRefresh = time.Time{}
	host.mu.Unlock()
	if err := host.refreshAgentsDue(context.Background()); err == nil {
		t.Fatal("expected refresh failure")
	}
	if got := atomic.LoadInt32(&calls); got != 2 {
		t.Fatalf("failure calls=%d", got)
	}
	status, backendErr := hc.BackendHealth()
	if status != "degraded" || backendErr == "" {
		t.Fatalf("failure backend health=(%q,%q)", status, backendErr)
	}
	if err := host.refreshAgentsDue(context.Background()); err != nil {
		t.Fatalf("failure retry cooldown should suppress without error: %v", err)
	}
	if got := atomic.LoadInt32(&calls); got != 2 {
		t.Fatalf("failure retry cooldown calls=%d", got)
	}
	host.mu.RLock()
	agents := append([]openBotAgentInfo(nil), host.agents...)
	host.mu.RUnlock()
	if len(agents) != 1 || agents[0].ID != "agent-a" || agents[0].Name != "Alpha" {
		t.Fatalf("agents were not preserved: %+v", agents)
	}
	sharedAgents := hc.AgentsSnapshot()
	if len(sharedAgents) != 1 || sharedAgents[0].ID != "agent-a" {
		t.Fatalf("hub agents were not preserved: %+v", sharedAgents)
	}

	atomic.StoreInt32(&fail, 0)
	time.Sleep(20 * time.Millisecond)
	if err := host.refreshAgentsDue(context.Background()); err != nil {
		t.Fatalf("failure cooldown retry: %v", err)
	}
	if got := atomic.LoadInt32(&calls); got != 3 {
		t.Fatalf("retry success calls=%d", got)
	}
	status, backendErr = hc.BackendHealth()
	if status != "ok" || backendErr != "" {
		t.Fatalf("success backend health=(%q,%q)", status, backendErr)
	}
}

func TestFormatOpenBotPeerPromptDisplayNameHostAlias(t *testing.T) {
	prompt := FormatOpenBotPeerPrompt(hub.Message{
		FromID: "peer-1", FromAlias: "ceo", FromDisplayName: "CEO Kim", FromHostAlias: "Mac-A1",
		FromKind: "peer", Text: "hello",
	}, "오대표")
	if !strings.Contains(prompt, "from_name: CEO Kim (Mac-A1)\nfrom_alias: ceo\n") {
		t.Fatalf("display-name header missing:\n%s", prompt)
	}
	sameAlias := FormatOpenBotPeerPrompt(hub.Message{
		FromID: "peer-1", FromAlias: "ceo", FromDisplayName: "ceo", FromHostAlias: "Mac-A1",
		FromKind: "peer", Text: "hello",
	}, "")
	if strings.Contains(sameAlias, "from_name:") {
		t.Fatalf("same-alias prompt unexpectedly contains from_name:\n%s", sameAlias)
	}
}
