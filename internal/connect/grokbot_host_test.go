package connect

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

const (
	testGrokHostID  = "8n7u05s5"
	testGrokChildID = "70gey445"
)

type fakeGrokSendCall struct {
	BotName   string
	Prompt    string
	FilePaths []string
}

type fakeGrokDriver struct {
	mu sync.Mutex

	bots         []hub.AgentSpec
	listErr      error
	sendResult   *GrokSendResult
	sendErr      error
	sendCalls    []fakeGrokSendCall
	selectCalls  []string
	interrupts   int
	closed       bool
	snapshotName string
	snapshotRows []GrokAssistantRow
	snapshotBusy bool
	snapshotErr  error
	fetchFn      func(ctx context.Context, src, fallbackKind string) ([]byte, string, string, error)
	sendBlock    chan struct{}
	sendStarted  chan struct{}
}

func (f *fakeGrokDriver) ListBots(ctx context.Context) ([]hub.AgentSpec, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.listErr != nil {
		return nil, f.listErr
	}
	return append([]hub.AgentSpec(nil), f.bots...), nil
}

func (f *fakeGrokDriver) SelectBot(ctx context.Context, botName string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.selectCalls = append(f.selectCalls, botName)
	return nil
}

func (f *fakeGrokDriver) SnapshotTranscript(ctx context.Context) (*GrokTranscriptSnapshot, error) {
	return &GrokTranscriptSnapshot{}, nil
}

func (f *fakeGrokDriver) SnapshotActiveBot(ctx context.Context) (string, []GrokAssistantRow, bool, string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.snapshotErr != nil {
		return "", nil, false, "", f.snapshotErr
	}
	name := f.snapshotName
	if name == "" {
		name = "Grok Bot"
	}
	return name, append([]GrokAssistantRow(nil), f.snapshotRows...), f.snapshotBusy, "", nil
}

func (f *fakeGrokDriver) SendAndWait(ctx context.Context, botName, prompt string, opts GrokSendOptions) (*GrokSendResult, error) {
	f.mu.Lock()
	f.sendCalls = append(f.sendCalls, fakeGrokSendCall{BotName: botName, Prompt: prompt, FilePaths: append([]string(nil), opts.FilePaths...)})
	res := f.sendResult
	err := f.sendErr
	block := f.sendBlock
	started := f.sendStarted
	f.mu.Unlock()
	if started != nil {
		select {
		case started <- struct{}{}:
		default:
		}
	}
	if block != nil {
		select {
		case <-block:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if err != nil {
		return nil, err
	}
	if res == nil {
		res = &GrokSendResult{Text: "answer", DeliveredKeys: []string{"t1s1"}, BeforeKeys: []string{"t1s0"}}
	}
	copyRes := *res
	copyRes.Media = append([]GrokMedia(nil), res.Media...)
	copyRes.DeliveredKeys = append([]string(nil), res.DeliveredKeys...)
	copyRes.BeforeKeys = append([]string(nil), res.BeforeKeys...)
	return &copyRes, nil
}

func (f *fakeGrokDriver) Interrupt(ctx context.Context) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.interrupts++
	return true
}

func (f *fakeGrokDriver) FetchMediaBytes(ctx context.Context, src, fallbackKind string) ([]byte, string, string, error) {
	f.mu.Lock()
	fn := f.fetchFn
	f.mu.Unlock()
	if fn != nil {
		return fn(ctx, src, fallbackKind)
	}
	return nil, "", "", errors.New("unexpected media fetch")
}

func (f *fakeGrokDriver) Close() {
	f.mu.Lock()
	f.closed = true
	f.mu.Unlock()
}

func (f *fakeGrokDriver) counts() (sends, interrupts int, selects []string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.sendCalls), f.interrupts, append([]string(nil), f.selectCalls...)
}

type grokUploadRecord struct {
	FromID      string
	Filename    string
	ContentType string
	Data        []byte
}

