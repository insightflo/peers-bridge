package connect

import (
	"bufio"
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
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

type cdpRPCCall struct {
	Method string
	Params json.RawMessage
}

type scriptedCDP struct {
	mu      sync.Mutex
	calls   []cdpRPCCall
	handler func(method string, params json.RawMessage) (json.RawMessage, error)
}

func (s *scriptedCDP) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	var raw json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return nil, err
		}
		raw = b
	}
	s.mu.Lock()
	s.calls = append(s.calls, cdpRPCCall{Method: method, Params: append(json.RawMessage(nil), raw...)})
	s.mu.Unlock()
	if s.handler == nil {
		return json.RawMessage(`{}`), nil
	}
	return s.handler(method, raw)
}

func (s *scriptedCDP) Close() error { return nil }

func (s *scriptedCDP) callsSnapshot() []cdpRPCCall {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]cdpRPCCall(nil), s.calls...)
}

func evalValue(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return json.RawMessage(`{"result":{"value":` + string(b) + `}}`)
}

func evalException(text string) json.RawMessage {
	b, _ := json.Marshal(map[string]any{"exceptionDetails": map[string]any{"text": text}})
	return json.RawMessage(b)
}

func cdpParamsMap(t *testing.T, raw json.RawMessage) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("params unmarshal: %v (%s)", err, raw)
	}
	return m
}

func TestGrokAgentIDConventionsAndLegacyResolution(t *testing.T) {
	if got := BotNameToAgentID("Grok Bot"); got != "grokbot-Grok-Bot" {
		t.Fatalf("ascii agent id=%q", got)
	}
	sum := sha1.Sum([]byte("그록봇"))
	wantKorean := fmt.Sprintf("grokbot-%x", sum[:4])
	if got := BotNameToAgentID("그록봇"); got != wantKorean {
		t.Fatalf("korean sha1 agent id=%q want %q", got, wantKorean)
	}
	if got := BotNameToAgentID("  Grok   Bot  "); got != "grokbot-Grok-Bot" {
		t.Fatalf("whitespace normalized id=%q", got)
	}

	specs := []hub.AgentSpec{{ID: "custom-exact", Name: "Exact Bot"}}
	if got := AgentIDToBotName("custom-exact", specs); got != "Exact Bot" {
		t.Fatalf("exact id resolved to %q", got)
	}
	if got := AgentIDToBotName("grokbot:Grok Bot", nil); got != "Grok Bot" {
		t.Fatalf("legacy colon id resolved to %q", got)
	}
	if got := AgentIDToBotName("grokbot-Grok-Bot", nil); got != "Grok Bot" {
		t.Fatalf("slug fallback resolved to %q", got)
	}
	if got := AgentIDToBotName("grokbot-1234abcd", nil); got != "1234abcd" {
		t.Fatalf("sha fallback resolved to %q", got)
	}
}

func TestGrokRowKeysAndMonotonicSelection(t *testing.T) {
	k1, ok1 := ParseRowKey("t9s99")
	k2, ok2 := ParseRowKey("t10s2@7")
	if !ok1 || !ok2 || k1.Turn != 9 || k1.Step != 99 || k2.Turn != 10 || k2.Step != 2 || k2.Sub != 7 {
		t.Fatalf("parse keys: %+v %v / %+v %v", k1, ok1, k2, ok2)
	}
	if _, ok := ParseRowKey("row:idx:3"); ok {
		t.Fatal("legacy row:idx key must not parse as monotonic key")
	}
	maxBefore, hasMax := ParseRowKey("t9s99")
	beforeKeys := map[string]bool{"t9s99": true, "row:idx:0": true}
	rows := []GrokAssistantRow{
		{Key: "t9s100", Text: "same conversation newer", Idx: 100},
		{Key: "t10s2", Text: "newer conversation", Idx: 2},
		{Key: "t8s999", Text: "older conversation", Idx: 999},
		{Key: "row:idx:0", Text: "unchanged legacy", Idx: 0},
	}
	got := SelectNewAssistantRows(rows, beforeKeys, maxBefore, hasMax, 99, -1)
	if len(got) != 2 || got[0].Key != "t9s100" || got[1].Key != "t10s2" {
		t.Fatalf("monotonic rows=%+v", got)
	}
	for _, row := range got {
		if strings.Contains(row.Text, "older") || strings.Contains(row.Text, "unchanged") {
			t.Fatalf("stale/virtualized row leaked: %+v", row)
		}
	}

	legacyRows := []GrokAssistantRow{{Key: "row:idx:101", Text: "legacy after sent user", Idx: 101}}
	got = SelectNewAssistantRows(legacyRows, beforeKeys, maxBefore, hasMax, 99, 100)
	if len(got) != 1 || got[0].Key != "row:idx:101" {
		t.Fatalf("sent_user_idx fallback rows=%+v", got)
	}
}

