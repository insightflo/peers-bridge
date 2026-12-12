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
	"sync/atomic"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
)

func testClient(server string) tclient {
	dir, _ := os.MkdirTemp("", "peers-hub-test")
	return tclient{Client: New(config.Config{BrokerURL: server, BrokerAuth: "tok", Name: "tester", StateDir: dir}), dir: dir}
}

type tclient struct {
	*Client
	dir string
}

func (t tclient) close() { os.RemoveAll(t.dir) }

func TestRegister409ReclaimAndListPeersShapes(t *testing.T) {
	var registers int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok" {
			t.Errorf("missing auth")
		}
		switch r.URL.Path {
		case "/register":
			if atomic.AddInt32(&registers, 1) == 1 {
				w.WriteHeader(409)
				fmt.Fprint(w, `{"error":"alias_conflict"}`)
				return
			}
			fmt.Fprint(w, `{"id":"p1"}`)
		case "/unregister":
			fmt.Fprint(w, `{"ok":true}`)
		case "/list-peers":
			if r.URL.Query().Get("shape") == "obj" {
				fmt.Fprint(w, `{"peers":[{"id":"p1","alias":"tester"}]}`)
			} else {
				fmt.Fprint(w, `[{"id":"p1","alias":"tester"}]`)
			}
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	id, err := c.Register(context.Background())
	if err != nil || id != "p1" {
		t.Fatalf("id=%q err=%v", id, err)
	}
	st, err := os.Stat(filepath.Join(c.dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0600 {
		t.Fatalf("state perm=%o", st.Mode().Perm())
	}
	arr, err := c.ListPeers(context.Background())
	if err != nil || len(arr) != 1 {
		t.Fatalf("arr=%v err=%v", arr, err)
	}
	if c.PeerID() != "p1" {
		t.Fatal("peer id not saved")
	}
}

func TestListPeersObjectShape(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, `{"peers":[{"id":"x"}]}`) }))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	p, err := c.ListPeers(context.Background())
	if err != nil || len(p) != 1 || p[0].ID != "x" {
		t.Fatalf("peers=%v err=%v", p, err)
	}
}

func TestPollAttachmentsCoalesceAndReply(t *testing.T) {
	var delivered []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"me"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/poll-messages":
			fmt.Fprint(w, `{"messages":[{"id":1,"from_id":"human","from_alias":"Human","text":"one","attachments":[{"id":"a1","name":"../evil.txt"}]},{"id":2,"from_id":"human","from_alias":"Human","text":"two"}]}`)
		case "/attachments/a1":
			fmt.Fprint(w, "attachment-data")
		case "/send-message":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			json.Unmarshal(b, &m)
			if m["to_id"] != "human" || m["reply_to_id"].(float64) != 1 {
				t.Errorf("bad send payload %v", m)
			}
			fmt.Fprint(w, `{"ok":true,"id":3}`)
		case "/mark-message-delivered":
			b, _ := io.ReadAll(r.Body)
			var m map[string]int64
			json.Unmarshal(b, &m)
			delivered = append(delivered, fmt.Sprint(m["id"]))
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	res, err := c.PollInbox(context.Background(), false, false, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Messages) != 1 || !strings.Contains(res.Messages[0].Text, "one\n\ntwo") {
		t.Fatalf("coalesced=%+v", res.Messages)
	}
	if len(res.Messages[0].LocalFiles) != 1 {
		t.Fatalf("local files=%v", res.Messages[0].LocalFiles)
	}
	if filepath.Base(res.Messages[0].LocalFiles[0]) != "evil.txt" {
		t.Fatalf("bad sanitized name %q", res.Messages[0].LocalFiles[0])
	}
	if len(delivered) != 0 {
		t.Fatalf("hub PollInbox unexpectedly manual-delivered ids %v", delivered)
	}
	out, err := c.ReplyTo(context.Background(), 1, "answer", nil)
	if err != nil || out["ok"] != true {
		t.Fatalf("reply=%v err=%v", out, err)
	}
}

