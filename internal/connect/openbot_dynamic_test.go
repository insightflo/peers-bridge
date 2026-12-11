package connect

import (
	"context"
	"encoding/json"
	"errors"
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

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestOpenBotConnectionPrecedence(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("OPENBOT_API_URL", "")
	t.Setenv("OPENBOT_API_TOKEN", "")
	c := NewOpenBotClient("", "", dir, "api")
	base, token, err := c.connection()
	if err != nil || base != defaultOpenBotAPIURL || token != "" {
		t.Fatalf("fallback connection base=%q token=%q err=%v", base, token, err)
	}
	if err := os.WriteFile(filepath.Join(dir, "token"), []byte("file-token\n"), 0600); err != nil {
		t.Fatal(err)
	}
	base, token, err = c.connection()
	if err != nil || base != defaultOpenBotAPIURL || token != "file-token" {
		t.Fatalf("fallback token connection base=%q token=%q err=%v", base, token, err)
	}
	if err := os.WriteFile(filepath.Join(dir, "url"), []byte(" http://openbot-file.test/ \n"), 0600); err != nil {
		t.Fatal(err)
	}
	base, token, err = c.connection()
	if err != nil || base != "http://openbot-file.test" || token != "file-token" {
		t.Fatalf("file connection base=%q token=%q err=%v", base, token, err)
	}

	t.Setenv("OPENBOT_API_URL", "http://openbot-env.test/")
	t.Setenv("OPENBOT_API_TOKEN", "env-token")
	c = NewOpenBotClient("", "", dir, "api")
	base, token, err = c.connection()
	if err != nil || base != "http://openbot-env.test" || token != "env-token" {
		t.Fatalf("env connection base=%q token=%q err=%v", base, token, err)
	}
	c.APIURL = "http://openbot-flag.test/"
	base, token, err = c.connection()
	if err != nil || base != "http://openbot-flag.test" || token != "env-token" {
		t.Fatalf("explicit connection base=%q token=%q err=%v", base, token, err)
	}
}

func TestFormatOpenBotPeerPromptEnvelope(t *testing.T) {
	prompt := FormatOpenBotPeerPrompt(hub.Message{
		ID: 42, FromID: "human-1", FromAlias: "CEO", FromKind: "peer", RoomID: "room-1",
		Text: "status please", SentAt: "2026-12-08T00:00:00Z", LocalFiles: []string{"/tmp/report.pdf"},
	}, "맥비서")
	for _, want := range []string{
		"[peers-bridge] Incoming peer message\n",
		"self_alias: 맥비서\n",
		"room_id: room-1\n",
		"from_alias: CEO\n",
		"from_id: human-1\n",
		"status please",
		"Attachments:\n- /tmp/report.pdf\n",
		`Reply command: peers send "CEO" "<your reply>" --name "맥비서" --room "room-1" --reply-to 42`,
	} {
		if !strings.Contains(prompt, want) {
			t.Fatalf("prompt missing %q:\n%s", want, prompt)
		}
	}
}

func TestFormatOpenBotPeerPromptOmitsReplyToForNonPositiveID(t *testing.T) {
	for _, id := range []int64{0, -1} {
		prompt := FormatOpenBotPeerPrompt(hub.Message{
			ID: id, FromID: "human-1", FromAlias: "CEO", FromKind: "peer", Text: "status please",
		}, "맥비서")
		if strings.Contains(prompt, "--reply-to") {
			t.Fatalf("prompt unexpectedly contains --reply-to for id %d:\n%s", id, prompt)
		}
	}
}

func TestDynamicOpenBotHostRegistrationServedDispatchAndEnvelope(t *testing.T) {
	type post struct {
		agent, text, clientMessageID string
	}
	var mu sync.Mutex
	var registerPayload map[string]any
	var heartbeatPayloads []map[string]any
	posts := map[string]post{}
	postNotify := make(chan post, 4)
	sendPayloads := map[int64]map[string]any{}
	sendNotify := make(chan map[string]any, 4)
	var pollCount int32

	openbotTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v1/agents":
			fmt.Fprint(w, `[{"id":"agent-a","name":"Alpha"}]`)
		case strings.HasSuffix(r.URL.Path, "/messages") && r.Method == "POST":
			b, _ := io.ReadAll(r.Body)
			var body map[string]any
			_ = json.Unmarshal(b, &body)
			agent := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/v1/agents/"), "/messages")
			p := post{agent: agent, text: body["text"].(string), clientMessageID: body["clientMessageId"].(string)}
			mu.Lock()
			key := "host"
			if strings.Contains(p.text, "self_alias: Alpha-Bot") {
				key = "child"
			} else if strings.Contains(p.text, "unknown task") {
				key = "unknown"
			}
			posts[key] = p
			mu.Unlock()
			postNotify <- p
			fmt.Fprint(w, `{"deliveries":[{"id":"delivery-1","recipientAgentId":"agent-a"}]}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer openbotTS.Close()

	brokerTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			b, _ := io.ReadAll(r.Body)
			var payload map[string]any
			_ = json.Unmarshal(b, &payload)
			mu.Lock()
			if registerPayload == nil {
				registerPayload = payload
			}
			mu.Unlock()
			fmt.Fprint(w, `{"id":"host-1"}`)
		case "/heartbeat":
			b, _ := io.ReadAll(r.Body)
			var payload map[string]any
			_ = json.Unmarshal(b, &payload)
			mu.Lock()
			heartbeatPayloads = append(heartbeatPayloads, payload)
			mu.Unlock()
			fmt.Fprint(w, `{"ok":true,"served_peers":[{"id":"child-1","alias":"Alpha-Bot","agent_id":"agent-a"}]}`)
		case "/poll-messages":
			if atomic.AddInt32(&pollCount, 1) == 1 {
				fmt.Fprint(w, `{"messages":[
					{"id":101,"from_id":"human-1","from_alias":"CEO","from_kind":"peer","to_id":"child-1","room_id":"room-1","text":"child task","sent_at":"2026-12-08T00:00:00Z","attachments":[{"id":"att1","name":"report.txt","mime":"text/plain","size":4}]},
					{"id":102,"from_id":"human-1","from_alias":"CEO","from_kind":"peer","to_id":"host-1","room_id":"room-1","text":"host task","sent_at":"2026-12-08T00:00:01Z","attachments":[]},
					{"id":103,"from_id":"human-1","from_alias":"CEO","from_kind":"peer","to_id":"child-unknown","room_id":"room-1","text":"unknown task","sent_at":"2026-12-08T00:00:02Z","attachments":[]}
				]}`)
			} else {
				fmt.Fprint(w, `{"messages":[]}`)
			}
		case "/attachments/att1":
			fmt.Fprint(w, "data")
		case "/send-message":
			b, _ := io.ReadAll(r.Body)
			var payload map[string]any
			_ = json.Unmarshal(b, &payload)
			mu.Lock()
			if id, ok := payload["reply_to_id"].(float64); ok {
				sendPayloads[int64(id)] = payload
			}
			mu.Unlock()
			sendNotify <- payload
			fmt.Fprint(w, `{"ok":true,"id":900}`)
		case "/mark-message-delivered", "/activity", "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		case "/events":
			w.WriteHeader(404)
		default:
			w.WriteHeader(404)
		}
	}))
	defer brokerTS.Close()

	stateDir := t.TempDir()
	hc := hub.New(config.Config{BrokerURL: brokerTS.URL, BrokerAuth: "tok", Name: "OpenBot-Mac", StateDir: stateDir})
	ob := NewOpenBotClient("", "", t.TempDir(), "api")
	ob.APIURL = openbotTS.URL
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() {
		done <- RunDynamicOpenBotHost(ctx, hc, ob, 20*time.Millisecond, 20*time.Millisecond, HostHooks{})
	}()

	for i := 0; i < 2; i++ {
		select {
		case <-postNotify:
		case <-time.After(4 * time.Second):
			t.Fatal("timed out waiting for dynamic host OpenBot deliveries")
		}
	}
	select {
	case <-sendNotify:
	case <-time.After(4 * time.Second):
		t.Fatal("timed out waiting for unknown-target error reply")
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("dynamic host run err=%v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("dynamic host did not stop")
	}

	mu.Lock()
	defer mu.Unlock()
	if registerPayload == nil {
		t.Fatal("host did not register")
	}
	if registerPayload["kind"] != "openbot-host" || registerPayload["pid"].(float64) != 0 {
		t.Fatalf("bad host registration payload: %v", registerPayload)
	}
	agents, ok := registerPayload["agents"].([]any)
	if !ok || len(agents) != 1 || agents[0].(map[string]any)["id"] != "agent-a" {
		t.Fatalf("host registration agents=%v", registerPayload["agents"])
	}
	if len(heartbeatPayloads) == 0 {
		t.Fatal("host did not heartbeat")
	}
	hbAgents, ok := heartbeatPayloads[0]["agents"].([]any)
	if !ok || len(hbAgents) != 1 {
		t.Fatalf("heartbeat did not refresh agents: %v", heartbeatPayloads[0])
	}
	child, ok := posts["child"]
	if !ok {
		t.Fatalf("no child delivery posts=%v", posts)
	}
	if child.agent != "agent-a" || child.clientMessageID != "peers-101" {
		t.Fatalf("child delivery=%+v", child)
	}
	for _, want := range []string{
		"self_alias: Alpha-Bot", "self_peer_id: child-1", "room_id: room-1", "from_alias: CEO", "from_id: human-1", "child task",
		`Reply command: peers send --from "child-1" "human-1" "<your reply>" --room "room-1" --reply-to 101`,
		"Attachments:\n- ",
	} {
		if !strings.Contains(child.text, want) {
			t.Fatalf("child prompt missing %q:\n%s", want, child.text)
		}
	}
	if !strings.Contains(child.text, filepath.Join(stateDir, "attachments", "101", "report.txt")) {
		t.Fatalf("child prompt lacks downloaded local file path:\n%s", child.text)
	}
	hostPost, ok := posts["host"]
	if !ok {
		t.Fatalf("no host fallback delivery posts=%v", posts)
	}
	if hostPost.agent != "agent-a" || !strings.Contains(hostPost.text, "self_alias: OpenBot-Mac") || !strings.Contains(hostPost.text, "host task") {
		t.Fatalf("host fallback delivery=%+v text=%s", hostPost, hostPost.text)
	}
	if unknownPost, exists := posts["unknown"]; exists {
		t.Fatalf("unknown target was misrouted to OpenBot: %+v", unknownPost)
	}
	errorPayload, ok := sendPayloads[103]
	if !ok {
		t.Fatalf("no unknown-target error reply sends=%v", sendPayloads)
	}
	if errorPayload["to_id"] != "human-1" || errorPayload["room_id"] != "room-1" {
		t.Fatalf("unknown-target error reply payload=%v", errorPayload)
	}
	errorText, _ := errorPayload["text"].(string)
	if !strings.HasPrefix(errorText, "OpenBot 대상 에이전트를 찾을 수 없습니다:") || !strings.Contains(errorText, "child-unknown") {
		t.Fatalf("unknown-target error reply text=%q", errorText)
	}
}

func TestDefaultAutomationDirForPerOSPriority(t *testing.T) {
	lookup := func(values map[string]string) func(string) string {
		return func(key string) string { return values[key] }
	}
	assertPriority := func(t *testing.T, goos, home string, env map[string]string, primary string) {
		t.Helper()
		if got := defaultAutomationDirFor(goos, home, lookup(env)); got != primary {
			t.Fatalf("absent automation dir got=%q want primary %q", got, primary)
		}
		legacy := filepath.Join(home, ".openbot", "automation")
		if err := os.MkdirAll(legacy, 0700); err != nil {
			t.Fatal(err)
		}
		if got := defaultAutomationDirFor(goos, home, lookup(env)); got != legacy {
			t.Fatalf("legacy fallback got=%q want %q", got, legacy)
		}
		if err := os.MkdirAll(primary, 0700); err != nil {
			t.Fatal(err)
		}
		if got := defaultAutomationDirFor(goos, home, lookup(env)); got != primary {
			t.Fatalf("primary priority got=%q want %q", got, primary)
		}
	}

	t.Run("darwin", func(t *testing.T) {
		home := t.TempDir()
		assertPriority(t, "darwin", home, map[string]string{}, filepath.Join(home, "Library", "Application Support", "OpenBot", "automation"))
	})
	t.Run("windows APPDATA set", func(t *testing.T) {
		home := t.TempDir()
		appdata := filepath.Join(home, "custom-roaming")
		assertPriority(t, "windows", home, map[string]string{"APPDATA": appdata}, filepath.Join(appdata, "OpenBot", "automation"))
	})
	t.Run("windows APPDATA unset", func(t *testing.T) {
		home := t.TempDir()
		assertPriority(t, "windows", home, map[string]string{}, filepath.Join(home, "AppData", "Roaming", "OpenBot", "automation"))
	})
	t.Run("linux XDG set", func(t *testing.T) {
		home := t.TempDir()
		xdg := filepath.Join(home, "xdg-config")
		assertPriority(t, "linux", home, map[string]string{"XDG_CONFIG_HOME": xdg}, filepath.Join(xdg, "OpenBot", "automation"))
	})
	t.Run("linux XDG unset", func(t *testing.T) {
		home := t.TempDir()
		assertPriority(t, "linux", home, map[string]string{}, filepath.Join(home, ".config", "OpenBot", "automation"))
	})
}

func TestDefaultCLIPathForPerOSPriority(t *testing.T) {
	home := t.TempDir()
	legacy := filepath.Join(home, ".local", "share", "openclaw", "openbot-cli.mjs")
	exists := func(paths ...string) func(string) bool {
		set := map[string]bool{}
		for _, path := range paths {
			set[path] = true
		}
		return func(path string) bool { return set[path] }
	}

	macCLI := "/Applications/OpenBot.app/Contents/Resources/cli/openbot-cli.mjs"
	if got := defaultCLIPathFor("darwin", home, exists(macCLI, legacy)); got != macCLI {
		t.Fatalf("darwin bundled CLI got=%q want %q", got, macCLI)
	}
	if got := defaultCLIPathFor("darwin", home, exists(legacy)); got != legacy {
		t.Fatalf("darwin legacy fallback got=%q want %q", got, legacy)
	}
	if got := defaultCLIPathFor("darwin", home, exists()); got != macCLI {
		t.Fatalf("darwin absent CLI got=%q want bundled default %q", got, macCLI)
	}

	linuxCLI := "/opt/OpenBot/app/resources/cli/openbot-cli.mjs"
	if got := defaultCLIPathFor("linux", home, exists(linuxCLI, legacy)); got != linuxCLI {
		t.Fatalf("linux bundled CLI got=%q want %q", got, linuxCLI)
	}
	if got := defaultCLIPathFor("linux", home, exists(legacy)); got != legacy {
		t.Fatalf("linux legacy fallback got=%q want %q", got, legacy)
	}
	if got := defaultCLIPathFor("linux", home, exists()); got != linuxCLI {
		t.Fatalf("linux absent CLI got=%q want bundled default %q", got, linuxCLI)
	}

	localAppData := filepath.Join(home, "local-appdata")
	programFiles := filepath.Join(home, "program-files")
	t.Setenv("LOCALAPPDATA", localAppData)
	t.Setenv("ProgramFiles", programFiles)
	localCLI := filepath.Join(localAppData, "Programs", "OpenBot", "resources", "cli", "openbot-cli.mjs")
	programCLI := filepath.Join(programFiles, "OpenBot", "resources", "cli", "openbot-cli.mjs")
	if got := defaultCLIPathFor("windows", home, exists(localCLI, programCLI, legacy)); got != localCLI {
		t.Fatalf("windows local CLI got=%q want %q", got, localCLI)
	}
	if got := defaultCLIPathFor("windows", home, exists(programCLI, legacy)); got != programCLI {
		t.Fatalf("windows program-files CLI got=%q want %q", got, programCLI)
	}
	if got := defaultCLIPathFor("windows", home, exists(legacy)); got != legacy {
		t.Fatalf("windows legacy fallback got=%q want %q", got, legacy)
	}
	if got := defaultCLIPathFor("windows", home, exists()); got != localCLI {
		t.Fatalf("windows absent CLI got=%q want local default %q", got, localCLI)
	}
}

func waitForOpenBotTestCondition(t *testing.T, timeout time.Duration, what string, fn func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if fn() {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func TestDaemonHandleReconnectDedupAndBrokerRestartSeqReset(t *testing.T) {
	d := NewDaemon(nil, nil)
	modes := make(chan string, 4)
	var count int32
	d.ReconnectRequest = func(mode string) {
		atomic.AddInt32(&count, 1)
		modes <- mode
	}
	assertAccepted := func(wantMode string, wantCount int32) {
		t.Helper()
		select {
		case mode := <-modes:
			if mode != wantMode {
				t.Fatalf("reconnect mode=%q want %q", mode, wantMode)
			}
		case <-time.After(time.Second):
			t.Fatalf("timed out waiting for reconnect callback count=%d", atomic.LoadInt32(&count))
		}
		if got := atomic.LoadInt32(&count); got != wantCount {
			t.Fatalf("reconnect count=%d want %d", got, wantCount)
		}
	}
	assertIgnored := func(wantCount int32) {
		t.Helper()
		time.Sleep(25 * time.Millisecond)
		if got := atomic.LoadInt32(&count); got != wantCount {
			t.Fatalf("reconnect count=%d want %d", got, wantCount)
		}
	}

	d.handleReconnect(10, "probe", "2026-12-10T07:00:00Z")
	assertAccepted("probe", 1)
	d.handleReconnect(10, "probe", "2026-12-10T07:00:00Z")
	assertIgnored(1)
	d.handleReconnect(1, "probe", "2026-12-10T07:00:00Z")
	assertIgnored(1)
	d.handleReconnect(1, "probe", "")
	assertIgnored(1)
	d.handleReconnect(1, "probe", "2026-12-10T07:00:05Z")
	assertAccepted("probe", 2)
}

func TestDynamicOpenBotRemoteProbeAndRestartZeroUnregister(t *testing.T) {
	t.Run("probe via SSE and heartbeat fallback refreshes degraded backend", func(t *testing.T) {
		var backendDown int32 = 1
		var agentsCalls int32
		openbotTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/v1/agents" {
				w.WriteHeader(404)
				return
			}
			atomic.AddInt32(&agentsCalls, 1)
			if atomic.LoadInt32(&backendDown) == 1 {
				w.WriteHeader(503)
				fmt.Fprint(w, `{"error":"backend degraded"}`)
				return
			}
			fmt.Fprint(w, `[{"id":"agent-a","name":"Alpha"}]`)
		}))
		defer openbotTS.Close()

		var mu sync.Mutex
		heartbeats := []map[string]any{}
		sseConnected := make(chan struct{}, 1)
		triggerSSEProbe := make(chan struct{})
		var armHeartbeatProbe int32
		var sentHeartbeatProbe int32
		brokerTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/register":
				fmt.Fprint(w, `{"id":"probe-host"}`)
			case "/heartbeat":
				var payload map[string]any
				_ = json.NewDecoder(r.Body).Decode(&payload)
				mu.Lock()
				heartbeats = append(heartbeats, payload)
				mu.Unlock()
				if atomic.LoadInt32(&armHeartbeatProbe) == 1 && atomic.CompareAndSwapInt32(&sentHeartbeatProbe, 0, 1) {
					fmt.Fprint(w, `{"ok":true,"reconnect_requested":true,"reconnect_mode":"probe","reconnect_seq":22,"reconnect_requested_at":"2026-12-10T07:00:10Z"}`)
					return
				}
				fmt.Fprint(w, `{"ok":true}`)
			case "/poll-messages":
				fmt.Fprint(w, `{"messages":[]}`)
			case "/events":
				w.Header().Set("Content-Type", "text/event-stream")
				select {
				case sseConnected <- struct{}{}:
				default:
				}
				select {
				case <-triggerSSEProbe:
					fmt.Fprint(w, "event: peer_reconnect_requested\ndata: {\"requested_peer_id\":\"probe-host\",\"mode\":\"probe\",\"seq\":21,\"requested_at\":\"2026-12-10T07:00:05Z\"}\n\n")
					if f, ok := w.(http.Flusher); ok {
						f.Flush()
					}
					<-r.Context().Done()
				case <-r.Context().Done():
				}
			case "/activity", "/mark-message-delivered":
				fmt.Fprint(w, `{"ok":true}`)
			case "/unregister":
				fmt.Fprint(w, `{"ok":true}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer brokerTS.Close()

		hc := hub.New(config.Config{BrokerURL: brokerTS.URL, BrokerAuth: "tok", Name: "OpenBot-Probe", StateDir: t.TempDir()})
		ob := NewOpenBotClient("", "", t.TempDir(), "api")
		ob.APIURL = openbotTS.URL
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		done := make(chan error, 1)
		go func() {
			done <- RunDynamicOpenBotHost(ctx, hc, ob, 25*time.Millisecond, 25*time.Millisecond, HostHooks{})
		}()

		waitForOpenBotTestCondition(t, 2*time.Second, "SSE connection", func() bool {
			select {
			case <-sseConnected:
				return true
			default:
				return false
			}
		})
		if got := atomic.LoadInt32(&agentsCalls); got != 1 {
			t.Fatalf("startup OpenBot agent probes=%d want 1", got)
		}
		atomic.StoreInt32(&backendDown, 0)
		close(triggerSSEProbe)

		waitForOpenBotTestCondition(t, 1500*time.Millisecond, "SSE probe to force OpenBot agent refresh", func() bool {
			return atomic.LoadInt32(&agentsCalls) >= 2
		})
		waitForOpenBotTestCondition(t, 1500*time.Millisecond, "backend_status ok heartbeat after SSE probe", func() bool {
			mu.Lock()
			defer mu.Unlock()
			for _, payload := range heartbeats {
				if payload["backend_status"] == "ok" {
					return true
				}
			}
			return false
		})

		agentsBeforeFallback := atomic.LoadInt32(&agentsCalls)
		mu.Lock()
		heartbeatsBeforeFallback := len(heartbeats)
		mu.Unlock()
		atomic.StoreInt32(&armHeartbeatProbe, 1)
		waitForOpenBotTestCondition(t, 1500*time.Millisecond, "heartbeat fallback probe to force OpenBot agent refresh", func() bool {
			return atomic.LoadInt32(&agentsCalls) > agentsBeforeFallback
		})
		waitForOpenBotTestCondition(t, 1500*time.Millisecond, "subsequent heartbeat after heartbeat fallback probe", func() bool {
			mu.Lock()
			defer mu.Unlock()
			return len(heartbeats) >= heartbeatsBeforeFallback+2
		})
		mu.Lock()
		lastHeartbeat := heartbeats[len(heartbeats)-1]
		mu.Unlock()
		if lastHeartbeat["backend_status"] != "ok" {
			t.Fatalf("last heartbeat backend_status=%v want ok", lastHeartbeat["backend_status"])
		}

		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("dynamic host run err=%v", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("dynamic host did not stop")
		}
	})

	t.Run("restart exits with restart error and zero unregister", func(t *testing.T) {
		openbotTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/v1/agents" {
				fmt.Fprint(w, `[{"id":"agent-a","name":"Alpha"}]`)
				return
			}
			w.WriteHeader(404)
		}))
		defer openbotTS.Close()

		var unregisterCount int32
		brokerTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/register":
				fmt.Fprint(w, `{"id":"restart-host"}`)
			case "/heartbeat":
				fmt.Fprint(w, `{"ok":true,"reconnect_requested":true,"reconnect_mode":"restart","reconnect_seq":77,"reconnect_requested_at":"2026-12-10T07:00:00Z"}`)
			case "/poll-messages":
				fmt.Fprint(w, `{"messages":[]}`)
			case "/events":
				w.Header().Set("Content-Type", "text/event-stream")
				if f, ok := w.(http.Flusher); ok {
					f.Flush()
				}
				<-r.Context().Done()
			case "/unregister":
				atomic.AddInt32(&unregisterCount, 1)
				fmt.Fprint(w, `{"ok":true}`)
			case "/activity", "/mark-message-delivered":
				fmt.Fprint(w, `{"ok":true}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer brokerTS.Close()

		hc := hub.New(config.Config{BrokerURL: brokerTS.URL, BrokerAuth: "tok", Name: "OpenBot-Restart", StateDir: t.TempDir()})
		ob := NewOpenBotClient("", "", t.TempDir(), "api")
		ob.APIURL = openbotTS.URL
		done := make(chan error, 1)
		go func() {
			done <- RunDynamicOpenBotHost(context.Background(), hc, ob, 20*time.Millisecond, 20*time.Millisecond, HostHooks{})
		}()
		select {
		case err := <-done:
			if err == nil || !errors.Is(err, ErrBridgeRestartRequested) {
				t.Fatalf("RunDynamicOpenBotHost err=%v want ErrBridgeRestartRequested", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("restart did not exit promptly")
		}
		if got := atomic.LoadInt32(&unregisterCount); got != 0 {
			t.Fatalf("/unregister calls=%d want 0", got)
		}
	})
}

func TestDynamicOpenBotFirstAgentTargetRejectsMultiAgentAmbiguity(t *testing.T) {
	hc := hub.New(config.Config{BrokerURL: "http://127.0.0.1:1", Name: "OpenBot-Mac", StateDir: t.TempDir()})
	if err := hc.SavePeerID("host-1"); err != nil {
		t.Fatal(err)
	}
	host := NewDynamicOpenBotHost(hc, nil, "")
	host.mu.Lock()
	host.agents = []openBotAgentInfo{
		{ID: "agent-a", Name: "헌터"},
		{ID: "agent-b", Name: "시스"},
	}
	host.mu.Unlock()

	if target, err := host.firstAgentTarget(); err == nil {
		t.Fatalf("expected ambiguity error for multi-agent host, got target=%+v", target)
	} else if !strings.Contains(err.Error(), "ambiguous host target") {
		t.Fatalf("unexpected error=%v", err)
	}

	// Single-agent host continues to work cleanly.
	host.mu.Lock()
	host.agents = []openBotAgentInfo{{ID: "agent-only", Name: "오대표"}}
	host.mu.Unlock()
	target, err := host.firstAgentTarget()
	if err != nil {
		t.Fatalf("single-agent host failed: %v", err)
	}
	if target.AgentRef != "agent-only" || target.SelfAlias != "OpenBot-Mac" || target.PeerID != "host-1" {
		t.Fatalf("single-agent target=%+v", target)
	}
}

func TestDynamicOpenBotHostPerAgentRoomIsolationAndFailureGuard(t *testing.T) {
	type sentPrompt struct {
		agent string
		text  string
	}
	var mu sync.Mutex
	var sent []sentPrompt
	var failNextSend int32

	openbotTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v1/agents":
			fmt.Fprint(w, `[{"id":"agent-a","name":"맥대표"},{"id":"agent-b","name":"헌터"}]`)
		case strings.HasSuffix(r.URL.Path, "/messages") && r.Method == "POST":
			b, _ := io.ReadAll(r.Body)
			var body struct {
				Text string `json:"text"`
			}
			_ = json.Unmarshal(b, &body)
			agent := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/v1/agents/"), "/messages")
			mu.Lock()
			sent = append(sent, sentPrompt{agent: agent, text: body.Text})
			mu.Unlock()
			if atomic.CompareAndSwapInt32(&failNextSend, 1, 0) {
				w.WriteHeader(500)
				fmt.Fprint(w, `{"error":"transient failure"}`)
				return
			}
			fmt.Fprintf(w, `{"deliveries":[{"id":"del-1","recipientAgentId":%q}]}`, agent)
		default:
			w.WriteHeader(404)
		}
	}))
	defer openbotTS.Close()

	brokerTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"ok":true}`)
	}))
	defer brokerTS.Close()

	hc := hub.New(config.Config{BrokerURL: brokerTS.URL, BrokerAuth: "tok", Name: "OpenBot-Mac", StateDir: t.TempDir()})
	if err := hc.SavePeerID("host-mac"); err != nil {
		t.Fatal(err)
	}
	ob := NewOpenBotClient("", "", t.TempDir(), "api")
	ob.APIURL = openbotTS.URL
	host := NewDynamicOpenBotHost(hc, ob, "OpenBot-Mac")
	host.UpdateServed([]hub.ServedPeer{
		{ID: "peer-a", Alias: "맥대표", AgentID: "agent-a"},
		{ID: "peer-b", Alias: "헌터", AgentID: "agent-b"},
	})

	msg := func(id int64, toID, roomID, text string) hub.Message {
		return hub.Message{
			ID: id, FromID: "human-ceo", FromAlias: "CEO", FromKind: "human",
			ToID: toID, RoomID: roomID, Text: text,
		}
	}

	// 1. Agent A first turn in task:3 -> no switch banner.
	if err := host.HandleMessages(context.Background(), []hub.Message{msg(1, "peer-a", "task:3", "a-1")}); err != nil {
		t.Fatal(err)
	}
	// 2. Agent B first turn in grp:hackathon -> MUST NOT get switch banner from Agent A's task:3!
	if err := host.HandleMessages(context.Background(), []hub.Message{msg(2, "peer-b", "grp:hackathon", "b-1")}); err != nil {
		t.Fatal(err)
	}
	// 3. Agent A switches to grp:hackathon, but Send FAILS -> lastRoomByAgent[agent-a] MUST stay task:3!
	atomic.StoreInt32(&failNextSend, 1)
	if err := host.HandleMessages(context.Background(), []hub.Message{msg(3, "peer-a", "grp:hackathon", "a-fail")}); err == nil {
		t.Fatal("expected send failure on turn 3")
	}
	// 4. Agent A stays in task:3 -> MUST NOT emit false switch banner from failed turn 3!
	if err := host.HandleMessages(context.Background(), []hub.Message{msg(4, "peer-a", "task:3", "a-2")}); err != nil {
		t.Fatal(err)
	}
	// 5. Agent A switches to grp:hackathon and succeeds -> emits task:3 -> grp:hackathon banner.
	if err := host.HandleMessages(context.Background(), []hub.Message{msg(5, "peer-a", "grp:hackathon", "a-3")}); err != nil {
		t.Fatal(err)
	}
	// 6. Agent B stays in grp:hackathon -> MUST NOT emit switch banner (isolated from Agent A).
	if err := host.HandleMessages(context.Background(), []hub.Message{msg(6, "peer-b", "grp:hackathon", "b-2")}); err != nil {
		t.Fatal(err)
	}
	// 7. Agent B switches grp:hackathon -> direct:peer-b -> emits grp:hackathon -> direct:peer-b banner.
	if err := host.HandleMessages(context.Background(), []hub.Message{msg(7, "peer-b", "direct:peer-b", "b-3")}); err != nil {
		t.Fatal(err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(sent) != 7 {
		t.Fatalf("expected 7 sends, got %d", len(sent))
	}
	if strings.Contains(sent[0].text, "[ROOM SWITCH:") {
		t.Fatalf("agent-a first turn unexpectedly has switch banner:\n%s", sent[0].text)
	}
	if strings.Contains(sent[1].text, "[ROOM SWITCH:") {
		t.Fatalf("agent-b first turn falsely inherited agent-a room:\n%s", sent[1].text)
	}
	if !strings.Contains(sent[2].text, "[ROOM SWITCH: 이전 방(task:3) → 현재 방(grp:hackathon · Group Chat)") {
		t.Fatalf("agent-a failed switch attempt missing banner:\n%s", sent[2].text)
	}
	if strings.Contains(sent[3].text, "[ROOM SWITCH:") {
		t.Fatalf("agent-a turn after failed switch fabricated false switch banner:\n%s", sent[3].text)
	}
	if !strings.Contains(sent[4].text, "[ROOM SWITCH: 이전 방(task:3) → 현재 방(grp:hackathon · Group Chat)") || !strings.Contains(sent[4].text, `--from "peer-a"`) || !strings.Contains(sent[4].text, `--room "grp:hackathon"`) {
		t.Fatalf("agent-a successful switch missing banner/flags:\n%s", sent[4].text)
	}
	if strings.Contains(sent[5].text, "[ROOM SWITCH:") {
		t.Fatalf("agent-b same-room turn unexpectedly has switch banner:\n%s", sent[5].text)
	}
	if !strings.Contains(sent[6].text, "[ROOM SWITCH: 이전 방(grp:hackathon) → 현재 방(direct:peer-b · 1:1 DM)") || !strings.Contains(sent[6].text, `--from "peer-b"`) || !strings.Contains(sent[6].text, `--room "direct:peer-b"`) {
		t.Fatalf("agent-b switch missing banner/flags:\n%s", sent[6].text)
	}
}