func TestEvalCDPJSONExceptionDetails(t *testing.T) {
	rpc := &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		if method != "Runtime.evaluate" {
			t.Fatalf("unexpected method %s", method)
		}
		return evalException("synthetic JS boom"), nil
	}}
	var out any
	err := evalCDPJSON(context.Background(), rpc, &out, `throw new Error("x")`)
	if err == nil || !strings.Contains(err.Error(), "synthetic JS boom") {
		t.Fatalf("exceptionDetails not surfaced: %v", err)
	}
}

func TestGrokBotListAndSelectCDPContract(t *testing.T) {
	evals := 0
	var expressions []string
	rpc := &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		if method != "Runtime.evaluate" {
			return json.RawMessage(`{}`), nil
		}
		evals++
		m := map[string]any{}
		_ = json.Unmarshal(params, &m)
		expr, _ := m["expression"].(string)
		expressions = append(expressions, expr)
		if evals == 1 {
			return evalValue([]string{"Grok Bot", "그록봇, unread activity"}), nil
		}
		if strings.Contains(expr, "sand-chat-header__name") {
			return evalValue("Grok Bot"), nil
		}
		return evalValue(true), nil
	}}
	driver := NewGrokBotCDPClientWithRPC(rpc, 60*time.Second)
	bots, err := driver.ListBots(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(bots) != 2 || bots[0].Name != "Grok Bot" || bots[0].ID != "grokbot-Grok-Bot" || bots[1].Name != "그록봇" || strings.Contains(bots[1].ID, "그록봇") {
		t.Fatalf("bots=%+v", bots)
	}
	if err := driver.SelectBot(context.Background(), "Grok Bot"); err != nil {
		t.Fatalf("select err=%v", err)
	}
	joined := strings.Join(expressions, "\n")
	if !strings.Contains(joined, `"Grok Bot"`) || !strings.Contains(joined, "unread activity") || !strings.Contains(joined, `div[role="listitem"]`) {
		t.Fatalf("select expression missing contract pieces: %s", joined)
	}
}

func TestGrokSnapshotExtractionContract(t *testing.T) {
	for _, needle := range []string{
		"tableToGfm",
		"[선택지]",
		"choices.length <= 8",
		"47185920",
		"reacted with",
		"sand-avatar",
		"sand-favicon",
		"data:image\\/svg",
		"data-row-key",
		"busy",
	} {
		if !strings.Contains(grokFullSnapshotExpr, needle) {
			t.Fatalf("snapshot expression missing %q", needle)
		}
	}
}