func TestUploadSendTaskApprovalInterruptAndBundle(t *testing.T) {
	var gotMultipart bool
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"me"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/attachments":
			if strings.Contains(r.Header.Get("Content-Type"), "multipart/form-data") {
				gotMultipart = true
				fmt.Fprint(w, `{"id":"att1"}`)
			} else {
				w.WriteHeader(400)
			}
		case "/send-message":
			fmt.Fprint(w, `{"ok":true,"id":9}`)
		case "/list-tasks":
			fmt.Fprint(w, `{"tasks":[],"counts":{}}`)
		case "/create-task":
			fmt.Fprint(w, `{"ok":true,"task":{"id":1}}`)
		case "/update-task":
			fmt.Fprint(w, `{"ok":true,"task":{"id":1}}`)
		case "/api/approvals":
			fmt.Fprint(w, `{"ok":true,"approval":{"id":2}}`)
		case "/api/peers/p2/interrupt":
			fmt.Fprint(w, `{"ok":true}`)
		case "/list-peers":
			fmt.Fprint(w, `[{"id":"p2","alias":"target"}]`)
		case "/api/bundle/manifest":
			fmt.Fprint(w, `{"version":"1","files":{"peers-test":{"sha256":"abc","size":3,"url":"/api/bundle/peers-test"}}}`)
		case "/api/bundle/peers-test":
			fmt.Fprint(w, "bin")
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	dir := c.dir
	fp := filepath.Join(dir, "f.txt")
	os.WriteFile(fp, []byte("x"), 0600)
	att, err := c.UploadAttachment(context.Background(), fp)
	if err != nil || att != "att1" || !gotMultipart {
		t.Fatalf("att=%q multi=%v err=%v", att, gotMultipart, err)
	}
	if _, err := c.SendMessage(context.Background(), "p2", "hello", "", 0, false, []string{fp}); err != nil {
		t.Fatal(err)
	}
	if _, err := c.ListTasks(context.Background(), "", "", 100); err != nil {
		t.Fatal(err)
	}
	if _, err := c.CreateTask(context.Background(), "t", "d", nil, "", "", "", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := c.UpdateTask(context.Background(), 1, map[string]string{"status": "done"}); err != nil {
		t.Fatal(err)
	}
	if _, err := c.RequestApproval(context.Background(), "t", "s", "", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := c.InterruptPeer(context.Background(), "target", "", ""); err != nil {
		t.Fatal(err)
	}
	m, err := c.FetchBundleManifest(context.Background())
	if err != nil || m.Files["peers-test"].SHA256 != "abc" {
		t.Fatalf("manifest=%+v err=%v", m, err)
	}
	b, err := c.FetchBundleFile(context.Background(), "peers-test")
	if err != nil || string(b) != "bin" {
		t.Fatalf("bundle=%q err=%v", b, err)
	}
}

func TestSSEEvents(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, ": connected\n\nevent: wake\ndata: {\"type\":\"interrupt\",\"peer_id\":\"p\",\"seq\":7}\n\n")
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	ch := make(chan Event, 1)
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	_ = c.StreamEvents(ctx, "p", func(e Event) {
		if e.Name == "wake" {
			ch <- e
		}
	})
	select {
	case e := <-ch:
		pid, seq, typ := e.InterruptPayload()
		if pid != "p" || seq != 7 || typ != "interrupt" {
			t.Fatalf("bad payload %q %d %q", pid, seq, typ)
		}
	case <-time.After(time.Second):
		t.Fatal("no sse event")
	}
}

func TestCoalesceInterruptBoundaries(t *testing.T) {
	msgs := []Message{{ID: 1, FromID: "a", Text: "x"}, {ID: 2, FromID: "a", Text: "y"}, {ID: 3, FromID: "a", Text: "!stop"}, {ID: 4, FromID: "a", Text: "z"}}
	out := CoalesceMessages(msgs)
	if len(out) != 3 || len(out[0].CoalescedIDs) != 2 {
		t.Fatalf("out=%+v", out)
	}
}

func TestBundleManifestRealBrokerPlatformsArray(t *testing.T) {
	payload := `{
		"version":"0.5.14",
		"files":{},
		"binaries":{
			"version":"0.5.14",
			"release_base_url":"https://github.com/insightflo/peers-bridge/releases/download/v0.5.14",
			"checksums_url":"https://github.com/insightflo/peers-bridge/releases/download/v0.5.14/peers-checksums.txt",
			"platforms":["peers-darwin-arm64","peers-linux-arm64","peers-linux-amd64","peers-windows-amd64.exe"]
		}
	}`
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/bundle/manifest" {
			w.WriteHeader(404)
			return
		}
		fmt.Fprint(w, payload)
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	m, err := c.FetchBundleManifest(context.Background())
	if err != nil {
		t.Fatalf("real broker manifest did not decode: %v", err)
	}
	if m.Binaries == nil {
		t.Fatal("binaries missing")
	}
	want := []string{"peers-darwin-arm64", "peers-linux-arm64", "peers-linux-amd64", "peers-windows-amd64.exe"}
	if strings.Join(m.Binaries.Platforms.List, ",") != strings.Join(want, ",") {
		t.Fatalf("platform list=%v", m.Binaries.Platforms.List)
	}
	if len(m.Binaries.Platforms.Map) != 0 {
		t.Fatalf("array payload unexpectedly populated nested map: %v", m.Binaries.Platforms.Map)
	}
	if !m.Binaries.Platforms.HasAsset("peers-linux-arm64") {
		t.Fatal("HasAsset did not find real broker platform")
	}
}

func TestBundleManifestLegacyNestedPlatformsObject(t *testing.T) {
	var m BundleManifest
	err := json.Unmarshal([]byte(`{
		"version":"1",
		"files":{},
		"binaries":{
			"version":"1",
			"release_base_url":"http://release",
			"checksums_url":"http://release/peers-checksums.txt",
			"platforms":{"linux":{"amd64":{"sha256":"abc","size":3,"url":"http://release/peers-linux-amd64"}}}
		}
	}`), &m)
	if err != nil {
		t.Fatalf("legacy nested manifest did not decode: %v", err)
	}
	got := m.Binaries.Platforms.Map["linux"]["amd64"]
	if got.SHA256 != "abc" || got.URL != "http://release/peers-linux-amd64" {
		t.Fatalf("legacy nested platform=%+v", got)
	}
	if len(m.Binaries.Platforms.List) != 0 {
		t.Fatalf("object payload unexpectedly populated list: %v", m.Binaries.Platforms.List)
	}
}

func TestBundleManifestRejectsInvalidPlatformsShape(t *testing.T) {
	var m BundleManifest
	if err := json.Unmarshal([]byte(`{"version":"1","files":{},"binaries":{"platforms":"linux-amd64"}}`), &m); err == nil {
		t.Fatal("scalar platforms shape unexpectedly decoded")
	}
}

func TestRegisterOpenBotHost409AdoptsWithoutUnregister(t *testing.T) {
	var registerCalls, unregisterCalls, heartbeatCalls int32
	var heartbeatID string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			atomic.AddInt32(&registerCalls, 1)
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Errorf("decode register: %v", err)
			}
			if body["kind"] != "openbot-host" {
				t.Errorf("register kind=%v", body["kind"])
			}
			w.WriteHeader(409)
			fmt.Fprint(w, `{"error":"alias_conflict"}`)
		case "/heartbeat":
			atomic.AddInt32(&heartbeatCalls, 1)
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Errorf("decode heartbeat: %v", err)
			}
			heartbeatID, _ = body["id"].(string)
			fmt.Fprint(w, `{"ok":true}`)
		case "/unregister":
			atomic.AddInt32(&unregisterCalls, 1)
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	c.Kind = "openbot-host"
	c.Name = "OpenBot-Mac"
	if err := c.SavePeerID("host-live"); err != nil {
		t.Fatal(err)
	}
	id, err := c.Register(context.Background())
	if err != nil || id != "host-live" {
		t.Fatalf("id=%q err=%v", id, err)
	}
	if atomic.LoadInt32(&unregisterCalls) != 0 {
		t.Fatal("openbot-host 409 destructively called /unregister")
	}
	if atomic.LoadInt32(&registerCalls) != 1 {
		t.Fatalf("register calls=%d want 1", registerCalls)
	}
	if atomic.LoadInt32(&heartbeatCalls) != 1 || heartbeatID != "host-live" {
		t.Fatalf("heartbeat calls=%d id=%q", heartbeatCalls, heartbeatID)
	}
}

