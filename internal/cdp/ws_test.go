package cdp

import (
	"bufio"
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func readClientFrame(br *bufio.Reader) (byte, []byte, error) {
	b0, e := br.ReadByte()
	if e != nil {
		return 0, nil, e
	}
	b1, e := br.ReadByte()
	if e != nil {
		return 0, nil, e
	}
	op := b0 & 0x0f
	ln := int(b1 & 0x7f)
	if ln == 126 {
		var x [2]byte
		br.Read(x[:])
		ln = int(binary.BigEndian.Uint16(x[:]))
	}
	mask := make([]byte, 4)
	br.Read(mask)
	payload := make([]byte, ln)
	_, e = br.Read(payload)
	if e != nil {
		return 0, nil, e
	}
	for i := range payload {
		payload[i] ^= mask[i%4]
	}
	return op, payload, nil
}

func writeServerFrame(w net.Conn, payload []byte) {
	header := []byte{0x81}
	if len(payload) < 126 {
		header = append(header, byte(len(payload)))
	} else {
		header = append(header, 126, byte(len(payload)>>8), byte(len(payload)))
	}
	w.Write(append(header, payload...))
}

func startWSServer(t *testing.T, handler func(net.Conn, *bufio.Reader)) (string, func()) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		br := bufio.NewReader(c)
		var key string
		for {
			line, err := br.ReadString('\n')
			if err != nil {
				return
			}
			line = strings.TrimRight(line, "\r\n")
			if line == "" {
				break
			}
			if strings.HasPrefix(strings.ToLower(line), "sec-websocket-key:") {
				key = strings.TrimSpace(line[18:])
			}
		}
		sum := sha1.Sum([]byte(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
		fmt.Fprintf(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", base64.StdEncoding.EncodeToString(sum[:]))
		handler(c, br)
	}()
	return "ws://" + ln.Addr().String() + "/ws", func() { ln.Close(); <-done }
}

func TestWebSocketEchoAndCDPCall(t *testing.T) {
	wsurl, stop := startWSServer(t, func(c net.Conn, br *bufio.Reader) {
		op, p, err := readClientFrame(br)
		if err != nil || op != 1 {
			return
		}
		var req map[string]any
		json.Unmarshal(p, &req)
		if req["method"] == "Runtime.evaluate" {
			resp := []byte(`{"id":1,"result":{"result":{"value":"ok"}}}`)
			writeServerFrame(c, resp)
		}
	})
	defer stop()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	ws, err := DialWS(ctx, wsurl)
	if err != nil {
		t.Fatal(err)
	}
	c := NewClient(ws)
	defer c.Close()
	v, err := c.Evaluate(ctx, "1+1")
	if err != nil {
		t.Fatal(err)
	}
	if v != "ok" {
		t.Fatalf("value=%v", v)
	}
}

func TestFindTarget(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `[{"id":"1","type":"page","title":"Grok","url":"https://grok.com/","webSocketDebuggerUrl":"ws://x/ws"}]`)
	}))
	defer ts.Close()
	target, err := FindTarget(context.Background(), ts.URL)
	if err != nil {
		t.Fatal(err)
	}
	if target.ID != "1" || !strings.Contains(target.WebSocketDebuggerURL, "ws://") {
		t.Fatalf("target=%+v", target)
	}
}
