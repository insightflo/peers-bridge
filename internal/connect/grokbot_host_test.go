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
	toID, botName, err := h.resolveTargetBot(context.Background(), testGrokChildID)
	if err != nil || toID != testGrokChildID || botName != "Grok Bot" {
		t.Fatalf("legacy child resolves to toID=%q bot=%q err=%v", toID, botName, err)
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
	if driver.sendCalls[0].Prompt != "[Room: room-human]\nhello grok" {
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

func TestBotPeerDMGroupLeakGuardAndPeerOriginRouting(t *testing.T) {
	mock := newGrokHubMock(t)
	mock.setPeers([]hub.Peer{
		{ID: "human-ceo", Alias: "CEO", Role: "human", Kind: "human"},
		{ID: "peer-mac", Alias: "맥대표", Kind: "openbot"},
		{ID: "peer-win", Alias: "윈대표", Kind: "openbot"},
		{ID: "peer-in", Alias: "인대표", Kind: "openbot"},
		{ID: "peer-hunter", Alias: "헌터", Kind: "openbot"},
	})
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	now := time.Date(2026, 12, 11, 9, 0, 0, 0, time.UTC)
	h.nowFn = func() time.Time { return now }

	// 1. CEO delegates to 맥대표 in task:3 -> binds PeerOriginRoutes[Grok Bot][peer-mac] = task:3.
	h.processMessage(context.Background(), hub.Message{
		ID: 1001, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
		RoomID: "task:3", Text: "맥대표에게 peers-bridge 홍보 초안 요청해",
	})

	// 2. CEO delegates in task:5 without naming 윈대표, but Grok's reply mentions 윈대표 -> binds peer-win -> task:5.
	driver.mu.Lock()
	driver.sendResult = &GrokSendResult{Text: "윈대표에게 업무 배부 전달했습니다.", DeliveredKeys: []string{"t2s1"}}
	driver.mu.Unlock()
	h.processMessage(context.Background(), hub.Message{
		ID: 1002, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
		RoomID: "task:5", Text: "업무 배부 진행해줘",
	})

	// 3. CEO later talks in grp:hackathon-merry-shipmas-2026 and mentions 인대표 -> HumanRoutes overwrites to grp:*,
	//    peer-in binds to grp:hackathon-merry-shipmas-2026, while peer-mac/peer-win retain task:3/task:5.
	driver.mu.Lock()
	driver.sendResult = &GrokSendResult{Text: "인대표와 상의하겠습니다.", DeliveredKeys: []string{"t3s1"}}
	driver.mu.Unlock()
	now = now.Add(2 * time.Minute)
	h.processMessage(context.Background(), hub.Message{
		ID: 1003, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
		RoomID: "grp:hackathon-merry-shipmas-2026", Text: "인대표 하고 상의해",
	})

	// 4a. Unrelated peer-hunter sends peer:* DM while HumanRoutes is grp:* -> MUST NOT leak into grp:*, routes to direct:<childID>.
	driver.mu.Lock()
	driver.sendResult = &GrokSendResult{Text: "헌터 보고 요약", DeliveredKeys: []string{"t4s1"}}
	driver.mu.Unlock()
	h.processMessage(context.Background(), hub.Message{
		ID: 1004, FromID: "peer-hunter", FromKind: "openbot", ToID: testGrokChildID,
		RoomID: "peer:peer-hunter", Text: "헌터 리서치 결과 보고드립니다 unique-hunter-1",
	})

	// 4b. peer-mac sends peer:* DM -> MUST route back to task:3 despite CEO later chatting in grp:hackathon!
	driver.mu.Lock()
	driver.sendResult = &GrokSendResult{Text: "맥대표 홍보 보고 요약", DeliveredKeys: []string{"t5s1"}}
	driver.mu.Unlock()
	h.processMessage(context.Background(), hub.Message{
		ID: 1005, FromID: "peer-mac", FromKind: "openbot", ToID: testGrokChildID,
		RoomID: "peer:peer-mac", Text: "홍보안 초안 완료 unique-mac-1",
	})

	// 4c. peer-win sends peer:* DM -> MUST route back to task:5 (bound via Grok reply text)!
	driver.mu.Lock()
	driver.sendResult = &GrokSendResult{Text: "윈대표 배부 보고 요약", DeliveredKeys: []string{"t6s1"}}
	driver.mu.Unlock()
	h.processMessage(context.Background(), hub.Message{
		ID: 1006, FromID: "peer-win", FromKind: "openbot", ToID: testGrokChildID,
		RoomID: "peer:peer-win", Text: "업무 배부 완료 unique-win-1",
	})

	// 4d. peer-in sends peer:* DM -> intentionally delegated in grp:hackathon -> returns to grp:hackathon!
	driver.mu.Lock()
	driver.sendResult = &GrokSendResult{Text: "인대표 회신 요약", DeliveredKeys: []string{"t7s1"}}
	driver.mu.Unlock()
	h.processMessage(context.Background(), hub.Message{
		ID: 1007, FromID: "peer-in", FromKind: "openbot", ToID: testGrokChildID,
		RoomID: "peer:peer-in", Text: "해커톤 의견 전달합니다 unique-in-1",
	})

	_, _, _, sends, _, _, _ := mock.snapshot()
	if len(sends) != 7 {
		t.Fatalf("expected 7 sends, got %d: %v", len(sends), sends)
	}
	if sends[3]["to_id"] != "human-ceo" || sends[3]["room_id"] != "direct:"+testGrokChildID {
		t.Fatalf("unrelated peer-hunter leaked or misrouted: %v", sends[3])
	}
	if sends[4]["to_id"] != "human-ceo" || sends[4]["room_id"] != "task:3" {
		t.Fatalf("peer-mac report did not return to task:3: %v", sends[4])
	}
	if sends[5]["to_id"] != "human-ceo" || sends[5]["room_id"] != "task:5" {
		t.Fatalf("peer-win report did not return to task:5: %v", sends[5])
	}
	if sends[6]["to_id"] != "human-ceo" || sends[6]["room_id"] != "grp:hackathon-merry-shipmas-2026" {
		t.Fatalf("intentional group delegation peer-in did not return to grp:hackathon: %v", sends[6])
	}
}

func TestBotPeerDMTaskRoomFreshnessWindow(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	now := time.Date(2026, 12, 11, 10, 0, 0, 0, time.UTC)
	h.nowFn = func() time.Time { return now }

	// CEO sends a message in task:9 without mentioning any peer.
	h.processMessage(context.Background(), hub.Message{
		ID: 1101, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
		RoomID: "task:9", Text: "잠시 대기해줘",
	})

	// Within 10m -> unbound botDM routes to task:9.
	now = now.Add(5 * time.Minute)
	h.processMessage(context.Background(), hub.Message{
		ID: 1102, FromID: "unbound-bot-a", FromKind: "openbot", ToID: testGrokChildID,
		RoomID: "peer:unbound-bot-a", Text: "fresh topic update unique-topic-fresh",
	})

	// After >10m -> unbound botDM conservatively routes to direct:<childID>.
	now = now.Add(10 * time.Minute)
	h.processMessage(context.Background(), hub.Message{
		ID: 1103, FromID: "unbound-bot-b", FromKind: "openbot", ToID: testGrokChildID,
		RoomID: "peer:unbound-bot-b", Text: "stale topic update unique-topic-stale",
	})

	_, _, _, sends, _, _, _ := mock.snapshot()
	if len(sends) != 3 {
		t.Fatalf("expected 3 sends, got %d: %v", len(sends), sends)
	}
	if sends[1]["room_id"] != "task:9" {
		t.Fatalf("fresh task:* route expected task:9, got %v", sends[1])
	}
	if sends[2]["room_id"] != "direct:"+testGrokChildID || sends[2]["to_id"] != "human-ceo" {
		t.Fatalf("stale task:* route expected direct:%s, got %v", testGrokChildID, sends[2])
	}
}

func TestPeerOriginRoutesPersistenceBackcompatAnd24hTTLExpiration(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "bridge-state.json")

	// 1. Backwards compatibility: load legacy bridge-state.json without peer_origin_routes key.
	legacyJSON := `{"alias":"GrokBot","peer_id":"8n7u05s5","agents":[],"seen_message_ids":[1],"human_routes":{"Grok Bot":{"to_id":"human-ceo","room_id":"task:3","reply_from_id":"70gey445","updated_at":"2026-12-11T08:00:00Z"}},"delivered_keys":{},"updated_at":"2026-12-11T08:00:00Z"}`
	if err := os.WriteFile(path, []byte(legacyJSON), 0600); err != nil {
		t.Fatal(err)
	}
	loadedLegacy := loadGrokBridgeState(path, "GrokBot")
	if loadedLegacy.PeerOriginRoutes == nil {
		t.Fatal("legacy load must initialize non-nil PeerOriginRoutes map")
	}
	if loadedLegacy.HumanRoutes["Grok Bot"].RoomID != "task:3" {
		t.Fatalf("legacy human route lost: %+v", loadedLegacy.HumanRoutes)
	}

	// 2. Persist PeerOriginRoutes via host and reload cleanly from bridge-state.json.
	mock := newGrokHubMock(t)
	mock.setPeers([]hub.Peer{{ID: "human-fresh", Role: "human", Alias: "FreshCEO"}})
	driver := &fakeGrokDriver{}
	hc := hub.New(config.Config{BrokerURL: mock.server.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: dir})
	h := NewDynamicGrokBotHost(hc, driver, "GrokBot")
	now := time.Date(2026, 12, 11, 12, 0, 0, 0, time.UTC)
	h.nowFn = func() time.Time { return now }
	h.mu.Lock()
	h.state.PeerID = testGrokHostID
	h.served[testGrokChildID] = hub.ServedPeer{ID: testGrokChildID, Alias: "그록봇", AgentID: "grokbot:Grok Bot"}
	h.mu.Unlock()

	h.rememberHumanRoute("Grok Bot", "human-old", "room-old", testGrokChildID)
	h.rememberPeerOriginRoute("Grok Bot", "peer-mac", GrokHumanRoute{
		ToID: "human-old", RoomID: "task:3", ReplyFromID: testGrokChildID,
		UpdatedAt: now.Format(time.RFC3339),
	})
	if err := h.saveState(); err != nil {
		t.Fatal(err)
	}

	// Reload into a brand-new host instance from the same state dir.
	h2 := NewDynamicGrokBotHost(hc, driver, "GrokBot")
	h2.nowFn = func() time.Time { return now }
	h2.mu.Lock()
	h2.served[testGrokChildID] = hub.ServedPeer{ID: testGrokChildID, Alias: "그록봇", AgentID: "grokbot:Grok Bot"}
	h2.mu.Unlock()

	// Within 24h TTL (at +23h): PeerOriginRoutes and HumanRoutes both valid.
	now = now.Add(23 * time.Hour)
	toID, roomID := h2.resolveBotDMRoute(context.Background(), "Grok Bot", "peer-mac", testGrokChildID)
	if toID != "human-old" || roomID != "task:3" {
		t.Fatalf("persisted peer origin within 24h failed: to=%q room=%q", toID, roomID)
	}
	hTo, hRoom := h2.resolveHumanRoute(context.Background(), "Grok Bot", testGrokChildID)
	if hTo != "human-old" || hRoom != "room-old" {
		t.Fatalf("persisted human route within 24h failed: to=%q room=%q", hTo, hRoom)
	}

	// Past 24h TTL (at +25h): both PeerOriginRoutes and HumanRoutes expire; falls back to fresh human peer + direct:<childID>.
	now = now.Add(2 * time.Hour)
	toID, roomID = h2.resolveBotDMRoute(context.Background(), "Grok Bot", "peer-mac", testGrokChildID)
	if toID != "human-fresh" || roomID != "direct:"+testGrokChildID {
		t.Fatalf("expired routes (>24h) did not fall back cleanly: to=%q room=%q", toID, roomID)
	}

	// Empty UpdatedAt on HumanRoutes is also treated as unset/expired.
	h2.mu.Lock()
	h2.state.HumanRoutes["Grok Bot"] = GrokHumanRoute{ToID: "stale-no-ts", RoomID: "room-stale", ReplyFromID: testGrokChildID, UpdatedAt: ""}
	h2.mu.Unlock()
	hTo, hRoom = h2.resolveHumanRoute(context.Background(), "Grok Bot", testGrokChildID)
	if hTo != "human-fresh" || hRoom != "direct:"+testGrokChildID {
		t.Fatalf("empty UpdatedAt route was not treated as unset: to=%q room=%q", hTo, hRoom)
	}
}

func TestPollFollowupsNoSilentDropWhenNoHumanRouteAndNoStaleGroupLeak(t *testing.T) {
	t.Run("does not mark deliveredKeys when toID is empty and retries once route appears", func(t *testing.T) {
		mock := newGrokHubMock(t)
		driver := &fakeGrokDriver{}
		h := newGrokTestHost(t, mock, driver)
		now := time.Date(2026, 12, 11, 14, 0, 0, 0, time.UTC)
		h.nowFn = func() time.Time { return now }

		driver.snapshotRows = []GrokAssistantRow{{Key: "t9s0", Text: "seed", Idx: 0}}
		h.SeedActiveBot(context.Background())

		// New followup row appears while NO human route and NO human peer exist.
		driver.snapshotRows = []GrokAssistantRow{
			{Key: "t9s0", Text: "seed", Idx: 0},
			{Key: "t9s1", Text: "important async result", Idx: 1},
		}
		if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 0 {
			t.Fatalf("initial stability poll sent=%d", sent)
		}
		now = now.Add(20 * time.Millisecond)
		if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 0 {
			t.Fatalf("poll without human route should send 0, got %d", sent)
		}

		// Verify t9s1 was NOT marked delivered!
		h.mu.RLock()
		keys := append([]string(nil), h.state.DeliveredKeys["Grok Bot"]...)
		h.mu.RUnlock()
		for _, k := range keys {
			if k == "t9s1" {
				t.Fatalf("t9s1 was silently marked delivered when toID was empty: %v", keys)
			}
		}

		// Once a human route becomes available, next PollFollowups delivers t9s1 cleanly.
		h.rememberHumanRoute("Grok Bot", "human-1", "direct:"+testGrokChildID, testGrokChildID)
		if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 1 {
			t.Fatalf("retry after human route appeared sent=%d, want 1", sent)
		}
		_, _, _, sends, _, _, _ := mock.snapshot()
		if len(sends) != 1 || sends[0]["text"] != "important async result" || sends[0]["to_id"] != "human-1" {
			t.Fatalf("retried followup sends=%v", sends)
		}
	})

	t.Run("group-leak guard redirects stale grp:* followup to direct:<botPeerID> while allowing fresh grp:*", func(t *testing.T) {
		mock := newGrokHubMock(t)
		driver := &fakeGrokDriver{}
		h := newGrokTestHost(t, mock, driver)
		now := time.Date(2026, 12, 11, 15, 0, 0, 0, time.UTC)
		h.nowFn = func() time.Time { return now }

		driver.snapshotRows = []GrokAssistantRow{{Key: "t10s0", Text: "seed", Idx: 0}}
		h.SeedActiveBot(context.Background())

		// Human sends a message in grp:hackathon at T=0.
		h.recordHumanTurn("Grok Bot", "human-ceo", "grp:hackathon", testGrokChildID)

		// Fresh followup at T=2m -> allowed into grp:hackathon.
		now = now.Add(2 * time.Minute)
		driver.snapshotRows = []GrokAssistantRow{
			{Key: "t10s0", Text: "seed", Idx: 0},
			{Key: "t10s1", Text: "fresh group followup", Idx: 1},
		}
		_ = h.PollFollowups(context.Background(), 10*time.Millisecond)
		now = now.Add(20 * time.Millisecond)
		if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 1 {
			t.Fatalf("fresh group followup sent=%d, want 1", sent)
		}

		// Stale followup at T=15m (>10m after last human turn in grp:hackathon) -> redirected to direct:<childID>.
		now = now.Add(13 * time.Minute)
		driver.snapshotRows = []GrokAssistantRow{
			{Key: "t10s0", Text: "seed", Idx: 0},
			{Key: "t10s1", Text: "fresh group followup", Idx: 1},
			{Key: "t10s2", Text: "late routine report", Idx: 2},
		}
		_ = h.PollFollowups(context.Background(), 10*time.Millisecond)
		now = now.Add(20 * time.Millisecond)
		if sent := h.PollFollowups(context.Background(), 10*time.Millisecond); sent != 1 {
			t.Fatalf("stale group followup sent=%d, want 1", sent)
		}

		_, _, _, sends, _, _, _ := mock.snapshot()
		if len(sends) != 2 {
			t.Fatalf("expected 2 followup sends, got %d: %v", len(sends), sends)
		}
		if sends[0]["room_id"] != "grp:hackathon" {
			t.Fatalf("fresh group followup room=%v, want grp:hackathon", sends[0]["room_id"])
		}
		if sends[1]["room_id"] != "direct:"+testGrokChildID || sends[1]["to_id"] != "human-ceo" {
			t.Fatalf("stale group followup leaked into grp:*: %v", sends[1])
		}
	})
}

func TestResolveTargetBotAndResolvePeerForBotRejectUnsafeFallbacks(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)

	// 1. Unknown explicit child toID MUST return an error (NOT fall back to host PeerID or "Grok Bot").
	pid, botName, err := h.resolveTargetBot(context.Background(), "unknown-child-999")
	if err == nil || pid != "" || botName != "" {
		t.Fatalf("unknown explicit child should error, got pid=%q bot=%q err=%v", pid, botName, err)
	}

	// processMessage must ignore unknown explicit child without invoking driver or sending under host ID.
	h.processMessage(context.Background(), hub.Message{
		ID: 1201, FromID: "human-1", FromKind: "human", ToID: "unknown-child-999",
		RoomID: "direct:unknown-child-999", Text: "hello stranger",
	})
	sendsCount, _, _ := driver.counts()
	_, _, _, sendPayloads, _, _, _ := mock.snapshot()
	if sendsCount != 0 || len(sendPayloads) != 0 {
		t.Fatalf("unknown explicit child triggered driver=%d or hub sends=%v", sendsCount, sendPayloads)
	}

	// 2. Host-addressed (toID == "" or toID == hostID) with single served child preserves legacy compatibility.
	pid, botName, err = h.resolveTargetBot(context.Background(), testGrokHostID)
	if err != nil || pid != testGrokChildID || botName != "Grok Bot" {
		t.Fatalf("single-bot host-addressed failed: pid=%q bot=%q err=%v", pid, botName, err)
	}
	pid, botName, err = h.resolveTargetBot(context.Background(), "")
	if err != nil || pid != testGrokChildID || botName != "Grok Bot" {
		t.Fatalf("single-bot empty toID failed: pid=%q bot=%q err=%v", pid, botName, err)
	}

	// 3. Multi-bot host: host-addressed MUST error (no arbitrary child/host fallback),
	//    and resolvePeerForBot MUST return "" on unmatched name (never h.PeerID()).
	h.mu.Lock()
	h.state.Agents = []hub.AgentSpec{
		{ID: "grokbot:Grok Bot", Name: "Grok Bot"},
		{ID: "grokbot-chief", Name: "비서실장"},
	}
	h.served["child-chief"] = hub.ServedPeer{ID: "child-chief", Alias: "비서실장", AgentID: "grokbot-chief"}
	h.mu.Unlock()

	if pid, botName, err = h.resolveTargetBot(context.Background(), testGrokHostID); err == nil {
		t.Fatalf("multi-bot host-addressed should fail, got pid=%q bot=%q", pid, botName)
	}
	if got := h.resolvePeerForBot("비서실장"); got != "child-chief" {
		t.Fatalf("matched bot resolvePeerForBot=%q, want child-chief", got)
	}
	if got := h.resolvePeerForBot("없는봇"); got != "" {
		t.Fatalf("unmatched bot on multi-bot host fell back to %q instead of empty", got)
	}
}

