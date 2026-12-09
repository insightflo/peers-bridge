package connect

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func writeHermesFixture(t *testing.T, dir, profileYAML, configYAML, envText string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if profileYAML != "" {
		if err := os.WriteFile(filepath.Join(dir, "profile.yaml"), []byte(profileYAML), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if configYAML != "" {
		if err := os.WriteFile(filepath.Join(dir, "config.yaml"), []byte(configYAML), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if envText != "" {
		if err := os.WriteFile(filepath.Join(dir, ".env"), []byte(envText), 0600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestDiscoverHermesProfilesScansMetadataAndFilters(t *testing.T) {
	home := t.TempDir()
	writeHermesFixture(t, home,
		"display_name: Renamed Primary\ndescription: Main assistant\nui_meta:\n  hermes-bots:\n    title: Chief Bot\n",
		"model:\n  default: claude-sonnet-4-6\n  provider: anthropic\nplatforms:\n  api_server:\n    port: 9101\n",
		"API_SERVER_KEY=default-secret-123456\nAPI_SERVER_HOST=127.0.0.1\n",
	)

	coder := filepath.Join(home, "profiles", "coder")
	writeHermesFixture(t, coder,
		"display_name: Friendly Coder\ndescription: Writes code\nui_meta:\n  hermes-bots:\n    title: Code Boss\n",
		"model:\n  default: gpt-5\nplatforms:\n  api_server:\n    host: 0.0.0.0\n    port: 9102\n",
		"export API_SERVER_KEY=\"coder-secret-123456\"\n",
	)
	writeHermesFixture(t, filepath.Join(home, "profiles", "hermes"),
		"display_name: Real Hermes\n", "", "API_SERVER_KEY=hermes-secret-123456\n")
	writeHermesFixture(t, filepath.Join(home, "profiles", "parked"),
		"", "", "")
	if err := os.WriteFile(filepath.Join(home, "profiles", "parked", "gateway.parked"), []byte("parked"), 0600); err != nil {
		t.Fatal(err)
	}
	writeHermesFixture(t, filepath.Join(home, "profiles", "standalone"),
		"", "gateway:\n  standalone: true\n", "")
	writeHermesFixture(t, filepath.Join(home, "profiles", "bad name"), "", "", "")
	writeHermesFixture(t, filepath.Join(home, "profiles", "gone"), "", "", "")
	if err := os.WriteFile(filepath.Join(home, "profiles", "gone", ".deleted"), []byte("deleted"), 0600); err != nil {
		t.Fatal(err)
	}

	profiles, err := DiscoverHermesProfiles(home, "", "", nil)
	if err != nil {
		t.Fatal(err)
	}
	byName := map[string]HermesProfile{}
	for _, p := range profiles {
		byName[p.Name] = p
	}
	for _, name := range []string{"default", "coder", "hermes"} {
		if _, ok := byName[name]; !ok {
			t.Fatalf("missing profile %q in %#v", name, profiles)
		}
	}
	for _, name := range []string{"parked", "standalone", "bad name", "gone"} {
		if _, ok := byName[name]; ok {
			t.Fatalf("filtered profile %q was returned", name)
		}
	}

	def := byName["default"]
	if def.Handle != "default" {
		t.Fatalf("default profile handle = %q, want default because profiles/hermes exists", def.Handle)
	}
	if def.BotTitle != "Chief Bot" || def.DisplayName != "Chief Bot" || def.Description != "Main assistant" {
		t.Fatalf("default metadata mismatch: %+v", def)
	}
	if def.Model != "claude-sonnet-4-6" || def.Provider != "anthropic" || def.APIPort != 9101 || def.APIHost != "127.0.0.1" {
		t.Fatalf("default config/env mismatch: %+v", def)
	}
	if def.APIKey != "default-secret-123456" {
		t.Fatalf("default key mismatch")
	}

	cp := byName["coder"]
	if cp.BotTitle != "Code Boss" || cp.DisplayName != "Code Boss" || cp.Description != "Writes code" {
		t.Fatalf("coder metadata mismatch: %+v", cp)
	}
	if cp.APIKey != "coder-secret-123456" || cp.APIHost != "0.0.0.0" || cp.APIPort != 9102 {
		t.Fatalf("coder endpoint/key mismatch: %+v", cp)
	}
	if byName["hermes"].DisplayName != "Real Hermes" {
		t.Fatalf("display_name fallback mismatch: %+v", byName["hermes"])
	}
}

func TestDiscoverHermesProfilesExplicitRemoteAndResolveURL(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "does-not-exist")
	profiles, err := DiscoverHermesProfiles(missing, "", "", []string{"coder"})
	if err != nil {
		t.Fatal(err)
	}
	if len(profiles) != 2 || profiles[0].Name != "default" || profiles[1].Name != "coder" {
		t.Fatalf("explicit remote discovery mismatch: %#v", profiles)
	}
	if profiles[0].Handle != "hermes" || profiles[1].Handle != "coder" {
		t.Fatalf("handle mismatch: %#v", profiles)
	}

	home := t.TempDir()
	writeHermesFixture(t, home, "", "platforms:\n  api_server:\n    host: 127.0.0.1\n    port: 9876\n", "")
	if got := ResolveHermesAPIURL(home, ""); got != "http://127.0.0.1:9876" {
		t.Fatalf("ResolveHermesAPIURL fallback = %q", got)
	}
	if got := ResolveHermesAPIURL(home, "https://gateway.example/"); got != "https://gateway.example" {
		t.Fatalf("explicit URL mismatch: %q", got)
	}
}

func TestHermesClientEnsureBotChatAndProfileURL(t *testing.T) {
	var mu sync.Mutex
	sessionGets := map[string]int{}
	var sawAuth string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		if strings.HasSuffix(r.URL.Path, "/api/sessions") && r.Method == http.MethodGet {
			sessionGets[r.URL.Path]++
			sawAuth = r.Header.Get("Authorization")
			w.Header().Set("Content-Type", "application/json")
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"bot-coder","title":"Bot Chat"}]}`)
			return
		}
		http.NotFound(w, r)
	}))
	defer ts.Close()

	client := NewHermesClient(ts.URL, "fallback-key", HermesProfile{Name: "coder", APIKey: "coder-secret-123456"})
	ctx := context.Background()
	id, err := client.EnsureBotChat(ctx, "coder")
	if err != nil {
		t.Fatal(err)
	}
	if id != "bot-coder" {
		t.Fatalf("session id = %q", id)
	}
	again, err := client.EnsureBotChat(ctx, "coder")
	if err != nil || again != id {
		t.Fatalf("cached EnsureBotChat = %q, %v", again, err)
	}
	if sessionGets["/p/coder/api/sessions"] != 1 {
		t.Fatalf("profile-scoped session lookup count = %#v", sessionGets)
	}
	if sawAuth != "Bearer coder-secret-123456" {
		t.Fatalf("per-profile auth header mismatch: %q", sawAuth)
	}
}

func TestHermesClientRunTurnStreamsEventsAndProgress(t *testing.T) {
	var runPayload map[string]any
	var idempotency string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/sessions":
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"botchat","title":"Bot Chat"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/v1/runs":
			if err := json.NewDecoder(r.Body).Decode(&runPayload); err != nil {
				t.Errorf("decode run payload: %v", err)
			}
			idempotency = r.Header.Get("Idempotency-Key")
			w.WriteHeader(http.StatusAccepted)
			_, _ = fmt.Fprint(w, `{"run_id":"run-1","status":"accepted"}`)
		case r.Method == http.MethodGet && r.URL.Path == "/v1/runs/run-1/events":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"tool.started\",\"tool\":{\"name\":\"search\"}}\n\n")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"run.completed\",\"output\":\"streamed done\"}\n\n")
		case r.Method == http.MethodGet && r.URL.Path == "/v1/runs/run-1":
			_, _ = fmt.Fprint(w, `{"id":"run-1","status":"completed","output":"streamed done"}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer ts.Close()

	client := NewHermesClient(ts.URL, "key", HermesProfile{Name: "default"})
	var progress []struct{ stage, detail string }
	res, err := client.RunTurn(context.Background(), HermesTurnRequest{
		Profile:        "default",
		Input:          "hello",
		IdempotencyKey: "peers-msg-42",
	}, func(stage, detail string) {
		progress = append(progress, struct{ stage, detail string }{stage, detail})
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.Output != "streamed done" || res.RunID != "run-1" || res.Status != "completed" {
		t.Fatalf("turn result mismatch: %+v", res)
	}
	if idempotency != "peers-msg-42" {
		t.Fatalf("idempotency key = %q", idempotency)
	}
	if runPayload["session_id"] != "botchat" || runPayload["input"] != "hello" {
		t.Fatalf("run payload mismatch: %#v", runPayload)
	}
	if len(progress) == 0 || progress[0].stage != "tool.started" || progress[0].detail != "search" {
		t.Fatalf("progress mismatch: %#v", progress)
	}
}

func TestHermesClientRunTurnLegacyFallback(t *testing.T) {
	var chatPayload map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/sessions":
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"botchat","title":"Bot Chat"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/v1/runs":
			http.NotFound(w, r)
		case r.Method == http.MethodPost && r.URL.Path == "/api/sessions/botchat/chat":
			if err := json.NewDecoder(r.Body).Decode(&chatPayload); err != nil {
				t.Errorf("decode chat payload: %v", err)
			}
			_, _ = fmt.Fprint(w, `{"text":"legacy ok"}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer ts.Close()

	client := NewHermesClient(ts.URL, "", HermesProfile{Name: "default"})
	res, err := client.RunTurn(context.Background(), HermesTurnRequest{Profile: "default", Input: "hello"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if res.Output != "legacy ok" || res.Status != "completed" {
		t.Fatalf("legacy result mismatch: %+v", res)
	}
	if chatPayload["message"] != "hello" {
		t.Fatalf("legacy payload mismatch: %#v", chatPayload)
	}
}

func TestHermesClientRunTurnMultimodalAndExtractsGeneratedImage(t *testing.T) {
	png, err := base64.StdEncoding.DecodeString("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
	if err != nil {
		t.Fatal(err)
	}
	att := filepath.Join(t.TempDir(), "pixel.png")
	if err := os.WriteFile(att, png, 0600); err != nil {
		t.Fatal(err)
	}
	var input any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/sessions":
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"botchat","title":"Bot Chat"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/v1/runs":
			var body struct {
				Input any `json:"input"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Errorf("decode run body: %v", err)
			}
			input = body.Input
			w.WriteHeader(http.StatusAccepted)
			_, _ = fmt.Fprint(w, `{"id":"run-img","status":"accepted"}`)
		case r.Method == http.MethodGet && r.URL.Path == "/v1/runs/run-img/events":
			http.NotFound(w, r)
		case r.Method == http.MethodGet && r.URL.Path == "/v1/runs/run-img":
			dataURL := "data:image/png;base64," + base64.StdEncoding.EncodeToString(png)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id":     "run-img",
				"status": "completed",
				"output": "caption ![](" + dataURL + ") done",
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer ts.Close()

	client := NewHermesClient(ts.URL, "", HermesProfile{Name: "default"})
	res, err := client.RunTurn(context.Background(), HermesTurnRequest{Profile: "default", Input: "look", FilePaths: []string{att}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	parts, ok := input.([]any)
	if !ok || len(parts) != 2 {
		t.Fatalf("multimodal input mismatch: %#v", input)
	}
	if len(res.MediaPaths) != 1 {
		t.Fatalf("generated files mismatch: %+v", res)
	}
	b, err := os.ReadFile(res.MediaPaths[0])
	if err != nil || len(b) == 0 {
		t.Fatalf("generated file unreadable: %v", err)
	}
	if strings.Contains(res.Output, "data:image") || !strings.Contains(res.Output, "caption") {
		t.Fatalf("output cleanup mismatch: %q", res.Output)
	}
	_ = os.Remove(res.MediaPaths[0])
}

func TestHermesClientStopRun(t *testing.T) {
	stopped := false
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost && r.URL.Path == "/v1/runs/run-9/stop" {
			stopped = true
			w.WriteHeader(http.StatusNoContent)
			return
		}
		http.NotFound(w, r)
	}))
	defer ts.Close()
	client := NewHermesClient(ts.URL, "", HermesProfile{Name: "default"})
	if err := client.StopRun(context.Background(), "default", "run-9"); err != nil {
		t.Fatal(err)
	}
	if !stopped {
		t.Fatal("stop endpoint was not called")
	}
}

func newTestHubClient(t *testing.T, serverURL string) *hub.Client {
	t.Helper()
	stateDir := t.TempDir()
	if err := config.SecureDir(stateDir); err != nil {
		t.Fatal(err)
	}
	return hub.New(config.Config{BrokerURL: serverURL, BrokerAuth: "Bearer test", Name: "Hermes", StateDir: stateDir})
}

func TestDynamicHermesHostSyncChildPeersRegistersAndPersists(t *testing.T) {
	var mu sync.Mutex
	var registrations []map[string]any
	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost && r.URL.Path == "/register" {
			var payload map[string]any
			if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
				t.Errorf("decode register: %v", err)
			}
			mu.Lock()
			registrations = append(registrations, payload)
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "child-coder", "peer_id": "child-coder"})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}))
	defer hubSrv.Close()

	hc := newTestHubClient(t, hubSrv.URL)
	if err := hc.SavePeerID("host-1"); err != nil {
		t.Fatal(err)
	}
	client := NewHermesClient("http://hermes.invalid", "", HermesProfile{Name: "coder", DisplayName: "Code Boss"})
	host := NewDynamicHermesHost(hc, client, "Hermes")
	host.DiscoverProfiles = func(context.Context) ([]HermesProfile, error) {
		return []HermesProfile{{Name: "coder", DisplayName: "Code Boss"}}, nil
	}
	if err := host.RefreshProfiles(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(registrations) != 1 {
		t.Fatalf("registrations = %#v", registrations)
	}
	reg := registrations[0]
	if reg["kind"] != "openbot" || reg["role"] != "hermes" || reg["agent_id"] != "hermes:coder" || reg["host_id"] != "host-1" {
		t.Fatalf("child registration mismatch: %#v", reg)
	}
	logicalName := fmt.Sprint(reg["logical_name"])
	if logicalName != "code-boss" && logicalName != "hermes-coder" {
		t.Fatalf("child alias mismatch: %#v", reg)
	}
	statePath := filepath.Join(hc.StateDir, "children", "coder", "state.json")
	if _, err := os.Stat(statePath); err != nil {
		t.Fatalf("child state missing: %v", err)
	}
}

func TestDynamicHermesHostProcessMessageRepliesAsChild(t *testing.T) {
	var mu sync.Mutex
	var sent []map[string]any
	var activities []map[string]any
	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		mu.Lock()
		switch r.URL.Path {
		case "/send-message":
			sent = append(sent, payload)
		case "/activity":
			activities = append(activities, payload)
		}
		mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}))
	defer hubSrv.Close()

	hermesSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/p/coder/api/sessions":
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"bot-coder","title":"Bot Chat"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/p/coder/v1/runs":
			w.WriteHeader(http.StatusAccepted)
			_, _ = fmt.Fprint(w, `{"id":"run-coder","status":"accepted"}`)
		case r.Method == http.MethodGet && r.URL.Path == "/p/coder/v1/runs/run-coder/events":
			http.NotFound(w, r)
		case r.Method == http.MethodGet && r.URL.Path == "/p/coder/v1/runs/run-coder":
			_, _ = fmt.Fprint(w, `{"id":"run-coder","status":"completed","output":"coder done"}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer hermesSrv.Close()

	hc := newTestHubClient(t, hubSrv.URL)
	if err := hc.SavePeerID("host-1"); err != nil {
		t.Fatal(err)
	}
	client := NewHermesClient(hermesSrv.URL, "", HermesProfile{Name: "coder"})
	host := NewDynamicHermesHost(hc, client, "Hermes")
	host.updateServed([]hub.ServedPeer{{ID: "child-coder", AgentID: "hermes:coder", Alias: "Hermes-coder"}})
	msg := hub.Message{ID: 42, FromID: "human", ToID: "child-coder", RoomID: "direct:human", Text: "hello"}
	host.processQueuedMessage(context.Background(), hermesQueuedMessage{message: msg, profile: "coder", responder: "child-coder"})
	if len(sent) != 1 {
		t.Fatalf("sent payloads = %#v", sent)
	}
	if sent[0]["from_id"] != "child-coder" || sent[0]["to_id"] != "human" || sent[0]["reply_to_id"] != float64(42) && sent[0]["reply_to_id"] != int64(42) {
		t.Fatalf("reply routing mismatch: %#v", sent[0])
	}
	if !strings.Contains(fmt.Sprint(sent[0]["text"]), "coder done") {
		t.Fatalf("reply text mismatch: %#v", sent[0])
	}
	if len(activities) == 0 {
		t.Fatal("expected activity updates")
	}
}

func TestDynamicHermesHostRoutineReportsAreSeededDedupedAndPersistent(t *testing.T) {
	var mu sync.Mutex
	execID := "exec-1"
	var sent []map[string]any
	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/send-message" {
			var payload map[string]any
			_ = json.NewDecoder(r.Body).Decode(&payload)
			mu.Lock()
			sent = append(sent, payload)
			mu.Unlock()
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}))
	defer hubSrv.Close()

	hermesSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/p/coder/api/jobs" {
			mu.Lock()
			id := execID
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"jobs": []map[string]any{{
				"id": "job-1", "name": "Nightly",
				"latest_execution": map[string]any{"id": id, "status": "completed", "output": "all good"},
			}}})
			return
		}
		http.NotFound(w, r)
	}))
	defer hermesSrv.Close()

	hc := newTestHubClient(t, hubSrv.URL)
	if err := hc.SavePeerID("host-1"); err != nil {
		t.Fatal(err)
	}
	client := NewHermesClient(hermesSrv.URL, "", HermesProfile{Name: "coder"})
	host := NewDynamicHermesHost(hc, client, "Hermes", HermesProfile{Name: "coder"})
	host.updateServed([]hub.ServedPeer{{ID: "child-coder", AgentID: "hermes:coder", Alias: "Hermes-coder"}})

	if n := host.PollRoutineResults(context.Background()); n != 0 {
		t.Fatalf("first seeding pass reported %d routines", n)
	}
	if len(sent) != 0 {
		t.Fatalf("first pass sent messages: %#v", sent)
	}
	mu.Lock()
	execID = "exec-2"
	mu.Unlock()
	if n := host.PollRoutineResults(context.Background()); n != 1 {
		t.Fatalf("second pass reported %d routines", n)
	}
	if len(sent) != 1 {
		t.Fatalf("sent payloads = %#v", sent)
	}
	if sent[0]["from_id"] != "child-coder" || !strings.Contains(fmt.Sprint(sent[0]["text"]), "⏰ [루틴 완료 · Nightly]") {
		t.Fatalf("routine message mismatch: %#v", sent[0])
	}
	if n := host.PollRoutineResults(context.Background()); n != 0 {
		t.Fatalf("dedup pass reported %d routines", n)
	}
	statePath := filepath.Join(hc.StateDir, "hermes-routines-reported-hermes.json")
	st, err := os.Stat(statePath)
	if err != nil {
		t.Fatalf("routine state missing: %v", err)
	}
	if st.Mode().Perm() != 0600 {
		t.Fatalf("routine state mode = %o", st.Mode().Perm())
	}
}

func TestHermesClientRunTurnPreservesSSETerminalStatusWhenPollFails(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/sessions":
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"botchat","title":"Bot Chat"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/v1/runs":
			w.WriteHeader(http.StatusAccepted)
			_, _ = fmt.Fprint(w, `{"run_id":"run-terminal","status":"accepted"}`)
		case r.Method == http.MethodGet && r.URL.Path == "/v1/runs/run-terminal/events":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"run.completed\",\"output\":\"stream terminal done\"}\n\n")
		case r.Method == http.MethodGet && r.URL.Path == "/v1/runs/run-terminal":
			http.Error(w, "poll unavailable", http.StatusInternalServerError)
		default:
			http.NotFound(w, r)
		}
	}))
	defer ts.Close()

	client := NewHermesClient(ts.URL, "", HermesProfile{Name: "default"})
	res, err := client.RunTurn(context.Background(), HermesTurnRequest{Profile: "default", Input: "hello"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != "completed" || res.Output != "stream terminal done" {
		t.Fatalf("terminal SSE result mismatch: %+v", res)
	}
}

func TestExtractHermesOutputMediaStripsInlineImagesBeyondCap(t *testing.T) {
	pngBase64 := "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
	parts := make([]string, 0, maxHermesOutputMediaFiles+1)
	for i := 0; i < maxHermesOutputMediaFiles+1; i++ {
		parts = append(parts, fmt.Sprintf("![alt-%d](data:image/png;base64,%s)", i, pngBase64))
	}
	cleaned, paths := extractHermesOutputMedia(strings.Join(parts, " "))
	defer removeHermesTempFiles(paths)
	if len(paths) != maxHermesOutputMediaFiles {
		t.Fatalf("media file count = %d, want %d", len(paths), maxHermesOutputMediaFiles)
	}
	if strings.Contains(cleaned, "data:image") || strings.Contains(cleaned, "![alt-") {
		t.Fatalf("inline image markdown was not stripped: %q", cleaned)
	}
	for i := 0; i < maxHermesOutputMediaFiles+1; i++ {
		if !strings.Contains(cleaned, fmt.Sprintf("alt-%d", i)) {
			t.Fatalf("alt text %d missing from cleaned output %q", i, cleaned)
		}
	}
}

func TestHermesAgentRemovesGeneratedMediaAfterSend(t *testing.T) {
	tempDir := t.TempDir()
	t.Setenv("TMPDIR", tempDir)
	pngBase64 := "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
	var mu sync.Mutex
	uploads := 0
	var sendPayload map[string]any
	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		switch r.URL.Path {
		case "/register":
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "peer-single"})
		case "/heartbeat", "/activity":
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case "/attachments":
			uploads++
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "att-1"})
		case "/send-message":
			sendPayload = map[string]any{}
			_ = json.NewDecoder(r.Body).Decode(&sendPayload)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	}))
	defer hubSrv.Close()

	hermesSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/sessions":
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"botchat","title":"Bot Chat"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/v1/runs":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": "run-img", "status": "completed",
				"output": "image ![generated](data:image/png;base64," + pngBase64 + ")",
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer hermesSrv.Close()

	hc := newTestHubClient(t, hubSrv.URL)
	agent := &HermesAgent{
		Hub: hc, Client: NewHermesClient(hermesSrv.URL, "", HermesProfile{Name: "default"}),
		Profile: "default", Alias: "Hermes",
	}
	msg := hub.Message{ID: 7, FromID: "human", ToID: "peer-single", RoomID: "direct:human", Text: "hello"}
	if err := agent.HandleMessages(context.Background(), []hub.Message{msg}); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if uploads != 1 {
		t.Fatalf("attachment uploads = %d, want 1", uploads)
	}
	atts, ok := sendPayload["attachments"].([]any)
	if !ok || len(atts) != 1 {
		t.Fatalf("send attachments mismatch: %#v", sendPayload)
	}
	leftovers, err := filepath.Glob(filepath.Join(tempDir, "hermes-media-*"))
	if err != nil {
		t.Fatal(err)
	}
	if len(leftovers) != 0 {
		t.Fatalf("temporary media files were not removed: %#v", leftovers)
	}
}

func TestHermesAgentRemovesGeneratedMediaOnTurnError(t *testing.T) {
	tempDir := t.TempDir()
	t.Setenv("TMPDIR", tempDir)
	pngBase64 := "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/register" {
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "peer-single"})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}))
	defer hubSrv.Close()

	hermesSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/sessions":
			_, _ = fmt.Fprint(w, `{"sessions":[{"id":"botchat","title":"Bot Chat"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/v1/runs":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": "run-failed-img", "status": "failed",
				"output": "failed image ![generated](data:image/png;base64," + pngBase64 + ")",
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer hermesSrv.Close()

	hc := newTestHubClient(t, hubSrv.URL)
	agent := &HermesAgent{
		Hub: hc, Client: NewHermesClient(hermesSrv.URL, "", HermesProfile{Name: "default"}),
		Profile: "default", Alias: "Hermes",
	}
	msg := hub.Message{ID: 8, FromID: "human", ToID: "peer-single", RoomID: "direct:human", Text: "hello"}
	if err := agent.HandleMessages(context.Background(), []hub.Message{msg}); err == nil {
		t.Fatal("expected the failed Hermes turn error")
	}
	leftovers, err := filepath.Glob(filepath.Join(tempDir, "hermes-media-*"))
	if err != nil {
		t.Fatal(err)
	}
	if len(leftovers) != 0 {
		t.Fatalf("temporary media files were not removed after turn error: %#v", leftovers)
	}
}

func TestDynamicHermesHostRoutineZeroJobsBaselineAllowsFirstFutureExecution(t *testing.T) {
	var mu sync.Mutex
	jobsReady := false
	var sent []map[string]any
	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/send-message" {
			var payload map[string]any
			_ = json.NewDecoder(r.Body).Decode(&payload)
			mu.Lock()
			sent = append(sent, payload)
			mu.Unlock()
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}))
	defer hubSrv.Close()

	hermesSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/p/coder/api/jobs" {
			mu.Lock()
			ready := jobsReady
			mu.Unlock()
			jobs := []map[string]any{}
			if ready {
				jobs = append(jobs, map[string]any{
					"id": "job-new", "name": "First Future",
					"latest_execution": map[string]any{"id": "exec-new", "status": "completed", "output": "first run complete"},
				})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"jobs": jobs})
			return
		}
		http.NotFound(w, r)
	}))
	defer hermesSrv.Close()

	hc := newTestHubClient(t, hubSrv.URL)
	if err := hc.SavePeerID("host-1"); err != nil {
		t.Fatal(err)
	}
	client := NewHermesClient(hermesSrv.URL, "", HermesProfile{Name: "coder"})
	host := NewDynamicHermesHost(hc, client, "Hermes", HermesProfile{Name: "coder"})
	host.updateServed([]hub.ServedPeer{{ID: "child-coder", AgentID: "hermes:coder", Alias: "Hermes-coder"}})

	if n := host.PollRoutineResults(context.Background()); n != 0 {
		t.Fatalf("zero-jobs first pass reported %d routines", n)
	}
	statePath := filepath.Join(hc.StateDir, "hermes-routines-reported-hermes.json")
	if _, err := os.Stat(statePath); err != nil {
		t.Fatalf("zero-jobs baseline state was not persisted: %v", err)
	}
	mu.Lock()
	jobsReady = true
	mu.Unlock()
	if n := host.PollRoutineResults(context.Background()); n != 1 {
		t.Fatalf("first future completed execution reported %d routines", n)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(sent) != 1 || !strings.Contains(fmt.Sprint(sent[0]["text"]), "⏰ [루틴 완료 · First Future]") {
		t.Fatalf("first future routine message mismatch: %#v", sent)
	}
}

