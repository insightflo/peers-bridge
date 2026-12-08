package cdp

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type WSConn struct {
	conn net.Conn
	r    *bufio.Reader
	mu   sync.Mutex
}

func DialWS(ctx context.Context, rawurl string) (*WSConn, error) {
	u, err := url.Parse(rawurl)
	if err != nil {
		return nil, err
	}
	if u.Scheme != "ws" && u.Scheme != "wss" {
		return nil, fmt.Errorf("unsupported websocket scheme %q", u.Scheme)
	}
	if u.Scheme == "wss" {
		return nil, fmt.Errorf("wss is not supported by this minimal client")
	}
	host := u.Host
	if !strings.Contains(host, ":") {
		host += ":80"
	}
	var d net.Dialer
	nc, err := d.DialContext(ctx, "tcp", host)
	if err != nil {
		return nil, err
	}
	keyBytes := make([]byte, 16)
	if _, err := rand.Read(keyBytes); err != nil {
		nc.Close()
		return nil, err
	}
	key := base64.StdEncoding.EncodeToString(keyBytes)
	path := u.RequestURI()
	if path == "" {
		path = "/"
	}
	if deadline, ok := ctx.Deadline(); ok {
		_ = nc.SetDeadline(deadline)
	}
	if _, err := fmt.Fprintf(nc, "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n", path, u.Host, key); err != nil {
		nc.Close()
		return nil, err
	}
	br := bufio.NewReader(nc)
	status, err := br.ReadString('\n')
	if err != nil {
		nc.Close()
		return nil, err
	}
	if !strings.Contains(status, "101") {
		nc.Close()
		return nil, fmt.Errorf("websocket handshake failed: %s", strings.TrimSpace(status))
	}
	headers := map[string]string{}
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			nc.Close()
			return nil, err
		}
		line = strings.TrimRight(line, "\r\n")
		if line == "" {
			break
		}
		if i := strings.IndexByte(line, ':'); i > 0 {
			headers[strings.ToLower(strings.TrimSpace(line[:i]))] = strings.TrimSpace(line[i+1:])
		}
	}
	want := key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
	sum := sha1.Sum([]byte(want))
	if headers["sec-websocket-accept"] != base64.StdEncoding.EncodeToString(sum[:]) {
		nc.Close()
		return nil, errors.New("websocket accept mismatch")
	}
	// The deadline is only for connect+handshake. CDP calls carry their own
	// contexts and must not inherit a stale handshake deadline.
	_ = nc.SetDeadline(time.Time{})
	return &WSConn{conn: nc, r: br}, nil
}

func (w *WSConn) Close() error { return w.conn.Close() }

func (w *WSConn) WriteMessage(opcode byte, payload []byte) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	header := []byte{0x80 | opcode}
	l := len(payload)
	switch {
	case l < 126:
		header = append(header, 0x80|byte(l))
	case l <= 65535:
		header = append(header, 0x80|126, byte(l>>8), byte(l))
	default:
		header = append(header, 0x80|127)
		var b [8]byte
		binary.BigEndian.PutUint64(b[:], uint64(l))
		header = append(header, b[:]...)
	}
	mask := make([]byte, 4)
	if _, err := rand.Read(mask); err != nil {
		return err
	}
	header = append(header, mask...)
	if _, err := w.conn.Write(header); err != nil {
		return err
	}
	out := make([]byte, l)
	for i := range payload {
		out[i] = payload[i] ^ mask[i%4]
	}
	_, err := w.conn.Write(out)
	return err
}

func (w *WSConn) ReadMessage() (byte, []byte, error) {
	var message []byte
	var firstOp byte
	for {
		b0, err := w.r.ReadByte()
		if err != nil {
			return 0, nil, err
		}
		b1, err := w.r.ReadByte()
		if err != nil {
			return 0, nil, err
		}
		fin := b0&0x80 != 0
		op := b0 & 0x0f
		masked := b1&0x80 != 0
		ln := uint64(b1 & 0x7f)
		if ln == 126 {
			var b [2]byte
			if _, err := io.ReadFull(w.r, b[:]); err != nil {
				return 0, nil, err
			}
			ln = uint64(binary.BigEndian.Uint16(b[:]))
		}
		if ln == 127 {
			var b [8]byte
			if _, err := io.ReadFull(w.r, b[:]); err != nil {
				return 0, nil, err
			}
			ln = binary.BigEndian.Uint64(b[:])
		}
		if ln > 64*1024*1024 {
			return 0, nil, errors.New("websocket frame too large")
		}
		var mask [4]byte
		if masked {
			if _, err := io.ReadFull(w.r, mask[:]); err != nil {
				return 0, nil, err
			}
		}
		payload := make([]byte, int(ln))
		if _, err := io.ReadFull(w.r, payload); err != nil {
			return 0, nil, err
		}
		if masked {
			for i := range payload {
				payload[i] ^= mask[i%4]
			}
		}
		switch op {
		case 0x9:
			_ = w.WriteMessage(0xA, payload)
			continue
		case 0x8:
			return op, payload, io.EOF
		case 0x1, 0x2, 0x0:
			if firstOp == 0 {
				firstOp = op
			}
			message = append(message, payload...)
			if fin {
				return firstOp, message, nil
			}
		}
	}
}