func TestRegisterOpenBotHost409RejectsReregisterAliasAdoption(t *testing.T) {
	var registerCalls, unregisterCalls, heartbeatCalls int32
	var heartbeatID string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			atomic.AddInt32(&registerCalls, 1)
			w.WriteHeader(409)
			fmt.Fprint(w, `{"error":"alias_conflict"}`)
		case "/list-peers":
			fmt.Fprint(w, `[{"id":"host-conflict","alias":"OpenBot-Mac"}]`)
		case "/heartbeat":
			atomic.AddInt32(&heartbeatCalls, 1)
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Errorf("decode heartbeat: %v", err)
			}
			heartbeatID, _ = body["id"].(string)
			fmt.Fprint(w, `{"ok":true,"reregister":true}`)
		case "/unregister":
			atomic.AddInt32(&unregisterCalls, 1)
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	c.Kind = "openbot-host"
	c.Name = "OpenBot-Mac"

	id, err := c.Register(context.Background())
	if err == nil || !IsHTTPStatus(err, 409) {
		t.Fatalf("err=%v want HTTP 409", err)
	}
	if id != "" {
		t.Fatalf("id=%q want empty rejected adoption", id)
	}
	if atomic.LoadInt32(&unregisterCalls) != 0 {
		t.Fatal("openbot-host cold-start 409 destructively called /unregister")
	}
	if atomic.LoadInt32(&registerCalls) != 1 {
		t.Fatalf("register calls=%d want 1", registerCalls)
	}
	if atomic.LoadInt32(&heartbeatCalls) != 1 || heartbeatID != "host-conflict" {
		t.Fatalf("heartbeat calls=%d id=%q", heartbeatCalls, heartbeatID)
	}
}

func TestAttachmentDirOverrideAtomicDownloadAndSizeCache(t *testing.T) {
	override := t.TempDir()
	t.Setenv("PEERS_BRIDGE_ATTACHMENT_DIR", override)
	var downloads int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/attachments/a1" {
			w.WriteHeader(404)
			return
		}
		atomic.AddInt32(&downloads, 1)
		fmt.Fprint(w, "hello")
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	msg := Message{ID: 77, Attachments: []Attachment{{ID: "a1", Name: "../report.txt", Size: 5}}}
	paths, err := c.DownloadAttachments(context.Background(), msg)
	if err != nil || len(paths) != 1 {
		t.Fatalf("paths=%v err=%v", paths, err)
	}
	want := filepath.Join(override, "77", "report.txt")
	if paths[0] != want {
		t.Fatalf("download path=%q want %q", paths[0], want)
	}
	b, err := os.ReadFile(want)
	if err != nil || string(b) != "hello" {
		t.Fatalf("downloaded data=%q err=%v", b, err)
	}
	if _, err := os.Stat(want + ".part"); !os.IsNotExist(err) {
		t.Fatalf(".part file left behind err=%v", err)
	}
	paths, err = c.DownloadAttachments(context.Background(), msg)
	if err != nil || len(paths) != 1 || paths[0] != want {
		t.Fatalf("cache paths=%v err=%v", paths, err)
	}
	if got := atomic.LoadInt32(&downloads); got != 1 {
		t.Fatalf("size-cache did not skip re-download, downloads=%d", got)
	}
}

