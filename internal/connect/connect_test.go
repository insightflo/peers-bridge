package connect

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestBuildCLIInvocationShapes(t *testing.T) {
	tests := []struct {
		cli  string
		want []string
	}{
		{"claude", []string{"claude", "-p", "--output-format", "json", "--append-system-prompt", "persona", "--model", "m", "--permission-mode", "bypassPermissions", "--resume", "s", "--", "prompt"}},
		{"codex", []string{"codex", "exec", "resume", "s", "--json", "--skip-git-repo-check", "-o", "out", "--model", "m", "--dangerously-bypass-approvals-and-sandbox", "-"}},
		{"agy", []string{"agy", "--output-format", "json", "--disable-slash-commands", "--model", "m", "--resume", "s", "--dangerously-skip-permissions", "-p", "prompt"}},
		{"pi", []string{"pi", "--mode", "json", "-p", "--session", "sf", "--append-system-prompt", "persona", "--model", "m", "--", "prompt"}},
		{"gemini", []string{"gemini", "--output-format", "json", "--model", "m", "--resume", "s", "--yolo", "-p", "prompt"}},
		{"opencode", []string{"opencode", "run", "--format", "json", "--model", "m", "--session", "s", "--dangerously-skip-permissions", "--", "prompt"}},
	}
	for _, tt := range tests {
		inv, err := BuildCLIInvocation(tt.cli, "prompt", "/tmp", "persona", "m", "s", true, "out", "sf")
		if err != nil {
			t.Fatalf("%s: %v", tt.cli, err)
		}
		if strings.Join(inv.Argv, "\x00") != strings.Join(tt.want, "\x00") {
			t.Errorf("%s argv=%v want %v", tt.cli, inv.Argv, tt.want)
		}
		if tt.cli == "codex" && inv.StdinText != "prompt" {
			t.Errorf("codex stdin missing")
		}
		if tt.cli == "gemini" && inv.Env["GEMINI_CLI_TRUST_WORKSPACE"] != "true" {
			t.Errorf("gemini env missing")
		}
	}
}

func TestParseCLIOutput(t *testing.T) {
	if r := ParseCLIOutput("claude", `{"result":"hello","session_id":"s"}`, ``); r.Text != "hello" || r.SessionID != "s" || r.IsError {
		t.Fatalf("claude %+v", r)
	}
	if r := ParseCLIOutput("codex", `{"type":"thread.started","thread_id":"t"}`, "answer"); r.Text != "answer" || r.SessionID != "t" {
		t.Fatalf("codex %+v", r)
	}
	if r := ParseCLIOutput("agy", `{"response":"ok","conversation_id":"c","status":"success"}`, ``); r.Text != "ok" || r.SessionID != "c" {
		t.Fatalf("agy %+v", r)
	}
	if r := ParseCLIOutput("pi", `{"type":"turn_end","message":{"role":"assistant","content":[{"text":"pi answer"}]}}`, ``); r.Text != "pi answer" {
		t.Fatalf("pi %+v", r)
	}
	if r := ParseCLIOutput("gemini", `{"response":"gem","session_id":"g"}`, ``); r.Text != "gem" || r.SessionID != "g" {
		t.Fatalf("gemini %+v", r)
	}
	if r := ParseCLIOutput("opencode", `{"type":"message_part","sessionID":"o","part":{"type":"text","text":"op"}}`, ``); r.Text != "op" || r.SessionID != "o" {
		t.Fatalf("opencode %+v", r)
	}
}

func TestOpenBotSanitizeFind(t *testing.T) {
	raw := json.RawMessage(`[{"id":"a","name":"Alpha"},{"id":"a","name":"Duplicate"},{"id":"b","name":"Beta"}]`)
	agents := SanitiseAgents(raw)
	if len(agents) != 2 {
		t.Fatalf("agents=%v", agents)
	}
	a, err := FindAgent(raw, "alpha")
	if err != nil || a["id"] != "a" {
		t.Fatalf("find=%v err=%v", a, err)
	}
	if _, err := FindAgent(raw, "missing"); err == nil {
		t.Fatal("missing should fail")
	}
}