type Client struct {
	ws      *WSConn
	next    int64
	mu      sync.Mutex
	pending map[int64]chan rpcResponse
	done    chan struct{}
}

type rpcResponse struct {
	Result json.RawMessage `json:"result"`
	Error  *struct {
		Message string `json:"message"`
	} `json:"error"`
	ID int64 `json:"id"`
}

func NewClient(ws *WSConn) *Client {
	c := &Client{ws: ws, next: 1, pending: map[int64]chan rpcResponse{}, done: make(chan struct{})}
	go c.readLoop()
	return c
}

func (c *Client) readLoop() {
	for {
		_, b, err := c.ws.ReadMessage()
		if err != nil {
			c.failAll(err)
			return
		}
		var resp rpcResponse
		if json.Unmarshal(b, &resp) != nil || resp.ID == 0 {
			continue
		}
		c.mu.Lock()
		ch := c.pending[resp.ID]
		delete(c.pending, resp.ID)
		c.mu.Unlock()
		if ch != nil {
			ch <- resp
		}
	}
}

func (c *Client) failAll(err error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for id, ch := range c.pending {
		ch <- rpcResponse{ID: id, Error: &struct {
			Message string `json:"message"`
		}{Message: err.Error()}}
		delete(c.pending, id)
	}
	select {
	case <-c.done:
	default:
		close(c.done)
	}
}

func (c *Client) Close() error { return c.ws.Close() }

func (c *Client) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := atomic.AddInt64(&c.next, 1) - 1
	ch := make(chan rpcResponse, 1)
	c.mu.Lock()
	c.pending[id] = ch
	c.mu.Unlock()
	body, _ := json.Marshal(map[string]any{"id": id, "method": method, "params": params})
	if err := c.ws.WriteMessage(0x1, body); err != nil {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
		return nil, err
	}
	select {
	case resp := <-ch:
		if resp.Error != nil {
			return nil, errors.New(resp.Error.Message)
		}
		return resp.Result, nil
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
		return nil, ctx.Err()
	case <-c.done:
		return nil, errors.New("cdp connection closed")
	}
}

type Target struct{ ID, Type, Title, URL, WebSocketDebuggerURL string }

func FindTarget(ctx context.Context, base string) (*Target, error) {
	base = strings.TrimRight(base, "/")
	if base == "" {
		base = "http://127.0.0.1:9222"
	}
	req, err := http.NewRequestWithContext(ctx, "GET", base+"/json", nil)
	if err != nil {
		return nil, err
	}
	hc := &http.Client{Timeout: 5 * time.Second}
	resp, err := hc.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("CDP /json HTTP %d", resp.StatusCode)
	}
	var raw []map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return nil, err
	}
	var first *Target
	for _, item := range raw {
		t := &Target{}
		t.ID, _ = item["id"].(string)
		t.Type, _ = item["type"].(string)
		t.Title, _ = item["title"].(string)
		t.URL, _ = item["url"].(string)
		t.WebSocketDebuggerURL, _ = item["webSocketDebuggerUrl"].(string)
		low := strings.ToLower(t.Title + " " + t.URL)
		if t.WebSocketDebuggerURL != "" && (strings.Contains(low, "grok") || strings.Contains(low, "renderer/index.html")) {
			return t, nil
		}
		if first == nil && t.Type == "page" && t.WebSocketDebuggerURL != "" {
			first = t
		}
	}
	if first != nil {
		return first, nil
	}
	return nil, errors.New("no CDP page target found")
}

func Connect(ctx context.Context, base string) (*Client, error) {
	t, err := FindTarget(ctx, base)
	if err != nil {
		return nil, err
	}
	ws, err := DialWS(ctx, t.WebSocketDebuggerURL)
	if err != nil {
		return nil, err
	}
	return NewClient(ws), nil
}

func (c *Client) Evaluate(ctx context.Context, expr string) (any, error) {
	res, err := c.Call(ctx, "Runtime.evaluate", map[string]any{"expression": expr, "returnByValue": true, "awaitPromise": true})
	if err != nil {
		return nil, err
	}
	var out struct {
		Result struct {
			Value any `json:"value"`
		} `json:"result"`
		ExceptionDetails any `json:"exceptionDetails"`
	}
	if err := json.Unmarshal(res, &out); err != nil {
		return nil, err
	}
	return out.Result.Value, nil
}

func (c *Client) InsertText(ctx context.Context, text string) error {
	_, err := c.Call(ctx, "Input.insertText", map[string]any{"text": text})
	return err
}