type grokHubMock struct {
	t      *testing.T
	server *httptest.Server

	mu                  sync.Mutex
	peers               []hub.Peer
	served              []hub.ServedPeer
	registerID          string
	conflictOnce        bool
	updateRequested     bool
	messages            []hub.Message
	repeatMessages      bool
	inboundAttachments  map[string][]byte
	registerPayloads    []map[string]any
	heartbeatPayloads   []map[string]any
	sendPayloads        []map[string]any
	activityPayloads    []map[string]any
	deliveredIDs        []int64
	uploads             []grokUploadRecord
	registerCount       int
	heartbeatCount      int
	pollCount           int
	unregisterCount     int
	listPeersCount      int
	nextUploadID        int
	unregisterRequested chan struct{}
}

func newGrokHubMock(t *testing.T) *grokHubMock {
	t.Helper()
	m := &grokHubMock{
		t:                  t,
		registerID:         testGrokHostID,
		inboundAttachments: map[string][]byte{},
		nextUploadID:       1,
		served: []hub.ServedPeer{{
			ID: testGrokChildID, Alias: "그록봇", AgentID: "grokbot:Grok Bot",
		}},
		unregisterRequested: make(chan struct{}, 4),
	}
	m.server = httptest.NewServer(http.HandlerFunc(m.handle))
	t.Cleanup(m.server.Close)
	return m
}

func decodeBodyMap(t *testing.T, r *http.Request) map[string]any {
	t.Helper()
	b, _ := io.ReadAll(r.Body)
	out := map[string]any{}
	if len(b) > 0 {
		if err := json.Unmarshal(b, &out); err != nil {
			t.Fatalf("decode %s body: %v (%s)", r.URL.Path, err, b)
		}
	}
	return out
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	b, _ := json.Marshal(v)
	_, _ = w.Write(b)
}

func (m *grokHubMock) assertRegisterPID(body map[string]any) {
	raw, ok := body["pid"]
	if !ok {
		m.t.Errorf("register payload missing required pid: %v", body)
		return
	}
	pid, ok := raw.(float64)
	if !ok || math.Trunc(pid) != pid || pid != 0 {
		m.t.Errorf("register payload pid must be integer 0, got %#v", raw)
	}
}