func TestFetchMediaBytesDataURIAndSandMediaProtocol(t *testing.T) {
	var methods []string
	var loadParams map[string]any
	ioReads := 0
	rpc := &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		methods = append(methods, method)
		switch method {
		case "Page.getFrameTree":
			return json.RawMessage(`{"frameTree":{"frame":{"id":"frame-1"}}}`), nil
		case "Network.loadNetworkResource":
			loadParams = cdpParamsMap(t, params)
			return json.RawMessage(`{"resource":{"success":true,"stream":"stream-1","headers":{"content-type":"image/jpeg"}}}`), nil
		case "IO.read":
			ioReads++
			if ioReads == 1 {
				chunk := base64.StdEncoding.EncodeToString([]byte("hello media"))
				return json.RawMessage(`{"base64Encoded":true,"data":"` + chunk + `","eof":false}`), nil
			}
			return json.RawMessage(`{"base64Encoded":true,"data":"","eof":true}`), nil
		case "IO.close":
			return json.RawMessage(`{}`), nil
		default:
			return json.RawMessage(`{}`), nil
		}
	}}
	driver := NewGrokBotCDPClientWithRPC(rpc, 60*time.Second)

	dataURI := "data:text/plain;base64," + base64.StdEncoding.EncodeToString([]byte("abc"))
	got, filename, mimeType, err := driver.FetchMediaBytes(context.Background(), dataURI, "image")
	if err != nil || string(got) != "abc" || mimeType != "text/plain" || !strings.HasPrefix(filename, "grokbot-media") {
		t.Fatalf("small data uri got=%q file=%q mime=%q err=%v", got, filename, mimeType, err)
	}

	oversized := "data:text/plain;base64," + strings.Repeat("A", grokBotInlineDataURICap)
	if _, _, _, err = driver.FetchMediaBytes(context.Background(), oversized, "image"); err == nil || !strings.Contains(err.Error(), "45MB") {
		t.Fatalf("oversized inline data URI was not rejected: %v", err)
	}

	got, filename, mimeType, err = driver.FetchMediaBytes(context.Background(), "sand-media://image/test", "image")
	if err != nil || string(got) != "hello media" || mimeType != "image/jpeg" || !strings.Contains(filename, ".") {
		t.Fatalf("sand media got=%q file=%q mime=%q err=%v", got, filename, mimeType, err)
	}
	joined := strings.Join(methods, ",")
	if !strings.Contains(joined, "Page.getFrameTree,Network.loadNetworkResource,IO.read") || methods[len(methods)-1] != "IO.close" {
		t.Fatalf("protocol sequence=%v", methods)
	}
	if loadParams["frameId"] != "frame-1" || loadParams["url"] != "sand-media://image/test" {
		t.Fatalf("load params=%v", loadParams)
	}
	opts, _ := loadParams["options"].(map[string]any)
	if opts["disableCache"] != false || opts["includeCredentials"] != true {
		t.Fatalf("load options=%v", opts)
	}
}

func TestFetchMediaBytesMalformedURLUsesFallbackFilename(t *testing.T) {
	malformed := "http://example.com/%zz"
	var loadURL string
	rpc := &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		switch method {
		case "Page.getFrameTree":
			return json.RawMessage(`{"frameTree":{"frame":{"id":"frame-1"}}}`), nil
		case "Network.loadNetworkResource":
			loadURL = fmt.Sprint(cdpParamsMap(t, params)["url"])
			return json.RawMessage(`{"resource":{"success":true,"stream":"stream-1","headers":{}}}`), nil
		case "IO.read":
			return json.RawMessage(`{"data":"media-bytes","eof":true}`), nil
		case "IO.close":
			return json.RawMessage(`{}`), nil
		default:
			return json.RawMessage(`{}`), nil
		}
	}}
	driver := NewGrokBotCDPClientWithRPC(rpc, 60*time.Second)
	data, filename, mimeType, err := driver.FetchMediaBytes(context.Background(), malformed, "image")
	if err != nil {
		t.Fatalf("malformed media URL fetch err=%v", err)
	}
	if loadURL != malformed {
		t.Fatalf("load url=%q want %q", loadURL, malformed)
	}
	if string(data) != "media-bytes" || mimeType != "image/png" || !strings.HasPrefix(filename, "grokbot-") || !strings.HasSuffix(filename, ".png") {
		t.Fatalf("malformed URL fallback data=%q file=%q mime=%q", data, filename, mimeType)
	}
}

