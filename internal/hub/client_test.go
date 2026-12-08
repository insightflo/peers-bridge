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