func (m *grokHubMock) handle(w http.ResponseWriter, r *http.Request) {
	switch {
	case r.URL.Path == "/register":
		body := decodeBodyMap(m.t, r)
		m.assertRegisterPID(body)
		m.mu.Lock()
		m.registerCount++
		count := m.registerCount
		m.registerPayloads = append(m.registerPayloads, body)
		conflict := m.conflictOnce && count == 1
		id := m.registerID
		served := append([]hub.ServedPeer(nil), m.served...)
		m.mu.Unlock()
		if conflict {
			w.WriteHeader(409)
			fmt.Fprint(w, `{"error":"logical name conflict"}`)
			return
		}
		writeJSON(w, map[string]any{"id": id, "served_peers": served})
	case r.URL.Path == "/heartbeat":
		body := decodeBodyMap(m.t, r)
		m.mu.Lock()
		m.heartbeatCount++
		m.heartbeatPayloads = append(m.heartbeatPayloads, body)
		served := append([]hub.ServedPeer(nil), m.served...)
		update := m.updateRequested
		m.mu.Unlock()
		writeJSON(w, map[string]any{"ok": true, "served_peers": served, "update_requested": update})
	case r.URL.Path == "/list-peers":
		m.mu.Lock()
		m.listPeersCount++
		peers := append([]hub.Peer(nil), m.peers...)
		m.mu.Unlock()
		writeJSON(w, peers)
	case r.URL.Path == "/poll-messages":
		_ = decodeBodyMap(m.t, r)
		m.mu.Lock()
		m.pollCount++
		msgs := append([]hub.Message(nil), m.messages...)
		if !m.repeatMessages {
			m.messages = nil
		}
		m.mu.Unlock()
		writeJSON(w, map[string]any{"messages": msgs})
	case r.URL.Path == "/mark-message-delivered":
		body := decodeBodyMap(m.t, r)
		id := int64(0)
		switch v := body["id"].(type) {
		case float64:
			id = int64(v)
		}
		m.mu.Lock()
		m.deliveredIDs = append(m.deliveredIDs, id)
		m.mu.Unlock()
		writeJSON(w, map[string]any{"ok": true})
	case r.URL.Path == "/send-message":
		body := decodeBodyMap(m.t, r)
		m.mu.Lock()
		m.sendPayloads = append(m.sendPayloads, body)
		m.mu.Unlock()
		writeJSON(w, map[string]any{"ok": true, "id": 900 + len(m.sendPayloads)})
	case r.URL.Path == "/activity":
		body := decodeBodyMap(m.t, r)
		m.mu.Lock()
		m.activityPayloads = append(m.activityPayloads, body)
		m.mu.Unlock()
		writeJSON(w, map[string]any{"ok": true})
	case r.URL.Path == "/attachments" && r.Method == "POST":
		if err := r.ParseMultipartForm(32 << 20); err != nil {
			m.t.Fatalf("parse multipart: %v", err)
		}
		file, header, err := r.FormFile("file")
		if err != nil {
			m.t.Fatalf("multipart file missing: %v", err)
		}
		data, _ := io.ReadAll(file)
		_ = file.Close()
		m.mu.Lock()
		id := fmt.Sprintf("upload-%d", m.nextUploadID)
		m.nextUploadID++
		m.uploads = append(m.uploads, grokUploadRecord{
			FromID: r.FormValue("from_id"), Filename: header.Filename,
			ContentType: header.Header.Get("Content-Type"), Data: data,
		})
		m.mu.Unlock()
		writeJSON(w, map[string]any{"id": id})
	case strings.HasPrefix(r.URL.Path, "/attachments/") && r.Method == "GET":
		id := strings.TrimPrefix(r.URL.Path, "/attachments/")
		m.mu.Lock()
		data, ok := m.inboundAttachments[id]
		m.mu.Unlock()
		if !ok {
			w.WriteHeader(404)
			return
		}
		_, _ = w.Write(data)
	case r.URL.Path == "/unregister":
		m.mu.Lock()
		m.unregisterCount++
		m.mu.Unlock()
		m.unregisterRequested <- struct{}{}
		writeJSON(w, map[string]any{"ok": true})
	case r.URL.Path == "/events":
		w.WriteHeader(404)
	default:
		w.WriteHeader(404)
	}
}

func (m *grokHubMock) snapshot() (registers, heartbeats, unregisters int, sendPayloads []map[string]any, heartbeatPayloads []map[string]any, delivered []int64, uploads []grokUploadRecord) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.registerCount, m.heartbeatCount, m.unregisterCount,
		append([]map[string]any(nil), m.sendPayloads...),
		append([]map[string]any(nil), m.heartbeatPayloads...),
		append([]int64(nil), m.deliveredIDs...),
		append([]grokUploadRecord(nil), m.uploads...)
}

func (m *grokHubMock) setPeers(peers []hub.Peer) {
	m.mu.Lock()
	m.peers = append([]hub.Peer(nil), peers...)
	m.mu.Unlock()
}

func (m *grokHubMock) setMessages(repeat bool, msgs ...hub.Message) {
	m.mu.Lock()
	m.messages = append([]hub.Message(nil), msgs...)
	m.repeatMessages = repeat
	m.mu.Unlock()
}

func newGrokTestHost(t *testing.T, mock *grokHubMock, driver *fakeGrokDriver) *DynamicGrokBotHost {
	t.Helper()
	dir := t.TempDir()
	hc := hub.New(config.Config{BrokerURL: mock.server.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: dir})
	h := NewDynamicGrokBotHost(hc, driver, "GrokBot")
	h.mu.Lock()
	h.state.PeerID = testGrokHostID
	h.state.Agents = []hub.AgentSpec{{ID: "grokbot:Grok Bot", Name: "Grok Bot"}}
	h.served[testGrokChildID] = hub.ServedPeer{ID: testGrokChildID, Alias: "그록봇", AgentID: "grokbot:Grok Bot"}
	h.lastAgentRefresh = time.Now()
	h.mu.Unlock()
	return h
}