func TestInterruptClicksStopOrEscapeFallback(t *testing.T) {
	rpc := &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		if method == "Runtime.evaluate" {
			return evalValue(true), nil
		}
		return json.RawMessage(`{}`), nil
	}}
	driver := NewGrokBotCDPClientWithRPC(rpc, 60*time.Second)
	if !driver.Interrupt(context.Background()) {
		t.Fatal("stop-button click interrupt returned false")
	}
	for _, call := range rpc.callsSnapshot() {
		if call.Method == "Input.dispatchKeyEvent" {
			t.Fatal("successful stop-button click must not use Escape fallback")
		}
	}

	rpc = &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		if method == "Runtime.evaluate" {
			return evalValue(false), nil
		}
		return json.RawMessage(`{}`), nil
	}}
	driver = NewGrokBotCDPClientWithRPC(rpc, 60*time.Second)
	if !driver.Interrupt(context.Background()) {
		t.Fatal("Escape fallback interrupt returned false")
	}
	keyTypes := []string{}
	for _, call := range rpc.callsSnapshot() {
		if call.Method == "Input.dispatchKeyEvent" {
			m := cdpParamsMap(t, call.Params)
			keyTypes = append(keyTypes, fmt.Sprint(m["type"]))
			if m["key"] != "Escape" {
				t.Fatalf("fallback key params=%v", m)
			}
		}
	}
	if strings.Join(keyTypes, ",") != "keyDown,keyUp" {
		t.Fatalf("fallback key events=%v", keyTypes)
	}
}

func transcriptSnapshot(assistants []GrokAssistantRow, users []GrokUserRow, reactions []GrokUserReaction, busy bool) json.RawMessage {
	maxIdx, maxUser := -1, -1
	rowKeys := make([]GrokUserRow, 0, len(assistants)+len(users))
	for _, row := range assistants {
		if row.Idx > maxIdx {
			maxIdx = row.Idx
		}
		rowKeys = append(rowKeys, GrokUserRow{Idx: row.Idx, Key: row.Key})
	}
	for _, row := range users {
		if row.Idx > maxIdx {
			maxIdx = row.Idx
		}
		if row.Idx > maxUser {
			maxUser = row.Idx
		}
		rowKeys = append(rowKeys, row)
	}
	return evalValue(GrokTranscriptSnapshot{
		MaxIdx: maxIdx, Assistants: assistants, Busy: busy, UserReactions: reactions,
		MaxUserIdx: maxUser, Users: users, RowKeys: rowKeys,
	})
}