func TestCleanupAttachmentDirsAndKeepHoursEnv(t *testing.T) {
	base := t.TempDir()
	oldDir := filepath.Join(base, "old")
	newDir := filepath.Join(base, "new")
	for _, dir := range []string{oldDir, newDir} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	oldTime := time.Now().Add(-48 * time.Hour)
	if err := os.Chtimes(oldDir, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	if err := CleanupAttachmentDirs(base, 24); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(oldDir); !os.IsNotExist(err) {
		t.Fatalf("old attachment dir still exists err=%v", err)
	}
	if _, err := os.Stat(newDir); err != nil {
		t.Fatalf("new attachment dir removed: %v", err)
	}
	if err := os.Chtimes(newDir, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	if err := CleanupAttachmentDirs(base, -1); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(newDir); err != nil {
		t.Fatalf("negative keep-hours removed dir: %v", err)
	}

	t.Setenv("PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS", "1.5")
	if got := AttachmentKeepHours(); got != 1.5 {
		t.Fatalf("custom keep hours=%v", got)
	}
	t.Setenv("PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS", "invalid")
	if got := AttachmentKeepHours(); got != 168.0 {
		t.Fatalf("invalid keep hours=%v", got)
	}
	t.Setenv("PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS", "-2")
	if got := AttachmentKeepHours(); got != -2 {
		t.Fatalf("negative keep hours=%v", got)
	}
}

func TestAttachmentKeepHoursRejectsNonFiniteValues(t *testing.T) {
	for _, raw := range []string{"NaN", "Inf", "-Inf"} {
		t.Run(raw, func(t *testing.T) {
			t.Setenv("PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS", raw)
			if got := AttachmentKeepHours(); got != 168.0 {
				t.Fatalf("non-finite keep hours %q=%v want default 168", raw, got)
			}
		})
	}
}

func TestSendMessageAsAndUploadAttachmentBytesAs(t *testing.T) {
	var sendPayload map[string]any
	var uploadFromID, uploadFilename, uploadMIME, uploadData string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/attachments":
			if err := r.ParseMultipartForm(1024); err != nil {
				t.Errorf("parse multipart: %v", err)
			}
			uploadFromID = r.FormValue("from_id")
			file, header, err := r.FormFile("file")
			if err != nil {
				t.Errorf("form file: %v", err)
				w.WriteHeader(400)
				return
			}
			defer file.Close()
			b, _ := io.ReadAll(file)
			uploadFilename = header.Filename
			uploadMIME = header.Header.Get("Content-Type")
			uploadData = string(b)
			fmt.Fprint(w, `{"id":"att-1"}`)
		case "/send-message":
			if err := json.NewDecoder(r.Body).Decode(&sendPayload); err != nil {
				t.Errorf("decode send: %v", err)
			}
			fmt.Fprint(w, `{"ok":true,"id":44}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	attID, err := c.UploadAttachmentBytesAs(context.Background(), "child-1", "notes.txt", "text/plain", []byte("abc"))
	if err != nil || attID != "att-1" {
		t.Fatalf("attID=%q err=%v", attID, err)
	}
	if uploadFromID != "child-1" || uploadFilename != "notes.txt" || uploadMIME != "text/plain" || uploadData != "abc" {
		t.Fatalf("upload fields from=%q filename=%q mime=%q data=%q", uploadFromID, uploadFilename, uploadMIME, uploadData)
	}
	res, err := c.SendMessageAs(context.Background(), "child-1", "human", "direct:child-1", "hello", true, []string{"att-1"})
	if err != nil || res["ok"] != true {
		t.Fatalf("send res=%v err=%v", res, err)
	}
	if sendPayload["from_id"] != "child-1" || sendPayload["to_id"] != "human" || sendPayload["room_id"] != "direct:child-1" || sendPayload["text"] != "hello" || sendPayload["proactive"] != true {
		t.Fatalf("send payload=%v", sendPayload)
	}
	atts, ok := sendPayload["attachments"].([]any)
	if !ok || len(atts) != 1 || atts[0] != "att-1" {
		t.Fatalf("send attachments=%v", sendPayload["attachments"])
	}
	if _, present := sendPayload["from_pid"]; present {
		t.Fatalf("SendMessageAs unexpectedly includes from_pid: %v", sendPayload)
	}
}

func TestSetActivityAsUsesExplicitPeerID(t *testing.T) {
	var activityPayload map[string]any
	var registerCalls int32
	longDetail := strings.Repeat("abcdef", 30)
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			atomic.AddInt32(&registerCalls, 1)
			fmt.Fprint(w, `{"id":"host-1"}`)
		case "/activity":
			if err := json.NewDecoder(r.Body).Decode(&activityPayload); err != nil {
				t.Errorf("decode activity: %v", err)
			}
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	if _, err := c.SetActivityAs(context.Background(), "child-9", "working", longDetail); err != nil {
		t.Fatal(err)
	}
	if atomic.LoadInt32(&registerCalls) != 0 {
		t.Fatalf("SetActivityAs unexpectedly registered client %d time(s)", registerCalls)
	}
	if activityPayload["id"] != "child-9" || activityPayload["activity"] != "working" {
		t.Fatalf("activity payload=%v", activityPayload)
	}
	if got := len([]rune(activityPayload["activity_detail"].(string))); got != 120 {
		t.Fatalf("activity detail rune length=%d want 120", got)
	}
	if _, err := c.SetActivityAs(context.Background(), "", "idle", ""); err == nil {
		t.Fatal("expected empty peer id error")
	}
}

func TestSendMessageAsReplyUploadsFilesAndThreadsReply(t *testing.T) {
	var sendPayload map[string]any
	var uploadFromIDs, uploadNames []string
	var uploadCount int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/attachments":
			if err := r.ParseMultipartForm(1024); err != nil {
				t.Errorf("parse multipart: %v", err)
			}
			uploadFromIDs = append(uploadFromIDs, r.FormValue("from_id"))
			_, header, err := r.FormFile("file")
			if err != nil {
				t.Errorf("form file: %v", err)
				w.WriteHeader(400)
				return
			}
			uploadNames = append(uploadNames, header.Filename)
			n := atomic.AddInt32(&uploadCount, 1)
			fmt.Fprintf(w, `{"id":"att-%d"}`, n)
		case "/send-message":
			if err := json.NewDecoder(r.Body).Decode(&sendPayload); err != nil {
				t.Errorf("decode send: %v", err)
			}
			fmt.Fprint(w, `{"ok":true,"id":99}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	dir := t.TempDir()
	img := filepath.Join(dir, "image.png")
	if err := os.WriteFile(img, []byte("png-data"), 0600); err != nil {
		t.Fatal(err)
	}
	c := testClient(ts.URL)
	defer c.close()
	res, err := c.SendMessageAsReply(context.Background(), "child-1", "human", "direct:child-1", 77, "caption", false, []string{img})
	if err != nil || res["ok"] != true {
		t.Fatalf("send reply res=%v err=%v", res, err)
	}
	if len(uploadFromIDs) != 1 || uploadFromIDs[0] != "child-1" || uploadNames[0] != "image.png" {
		t.Fatalf("uploads from=%v names=%v", uploadFromIDs, uploadNames)
	}
	if sendPayload["from_id"] != "child-1" || sendPayload["to_id"] != "human" || sendPayload["room_id"] != "direct:child-1" || sendPayload["reply_to_id"].(float64) != 77 || sendPayload["text"] != "caption" {
		t.Fatalf("send payload=%v", sendPayload)
	}
	atts, ok := sendPayload["attachments"].([]any)
	if !ok || len(atts) != 1 || atts[0] != "att-1" {
		t.Fatalf("send attachments=%v", sendPayload["attachments"])
	}
}

func TestClientPrefersDirectCFAccessCompatibleRoutes(t *testing.T) {
	var paths []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.Method+" "+r.URL.Path)
		switch r.URL.Path {
		case "/approvals":
			fmt.Fprint(w, `{"ok":true,"approval":{"id":2}}`)
		case "/list-peers":
			fmt.Fprint(w, `[]`)
		case "/peers/p2/interrupt":
			fmt.Fprint(w, `{"ok":true}`)
		case "/tasks":
			if r.URL.Query().Get("status") != "queued" || r.URL.Query().Get("assignee") != "bot" || r.URL.Query().Get("limit") != "7" {
				t.Errorf("bad tasks query %q", r.URL.RawQuery)
			}
			fmt.Fprint(w, `{"tasks":[],"counts":{}}`)
		case "/bundle/manifest":
			fmt.Fprint(w, `{"version":"1","files":{"peers-test":{"sha256":"abc","size":3,"url":"/bundle/peers-test"}}}`)
		case "/bundle/peers-test":
			fmt.Fprint(w, "bin")
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	if _, err := c.RequestApproval(context.Background(), "title", "summary", "", "me"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.InterruptPeer(context.Background(), "p2", "", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := c.ListTasks(context.Background(), "queued", "bot", 7); err != nil {
		t.Fatal(err)
	}
	if _, err := c.FetchBundleManifest(context.Background()); err != nil {
		t.Fatal(err)
	}
	if b, err := c.FetchBundleFile(context.Background(), "peers-test"); err != nil || string(b) != "bin" {
		t.Fatalf("bundle=%q err=%v", b, err)
	}
	joined := strings.Join(paths, "\n")
	for _, want := range []string{"POST /approvals", "POST /peers/p2/interrupt", "GET /tasks", "GET /bundle/manifest", "GET /bundle/peers-test"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("missing direct route %q in:\n%s", want, joined)
		}
	}
	if strings.Contains(joined, "/api/approvals") || strings.Contains(joined, "/api/peers/") || strings.Contains(joined, "/api/tasks") || strings.Contains(joined, "/api/bundle/") {
		t.Fatalf("modern routes unexpectedly fell back to /api:\n%s", joined)
	}
}

func TestClientFallsBackToAPIRoutesOn404(t *testing.T) {
	var paths []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.Method+" "+r.URL.Path)
		switch r.URL.Path {
		case "/api/approvals":
			fmt.Fprint(w, `{"ok":true,"approval":{"id":2}}`)
		case "/list-peers":
			fmt.Fprint(w, `[]`)
		case "/api/peers/p2/interrupt":
			fmt.Fprint(w, `{"ok":true}`)
		case "/api/tasks":
			fmt.Fprint(w, `{"tasks":[],"counts":{}}`)
		case "/api/bundle/manifest":
			fmt.Fprint(w, `{"version":"1","files":{"peers-test":{"sha256":"abc","size":3,"url":"/api/bundle/peers-test"}}}`)
		case "/api/bundle/peers-test":
			fmt.Fprint(w, "bin")
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	if _, err := c.RequestApproval(context.Background(), "title", "summary", "", "me"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.InterruptPeer(context.Background(), "p2", "", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := c.ListTasks(context.Background(), "", "", 100); err != nil {
		t.Fatal(err)
	}
	if _, err := c.FetchBundleManifest(context.Background()); err != nil {
		t.Fatal(err)
	}
	if b, err := c.FetchBundleFile(context.Background(), "peers-test"); err != nil || string(b) != "bin" {
		t.Fatalf("bundle=%q err=%v", b, err)
	}
	joined := strings.Join(paths, "\n")
	for _, pair := range [][2]string{
		{"POST /approvals", "POST /api/approvals"},
		{"POST /peers/p2/interrupt", "POST /api/peers/p2/interrupt"},
		{"GET /tasks", "GET /api/tasks"},
		{"GET /bundle/manifest", "GET /api/bundle/manifest"},
		{"GET /bundle/peers-test", "GET /api/bundle/peers-test"},
	} {
		direct := strings.Index(joined, pair[0])
		api := strings.Index(joined, pair[1])
		if direct < 0 || api < 0 || direct > api {
			t.Fatalf("fallback order for %q -> %q wrong in:\n%s", pair[0], pair[1], joined)
		}
	}
}

func TestClientFallsBackToAPIRoutesOnLegacyPlainTextGET(t *testing.T) {
	var paths []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.Method+" "+r.URL.Path)
		switch r.URL.Path {
		case "/tasks", "/bundle/manifest", "/bundle/peers-test":
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			fmt.Fprint(w, "claude-peers broker")
		case "/api/tasks":
			if r.URL.Query().Get("status") != "queued" || r.URL.Query().Get("assignee") != "bot" || r.URL.Query().Get("limit") != "7" {
				t.Errorf("bad fallback tasks query %q", r.URL.RawQuery)
			}
			fmt.Fprint(w, `{"tasks":[{"id":1}],"counts":{"queued":1},"source":"api"}`)
		case "/api/bundle/manifest":
			fmt.Fprint(w, `{"version":"1","files":{"peers-test":{"sha256":"abc","size":3,"url":"/api/bundle/peers-test"}}}`)
		case "/api/bundle/peers-test":
			fmt.Fprint(w, "bin")
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	tasks, err := c.ListTasks(context.Background(), "queued", "bot", 7)
	if err != nil {
		t.Fatal(err)
	}
	if tasks["source"] != "api" {
		t.Fatalf("tasks did not come from API fallback: %v", tasks)
	}
	m, err := c.FetchBundleManifest(context.Background())
	if err != nil || m.Files["peers-test"].SHA256 != "abc" {
		t.Fatalf("manifest=%+v err=%v", m, err)
	}
	if b, err := c.FetchBundleFile(context.Background(), "peers-test"); err != nil || string(b) != "bin" {
		t.Fatalf("bundle=%q err=%v", b, err)
	}
	joined := strings.Join(paths, "\n")
	for _, pair := range [][2]string{
		{"GET /tasks", "GET /api/tasks"},
		{"GET /bundle/manifest", "GET /api/bundle/manifest"},
		{"GET /bundle/peers-test", "GET /api/bundle/peers-test"},
	} {
		direct := strings.Index(joined, pair[0])
		api := strings.Index(joined, pair[1])
		if direct < 0 || api < 0 || direct > api {
			t.Fatalf("legacy plain-text fallback order for %q -> %q wrong in:\n%s", pair[0], pair[1], joined)
		}
	}
}

func TestBackendHealthHeartbeatRegisterSerializationAndRedaction(t *testing.T) {
	var muCaptures struct {
		register  map[string]any
		heartbeat []map[string]any
	}
	var registerCount int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		var payload map[string]any
		_ = json.Unmarshal(b, &payload)
		switch r.URL.Path {
		case "/register":
			muCaptures.register = payload
			atomic.AddInt32(&registerCount, 1)
			fmt.Fprint(w, `{"id":"health-peer"}`)
		case "/heartbeat":
			muCaptures.heartbeat = append(muCaptures.heartbeat, payload)
			fmt.Fprint(w, `{"ok":true,"reconnect_requested":true,"reconnect_mode":"restart","reconnect_seq":77,"reconnect_requested_at":"2026-12-10T00:00:00Z"}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	secretErr := "OpenBot API unreachable token=secret-token Authorization: Bearer bearer-secret " + strings.Repeat("x", 320)
	c.SetBackendHealth("degraded", secretErr)
	if _, err := c.Register(context.Background()); err != nil {
		t.Fatal(err)
	}
	if atomic.LoadInt32(&registerCount) != 1 {
		t.Fatalf("register count=%d", registerCount)
	}
	if muCaptures.register["backend_status"] != "degraded" {
		t.Fatalf("register backend payload=%v", muCaptures.register)
	}
	errText, _ := muCaptures.register["backend_error"].(string)
	if strings.Contains(errText, "secret-token") || strings.Contains(errText, "bearer-secret") {
		t.Fatalf("backend error leaked secret: %q", errText)
	}
	if !strings.Contains(errText, "token=[redacted]") || !strings.Contains(errText, "Bearer [redacted]") {
		t.Fatalf("backend error was not redacted: %q", errText)
	}
	if got := len([]rune(errText)); got > 300 {
		t.Fatalf("backend error length=%d", got)
	}

	hb, err := c.Heartbeat(context.Background(), c.PeerID(), "", "")
	if err != nil {
		t.Fatal(err)
	}
	if !hb.ReconnectRequested || hb.ReconnectMode != "restart" || hb.ReconnectSeq != 77 || hb.ReconnectRequestedAt != "2026-12-10T00:00:00Z" {
		t.Fatalf("reconnect heartbeat response=%+v", hb)
	}
	if len(muCaptures.heartbeat) != 1 || muCaptures.heartbeat[0]["backend_status"] != "degraded" {
		t.Fatalf("heartbeat payloads=%v", muCaptures.heartbeat)
	}

	c.SetBackendHealth("ok", "ignored")
	if _, err := c.Heartbeat(context.Background(), c.PeerID(), "", ""); err != nil {
		t.Fatal(err)
	}
	last := muCaptures.heartbeat[len(muCaptures.heartbeat)-1]
	if last["backend_status"] != "ok" {
		t.Fatalf("ok heartbeat payload=%v", last)
	}
	if value, exists := last["backend_error"]; !exists || value != "" {
		t.Fatalf("ok heartbeat backend_error=%v exists=%v", value, exists)
	}
	status, errMsg := c.BackendHealth()
	if status != "ok" || errMsg != "" {
		t.Fatalf("backend health=(%q,%q)", status, errMsg)
	}
}

func TestSSEReconnectRequestedPayload(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: peer_reconnect_requested\ndata: {\"peer_id\":\"host-1\",\"requested_peer_id\":\"child-1\",\"mode\":\"RESTART\",\"seq\":42,\"requested_at\":\"2026-12-10T01:02:03Z\"}\n\n")
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()
	ch := make(chan Event, 1)
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	_ = c.StreamEvents(ctx, "child-1", func(e Event) {
		if e.Name == "peer_reconnect_requested" {
			ch <- e
		}
	})
	select {
	case e := <-ch:
		peerID, mode, seq, ok := e.ReconnectPayload()
		if !ok || peerID != "child-1" || mode != "restart" || seq != 42 {
			t.Fatalf("reconnect payload=(%q,%q,%d,%v)", peerID, mode, seq, ok)
		}
		if got := e.ReconnectRequestedAt(); got != "2026-12-10T01:02:03Z" {
			t.Fatalf("requested_at=%q", got)
		}
	case <-time.After(time.Second):
		t.Fatal("no reconnect sse event")
	}
}

func TestAdoptPeerByAliasKindAndAmbiguityGuards(t *testing.T) {
	t.Run("skips mismatched kind across all kinds", func(t *testing.T) {
		var hbCalls int32
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/list-peers":
				fmt.Fprint(w, `[{"id":"o53btbz5","alias":"시스","kind":"openbot","status":"online"}]`)
			case "/heartbeat":
				atomic.AddInt32(&hbCalls, 1)
				fmt.Fprint(w, `{"ok":true}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer ts.Close()

		for _, clientKind := range []string{"peer", "openbot-host"} {
			c := testClient(ts.URL)
			c.Kind = clientKind
			c.Name = "시스"
			got := c.AdoptPeerByAlias(context.Background())
			c.close()
			if got != "" {
				t.Fatalf("kind=%q unexpectedly adopted openbot child %q", clientKind, got)
			}
		}
		if atomic.LoadInt32(&hbCalls) != 0 {
			t.Fatalf("mismatched kind triggered %d heartbeat(s)", hbCalls)
		}
	})

	t.Run("refuses ambiguous duplicate alias candidates", func(t *testing.T) {
		var hbCalls int32
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/list-peers":
				fmt.Fprint(w, `[{"id":"p-1","alias":"DupBot","kind":"peer"},{"id":"p-2","alias":"DupBot","kind":"peer"}]`)
			case "/heartbeat":
				atomic.AddInt32(&hbCalls, 1)
				fmt.Fprint(w, `{"ok":true}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()
		c.Kind = "peer"
		c.Name = "DupBot"
		if got := c.AdoptPeerByAlias(context.Background()); got != "" {
			t.Fatalf("ambiguous alias adopted %q want empty", got)
		}
		if atomic.LoadInt32(&hbCalls) != 0 {
			t.Fatalf("ambiguous alias triggered %d heartbeat(s)", hbCalls)
		}
	})

	t.Run("prefers unique exact kind match over untyped candidate", func(t *testing.T) {
		var hbID string
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/list-peers":
				fmt.Fprint(w, `[{"id":"legacy-1","alias":"HostBot"},{"id":"host-1","alias":"HostBot","kind":"openbot-host"}]`)
			case "/heartbeat":
				var body map[string]any
				_ = json.NewDecoder(r.Body).Decode(&body)
				hbID, _ = body["id"].(string)
				fmt.Fprint(w, `{"ok":true}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()
		c.Kind = "openbot-host"
		c.Name = "HostBot"
		if got := c.AdoptPeerByAlias(context.Background()); got != "host-1" || hbID != "host-1" {
			t.Fatalf("got=%q hbID=%q want host-1", got, hbID)
		}
	})
}

func TestReplyToAsDoesNotMutateStateOrRegister(t *testing.T) {
	var registerCalls, heartbeatCalls int32
	var sendPayload map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			atomic.AddInt32(&registerCalls, 1)
			fmt.Fprint(w, `{"id":"reg"}`)
		case "/heartbeat":
			atomic.AddInt32(&heartbeatCalls, 1)
			fmt.Fprint(w, `{"ok":true}`)
		case "/list-peers":
			fmt.Fprint(w, `[{"id":"child-7","alias":"ChildSeven"}]`)
		case "/send-message":
			_ = json.NewDecoder(r.Body).Decode(&sendPayload)
			fmt.Fprint(w, `{"ok":true,"id":91}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	c := testClient(ts.URL)
	defer c.close()
	stateFile := filepath.Join(c.dir, "state.json")
	orig := `{"peer_id":"orig-id","alias":"tester"}`
	if err := os.WriteFile(stateFile, []byte(orig), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(c.dir, "inbox_routes.json"), []byte(`{"12":{"from_id":"human-1","room_id":"room-12"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	res, err := c.ReplyToAs(context.Background(), "ChildSeven", 12, "reply text", nil)
	if err != nil || res["ok"] != true {
		t.Fatalf("ReplyToAs res=%v err=%v", res, err)
	}
	if registerCalls != 0 || heartbeatCalls != 0 {
		t.Fatalf("ReplyToAs called register=%d heartbeat=%d", registerCalls, heartbeatCalls)
	}
	b, err := os.ReadFile(stateFile)
	if err != nil || string(b) != orig {
		t.Fatalf("state.json modified: %q err=%v", string(b), err)
	}
	if sendPayload["from_id"] != "child-7" || sendPayload["to_id"] != "human-1" || sendPayload["room_id"] != "room-12" || sendPayload["reply_to_id"].(float64) != 12 {
		t.Fatalf("sendPayload=%v", sendPayload)
	}
}

func TestListRoomsPrimaryGETRooms(t *testing.T) {
	var paths []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.Method+" "+r.URL.Path)
		if r.Header.Get("Authorization") != "Bearer tok" {
			t.Errorf("missing auth header")
		}
		switch r.URL.Path {
		case "/rooms":
			if r.Method != "GET" {
				t.Errorf("primary rooms method = %s", r.Method)
			}
			if r.URL.Query().Get("kind") != "grp" || r.URL.Query().Get("q") != "ops" {
				t.Errorf("bad rooms query %q", r.URL.RawQuery)
			}
			fmt.Fprint(w, `{"rooms":[`+
				`{"id":"grp:ops","name":"Ops","members":["p1","p2"],"bot_relay":true,"created_at":"2024-01-01T00:00:00Z","updated_at":"2024-01-02T00:00:00Z"},`+
				`{"id":"task:7","name":"Ops task","members":["p1"]}]}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	rooms, err := c.ListChatRooms(context.Background(), "grp", "ops")
	if err != nil {
		t.Fatal(err)
	}
	if len(rooms) != 1 || rooms[0].ID != "grp:ops" || rooms[0].Name != "Ops" {
		t.Fatalf("rooms=%+v", rooms)
	}
	if len(rooms[0].Members) != 2 || rooms[0].Members[1] != "p2" || !rooms[0].BotRelay {
		t.Fatalf("room fields=%+v", rooms[0])
	}
	if rooms[0].CreatedAt != "2024-01-01T00:00:00Z" || rooms[0].UpdatedAt != "2024-01-02T00:00:00Z" {
		t.Fatalf("room timestamps=%+v", rooms[0])
	}
	joined := strings.Join(paths, "\n")
	if strings.Contains(joined, "/list-rooms") || strings.Contains(joined, "/api/rooms") {
		t.Fatalf("primary route unexpectedly fell back:\n%s", joined)
	}
}

func TestListRoomsFallsBackToPostListRooms(t *testing.T) {
	var paths []string
	var listPayload map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.Method+" "+r.URL.Path)
		switch r.URL.Path {
		case "/list-rooms":
			if r.Method != "POST" {
				t.Errorf("list-rooms method = %s", r.Method)
			}
			_ = json.NewDecoder(r.Body).Decode(&listPayload)
			fmt.Fprint(w, `{"rooms":[{"id":"grp:keep","name":"Keep"},{"id":"task:1","name":"Drop"}]}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	rooms, err := c.ListChatRooms(context.Background(), "grp", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(rooms) != 1 || rooms[0].ID != "grp:keep" {
		t.Fatalf("rooms=%+v", rooms)
	}
	if listPayload["kind"] != "grp" {
		t.Fatalf("list-rooms payload=%v", listPayload)
	}
	if _, ok := listPayload["q"]; ok {
		t.Fatalf("empty query should be omitted: %v", listPayload)
	}
	joined := strings.Join(paths, "\n")
	if !strings.Contains(joined, "GET /rooms") || !strings.Contains(joined, "POST /list-rooms") {
		t.Fatalf("missing primary/list fallback order:\n%s", joined)
	}
	if strings.Contains(joined, "/api/rooms") {
		t.Fatalf("legacy route hit unexpectedly:\n%s", joined)
	}
	if strings.Index(joined, "GET /rooms") > strings.Index(joined, "POST /list-rooms") {
		t.Fatalf("fallback order wrong:\n%s", joined)
	}
}

func TestListRoomsLegacyAPIFallbackFiltersClientSide(t *testing.T) {
	var paths []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.Method+" "+r.URL.Path)
		switch r.URL.Path {
		case "/rooms", "/list-rooms":
			// Emulate an older hub: the modern routes do not exist and GET falls
			// through to the plain-text terminal fallback.
			if r.Method == "GET" {
				w.Header().Set("Content-Type", "text/plain; charset=utf-8")
				fmt.Fprint(w, "claude-peers broker")
				return
			}
			w.WriteHeader(404)
		case "/api/rooms":
			// Legacy hubs ignore kind/q and return every room.
			fmt.Fprint(w, `{"rooms":[`+
				`{"id":"grp:Ops-Room","name":"Ops"},`+
				`{"id":"task:9","name":"Legacy ops"},`+
				`{"id":"grp:unrelated","name":"Other"}]}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	c := testClient(ts.URL)
	defer c.close()

	rooms, err := c.ListChatRooms(context.Background(), "grp", "ops")
	if err != nil {
		t.Fatal(err)
	}
	if len(rooms) != 1 || rooms[0].ID != "grp:Ops-Room" {
		t.Fatalf("client-side filter failed: %+v", rooms)
	}
	joined := strings.Join(paths, "\n")
	for _, want := range []string{"GET /rooms", "POST /list-rooms", "GET /api/rooms"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("missing route %q in:\n%s", want, joined)
		}
	}
	if strings.Index(joined, "GET /rooms") > strings.Index(joined, "POST /list-rooms") ||
		strings.Index(joined, "POST /list-rooms") > strings.Index(joined, "GET /api/rooms") {
		t.Fatalf("legacy fallback order wrong:\n%s", joined)
	}

	all, err := c.ListChatRooms(context.Background(), "", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(all) != 3 {
		t.Fatalf("unfiltered rooms=%+v", all)
	}
}

func TestCreateRoomPrimaryAndFallbacks(t *testing.T) {
	t.Run("primary create-room direct shape", func(t *testing.T) {
		var paths []string
		var payload map[string]any
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			paths = append(paths, r.Method+" "+r.URL.Path)
			switch r.URL.Path {
			case "/create-room":
				if r.Header.Get("Authorization") != "Bearer tok" {
					t.Errorf("missing auth header")
				}
				_ = json.NewDecoder(r.Body).Decode(&payload)
				fmt.Fprint(w, `{"id":"grp:new","name":"New","members":["p1"],"bot_relay":true,"created_at":"c","updated_at":"u"}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer ts.Close()
		c := testClient(ts.URL)
		defer c.close()

		room, err := c.CreateRoom(context.Background(), CreateRoomRequest{ID: "grp:new", Name: "New", Members: []string{"p1"}, BotRelay: true})
		if err != nil {
			t.Fatal(err)
		}
		if room == nil || room.ID != "grp:new" || room.Name != "New" || !room.BotRelay || len(room.Members) != 1 {
			t.Fatalf("room=%+v", room)
		}
		if payload["id"] != "grp:new" || payload["name"] != "New" || payload["bot_relay"] != true {
			t.Fatalf("payload=%v", payload)
		}
		if strings.Contains(strings.Join(paths, "\n"), "/api/rooms") || strings.Contains(strings.Join(paths, "\n"), "POST /rooms") {
			t.Fatalf("unexpected fallback:\n%s", strings.Join(paths, "\n"))
		}
	})

	t.Run("fallback to rooms wrapper shape", func(t *testing.T) {
		var paths []string
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			paths = append(paths, r.Method+" "+r.URL.Path)
			switch r.URL.Path {
			case "/rooms":
				fmt.Fprint(w, `{"room":{"id":"grp:wrap","name":"Wrapped","members":[],"bot_relay":false}}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer ts.Close()
		c := testClient(ts.URL)
		defer c.close()

		room, err := c.CreateRoom(context.Background(), CreateRoomRequest{Name: "Wrapped"})
		if err != nil {
			t.Fatal(err)
		}
		if room == nil || room.ID != "grp:wrap" || room.Name != "Wrapped" {
			t.Fatalf("room=%+v", room)
		}
		joined := strings.Join(paths, "\n")
		if strings.Contains(joined, "/api/rooms") {
			t.Fatalf("legacy fallback hit unexpectedly:\n%s", joined)
		}
	})

	t.Run("legacy api fallback", func(t *testing.T) {
		var paths []string
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			paths = append(paths, r.Method+" "+r.URL.Path)
			switch r.URL.Path {
			case "/api/rooms":
				fmt.Fprint(w, `{"id":"task:3","name":"Legacy","members":["p9"],"bot_relay":false,"created_at":"c","updated_at":"u"}`)
			default:
				w.WriteHeader(404)
			}
		}))
		defer ts.Close()
		c := testClient(ts.URL)
		defer c.close()

		room, err := c.CreateRoom(context.Background(), CreateRoomRequest{Name: "Legacy", Members: []string{"p9"}})
		if err != nil {
			t.Fatal(err)
		}
		if room == nil || room.ID != "task:3" || len(room.Members) != 1 || room.Members[0] != "p9" {
			t.Fatalf("room=%+v", room)
		}
		joined := strings.Join(paths, "\n")
		for _, want := range []string{"POST /create-room", "POST /rooms", "POST /api/rooms"} {
			if !strings.Contains(joined, want) {
				t.Fatalf("missing route %q in:\n%s", want, joined)
			}
		}
		if strings.Index(joined, "POST /create-room") > strings.Index(joined, "POST /api/rooms") {
			t.Fatalf("fallback order wrong:\n%s", joined)
		}
	})
}