func mustReadHermesChildState(t *testing.T, stateDir, profile string) (string, string) {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(stateDir, "children", profile, "state.json"))
	if err != nil {
		t.Fatalf("read child state for %q: %v", profile, err)
	}
	var state struct {
		PeerID string `json:"peer_id"`
		Alias  string `json:"alias"`
	}
	if err := json.Unmarshal(b, &state); err != nil {
		t.Fatalf("decode child state for %q: %v", profile, err)
	}
	return strings.TrimSpace(state.PeerID), strings.TrimSpace(state.Alias)
}

func TestDynamicHermesHostRestartDoesNotDuplicateChildren(t *testing.T) {
	type registeredPeer struct {
		ID      string
		Alias   string
		Kind    string
		HostID  string
		AgentID string
		Status  string
	}
	var mu sync.Mutex
	peersByID := map[string]registeredPeer{}
	childRegistrations := 0
	childSeq := 0

	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]any
		if r.Body != nil {
			_ = json.NewDecoder(r.Body).Decode(&payload)
		}
		writeJSON := func(v any) {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(v)
		}
		mu.Lock()
		defer mu.Unlock()
		switch r.URL.Path {
		case "/register":
			kind, _ := payload["kind"].(string)
			alias, _ := payload["logical_name"].(string)
			if kind == "openbot" {
				childRegistrations++
				childSeq++
				id := fmt.Sprintf("child-%d", childSeq)
				hostID, _ := payload["host_id"].(string)
				agentID, _ := payload["agent_id"].(string)
				peersByID[id] = registeredPeer{ID: id, Alias: alias, Kind: kind, HostID: hostID, AgentID: agentID, Status: "online"}
				writeJSON(map[string]any{"id": id, "alias": alias})
				return
			}
			if requested, _ := payload["peer_id"].(string); requested != "" {
				if existing, ok := peersByID[requested]; ok && existing.Kind == "openbot-host" {
					writeJSON(map[string]any{"id": existing.ID, "alias": existing.Alias})
					return
				}
			}
			id := "host-1"
			peersByID[id] = registeredPeer{ID: id, Alias: alias, Kind: kind, Status: "online"}
			writeJSON(map[string]any{"id": id, "alias": alias})
		case "/heartbeat":
			id, _ := payload["id"].(string)
			served := []map[string]any{}
			for _, peer := range peersByID {
				if peer.Kind == "openbot" && peer.HostID == id {
					served = append(served, map[string]any{"id": peer.ID, "alias": peer.Alias, "agent_id": peer.AgentID})
				}
			}
			writeJSON(map[string]any{"ok": true, "served_peers": served})
		case "/list-peers":
			peers := []map[string]any{}
			for _, peer := range peersByID {
				peers = append(peers, map[string]any{
					"id": peer.ID, "alias": peer.Alias, "kind": peer.Kind,
					"host_id": peer.HostID, "agent_id": peer.AgentID, "status": peer.Status,
				})
			}
			writeJSON(peers)
		default:
			writeJSON(map[string]any{"ok": true})
		}
	}))
	defer hubSrv.Close()

	stateDir := t.TempDir()
	if err := config.SecureDir(stateDir); err != nil {
		t.Fatal(err)
	}
	newHubClient := func() *hub.Client {
		return hub.New(config.Config{BrokerURL: hubSrv.URL, BrokerAuth: "Bearer test", Name: "Hermes", StateDir: stateDir})
	}
	client := NewHermesClient("http://hermes.invalid", "")
	defaultProfile := HermesProfile{Name: "default", DisplayName: "Hermes"}
	researcherProfile := HermesProfile{Name: "researcher", DisplayName: "Researcher"}
	ctx := context.Background()

	first := NewDynamicHermesHost(newHubClient(), client, "Hermes", defaultProfile)
	if err := first.Register(ctx); err != nil {
		t.Fatal(err)
	}
	originalDefault, _ := mustReadHermesChildState(t, stateDir, "default")
	if originalDefault == "" {
		t.Fatal("initial default child state has empty peer_id")
	}

	restarted := NewDynamicHermesHost(newHubClient(), client, "Hermes", defaultProfile, researcherProfile)
	if err := restarted.Register(ctx); err != nil {
		t.Fatal(err)
	}
	afterFirstDefault, _ := mustReadHermesChildState(t, stateDir, "default")
	originalResearcher, _ := mustReadHermesChildState(t, stateDir, "researcher")
	if afterFirstDefault != originalDefault {
		t.Fatalf("default child changed on first restarted register: got %q, want original %q", afterFirstDefault, originalDefault)
	}
	if originalResearcher == "" {
		t.Fatal("researcher child state has empty peer_id after first restarted register")
	}
	if err := restarted.Register(ctx); err != nil {
		t.Fatal(err)
	}

	finalDefault, _ := mustReadHermesChildState(t, stateDir, "default")
	finalResearcher, _ := mustReadHermesChildState(t, stateDir, "researcher")
	if finalDefault != originalDefault || finalResearcher != originalResearcher {
		t.Fatalf("adopted child IDs mismatch: default=%q want %q, researcher=%q want %q", finalDefault, originalDefault, finalResearcher, originalResearcher)
	}
	if restarted.children["default"] != originalDefault || restarted.children["researcher"] != originalResearcher {
		t.Fatalf("in-memory children mismatch: %#v", restarted.children)
	}
	mu.Lock()
	count := childRegistrations
	hostID := peersByID["host-1"].ID
	mu.Unlock()
	if count != 2 {
		t.Fatalf("child register calls = %d, want exactly 2", count)
	}
	if restarted.PeerID() != "host-1" || hostID != "host-1" {
		t.Fatalf("host ID mismatch: restarted=%q registry=%q", restarted.PeerID(), hostID)
	}
}