func TestFindExistingHostByAliasStrictKindAndAmbiguityGuard(t *testing.T) {
	mock := newGrokHubMock(t)
	driver := &fakeGrokDriver{}
	h := newGrokTestHost(t, mock, driver)
	h.mu.Lock()
	h.state.PeerID = ""
	h.mu.Unlock()

	// 1. Must NOT adopt kind=="openbot" child peer or kind=="" peer.
	mock.setPeers([]hub.Peer{
		{ID: "child-1", Alias: "GrokBot", Kind: "openbot"},
		{ID: "blank-kind", Alias: "GrokBot", Kind: ""},
	})
	if got := h.findExistingHostByAlias(context.Background()); got != "" {
		t.Fatalf("must not adopt non-openbot-host peer, got %q", got)
	}

	// 2. Single matching openbot-host is adopted.
	mock.setPeers([]hub.Peer{
		{ID: "child-1", Alias: "GrokBot", Kind: "openbot"},
		{ID: "host-a", Alias: "GrokBot", Kind: "openbot-host"},
	})
	if got := h.findExistingHostByAlias(context.Background()); got != "host-a" {
		t.Fatalf("expected sole openbot-host host-a, got %q", got)
	}

	// 3. Multiple openbot-hosts with same alias and no saved ID -> refuse ambiguous adoption.
	mock.setPeers([]hub.Peer{
		{ID: "host-a", Alias: "GrokBot", Kind: "openbot-host"},
		{ID: "host-b", Alias: "GrokBot", Kind: "openbot-host"},
	})
	if got := h.findExistingHostByAlias(context.Background()); got != "" {
		t.Fatalf("ambiguous openbot-hosts must be refused, got %q", got)
	}

	// 4. Multiple openbot-hosts with same alias, one matches saved ID -> prefer saved ID.
	h.mu.Lock()
	h.state.PeerID = "host-b"
	h.mu.Unlock()
	if got := h.findExistingHostByAlias(context.Background()); got != "host-b" {
		t.Fatalf("expected saved host-b on disambiguation, got %q", got)
	}
}