func TestSendAndWaitUsesFileInputStreamsBubblesAndReturnsExtraction(t *testing.T) {
	tmp := t.TempDir()
	attachment := filepath.Join(tmp, "input note.txt")
	if err := os.WriteFile(attachment, []byte("attachment body"), 0600); err != nil {
		t.Fatal(err)
	}

	snapshots := 0
	var bubbles []string
	rpc := &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		switch method {
		case "Runtime.evaluate":
			m := cdpParamsMap(t, params)
			expr, _ := m["expression"].(string)
			if strings.Contains(expr, "sand-virtual-transcript__row") {
				snapshots++
				old := GrokAssistantRow{Key: "t1s0", Text: "old", Idx: 0}
				user := GrokUserRow{Key: "t2s0", Idx: 1}
				first := GrokAssistantRow{Key: "t2s1", Text: "first streaming segment", Idx: 2}
				secondDraft := GrokAssistantRow{Key: "t2s2", Text: "draft", Idx: 3}
				secondFinal := GrokAssistantRow{
					Key: "t2s2", Idx: 3,
					Text:  "done\n\n| A |\n| --- |\n| 1 |\n\n[선택지]\n- 첫 번째\n- 두 번째",
					Media: []GrokMedia{{Kind: "image", Src: "data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte("png"))}},
				}
				switch snapshots {
				case 1:
					return transcriptSnapshot([]GrokAssistantRow{old}, nil, nil, false), nil
				case 2:
					return transcriptSnapshot([]GrokAssistantRow{old, first}, []GrokUserRow{user}, nil, true), nil
				case 3, 4:
					return transcriptSnapshot([]GrokAssistantRow{old, first, secondDraft}, []GrokUserRow{user}, nil, true), nil
				default:
					return transcriptSnapshot([]GrokAssistantRow{old, first, secondFinal}, []GrokUserRow{user}, nil, false), nil
				}
			}
			if strings.Contains(expr, "sand-chat-header__name") {
				return evalValue("Grok Bot"), nil
			}
			return evalValue(true), nil
		case "DOM.getDocument":
			return json.RawMessage(`{"root":{"nodeId":11}}`), nil
		case "DOM.querySelector":
			return json.RawMessage(`{"nodeId":22}`), nil
		default:
			return json.RawMessage(`{}`), nil
		}
	}}
	driver := NewGrokBotCDPClientWithRPC(rpc, 60*time.Second)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	res, err := driver.SendAndWait(ctx, "Grok Bot", "prompt", GrokSendOptions{
		FilePaths: []string{attachment},
		OnBubble: func(key, text string, media []GrokMedia) {
			bubbles = append(bubbles, key+":"+text)
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if res == nil || !strings.Contains(res.Text, "first streaming segment") || !strings.Contains(res.Text, "| A |") || !strings.Contains(res.Text, "[선택지]") {
		t.Fatalf("result text=%q res=%+v", resText(res), res)
	}
	if len(res.BeforeKeys) != 1 || res.BeforeKeys[0] != "t1s0" || len(res.DeliveredKeys) != 2 {
		t.Fatalf("result keys=%+v", res)
	}
	if len(res.Media) != 1 || res.Media[0].Kind != "image" || !strings.HasPrefix(res.Media[0].Src, "data:image/png") {
		t.Fatalf("media=%+v", res.Media)
	}
	joinedBubbles := strings.Join(bubbles, "\n")
	if !strings.Contains(joinedBubbles, "t2s1:first streaming segment") {
		t.Fatalf("streaming bubbles=%v", bubbles)
	}

	var sawSetFiles, sawInsert bool
	keyEvents := 0
	for _, call := range rpc.callsSnapshot() {
		switch call.Method {
		case "DOM.setFileInputFiles":
			sawSetFiles = true
			m := cdpParamsMap(t, call.Params)
			files, _ := m["files"].([]any)
			if len(files) != 1 || files[0] != attachment {
				t.Fatalf("setFileInputFiles params=%v", m)
			}
		case "Input.insertText":
			sawInsert = true
			m := cdpParamsMap(t, call.Params)
			if m["text"] != "prompt" {
				t.Fatalf("insert params=%v", m)
			}
		case "Input.dispatchKeyEvent":
			keyEvents++
		}
	}
	if !sawSetFiles || !sawInsert || keyEvents != 2 {
		t.Fatalf("files=%v insert=%v keyEvents=%d", sawSetFiles, sawInsert, keyEvents)
	}
}

func resText(res *GrokSendResult) string {
	if res == nil {
		return ""
	}
	return res.Text
}

func TestSendAndWaitReactionOnlyUserRow(t *testing.T) {
	snapshots := 0
	rpc := &scriptedCDP{handler: func(method string, params json.RawMessage) (json.RawMessage, error) {
		if method != "Runtime.evaluate" {
			return json.RawMessage(`{}`), nil
		}
		m := cdpParamsMap(t, params)
		expr, _ := m["expression"].(string)
		if strings.Contains(expr, "sand-chat-header__name") {
			return evalValue("Grok Bot"), nil
		}
		if !strings.Contains(expr, "sand-virtual-transcript__row") {
			return evalValue(true), nil
		}
		snapshots++
		if snapshots == 1 {
			return transcriptSnapshot(nil, nil, nil, false), nil
		}
		user := GrokUserRow{Key: "t4s0", Idx: 0}
		reaction := GrokUserReaction{Key: "t4s0", Idx: 0, Emojis: []string{"👍"}}
		return transcriptSnapshot(nil, []GrokUserRow{user}, []GrokUserReaction{reaction}, false), nil
	}}
	driver := NewGrokBotCDPClientWithRPC(rpc, 60*time.Second)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	res, err := driver.SendAndWait(ctx, "Grok Bot", "reacted", GrokSendOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if res == nil || !res.IsReactionOnly || res.Text != "👍" || len(res.DeliveredKeys) != 0 {
		t.Fatalf("reaction result=%+v", res)
	}
}

// --- Minimal mock CDP WebSocket server used to verify lazy reconnect behavior.

type mockCDPWSHandler func(connID int, method string, params json.RawMessage) (result json.RawMessage, errText string, closeAfter bool)

type mockCDPWSServer struct {
	server *httptest.Server
	mu     sync.Mutex
	connID int
	handle mockCDPWSHandler
}

func newMockCDPWSServer(t *testing.T, handler mockCDPWSHandler) *mockCDPWSServer {
	t.Helper()
	m := &mockCDPWSServer{handle: handler}
	mux := http.NewServeMux()
	mux.HandleFunc("/json", func(w http.ResponseWriter, r *http.Request) {
		wsURL := "ws://" + r.Host + "/ws"
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `[{"type":"page","url":"https://grok.com/","webSocketDebuggerUrl":%q}]`, wsURL)
	})
	mux.HandleFunc("/ws", m.serveWS)
	m.server = httptest.NewServer(mux)
	t.Cleanup(m.server.Close)
	return m
}

func (m *mockCDPWSServer) connections() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.connID
}

func (m *mockCDPWSServer) serveWS(w http.ResponseWriter, r *http.Request) {
	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "no hijack", 500)
		return
	}
	conn, rw, err := hj.Hijack()
	if err != nil {
		return
	}
	defer conn.Close()
	m.mu.Lock()
	m.connID++
	connID := m.connID
	m.mu.Unlock()
	accept := websocketAccept(r.Header.Get("Sec-WebSocket-Key"))
	fmt.Fprintf(conn, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", accept)
	for {
		opcode, payload, err := readTestWSFrame(rw.Reader)
		if err != nil {
			return
		}
		switch opcode {
		case 8:
			return
		case 9:
			_ = writeTestWSFrame(conn, 10, payload)
			continue
		case 1:
		default:
			continue
		}
		var req struct {
			ID     int             `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		if json.Unmarshal(payload, &req) != nil {
			continue
		}
		result, errText, closeAfter := m.handle(connID, req.Method, req.Params)
		var out []byte
		if errText != "" {
			e, _ := json.Marshal(map[string]any{"code": -32000, "message": errText})
			out, _ = json.Marshal(map[string]any{"id": req.ID, "error": json.RawMessage(e)})
		} else {
			if len(result) == 0 {
				result = json.RawMessage(`{}`)
			}
			out, _ = json.Marshal(map[string]any{"id": req.ID, "result": json.RawMessage(result)})
		}
		if writeTestWSFrame(conn, 1, out) != nil {
			return
		}
		if closeAfter {
			return
		}
	}
}

func websocketAccept(key string) string {
	h := sha1.Sum([]byte(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
	return base64.StdEncoding.EncodeToString(h[:])
}

func readTestWSFrame(r *bufio.Reader) (byte, []byte, error) {
	b1, err := r.ReadByte()
	if err != nil {
		return 0, nil, err
	}
	b2, err := r.ReadByte()
	if err != nil {
		return 0, nil, err
	}
	opcode := b1 & 0x0f
	ln := uint64(b2 & 0x7f)
	if ln == 126 {
		var ext [2]byte
		if _, err := io.ReadFull(r, ext[:]); err != nil {
			return 0, nil, err
		}
		ln = uint64(binary.BigEndian.Uint16(ext[:]))
	} else if ln == 127 {
		var ext [8]byte
		if _, err := io.ReadFull(r, ext[:]); err != nil {
			return 0, nil, err
		}
		ln = binary.BigEndian.Uint64(ext[:])
	}
	var mask [4]byte
	masked := b2&0x80 != 0
	if masked {
		if _, err := io.ReadFull(r, mask[:]); err != nil {
			return 0, nil, err
		}
	}
	if ln > 64<<20 {
		return 0, nil, fmt.Errorf("oversize test frame")
	}
	payload := make([]byte, int(ln))
	if _, err := io.ReadFull(r, payload); err != nil {
		return 0, nil, err
	}
	if masked {
		for i := range payload {
			payload[i] ^= mask[i%4]
		}
	}
	return opcode, payload, nil
}

func writeTestWSFrame(w io.Writer, opcode byte, payload []byte) error {
	header := []byte{0x80 | opcode}
	ln := len(payload)
	switch {
	case ln < 126:
		header = append(header, byte(ln))
	case ln <= 65535:
		header = append(header, 126, byte(ln>>8), byte(ln))
	default:
		header = append(header, 127)
		var ext [8]byte
		binary.BigEndian.PutUint64(ext[:], uint64(ln))
		header = append(header, ext[:]...)
	}
	if _, err := w.Write(header); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

func TestReconnectingCDPReconnectsAfterConnectionDrop(t *testing.T) {
	mock := newMockCDPWSServer(t, func(connID int, method string, params json.RawMessage) (json.RawMessage, string, bool) {
		if method != "Runtime.evaluate" {
			return json.RawMessage(`{}`), "", false
		}
		value := fmt.Sprintf("conn-%d", connID)
		return evalValue(value), "", connID == 1
	})
	rc := NewReconnectingCDP(mock.server.URL)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var first string
	if err := evalCDPJSON(ctx, rc, &first, `1+1`); err != nil || first != "conn-1" {
		t.Fatalf("first eval=%q err=%v", first, err)
	}
	var second string
	if err := evalCDPJSON(ctx, rc, &second, `1+1`); err == nil {
		t.Fatalf("second eval unexpectedly succeeded with %q", second)
	}
	rc.mu.Lock()
	rc.nextConnect = time.Time{}
	rc.mu.Unlock()
	var third string
	if err := evalCDPJSON(ctx, rc, &third, `1+1`); err != nil || third != "conn-2" {
		t.Fatalf("third eval=%q err=%v", third, err)
	}
	if mock.connections() != 2 {
		t.Fatalf("connections=%d", mock.connections())
	}
}

func TestReconnectingCDPProtocolErrorDoesNotCloseOrBackoff(t *testing.T) {
	var mu sync.Mutex
	rpcCalls := 0
	mock := newMockCDPWSServer(t, func(connID int, method string, params json.RawMessage) (json.RawMessage, string, bool) {
		if method != "Runtime.evaluate" {
			return json.RawMessage(`{}`), "", false
		}
		mu.Lock()
		rpcCalls++
		call := rpcCalls
		mu.Unlock()
		if call == 1 {
			return nil, "DOM.setFileInputFiles failed", false
		}
		return evalValue("ok"), "", false
	})
	rc := NewReconnectingCDP(mock.server.URL)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var first string
	err := evalCDPJSON(ctx, rc, &first, `1+1`)
	if err == nil || !strings.Contains(err.Error(), "DOM.setFileInputFiles failed") {
		t.Fatalf("first eval err=%v value=%q", err, first)
	}
	var second string
	if err := evalCDPJSON(ctx, rc, &second, `1+1`); err != nil || second != "ok" {
		t.Fatalf("protocol error armed reconnect/backoff: second=%q err=%v", second, err)
	}
	if mock.connections() != 1 {
		t.Fatalf("protocol error closed healthy websocket; connections=%d", mock.connections())
	}
	if last := rc.LastError(); last != nil {
		t.Fatalf("protocol error recorded as reconnect failure: %v", last)
	}
}

func TestLegacyGrokBotAgentBotDMNeverLeaksIntoGroupRoom(t *testing.T) {
	var mu sync.Mutex
	var sends []map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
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

	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "GrokBot", StateDir: t.TempDir()})
	if err := hc.SavePeerID("grok-legacy-self"); err != nil {
		t.Fatal(err)
	}
	ag := NewGrokBotAgent(hc, nil, "GrokBot")
	ag.SendPrompt = func(ctx context.Context, prompt string) (string, error) {
		return "legacy bot summary", nil
	}

	ag.rememberHumanRoute(hub.Message{
		FromID: "human-ceo", FromKind: "human",
		RoomID: "grp:hackathon-merry-shipmas-2026", Text: "hi group",
	})
	err := ag.HandleMessages(context.Background(), []hub.Message{{
		ID: 55, FromID: "peer-other-legacy", FromKind: "openbot",
		RoomID: "peer:peer-other-legacy", Text: "legacy botDM anti-leak test message",
	}})
	if err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(sends) != 1 {
		t.Fatalf("expected 1 send, got %v", sends)
	}
	if sends[0]["to_id"] != "human-ceo" || sends[0]["room_id"] != "direct:grok-legacy-self" {
		t.Fatalf("legacy GrokBotAgent leaked botDM into group room: %v", sends[0])
	}
}