func TestDynamicHermesHostReconcileAdoptsExistingChildrenFromListPeers(t *testing.T) {
	var mu sync.Mutex
	childRegisterCalls := 0
	statuses := map[string]string{
		"child-a-online":  "online",
		"child-z-online":  "online",
		"child-0-offline": "offline",
	}
	order := []string{"child-a-online", "child-z-online", "child-0-offline"}

	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]any
		if r.Body != nil {
			_ = json.NewDecoder(r.Body).Decode(&payload)
		}
		writeJSON := func(v any) {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(v)
		}
		mu.Lock()
		defer mu.Unlock()
		switch r.URL.Path {
		case "/register":
			kind, _ := payload["kind"].(string)
			if kind == "openbot" {
				childRegisterCalls++
				writeJSON(map[string]any{"id": "unexpected-child", "alias": "unexpected-child"})
				return
			}
			writeJSON(map[string]any{"id": "host-1", "alias": "Hermes"})
		case "/heartbeat":
			writeJSON(map[string]any{"ok": true})
		case "/list-peers":
			peers := []map[string]any{}
			for _, id := range order {
				peers = append(peers, map[string]any{
					"id": id, "alias": "hermes", "kind": "openbot", "host_id": "host-1",
					"agent_id": "hermes:default", "status": statuses[id],
				})
			}
			writeJSON(peers)
		default:
			writeJSON(map[string]any{"ok": true})
		}
	}))
	defer hubSrv.Close()

	stateDir := t.TempDir()
	if err := config.SecureDir(stateDir); err != nil {
		t.Fatal(err)
	}
	newHubClient := func() *hub.Client {
		return hub.New(config.Config{BrokerURL: hubSrv.URL, BrokerAuth: "Bearer test", Name: "Hermes", StateDir: stateDir})
	}
	client := NewHermesClient("http://hermes.invalid", "")
	profile := HermesProfile{Name: "default", DisplayName: "Hermes"}
	ctx := context.Background()

	host := NewDynamicHermesHost(newHubClient(), client, "Hermes", profile)
	if err := host.Register(ctx); err != nil {
		t.Fatal(err)
	}
	if got := host.children["default"]; got != "child-a-online" {
		t.Fatalf("adopted child = %q, want deterministic online lexical winner child-a-online", got)
	}
	peerID, _ := mustReadHermesChildState(t, stateDir, "default")
	if peerID != "child-a-online" {
		t.Fatalf("persisted child peer_id = %q, want child-a-online", peerID)
	}

	mu.Lock()
	statuses["child-a-online"] = "offline"
	mu.Unlock()
	restarted := NewDynamicHermesHost(newHubClient(), client, "Hermes", profile)
	if err := restarted.Register(ctx); err != nil {
		t.Fatal(err)
	}
	if got := restarted.children["default"]; got != "child-a-online" {
		t.Fatalf("saved child tie-break winner = %q, want saved child-a-online", got)
	}
	peerID, _ = mustReadHermesChildState(t, stateDir, "default")
	if peerID != "child-a-online" {
		t.Fatalf("persisted child peer_id after restart = %q, want child-a-online", peerID)
	}
	mu.Lock()
	count := childRegisterCalls
	mu.Unlock()
	if count != 0 {
		t.Fatalf("child register calls = %d, want 0", count)
	}
}