func bodyAgents(t *testing.T, body map[string]any) []hub.AgentSpec {
	t.Helper()
	b, err := json.Marshal(body["agents"])
	if err != nil {
		t.Fatalf("marshal agents: %v", err)
	}
	var out []hub.AgentSpec
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatalf("unmarshal agents: %v (%v)", err, body["agents"])
	}
	return out
}

func TestGrokBridgeStateCompatibilityAndAtomicPermissions(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "bridge-state.json")
	seen := make([]int64, 0, 600)
	for i := 1; i <= 600; i++ {
		seen = append(seen, int64(i))
	}
	keys := make([]string, 0, 505)
	for i := 0; i < 505; i++ {
		keys = append(keys, fmt.Sprintf("t1s%d", i))
	}
	state := GrokBridgeState{
		Alias: "GrokBot", PeerID: testGrokHostID,
		Agents:         []hub.AgentSpec{{ID: "grokbot:Grok Bot", Name: "Grok Bot"}},
		SeenMessageIDs: seen,
		HumanRoutes:    map[string]GrokHumanRoute{"Grok Bot": {ToID: "human", RoomID: "room", ReplyFromID: testGrokChildID, UpdatedAt: "2026-01-01T00:00:00Z"}},
		DeliveredKeys:  map[string][]string{"Grok Bot": keys},
		UpdatedAt:      "2026-01-01T00:00:00Z",
	}
	if err := saveGrokBridgeState(path, state); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("bridge-state mode=%o", info.Mode().Perm())
	}
	loaded := loadGrokBridgeState(path, "GrokBot")
	if loaded.PeerID != testGrokHostID || loaded.Alias != "GrokBot" || loaded.HumanRoutes["Grok Bot"].ToID != "human" {
		t.Fatalf("loaded state=%+v", loaded)
	}
	if len(loaded.SeenMessageIDs) != 500 || loaded.SeenMessageIDs[0] != 101 || loaded.SeenMessageIDs[499] != 600 {
		t.Fatalf("seen cap/sort=%v len=%d", loaded.SeenMessageIDs[:3], len(loaded.SeenMessageIDs))
	}
	if got := loaded.DeliveredKeys["Grok Bot"]; len(got) != 500 || got[0] != "t1s5" || got[499] != "t1s504" {
		t.Fatalf("delivered key cap len=%d first=%v", len(got), got[:2])
	}
	var raw map[string]any
	b, _ := os.ReadFile(path)
	if err := json.Unmarshal(b, &raw); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"alias", "peer_id", "agents", "seen_message_ids", "human_routes", "delivered_keys", "updated_at"} {
		if _, ok := raw[key]; !ok {
			t.Fatalf("bridge state missing python-compatible key %q: %v", key, raw)
		}
	}
}

func legacyMachinePeers() []hub.Peer {
	return []hub.Peer{
		{ID: testGrokHostID, Alias: "GrokBot", Kind: "openbot-host", Role: "grokbot"},
		{ID: testGrokChildID, Alias: "그록봇", HostID: testGrokHostID, AgentID: "grokbot:Grok Bot"},
	}
}