func TestDynamicGrokBotHostRoomContextIsolationAndFailureGuard(t *testing.T) {
	t.Run("first empty room normalized to direct emits no switch banner and same room stays clean", func(t *testing.T) {
		mock := newGrokHubMock(t)
		driver := &fakeGrokDriver{}
		h := newGrokTestHost(t, mock, driver)

		// First message has empty RoomID -> normalized to direct:<childID>, prevRoom == "" -> NO switch banner!
		h.processMessage(context.Background(), hub.Message{
			ID: 2001, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "", Text: "first dm",
		})
		// Second message uses explicit direct:<childID> -> same room -> NO switch banner!
		h.processMessage(context.Background(), hub.Message{
			ID: 2002, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "direct:" + testGrokChildID, Text: "second dm",
		})
		// Third message switches to task:3 -> emits direct:<childID> -> task:3 banner!
		h.processMessage(context.Background(), hub.Message{
			ID: 2003, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "task:3", Text: "start task 3",
		})
		// Fourth message stays in task:3 -> NO switch banner!
		h.processMessage(context.Background(), hub.Message{
			ID: 2004, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "task:3", Text: "continue task 3",
		})

		driver.mu.Lock()
		calls := append([]fakeGrokSendCall(nil), driver.sendCalls...)
		driver.mu.Unlock()
		if len(calls) != 4 {
			t.Fatalf("expected 4 calls, got %d", len(calls))
		}
		if strings.Contains(calls[0].Prompt, "[ROOM SWITCH:") || !strings.Contains(calls[0].Prompt, "[Room: direct:"+testGrokChildID+"] (1:1 DM)") {
			t.Fatalf("first normalized empty-room prompt wrong:\n%s", calls[0].Prompt)
		}
		if strings.Contains(calls[1].Prompt, "[ROOM SWITCH:") || !strings.Contains(calls[1].Prompt, "[Room: direct:"+testGrokChildID+"] (1:1 DM)") {
			t.Fatalf("same-room direct prompt wrong:\n%s", calls[1].Prompt)
		}
		if !strings.Contains(calls[2].Prompt, "[ROOM SWITCH: 이전 방(direct:"+testGrokChildID+") → 현재 방(task:3 · Task Topic Room)") || !strings.Contains(calls[2].Prompt, "[Room: task:3] (Task Topic Room)") {
			t.Fatalf("direct->task:3 switch prompt wrong:\n%s", calls[2].Prompt)
		}
		if strings.Contains(calls[3].Prompt, "[ROOM SWITCH:") || !strings.Contains(calls[3].Prompt, "[Room: task:3] (Task Topic Room)") {
			t.Fatalf("same-room task:3 prompt wrong:\n%s", calls[3].Prompt)
		}
	})

	t.Run("failed SendAndWait does not update lastRoomByBot and multi-bot isolation holds", func(t *testing.T) {
		mock := newGrokHubMock(t)
		driver := &fakeGrokDriver{}
		h := newGrokTestHost(t, mock, driver)
		h.mu.Lock()
		h.state.Agents = []hub.AgentSpec{
			{ID: "grokbot:Grok Bot", Name: "Grok Bot"},
			{ID: "grokbot-chief", Name: "비서실장"},
		}
		h.served["child-chief"] = hub.ServedPeer{ID: "child-chief", Alias: "비서실장", AgentID: "grokbot-chief"}
		h.mu.Unlock()

		// 1. Grok Bot first turn in task:3 succeeds.
		h.processMessage(context.Background(), hub.Message{
			ID: 2101, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "task:3", Text: "task 3 init",
		})
		// 2. Grok Bot switches to grp:hackathon, but SendAndWait FAILS -> lastRoomByBot["grok bot"] MUST remain task:3!
		driver.mu.Lock()
		driver.sendErr = errors.New("cdp timeout")
		driver.mu.Unlock()
		h.processMessage(context.Background(), hub.Message{
			ID: 2102, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "grp:hackathon", Text: "failed group turn",
		})
		driver.mu.Lock()
		driver.sendErr = nil
		driver.mu.Unlock()
		// 3. Grok Bot next turn is back in task:3 -> MUST NOT emit a false grp:hackathon->task:3 switch banner!
		h.processMessage(context.Background(), hub.Message{
			ID: 2103, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "task:3", Text: "still task 3",
		})
		// 4. Retry Grok Bot switch to grp:hackathon succeeds -> gets task:3 -> grp:hackathon switch banner!
		h.processMessage(context.Background(), hub.Message{
			ID: 2104, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "grp:hackathon", Text: "group turn retry",
		})
		// 5. Second bot 비서실장 receives its first turn in task:9 -> MUST NOT inherit Grok Bot's grp:hackathon!
		h.processMessage(context.Background(), hub.Message{
			ID: 2105, FromID: "human-ceo", FromKind: "human", ToID: "child-chief",
			RoomID: "task:9", Text: "chief task 9",
		})

		driver.mu.Lock()
		calls := append([]fakeGrokSendCall(nil), driver.sendCalls...)
		driver.mu.Unlock()
		if len(calls) != 5 {
			t.Fatalf("expected 5 calls, got %d", len(calls))
		}
		if strings.Contains(calls[0].Prompt, "[ROOM SWITCH:") {
			t.Fatalf("call 0 should not emit switch banner:\n%s", calls[0].Prompt)
		}
		if strings.Contains(calls[2].Prompt, "[ROOM SWITCH:") {
			t.Fatalf("call 2 fabricated false switch banner after failed SendAndWait:\n%s", calls[2].Prompt)
		}
		if !strings.Contains(calls[3].Prompt, "[ROOM SWITCH: 이전 방(task:3) → 현재 방(grp:hackathon · Group Chat)") {
			t.Fatalf("call 3 retry lost switch banner:\n%s", calls[3].Prompt)
		}
		if strings.Contains(calls[4].Prompt, "[ROOM SWITCH:") || !strings.Contains(calls[4].Prompt, "[Room: task:9] (Task Topic Room)") {
			t.Fatalf("second bot first turn leaked room from Grok Bot:\n%s", calls[4].Prompt)
		}
	})

	t.Run("task to grp switch injects guard while preserving PeerOriginRoutes and grp anti-leak", func(t *testing.T) {
		mock := newGrokHubMock(t)
		mock.setPeers([]hub.Peer{
			{ID: "human-ceo", Alias: "CEO", Role: "human", Kind: "human"},
			{ID: "peer-mac", Alias: "맥대표", Kind: "openbot"},
			{ID: "peer-hunter", Alias: "헌터", Kind: "openbot"},
		})
		driver := &fakeGrokDriver{}
		h := newGrokTestHost(t, mock, driver)
		now := time.Date(2026, 12, 11, 16, 0, 0, 0, time.UTC)
		h.nowFn = func() time.Time { return now }

		// 1. task:3 delegates to 맥대표 -> binds peer-mac -> task:3.
		h.processMessage(context.Background(), hub.Message{
			ID: 2201, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "task:3", Text: "맥대표에게 진행상황 물어봐",
		})
		// 2. Switch to grp:hackathon -> injects room switch banner.
		now = now.Add(time.Minute)
		h.processMessage(context.Background(), hub.Message{
			ID: 2202, FromID: "human-ceo", FromKind: "human", ToID: testGrokChildID,
			RoomID: "grp:hackathon", Text: "해커톤 일정 잡자",
		})
		// 3. peer-mac DM -> MUST still route back to task:3 via PeerOriginRoutes.
		h.processMessage(context.Background(), hub.Message{
			ID: 2203, FromID: "peer-mac", FromKind: "openbot", ToID: testGrokChildID,
			RoomID: "peer:peer-mac", Text: "맥대표 진행 보고 unique-guard-mac",
		})
		// 4. Unrelated peer-hunter DM -> MUST NOT leak into grp:hackathon; routes to direct:<childID>.
		h.processMessage(context.Background(), hub.Message{
			ID: 2204, FromID: "peer-hunter", FromKind: "openbot", ToID: testGrokChildID,
			RoomID: "peer:peer-hunter", Text: "헌터 독립 보고 unique-guard-hunter",
		})

		driver.mu.Lock()
		calls := append([]fakeGrokSendCall(nil), driver.sendCalls...)
		driver.mu.Unlock()
		if len(calls) != 4 {
			t.Fatalf("expected 4 calls, got %d", len(calls))
		}
		if !strings.Contains(calls[1].Prompt, "[ROOM SWITCH: 이전 방(task:3) → 현재 방(grp:hackathon · Group Chat)") {
			t.Fatalf("task:3 -> grp:hackathon switch banner missing:\n%s", calls[1].Prompt)
		}
		if !strings.Contains(calls[2].Prompt, "[ROOM SWITCH: 이전 방(grp:hackathon) → 현재 방(peer:peer-mac · Bot-to-Bot DM)") {
			t.Fatalf("grp:hackathon -> peer:peer-mac switch banner missing:\n%s", calls[2].Prompt)
		}

		_, _, _, sends, _, _, _ := mock.snapshot()
		if len(sends) != 4 {
			t.Fatalf("expected 4 sends, got %d: %v", len(sends), sends)
		}
		if sends[2]["room_id"] != "task:3" || sends[2]["to_id"] != "human-ceo" {
			t.Fatalf("PeerOriginRoutes broken after room switch: %v", sends[2])
		}
		if sends[3]["room_id"] != "direct:"+testGrokChildID || sends[3]["to_id"] != "human-ceo" {
			t.Fatalf("grp:* anti-leak guard broken: %v", sends[3])
		}
	})
}