func TestDynamicHermesHostReconcileFailsClosedOnListPeersError(t *testing.T) {
	var mu sync.Mutex
	childRegisterCalls := 0
	hubSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]any
		if r.Body != nil {
			_ = json.NewDecoder(r.Body).Decode(&payload)
		}
		mu.Lock()
		defer mu.Unlock()
		switch r.URL.Path {
		case "/heartbeat", "/list-peers":
			http.Error(w, "hub unavailable", http.StatusInternalServerError)
		case "/register":
			if kind, _ := payload["kind"].(string); kind == "openbot" {
				childRegisterCalls++
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "unexpected-child"})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	}))
	defer hubSrv.Close()

	hc := newTestHubClient(t, hubSrv.URL)
	if err := hc.SavePeerID("host-1"); err != nil {
		t.Fatal(err)
	}
	client := NewHermesClient("http://hermes.invalid", "")
	host := NewDynamicHermesHost(hc, client, "Hermes", HermesProfile{Name: "default", DisplayName: "Hermes"})
	err := host.reconcileChildren(context.Background())
	if err == nil {
		t.Fatal("reconcileChildren returned nil error, want fail-closed ListPeers error")
	}
	if !strings.Contains(err.Error(), "list peers before registering Hermes child") {
		t.Fatalf("reconcileChildren error mismatch: %v", err)
	}
	mu.Lock()
	count := childRegisterCalls
	mu.Unlock()
	if count != 0 {
		t.Fatalf("child register calls = %d, want 0", count)
	}
}