func TestRegisterAdoptsSavedHostAndPreservesLegacyChildWithoutDuplicateMint(t *testing.T) {
	mock := newGrokHubMock(t)
	mock.setPeers(legacyMachinePeers())
	dir := t.TempDir()
	state := GrokBridgeState{
		Alias: "GrokBot", PeerID: testGrokHostID,
		Agents: []hub.AgentSpec{{ID: "grokbot-Grok-Bot", Name: "Grok Bot"}},
	}
	if err := saveGrokBridgeState(filepath.Join(dir, "bridge-state.json"), state); err != nil {
		t.Fatal(err)
	}
	hc := hub.New(config.Config{BrokerURL: mock.server.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: dir})
	driver := &fakeGrokDriver{bots: []hub.AgentSpec{{ID: "grokbot-Grok-Bot", Name: "Grok Bot"}}}
	h := NewDynamicGrokBotHost(hc, driver, "GrokBot")
	if err := h.Register(context.Background()); err != nil {
		t.Fatal(err)
	}
	registers, heartbeats, unregisters, _, heartbeatPayloads, _, _ := mock.snapshot()
	if registers != 0 {
		t.Fatalf("saved host should be adopted by heartbeat without /register; registers=%d", registers)
	}
	if unregisters != 0 {
		t.Fatalf("unsafe /unregister path used %d times", unregisters)
	}
	if heartbeats == 0 {
		t.Fatal("no adoption heartbeat recorded")
	}
	agents := bodyAgents(t, heartbeatPayloads[0])
	if len(agents) != 1 || agents[0].ID != "grokbot:Grok Bot" || agents[0].Name != "Grok Bot" {
		t.Fatalf("first heartbeat agents minted/wrong: %+v", agents)
	}
	for _, hb := range heartbeatPayloads {
		for _, agent := range bodyAgents(t, hb) {
			if agent.ID == "grokbot-Grok-Bot" {
				t.Fatalf("duplicate mint candidate leaked into heartbeat: %+v", hb)
			}
		}
	}
	toID, botName := h.resolveTargetBot(context.Background(), testGrokChildID)
	if toID != testGrokChildID || botName != "Grok Bot" {
		t.Fatalf("legacy child resolves to toID=%q bot=%q", toID, botName)
	}
	if got := h.AgentsSnapshot(); len(got) != 1 || got[0].ID != "grokbot:Grok Bot" {
		t.Fatalf("state agents=%+v", got)
	}
}

func TestRegister409AdoptsExistingHostWithoutUnregisterAndHeartbeatUsesLegacyID(t *testing.T) {
	mock := newGrokHubMock(t)
	mock.conflictOnce = true
	mock.setPeers(legacyMachinePeers())
	dir := t.TempDir()
	hc := hub.New(config.Config{BrokerURL: mock.server.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: dir})
	driver := &fakeGrokDriver{bots: []hub.AgentSpec{{ID: "grokbot-Grok-Bot", Name: "Grok Bot"}}}
	h := NewDynamicGrokBotHost(hc, driver, "GrokBot")
	if err := h.Register(context.Background()); err != nil {
		t.Fatal(err)
	}
	registers, heartbeats, unregisters, _, heartbeatPayloads, _, _ := mock.snapshot()
	if registers != 1 || heartbeats == 0 {
		t.Fatalf("register/heartbeat counts=%d/%d", registers, heartbeats)
	}
	if unregisters != 0 {
		t.Fatalf("409 adoption must not unregister existing host (count=%d)", unregisters)
	}
	agents := bodyAgents(t, heartbeatPayloads[0])
	if len(agents) != 1 || agents[0].ID != "grokbot:Grok Bot" {
		t.Fatalf("adoption heartbeat agents=%+v", agents)
	}
}