func TestOpenBotAPIAndDelivery(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "url"), []byte(""), 0600)
	os.WriteFile(filepath.Join(dir, "token"), []byte("tok"), 0600)
	var authed bool
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		authed = r.Header.Get("Authorization") == "Bearer tok"
		if r.URL.Path == "/v1/agents" {
			fmt.Fprint(w, `[{"id":"a","name":"Alpha"}]`)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/messages") {
			fmt.Fprint(w, `{"deliveries":[{"id":"d1","recipientAgentId":"a"}]}`)
			return
		}
		if strings.Contains(r.URL.Path, "/deliveries/") {
			fmt.Fprint(w, `{"status":"completed"}`)
			return
		}
		w.WriteHeader(404)
	}))
	defer ts.Close()
	os.WriteFile(filepath.Join(dir, "url"), []byte(ts.URL), 0600)
	c := NewOpenBotClient("", "", dir, "api")
	agents, err := c.ListAgents(context.Background())
	if err != nil || len(agents) != 1 || !authed {
		t.Fatalf("agents=%v err=%v auth=%v", agents, err, authed)
	}
	id, err := c.Send(context.Background(), "alpha", "hello", "mid")
	if err != nil || id != "a" || c.LastDeliveryID != "d1" {
		t.Fatalf("send id=%q delivery=%q err=%v", id, c.LastDeliveryID, err)
	}
	st, err := c.DeliveryStatus(context.Background(), "a", "d1")
	if err != nil || st != "completed" {
		t.Fatalf("status=%q err=%v", st, err)
	}
}

func TestHerdrHelpers(t *testing.T) {
	if !IsLiveTerminal(HcTerminal{State: "live"}) {
		t.Fatal("live")
	}
	if !IsBusyTerminal(HcTerminal{Status: "working"}) {
		t.Fatal("busy")
	}
	if got := ExtractHcReply("before", "before\nanswer"); got != "answer" {
		t.Fatalf("reply=%q", got)
	}
	if got := StripAlreadySentReply("echo answer", "echo"); got != "answer" {
		t.Fatalf("strip=%q", got)
	}
}

func TestGrokRoutingAndHTML(t *testing.T) {
	human := hub.Message{ID: 1, FromID: "human", FromKind: "human", Text: "hi"}
	bot := hub.Message{ID: 2, FromID: "otherbot", FromKind: "peer", RoomID: "peer:x", Text: "quota error"}
	if !IsHumanSender(human) || IsHumanSender(bot) {
		t.Fatal("human classification")
	}
	if !IsBotPeerDM(bot) || IsBotPeerDM(human) {
		t.Fatal("bot dm classification")
	}
	if !ShouldSuppressBotAlert("quota exceeded") {
		t.Fatal("quota suppression")
	}
	if !AntiLoopAllow("k", time.Second) {
		t.Fatal("first loop should allow")
	}
	if AntiLoopAllow("k", time.Second) {
		t.Fatal("duplicate loop should suppress")
	}
	md := HTMLTablesToMarkdown(`<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>`)
	if !strings.Contains(md, "| A | B |") || !strings.Contains(md, "| --- | --- |") {
		t.Fatalf("md=%q", md)
	}
	if MonotonicAnchor([]int64{1, 9, 3}) != 9 {
		t.Fatal("anchor")
	}
}

func TestOpenAIService(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer key" {
			t.Errorf("missing api key")
		}
		fmt.Fprint(w, `{"choices":[{"message":{"content":"answer"}}]}`)
	}))
	defer ts.Close()
	s := NewOpenAIService(ServiceBridgeConfig{Endpoint: ts.URL, APIKey: "key", Model: "m"})
	got, err := s.Complete(context.Background(), []map[string]string{{"role": "user", "content": "hi"}})
	if err != nil || got != "answer" {
		t.Fatalf("got=%q err=%v", got, err)
	}
}

func TestStateStore(t *testing.T) {
	s := NewStateStore(t.TempDir())
	s.SetSession("agent", "room", map[string]string{"session_id": "x"})
	if got := s.Session("agent", "room")["session_id"]; got != "x" {
		t.Fatalf("session=%q", got)
	}
	s.ResetSession("agent", "room")
	if got := s.Session("agent", "room")["session_id"]; got != "" {
		t.Fatalf("reset session=%q", got)
	}
}