func TestPollOnceRoutesHumanMessageToLegacyChildAndDedupesRedelivery(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	msg := hub.Message{ID: 101, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-human", Text: "hello grok"}
	mock.setMessages(true, msg)
	handled, err := h.PollOnce(context.Background())
	if err != nil || handled != 1 {
		t.Fatalf("poll handled=%d err=%v", handled, err)
	}
	sends, _, _ := driver.counts()
	if sends != 1 {
		t.Fatalf("driver sends=%d", sends)
	}
	if driver.sendCalls[0].Prompt != "hello grok" {
		t.Fatalf("prompt=%q", driver.sendCalls[0].Prompt)
	}
	_, _, _, sendPayloads, _, delivered, _ := mock.snapshot()
	if len(sendPayloads) != 1 {
		t.Fatalf("send payloads=%v", sendPayloads)
	}
	got := sendPayloads[0]
	if got["from_id"] != testGrokChildID || got["to_id"] != "human-1" || got["room_id"] != "room-human" || got["text"] != "answer" || got["reply_to_id"] != float64(101) {
		t.Fatalf("send payload=%v", got)
	}
	if len(delivered) != 1 || delivered[0] != 101 {
		t.Fatalf("delivered ids=%v", delivered)
	}

	handled, err = h.PollOnce(context.Background())
	if err != nil || handled != 0 {
		t.Fatalf("redelivered poll handled=%d err=%v", handled, err)
	}
	sends, _, _ = driver.counts()
	if sends != 1 {
		t.Fatalf("duplicate delivery reached driver %d times", sends)
	}
	_, _, _, _, _, delivered, _ = mock.snapshot()
	if len(delivered) != 2 || delivered[1] != 101 {
		t.Fatalf("duplicate redelivery was not marked delivered cleanly: %v", delivered)
	}
}

func TestReactionOnlyAckHumanEchoVersusBotDMSilent(t *testing.T) {
	t.Run("human direct gets emoji text", func(t *testing.T) {
		mock := newGrokHubMock(t)
		driver := &fakeGrokDriver{sendResult: &GrokSendResult{Text: "👍", IsReactionOnly: true}}
		h := newGrokTestHost(t, mock, driver)
		h.processMessage(context.Background(), hub.Message{ID: 201, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-human", Text: "nice"})
		_, _, _, sends, _, _, _ := mock.snapshot()
		if len(sends) != 1 || sends[0]["text"] != "👍" {
			t.Fatalf("human reaction sends=%v", sends)
		}
	})

	t.Run("bot DM reaction closes silently", func(t *testing.T) {
		mock := newGrokHubMock(t)
		mock.setPeers([]hub.Peer{{ID: "human-1", Role: "human", Alias: "human"}})
		driver := &fakeGrokDriver{sendResult: &GrokSendResult{Text: "👍", IsReactionOnly: true}}
		h := newGrokTestHost(t, mock, driver)
		h.processMessage(context.Background(), hub.Message{ID: 202, FromID: "otherbot-reaction-test", FromKind: "openbot", ToID: testGrokChildID, RoomID: "peer:otherbot-reaction-test", Text: "ack please"})
		_, _, _, sends, _, _, _ := mock.snapshot()
		if len(sends) != 0 {
			t.Fatalf("bot-DM reaction-only ack echoed to owner: %v", sends)
		}
		if len(driver.sendCalls) != 1 || !strings.Contains(driver.sendCalls[0].Prompt, "[발신:") || !strings.Contains(driver.sendCalls[0].Prompt, "이 대화창의 답장은") {
			t.Fatalf("bot prompt missing Korean envelope: %+v", driver.sendCalls)
		}
	})
}

func TestInterruptCommandSelectsBotClicksStopAndRepliesWithoutInvokingGrok(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	mock.setMessages(false, hub.Message{ID: 301, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-human", Text: "/stop"})
	handled, err := h.PollOnce(context.Background())
	if err != nil || handled != 1 {
		t.Fatalf("handled=%d err=%v", handled, err)
	}
	sends, interrupts, selects := driver.counts()
	if sends != 0 || interrupts != 1 || len(selects) != 1 || selects[0] != "Grok Bot" {
		t.Fatalf("driver sends=%d interrupts=%d selects=%v", sends, interrupts, selects)
	}
	_, _, _, payloads, _, _, _ := mock.snapshot()
	if len(payloads) != 1 || payloads[0]["text"] != "⏹ [Grok Bot] 현재 작업을 중단했습니다." || payloads[0]["reply_to_id"] != float64(301) {
		t.Fatalf("interrupt reply payloads=%v", payloads)
	}
}

func TestIncomingAttachmentsAreDownloadedAndPassedAsLocalFiles(t *testing.T) {
	mock := newGrokHubMock(t)
	mock.inboundAttachments["att-in"] = []byte("attachment body")
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	h.processMessage(context.Background(), hub.Message{
		ID: 401, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-human", Text: "read this",
		Attachments: []hub.Attachment{{ID: "att-in", Name: "note.txt", Mime: "text/plain", Size: 15}},
	})
	if len(driver.sendCalls) != 1 {
		t.Fatalf("send calls=%+v", driver.sendCalls)
	}
	call := driver.sendCalls[0]
	if len(call.FilePaths) != 1 {
		t.Fatalf("file paths=%v", call.FilePaths)
	}
	b, err := os.ReadFile(call.FilePaths[0])
	if err != nil || string(b) != "attachment body" {
		t.Fatalf("downloaded file=%q err=%v", b, err)
	}
	if !strings.Contains(call.Prompt, "[첨부파일]") || !strings.Contains(call.Prompt, call.FilePaths[0]) {
		t.Fatalf("prompt missing attachment section/path: %q", call.Prompt)
	}
}

func TestOutboundMediaUploadPostsExplicitFromIDAndSendMessageReferencesAttachment(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{
		sendResult: &GrokSendResult{Text: "image ready", Media: []GrokMedia{{Kind: "image", Src: "data:image/png;base64,AAA"}}},
		fetchFn: func(ctx context.Context, src, fallbackKind string) ([]byte, string, string, error) {
			return []byte("png-bytes"), "out.png", "image/png", nil
		},
	}
	h := newGrokTestHost(t, mock, driver)
	h.processMessage(context.Background(), hub.Message{ID: 501, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-human", Text: "make image"})
	_, _, _, sends, _, _, uploads := mock.snapshot()
	if len(uploads) != 1 {
		t.Fatalf("uploads=%+v", uploads)
	}
	up := uploads[0]
	if up.FromID != testGrokChildID || up.Filename != "out.png" || up.ContentType != "image/png" || string(up.Data) != "png-bytes" {
		t.Fatalf("upload=%+v", up)
	}
	if len(sends) != 1 {
		t.Fatalf("sends=%v", sends)
	}
	atts, _ := sends[0]["attachments"].([]any)
	if len(atts) != 1 || atts[0] != "upload-1" || sends[0]["from_id"] != testGrokChildID {
		t.Fatalf("send attachments payload=%v", sends[0])
	}
}

func TestBotPeerDMUsesRememberedHumanOwnerRouteAndAntiLoopSuppressesDuplicate(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	h.processMessage(context.Background(), hub.Message{ID: 601, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-human", Text: "first human"})
	uniqueBot := "owner-route-bot-test"
	botText := "ordinary status update for owner routing test"
	h.processMessage(context.Background(), hub.Message{ID: 602, FromID: uniqueBot, FromKind: "openbot", ToID: testGrokChildID, RoomID: "peer:" + uniqueBot, Text: botText})
	h.processMessage(context.Background(), hub.Message{ID: 603, FromID: uniqueBot, FromKind: "openbot", ToID: testGrokChildID, RoomID: "peer:" + uniqueBot, Text: botText})
	sends, _, _ := driver.counts()
	if sends != 2 {
		t.Fatalf("duplicate bot DM reached driver; sends=%d", sends)
	}
	_, _, _, payloads, _, _, _ := mock.snapshot()
	if len(payloads) != 2 {
		t.Fatalf("send payloads=%v", payloads)
	}
	owner := payloads[1]
	if owner["to_id"] != "human-1" || owner["room_id"] != "room-human" {
		t.Fatalf("owner route payload=%v", owner)
	}
	if _, exists := owner["reply_to_id"]; exists {
		t.Fatalf("bot owner forward must not thread back into peer loop: %v", owner)
	}
	h.mu.RLock()
	route := h.state.HumanRoutes["Grok Bot"]
	h.mu.RUnlock()
	if route.ToID != "human-1" || route.RoomID != "room-human" || route.ReplyFromID != testGrokChildID {
		t.Fatalf("persisted human route=%+v", route)
	}
}

func TestPeerUpdateRequestedEventTriggersCallbackAndWake(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	updated := make(chan struct{}, 1)
	h.UpdateRequest = func() { updated <- struct{}{} }
	if !h.handleEvent(hub.Event{Name: "peer_update_requested"}) {
		t.Fatal("peer_update_requested should not terminate host")
	}
	select {
	case <-updated:
	case <-time.After(time.Second):
		t.Fatal("update callback did not fire")
	}
	select {
	case <-h.wakeCh:
	case <-time.After(time.Second):
		t.Fatal("peer_update_requested did not wake host")
	}
}

func TestSeedActiveBotAndFollowupDeliverLateRowOnce(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	driver.snapshotRows = []GrokAssistantRow{{Key: "t8s0", Text: "existing", Idx: 0}}
	h.SeedActiveBot(context.Background())
	h.mu.RLock()
	seeded := append([]string(nil), h.state.DeliveredKeys["Grok Bot"]...)
	h.mu.RUnlock()
	if len(seeded) != 1 || seeded[0] != "t8s0" {
		t.Fatalf("seeded keys=%v", seeded)
	}

	h.rememberHumanRoute("Grok Bot", "human-1", "room-human", testGrokChildID)
	driver.snapshotRows = []GrokAssistantRow{
		{Key: "t8s0", Text: "existing", Idx: 0},
		{Key: "t8s1", Text: "late answer", Idx: 1},
	}
	if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 0 {
		t.Fatalf("first followup pass sent=%d before stability", sent)
	}
	time.Sleep(15 * time.Millisecond)
	if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 1 {
		t.Fatalf("second followup pass sent=%d", sent)
	}
	if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 0 {
		t.Fatalf("followup redelivered on third pass sent=%d", sent)
	}
	_, _, _, sends, _, _, _ := mock.snapshot()
	if len(sends) != 1 || sends[0]["text"] != "late answer" || sends[0]["to_id"] != "human-1" || sends[0]["room_id"] != "room-human" || sends[0]["from_id"] != testGrokChildID {
		t.Fatalf("followup sends=%v", sends)
	}
}

func TestRunHeartbeatContinuesWhileSendAndWaitBlocks(t *testing.T) {
	mock := newGrokHubMock(t)
	mock.setPeers(legacyMachinePeers())
	dir := t.TempDir()
	hc := hub.New(config.Config{BrokerURL: mock.server.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: dir})
	block := make(chan struct{})
	driver := &fakeGrokDriver{
		bots:        []hub.AgentSpec{{ID: "grokbot-Grok-Bot", Name: "Grok Bot"}},
		sendBlock:   block,
		sendStarted: make(chan struct{}, 1),
	}
	h := NewDynamicGrokBotHost(hc, driver, "GrokBot")
	mock.setMessages(false, hub.Message{ID: 701, FromID: "human-1", FromKind: "human", ToID: testGrokChildID, RoomID: "room-human", Text: "slow turn"})
	ctx, cancel := context.WithCancel(context.Background())
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(block) }) }
	defer cancel()
	defer release()
	done := make(chan error, 1)
	go func() { done <- h.Run(ctx, 25*time.Millisecond, 10*time.Millisecond) }()
	select {
	case <-driver.sendStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("blocking SendAndWait did not start")
	}
	_, baselineHeartbeats, _, _, _, _, _ := mock.snapshot()
	wantHeartbeats := baselineHeartbeats + 2
	deadline := time.Now().Add(2 * time.Second)
	for {
		_, heartbeats, _, _, _, _, _ := mock.snapshot()
		if heartbeats >= wantHeartbeats {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("heartbeats starved while SendAndWait blocked: baseline=%d current=%d", baselineHeartbeats, heartbeats)
		}
		time.Sleep(5 * time.Millisecond)
	}
	release()
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("run error=%v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("run did not stop")
	}
}

func TestRunRegistersPollsAndUnregistersOnShutdown(t *testing.T) {
	mock := newGrokHubMock(t)
	mock.setPeers(legacyMachinePeers())
	dir := t.TempDir()
	hc := hub.New(config.Config{BrokerURL: mock.server.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: dir})
	driver := &fakeGrokDriver{bots: []hub.AgentSpec{{ID: "grokbot-Grok-Bot", Name: "Grok Bot"}}}
	h := NewDynamicGrokBotHost(hc, driver, "GrokBot")
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.Run(ctx, 20*time.Millisecond, 20*time.Millisecond) }()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if h.PeerID() != "" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("host did not register")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("run error=%v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("run did not stop")
	}
	_, _, unregisters, _, _, _, _ := mock.snapshot()
	if unregisters != 1 {
		t.Fatalf("unregister count=%d", unregisters)
	}
	driver.mu.Lock()
	closed := driver.closed
	driver.mu.Unlock()
	if !closed {
		t.Fatal("driver was not closed on shutdown")
	}
}
