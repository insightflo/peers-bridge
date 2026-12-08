package connect

import (
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/url"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/cdp"
	"github.com/insightflo/peers-bridge/internal/hub"
)

const (
	DefaultGrokBotCDPURL      = "http://127.0.0.1:9223"
	DefaultGrokBotTimeout     = 360 * time.Second
	DefaultGrokBotStable      = 2500 * time.Millisecond
	grokBotInlineDataURICap   = 45 * 1024 * 1024
	grokBotOutboundMediaCap   = 95 * 1024 * 1024
	grokBotMediaIOReadChunk   = 1024 * 1024
	grokBotReconnectBaseDelay = 500 * time.Millisecond
	grokBotReconnectMaxDelay  = 10 * time.Second
)

type CDPRPC interface {
	Call(ctx context.Context, method string, params any) (json.RawMessage, error)
	Close() error
}

type ReconnectingCDP struct {
	BaseURL string
	Dial    func(ctx context.Context, base string) (*cdp.Client, error)

	mu          sync.Mutex
	client      *cdp.Client
	nextConnect time.Time
	failures    int
	lastErr     error
}

func NewReconnectingCDP(baseURL string) *ReconnectingCDP {
	baseURL = strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if baseURL == "" {
		baseURL = DefaultGrokBotCDPURL
	}
	return &ReconnectingCDP{BaseURL: baseURL, Dial: cdp.Connect}
}

func (r *ReconnectingCDP) connectLocked(ctx context.Context) (*cdp.Client, error) {
	if r.client != nil {
		return r.client, nil
	}
	if now := time.Now(); now.Before(r.nextConnect) {
		if r.lastErr != nil {
			return nil, fmt.Errorf("cdp reconnect backoff until %s after: %w", r.nextConnect.Format(time.RFC3339), r.lastErr)
		}
		return nil, errors.New("cdp reconnect backoff active")
	}
	dial := r.Dial
	if dial == nil {
		dial = cdp.Connect
	}
	client, err := dial(ctx, r.BaseURL)
	if err != nil {
		r.failures++
		shift := r.failures - 1
		if shift > 4 {
			shift = 4
		}
		delay := grokBotReconnectBaseDelay << shift
		if delay > grokBotReconnectMaxDelay {
			delay = grokBotReconnectMaxDelay
		}
		r.nextConnect = time.Now().Add(delay)
		r.lastErr = err
		return nil, err
	}
	r.client = client
	r.failures = 0
	r.nextConnect = time.Time{}
	r.lastErr = nil
	return client, nil
}

func (r *ReconnectingCDP) resetLocked(err error) {
	if r.client != nil {
		_ = r.client.Close()
		r.client = nil
	}
	r.failures++
	shift := r.failures - 1
	if shift > 4 {
		shift = 4
	}
	delay := grokBotReconnectBaseDelay << shift
	if delay > grokBotReconnectMaxDelay {
		delay = grokBotReconnectMaxDelay
	}
	r.nextConnect = time.Now().Add(delay)
	r.lastErr = err
}

func isCDPTransportError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
		return true
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	msg := strings.ToLower(strings.TrimSpace(err.Error()))
	if msg == "eof" || strings.HasPrefix(msg, "eof:") {
		return true
	}
	for _, needle := range []string{
		"cdp connection closed",
		"use of closed network connection",
		"connection reset by peer",
		"broken pipe",
		"unexpected eof",
		"read tcp ",
		"write tcp ",
		"websocket frame too large",
		"connection refused",
		"network is unreachable",
		"no route to host",
		"i/o timeout",
	} {
		if strings.Contains(msg, needle) {
			return true
		}
	}
	return false
}

func (r *ReconnectingCDP) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	r.mu.Lock()
	client, err := r.connectLocked(ctx)
	r.mu.Unlock()
	if err != nil {
		return nil, err
	}
	res, err := client.Call(ctx, method, params)
	if err == nil {
		return res, nil
	}
	if isCDPTransportError(err) {
		r.mu.Lock()
		if r.client == client {
			r.resetLocked(err)
		}
		r.mu.Unlock()
	}
	return nil, err
}

func (r *ReconnectingCDP) Close() error {
	r.mu.Lock()
	client := r.client
	r.client = nil
	r.mu.Unlock()
	if client != nil {
		return client.Close()
	}
	return nil
}

func (r *ReconnectingCDP) LastError() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.lastErr
}

type GrokMedia struct {
	Kind string `json:"kind"`
	Src  string `json:"src"`
	Alt  string `json:"alt"`
}

type GrokAssistantRow struct {
	Idx   int         `json:"idx"`
	Key   string      `json:"key"`
	Text  string      `json:"text"`
	Media []GrokMedia `json:"media"`
}

type GrokUserRow struct {
	Idx int    `json:"idx"`
	Key string `json:"key"`
}

type GrokUserReaction struct {
	Idx    int      `json:"idx"`
	Key    string   `json:"key"`
	Emojis []string `json:"emojis"`
}

type GrokTranscriptSnapshot struct {
	MaxIdx        int                `json:"maxIdx"`
	Assistants    []GrokAssistantRow `json:"assistants"`
	Busy          bool               `json:"busy"`
	BusyLabel     string             `json:"busyLabel"`
	UserReactions []GrokUserReaction `json:"userReactions"`
	MaxUserIdx    int                `json:"maxUserIdx"`
	Users         []GrokUserRow      `json:"users"`
	RowKeys       []GrokUserRow      `json:"rowKeys"`
}

type GrokSendOptions struct {
	OnProgress     func(string)
	OnBubble       func(key, text string, media []GrokMedia)
	FilePaths      []string
	InterruptEvent *GrokInterruptEvent
}

type GrokSendResult struct {
	Text           string
	Media          []GrokMedia
	IsReactionOnly bool
	Interrupted    bool
	DeliveredKeys  []string
	BeforeKeys     []string
}

type GrokInterruptEvent struct {
	mu  sync.Mutex
	ch  chan struct{}
	set bool
}

func NewGrokInterruptEvent() *GrokInterruptEvent {
	return &GrokInterruptEvent{ch: make(chan struct{})}
}

func (e *GrokInterruptEvent) Set() {
	if e == nil {
		return
	}
	e.mu.Lock()
	if !e.set {
		close(e.ch)
		e.set = true
	}
	e.mu.Unlock()
}

func (e *GrokInterruptEvent) Clear() {
	if e == nil {
		return
	}
	e.mu.Lock()
	if e.set {
		e.ch = make(chan struct{})
		e.set = false
	}
	e.mu.Unlock()
}

func (e *GrokInterruptEvent) IsSet() bool {
	if e == nil {
		return false
	}
	e.mu.Lock()
	v := e.set
	e.mu.Unlock()
	return v
}

func (e *GrokInterruptEvent) Wait(d time.Duration) bool {
	if e == nil {
		time.Sleep(d)
		return false
	}
	e.mu.Lock()
	ch := e.ch
	set := e.set
	e.mu.Unlock()
	if set {
		return true
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ch:
		return true
	case <-t.C:
		return false
	}
}

type GrokBotDriver interface {
	ListBots(ctx context.Context) ([]hub.AgentSpec, error)
	SelectBot(ctx context.Context, botName string) error
	SnapshotTranscript(ctx context.Context) (*GrokTranscriptSnapshot, error)
	SnapshotActiveBot(ctx context.Context) (string, []GrokAssistantRow, bool, string, error)
	SendAndWait(ctx context.Context, botName, prompt string, opts GrokSendOptions) (*GrokSendResult, error)
	Interrupt(ctx context.Context) bool
	FetchMediaBytes(ctx context.Context, src, fallbackKind string) ([]byte, string, string, error)
	Close()
}

type GrokBotCDPClient struct {
	RPC                  CDPRPC
	Timeout              time.Duration
	Stable               time.Duration
	Logger               func(string)
	LastReplyWasReaction bool
	LastInterrupted      bool
	LastDeliveredKeys    []string
	LastBeforeKeys       []string
}

func NewGrokBotCDPClient(cdpURL string, timeout time.Duration) *GrokBotCDPClient {
	return NewGrokBotCDPClientWithRPC(NewReconnectingCDP(cdpURL), timeout)
}

func NewGrokBotCDPClientWithRPC(rpc CDPRPC, timeout time.Duration) *GrokBotCDPClient {
	if timeout <= 0 {
		timeout = DefaultGrokBotTimeout
	}
	return &GrokBotCDPClient{RPC: rpc, Timeout: timeout, Stable: DefaultGrokBotStable, Logger: func(string) {}}
}

func (c *GrokBotCDPClient) Close() {
	if c != nil && c.RPC != nil {
		_ = c.RPC.Close()
	}
}

func (c *GrokBotCDPClient) log(msg string) {
	if c != nil && c.Logger != nil {
		c.Logger(msg)
	}
}

func cdpExceptionText(v json.RawMessage) string {
	if len(v) == 0 || string(v) == "null" {
		return ""
	}
	var obj struct {
		Text      string `json:"text"`
		Exception struct {
			Text        string `json:"text"`
			Description string `json:"description"`
		} `json:"exception"`
	}
	if json.Unmarshal(v, &obj) == nil {
		if obj.Exception.Description != "" {
			return obj.Exception.Description
		}
		if obj.Exception.Text != "" {
			return obj.Exception.Text
		}
		if obj.Text != "" {
			return obj.Text
		}
	}
	return string(v)
}

func evalCDPJSON(ctx context.Context, rpc CDPRPC, out any, expression string) error {
	if rpc == nil {
		return errors.New("cdp rpc unavailable")
	}
	res, err := rpc.Call(ctx, "Runtime.evaluate", map[string]any{
		"expression": expression, "returnByValue": true, "awaitPromise": true,
	})
	if err != nil {
		return err
	}
	var decoded struct {
		Result struct {
			Value json.RawMessage `json:"value"`
		} `json:"result"`
		ExceptionDetails json.RawMessage `json:"exceptionDetails"`
	}
	if err := json.Unmarshal(res, &decoded); err != nil {
		return fmt.Errorf("decode Runtime.evaluate result: %w", err)
	}
	if detail := cdpExceptionText(decoded.ExceptionDetails); detail != "" {
		return fmt.Errorf("javascript evaluation failed: %s", detail)
	}
	if len(decoded.Result.Value) == 0 || string(decoded.Result.Value) == "null" {
		if out != nil {
			if b, err := json.Marshal(decoded.Result.Value); err == nil && string(b) != "null" {
				return json.Unmarshal(b, out)
			}
		}
		return nil
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal(decoded.Result.Value, out); err != nil {
		return fmt.Errorf("decode Runtime.evaluate value: %w", err)
	}
	return nil
}

func normalizeGrokLabel(s string) string {
	return strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
}

func stripUnreadActivity(s string) string {
	clean := normalizeGrokLabel(s)
	if i := strings.Index(strings.ToLower(clean), ", unread activity"); i >= 0 {
		clean = strings.TrimSpace(clean[:i])
	}
	return clean
}

var grokBotASCIIRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9 .@_-]{0,48}$`)
var grokBotSlugInvalidRe = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

func BotNameToAgentID(name string) string {
	clean := normalizeGrokLabel(name)
	if grokBotASCIIRe.MatchString(clean) {
		slug := strings.Trim(grokBotSlugInvalidRe.ReplaceAllString(clean, "-"), "-")
		if slug != "" {
			out := "grokbot-" + slug
			if len(out) > 60 {
				out = out[:60]
			}
			return out
		}
	}
	sum := sha1.Sum([]byte(clean))
	return "grokbot-" + hex.EncodeToString(sum[:])[:8]
}

func grokSlugToName(slug string) string {
	slug = strings.TrimSpace(slug)
	if slug == "" {
		return ""
	}
	slug = strings.ReplaceAll(slug, "-", " ")
	return normalizeGrokLabel(slug)
}

func AgentIDToBotName(agentID string, agents []hub.AgentSpec) string {
	val := strings.TrimSpace(agentID)
	for _, item := range agents {
		if item.ID == val && strings.TrimSpace(item.Name) != "" {
			return item.Name
		}
	}
	if strings.HasPrefix(val, "grokbot:") {
		if out := strings.TrimSpace(strings.TrimPrefix(val, "grokbot:")); out != "" {
			return out
		}
		return "Grok Bot"
	}
	if strings.HasPrefix(val, "grokbot-") {
		if out := grokSlugToName(strings.TrimPrefix(val, "grokbot-")); out != "" {
			return out
		}
		return "Grok Bot"
	}
	return "Grok Bot"
}

type RowKeyOrder struct {
	Turn int
	Step int
	Sub  int
}

var rowKeyOrderRe = regexp.MustCompile(`^t([0-9]+)s([0-9]+)(?:@([0-9]+))?$`)

func ParseRowKey(key string) (RowKeyOrder, bool) {
	m := rowKeyOrderRe.FindStringSubmatch(strings.TrimSpace(key))
	if m == nil {
		return RowKeyOrder{}, false
	}
	var out RowKeyOrder
	_, _ = fmt.Sscan(m[1], &out.Turn)
	_, _ = fmt.Sscan(m[2], &out.Step)
	if m[3] != "" {
		_, _ = fmt.Sscan(m[3], &out.Sub)
	}
	return out, true
}

func compareRowKeyOrder(a, b RowKeyOrder) int {
	if a.Turn != b.Turn {
		if a.Turn < b.Turn {
			return -1
		}
		return 1
	}
	if a.Step != b.Step {
		if a.Step < b.Step {
			return -1
		}
		return 1
	}
	if a.Sub != b.Sub {
		if a.Sub < b.Sub {
			return -1
		}
		return 1
	}
	return 0
}

func MaxRowKeyOrder(rows []GrokUserRow) (RowKeyOrder, bool) {
	var best RowKeyOrder
	okBest := false
	for _, row := range rows {
		if parsed, ok := ParseRowKey(row.Key); ok && (!okBest || compareRowKeyOrder(parsed, best) > 0) {
			best = parsed
			okBest = true
		}
	}
	return best, okBest
}

func SelectNewAssistantRows(assistants []GrokAssistantRow, beforeKeys map[string]bool, maxKeyBefore RowKeyOrder, hasMaxKeyBefore bool, maxIdxBefore, sentUserIdx int) []GrokAssistantRow {
	out := []GrokAssistantRow{}
	for _, row := range assistants {
		key := strings.TrimSpace(row.Key)
		if beforeKeys[key] {
			continue
		}
		keyOrder, hasKeyOrder := ParseRowKey(key)
		if hasKeyOrder && hasMaxKeyBefore {
			if compareRowKeyOrder(keyOrder, maxKeyBefore) > 0 {
				out = append(out, row)
			}
			continue
		}
		if sentUserIdx >= 0 && row.Idx > sentUserIdx {
			out = append(out, row)
			continue
		}
		if row.Idx > maxIdxBefore {
			out = append(out, row)
		}
	}
	return out
}

const grokListBotsExpr = `(() => {
  const out = [];
  const seen = new Set();
  const add = (n) => {
    const clean = (n || '').replace(/\s+/g, ' ').trim();
    if (clean && !seen.has(clean)) { seen.add(clean); out.push(clean); }
  };
  const mainBtn = document.querySelector('button[aria-label*="Main Bot"]');
  if (mainBtn) {
    const raw = (mainBtn.getAttribute('aria-label') || '').split(',')[0].trim();
    add(raw || 'Grok Bot');
  }
  for (const item of document.querySelectorAll('div[role="listitem"]')) {
    const btn = item.querySelector('button[aria-label]');
    if (!btn) continue;
    const label = (btn.getAttribute('aria-label') || '').trim();
    if (label) add(label);
  }
  return out;
})()`

func (c *GrokBotCDPClient) ListBots(ctx context.Context) ([]hub.AgentSpec, error) {
	var names []string
	if err := evalCDPJSON(ctx, c.RPC, &names, grokListBotsExpr); err != nil {
		return nil, err
	}
	out := make([]hub.AgentSpec, 0, len(names))
	seen := map[string]bool{}
	for _, name := range names {
		name = stripUnreadActivity(name)
		if name == "" || seen[name] {
			continue
		}
		seen[name] = true
		out = append(out, hub.AgentSpec{ID: BotNameToAgentID(name), Name: name})
	}
	return out, nil
}

func grokSelectBotClickExpr(target string) string {
	b, _ := json.Marshal(target)
	return `((name) => {
  const norm = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const base = (s) => {
    const n = norm(s);
    const i = n.toLowerCase().indexOf(', unread activity');
    return i >= 0 ? n.slice(0, i).trim() : n;
  };
  const want = norm(name).toLowerCase();
  const mainBtn = document.querySelector('button[aria-label*="Main Bot"]');
  if (mainBtn) {
    const mainName = base((mainBtn.getAttribute('aria-label') || '').split(',')[0]);
    if (want === 'grok bot' || want === mainName.toLowerCase()) {
      mainBtn.click();
      return true;
    }
  }
  for (const item of document.querySelectorAll('div[role="listitem"]')) {
    const btn = item.querySelector('button[aria-label]');
    if (!btn) continue;
    const raw = btn.getAttribute('aria-label') || '';
    const label = norm(raw).toLowerCase();
    if (label === want || base(raw).toLowerCase() === want) {
      btn.scrollIntoView({ block: 'center' });
      btn.click();
      return true;
    }
  }
  return false;
})(` + string(b) + `)`
}

const grokHeaderNameExpr = `(() => {
  const h = document.querySelector('.sand-chat-header__name, header [role="heading"]');
  return h ? (h.innerText || '').trim() : '';
})()`

func (c *GrokBotCDPClient) SelectBot(ctx context.Context, botName string) error {
	target := normalizeGrokLabel(botName)
	if target == "" {
		target = "Grok Bot"
	}
	var clicked bool
	if err := evalCDPJSON(ctx, c.RPC, &clicked, grokSelectBotClickExpr(target)); err != nil {
		return fmt.Errorf("select Grok Bot %q: %w", target, err)
	}
	if !clicked {
		return fmt.Errorf("Grok Bot %q not found in sidebar", target)
	}
	deadline := time.Now().Add(4 * time.Second)
	want := strings.ToLower(stripUnreadActivity(target))
	for time.Now().Before(deadline) {
		var cur string
		if err := evalCDPJSON(ctx, c.RPC, &cur, grokHeaderNameExpr); err == nil {
			if stripUnreadActivity(cur) != "" && strings.EqualFold(stripUnreadActivity(cur), want) {
				time.Sleep(350 * time.Millisecond)
				return nil
			}
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(150 * time.Millisecond):
		}
	}
	time.Sleep(350 * time.Millisecond)
	return nil
}

const grokFullSnapshotExpr = `(() => {
  const log = document.querySelector('div[role="log"][aria-label="Conversation transcript"]');
  if (log) log.scrollTop = log.scrollHeight;
  const IGNORE_BTN = /^(?:copy|복사|copy table|표 복사|copy options|복사 옵션|download csv|csv 다운로드|retry|다시 시도|share|공유|like|dislike|좋아요|싫어요|edit|편집|delete|삭제|more|더 보기|close|닫기|stop|중지|cancel|취소|composer actions|start voice input|start voice chat|terminal\s+ran\s+\d+\s+commands?)$/i;
  const cleanTableCell = (cell) => (cell.innerText || cell.textContent || '')
    .replace(/[\r\n\t]+/g, ' ')
    .replace(/ {2,}/g, ' ')
    .trim()
    .replace(/\|/g, '\\|');
  const tableToGfm = (table) => {
    const rows = [...table.querySelectorAll('tr')]
      .map((tr) => [...tr.querySelectorAll('th,td')].map(cleanTableCell))
      .filter((cells) => cells.length > 0);
    const colCount = Math.max(0, ...rows.map((cells) => cells.length));
    if (!colCount) return '';
    const normalized = rows.map((cells) => {
      const out = cells.slice(0, colCount);
      while (out.length < colCount) out.push('');
      return out;
    });
    const line = (cells) => '| ' + cells.join(' | ') + ' |';
    const header = normalized[0];
    const lines = [line(header), '| ' + header.map(() => '---').join(' | ') + ' |'];
    for (const cells of normalized.slice(1)) lines.push(line(cells));
    return lines.join('\n');
  };
  const convertTablesToGfm = (root) => {
    for (const table of [...root.querySelectorAll('table')]) {
      const markdown = tableToGfm(table);
      const pre = document.createElement('pre');
      pre.style.cssText = 'white-space:pre-wrap;margin:0;';
      pre.textContent = markdown ? '\n\n' + markdown + '\n\n' : '';
      table.replaceWith(pre);
    }
  };
  const rows = [...document.querySelectorAll('div.sand-virtual-transcript__row[role="article"]')];
  let maxIdx = -1;
  let maxUserIdx = -1;
  const assistants = [];
  const users = [];
  const rowKeys = [];
  const userReactions = [];
  for (const row of rows) {
    const idx = parseInt(row.getAttribute('data-index') || '-1', 10);
    const key = row.getAttribute('data-row-key') || String(idx);
    rowKeys.push({ idx, key });
    if (Number.isFinite(idx) && idx > maxIdx) maxIdx = idx;
    if (row.getAttribute('data-role') === 'user') {
      if (Number.isFinite(idx) && idx > maxUserIdx) maxUserIdx = idx;
      users.push({ idx, key });
      const emojis = [];
      for (const rb of row.querySelectorAll('button[aria-label*="reacted with" i]')) {
        const aria = (rb.getAttribute('aria-label') || '').trim();
        const m = /reacted with\s+(.+)$/i.exec(aria);
        const emoji = (m ? m[1] : (rb.innerText || rb.textContent || '')).trim();
        if (emoji && !emojis.includes(emoji)) emojis.push(emoji);
      }
      if (emojis.length) userReactions.push({ idx, key, emojis });
      continue;
    }
    if (row.querySelector('.sand-activity-mark, .sand-activity-slot') && !row.querySelector('.sand-message-prose, video, img, audio')) continue;
    const block = row.querySelector('.sand-message-block') || row;
    const media = [];
    const seenMedia = new Set();
    const addMedia = (kind, rawSrc, alt) => {
      const src = (rawSrc || '').trim();
      if (!src || seenMedia.has(src)) return;
      if (/^(?:sand-avatar|sand-favicon):/i.test(src)) return;
      if (/^data:image\/svg/i.test(src)) return;
      if (/^data:/i.test(src) && src.length > 47185920) return;
      seenMedia.add(src);
      media.push({ kind, src, alt: (alt || '').trim() });
    };
    for (const v of block.querySelectorAll('video')) {
      const s = v.getAttribute('src') || v.currentSrc || (v.querySelector('source') && v.querySelector('source').getAttribute('src')) || '';
      addMedia('video', s, v.getAttribute('title') || '');
    }
    for (const im of block.querySelectorAll('img')) {
      const s = im.getAttribute('src') || im.currentSrc || '';
      const w = im.naturalWidth || im.getBoundingClientRect().width || 0;
      const h = im.naturalHeight || im.getBoundingClientRect().height || 0;
      if (w > 0 && h > 0 && w < 36 && h < 36) continue;
      addMedia('image', s, im.getAttribute('alt') || '');
    }
    for (const au of block.querySelectorAll('audio')) {
      const s = au.getAttribute('src') || au.currentSrc || (au.querySelector('source') && au.querySelector('source').getAttribute('src')) || '';
      addMedia('audio', s, au.getAttribute('title') || '');
    }
    const DURATION_RE = /^\d{1,2}:\d{2}(?::\d{2})?$/;
    const choices = [];
    const seen = new Set();
    const removeIdx = new Set();
    const allBtns = [...block.querySelectorAll('button')];
    allBtns.forEach((btn, i) => {
      const lbl = (btn.innerText || btn.textContent || '').replace(/\s+/g, ' ').trim();
      const hasMediaChild = Boolean(btn.querySelector('video, img, audio, .sand-video-thumb__poster'));
      if (hasMediaChild || DURATION_RE.test(lbl) || !lbl || IGNORE_BTN.test(lbl)) { removeIdx.add(i); return; }
      const r = btn.getBoundingClientRect();
      const cs = getComputedStyle(btn);
      if (!btn.disabled && r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden' && lbl.length <= 100 && !seen.has(lbl)) {
        seen.add(lbl);
        choices.push(lbl);
        removeIdx.add(i);
      }
    });
    let body = '';
    {
      const host = document.createElement('div');
      host.style.cssText = 'opacity:0;pointer-events:none;position:fixed;left:-99999px;top:0;';
      const clone = block.cloneNode(true);
      if (removeIdx.size) {
        const cloneBtns = [...clone.querySelectorAll('button')];
        for (const i of removeIdx) if (cloneBtns[i]) cloneBtns[i].remove();
      }
      clone.querySelectorAll('time, [data-find-skip], [hidden], .sand-activity-slot, .sand-activity-mark, .sand-video-thumb__duration, video, audio').forEach(n => n.remove());
      host.appendChild(clone);
      document.body.appendChild(host);
      convertTablesToGfm(clone);
      try { body = (clone.innerText || clone.textContent || '').trim(); } finally { host.remove(); }
    }
    if (media.length && DURATION_RE.test(body)) body = '';
    let finalText = body;
    if (choices.length && choices.length <= 8) {
      const choiceBlock = '[선택지]\n' + choices.map(c => '- ' + c).join('\n');
      finalText = body ? body + '\n\n' + choiceBlock : choiceBlock;
    }
    if (finalText || media.length) assistants.push({ idx, key, text: finalText, media });
  }
  assistants.sort((a, b) => a.idx - b.idx);
  userReactions.sort((a, b) => a.idx - b.idx);
  const isVisible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0 || r.x < 240) return false;
    const cs = getComputedStyle(el);
    return cs.display !== 'none' && cs.visibility !== 'hidden' && parseFloat(cs.opacity) > 0.05;
  };
  let busy = false;
  let busyLabel = '';
  for (const el of document.querySelectorAll('.sand-activity-mark, .sand-activity-slot, .sand-shimmer-text')) {
    if (!isVisible(el)) continue;
    busy = true;
    const lblEl = el.querySelector?.('.sand-activity-mark__label, .sand-shimmer-text') || el;
    const txt = (lblEl.innerText || lblEl.textContent || '').replace(/\s+/g, ' ').trim();
    if (txt && !busyLabel) busyLabel = txt;
  }
  if (!busy) {
    for (const b of document.querySelectorAll('button[aria-label*="Stop" i], button[aria-label*="Cancel" i], button[aria-label*="중지"]')) {
      if (b.disabled) continue;
      const cs = getComputedStyle(b);
      if (isVisible(b) && cs.pointerEvents !== 'none') {
        busy = true;
        break;
      }
    }
  }
  return { maxIdx, assistants, busy, busyLabel, userReactions, maxUserIdx, users, rowKeys };
})()`

func (c *GrokBotCDPClient) SnapshotTranscript(ctx context.Context) (*GrokTranscriptSnapshot, error) {
	var snap GrokTranscriptSnapshot
	if err := evalCDPJSON(ctx, c.RPC, &snap, grokFullSnapshotExpr); err != nil {
		return nil, err
	}
	return &snap, nil
}

func (c *GrokBotCDPClient) activeBotName(ctx context.Context) (string, error) {
	var name string
	if err := evalCDPJSON(ctx, c.RPC, &name, grokHeaderNameExpr); err != nil {
		return "", err
	}
	name = normalizeGrokLabel(name)
	if name == "" {
		name = "Grok Bot"
	}
	return name, nil
}

func (c *GrokBotCDPClient) SnapshotActiveBot(ctx context.Context) (string, []GrokAssistantRow, bool, string, error) {
	name, err := c.activeBotName(ctx)
	if err != nil {
		return "", nil, false, "", err
	}
	snap, err := c.SnapshotTranscript(ctx)
	if err != nil {
		return "", nil, false, "", err
	}
	return name, snap.Assistants, snap.Busy, snap.BusyLabel, nil
}

const grokFocusComposerExpr = `(() => {
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    const cs = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden';
  };
  const sels = [
    'div[role="textbox"][aria-label="Prompt"]',
    'div[contenteditable="true"][role="textbox"]',
    'textarea:not([disabled]):not([aria-label="Your own answer"])'
  ];
  for (const sel of sels) {
    const els = [...document.querySelectorAll(sel)].filter(visible);
    const el = els[els.length - 1];
    if (el) { el.click(); el.focus(); return true; }
  }
  return false;
})()`

func (c *GrokBotCDPClient) attachFiles(ctx context.Context, files []string) error {
	if len(files) == 0 {
		return nil
	}
	var doc struct {
		Root struct {
			NodeID int `json:"nodeId"`
		} `json:"root"`
	}
	res, err := c.RPC.Call(ctx, "DOM.getDocument", map[string]any{"depth": 1})
	if err != nil {
		return err
	}
	if err := json.Unmarshal(res, &doc); err != nil {
		return err
	}
	if doc.Root.NodeID == 0 {
		return errors.New("DOM.getDocument returned no root nodeId")
	}
	abs := []string{}
	for _, f := range files {
		if strings.TrimSpace(f) == "" {
			continue
		}
		if absPath, err := filepath.Abs(f); err == nil {
			abs = append(abs, absPath)
		} else {
			abs = append(abs, f)
		}
	}
	if len(abs) == 0 {
		return nil
	}
	var nodeID int
	for _, selector := range []string{`input.sand-prompt-file-input[type="file"]`, `input[type="file"]`} {
		res, err = c.RPC.Call(ctx, "DOM.querySelector", map[string]any{"nodeId": doc.Root.NodeID, "selector": selector})
		if err != nil {
			continue
		}
		var qr struct {
			NodeID int `json:"nodeId"`
		}
		if json.Unmarshal(res, &qr) == nil && qr.NodeID != 0 {
			nodeID = qr.NodeID
			break
		}
	}
	if nodeID == 0 {
		return errors.New("Grok prompt file input not found")
	}
	_, err = c.RPC.Call(ctx, "DOM.setFileInputFiles", map[string]any{"nodeId": nodeID, "files": abs})
	if err != nil {
		return err
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(600 * time.Millisecond):
	}
	return nil
}

func (c *GrokBotCDPClient) insertPrompt(ctx context.Context, prompt string) error {
	var focused bool
	if err := evalCDPJSON(ctx, c.RPC, &focused, grokFocusComposerExpr); err != nil {
		return err
	}
	if !focused {
		return errors.New("Grok prompt composer not found")
	}
	if _, err := c.RPC.Call(ctx, "Input.insertText", map[string]any{"text": prompt}); err != nil {
		return err
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(150 * time.Millisecond):
	}
	down := map[string]any{"type": "keyDown", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13, "nativeVirtualKeyCode": 13, "text": "\r"}
	if _, err := c.RPC.Call(ctx, "Input.dispatchKeyEvent", down); err != nil {
		return err
	}
	up := map[string]any{"type": "keyUp", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13, "nativeVirtualKeyCode": 13}
	_, err := c.RPC.Call(ctx, "Input.dispatchKeyEvent", up)
	return err
}

func grokRowSignature(row GrokAssistantRow) string {
	media := make([]string, 0, len(row.Media))
	for _, item := range row.Media {
		media = append(media, item.Src)
	}
	return strings.TrimSpace(row.Text) + "|" + strings.Join(media, "|")
}

func collectGrokMedia(rows []GrokAssistantRow) []GrokMedia {
	out := []GrokMedia{}
	for _, row := range rows {
		out = append(out, row.Media...)
	}
	return out
}

func selectNewUserRows(users []GrokUserRow, beforeUserKeys map[string]bool, maxKeyBefore RowKeyOrder, hasMaxKeyBefore bool, maxUserIdxBefore, maxIdxBefore int) []GrokUserRow {
	out := []GrokUserRow{}
	for _, row := range users {
		key := strings.TrimSpace(row.Key)
		if key == "" || beforeUserKeys[key] {
			continue
		}
		keyOrder, hasKeyOrder := ParseRowKey(key)
		if hasKeyOrder && hasMaxKeyBefore {
			if compareRowKeyOrder(keyOrder, maxKeyBefore) > 0 {
				out = append(out, row)
			}
			continue
		}
		if row.Idx > maxUserIdxBefore || row.Idx > maxIdxBefore {
			out = append(out, row)
		}
	}
	return out
}

func isNewUserReaction(row GrokUserReaction, beforeUserKeys map[string]bool, newUserKeys map[string]bool, maxKeyBefore RowKeyOrder, hasMaxKeyBefore bool, maxIdxBefore, sentUserIdx int) bool {
	key := strings.TrimSpace(row.Key)
	if beforeUserKeys[key] {
		return false
	}
	if key != "" && newUserKeys[key] {
		return true
	}
	keyOrder, hasKeyOrder := ParseRowKey(key)
	if hasKeyOrder && hasMaxKeyBefore {
		return compareRowKeyOrder(keyOrder, maxKeyBefore) > 0
	}
	if sentUserIdx >= 0 && row.Idx == sentUserIdx {
		return true
	}
	return row.Idx > maxIdxBefore
}

func joinGrokRowsText(rows []GrokAssistantRow) string {
	parts := []string{}
	for _, row := range rows {
		if text := strings.TrimSpace(row.Text); text != "" {
			parts = append(parts, text)
		}
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

func (c *GrokBotCDPClient) SendAndWait(ctx context.Context, botName, prompt string, opts GrokSendOptions) (*GrokSendResult, error) {
	if botName = normalizeGrokLabel(botName); botName == "" {
		botName = "Grok Bot"
	}
	c.LastReplyWasReaction = false
	c.LastInterrupted = false
	c.LastDeliveredKeys = nil
	c.LastBeforeKeys = nil
	res := &GrokSendResult{}
	if opts.InterruptEvent != nil && opts.InterruptEvent.IsSet() {
		c.LastInterrupted = true
		res.Interrupted = true
		c.Interrupt(ctx)
		return res, nil
	}
	if err := c.SelectBot(ctx, botName); err != nil {
		return nil, err
	}
	snap0, err := c.SnapshotTranscript(ctx)
	if err != nil {
		return nil, err
	}
	maxIdxBefore := snap0.MaxIdx
	beforeKeys := map[string]bool{}
	beforeUserKeys := map[string]bool{}
	beforeAssistantKeys := []string{}
	for _, row := range snap0.Assistants {
		beforeKeys[row.Key] = true
		beforeAssistantKeys = append(beforeAssistantKeys, row.Key)
	}
	for _, row := range snap0.Users {
		beforeUserKeys[row.Key] = true
	}
	maxUserIdxBefore := snap0.MaxUserIdx
	rowKeys := snap0.RowKeys
	if len(rowKeys) == 0 {
		for _, row := range snap0.Assistants {
			rowKeys = append(rowKeys, GrokUserRow{Idx: row.Idx, Key: row.Key})
		}
		rowKeys = append(rowKeys, snap0.Users...)
	}
	maxKeyBefore, hasMaxKeyBefore := MaxRowKeyOrder(rowKeys)
	c.LastBeforeKeys = append([]string(nil), beforeAssistantKeys...)
	res.BeforeKeys = append([]string(nil), beforeAssistantKeys...)

	if len(opts.FilePaths) > 0 {
		if err := c.attachFiles(ctx, opts.FilePaths); err != nil {
			c.log("grokbot set file input files failed: " + err.Error())
		}
	}
	if err := c.insertPrompt(ctx, prompt); err != nil {
		return nil, err
	}
	if opts.OnProgress != nil {
		opts.OnProgress(botName + " 응답 생성 중…")
	}

	timeout := c.Timeout
	if timeout <= 0 {
		timeout = DefaultGrokBotTimeout
	}
	stableSec := c.Stable
	if stableSec < 2500*time.Millisecond {
		stableSec = 2500 * time.Millisecond
	}
	postBusyGrace := 2400 * time.Millisecond
	deadline := time.Now().Add(timeout)
	lastJoined := ""
	lastChange := time.Now()
	lastReaction := ""
	lastReactionChange := time.Time{}
	lastBusyAt := time.Time{}
	lastProgressLabel := ""
	sawBusy := false
	type rowState struct {
		sig       string
		changedAt time.Time
		idx       int
	}
	rowStates := map[string]rowState{}
	streamedKeys := map[string]bool{}
	latestNewRows := []GrokAssistantRow{}
	sentUserIdx := -1

	flushRemaining := func(rows []GrokAssistantRow) {
		delivered := []string{}
		if opts.OnBubble != nil {
			for _, row := range rows {
				key := row.Key
				text := strings.TrimSpace(row.Text)
				if (text != "" || len(row.Media) > 0) && !streamedKeys[key] {
					streamedKeys[key] = true
					opts.OnBubble(key, text, append([]GrokMedia(nil), row.Media...))
				}
			}
		}
		for _, row := range rows {
			if strings.TrimSpace(row.Text) != "" || len(row.Media) > 0 {
				delivered = append(delivered, row.Key)
			}
		}
		res.DeliveredKeys = delivered
		c.LastDeliveredKeys = append([]string(nil), delivered...)
	}

	interruptedPartial := func() (*GrokSendResult, error) {
		c.LastInterrupted = true
		res.Interrupted = true
		c.Interrupt(ctx)
		flushRemaining(latestNewRows)
		res.Text = joinGrokRowsText(latestNewRows)
		res.Media = collectGrokMedia(latestNewRows)
		return res, nil
	}

	for time.Now().Before(deadline) {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if opts.InterruptEvent != nil {
			if opts.InterruptEvent.Wait(800 * time.Millisecond) {
				return interruptedPartial()
			}
		} else {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(800 * time.Millisecond):
			}
		}
		snap, err := c.SnapshotTranscript(ctx)
		if err != nil {
			continue
		}
		if opts.InterruptEvent != nil && opts.InterruptEvent.IsSet() {
			return interruptedPartial()
		}
		assistants := snap.Assistants
		busy := snap.Busy
		busyLabel := snap.BusyLabel
		userReactions := snap.UserReactions
		now := time.Now()
		if busy {
			sawBusy = true
			lastBusyAt = now
			if opts.OnProgress != nil {
				detail := botName + " 작업 실행 중…"
				if busyLabel != "" {
					detail = botName + ": " + busyLabel
				}
				if detail != lastProgressLabel {
					lastProgressLabel = detail
					opts.OnProgress(detail)
				}
			}
		}
		newUserRows := selectNewUserRows(snap.Users, beforeUserKeys, maxKeyBefore, hasMaxKeyBefore, maxUserIdxBefore, maxIdxBefore)
		newUserKeys := map[string]bool{}
		for _, row := range newUserRows {
			newUserKeys[row.Key] = true
			if row.Idx > sentUserIdx {
				sentUserIdx = row.Idx
			}
		}
		newRows := SelectNewAssistantRows(assistants, beforeKeys, maxKeyBefore, hasMaxKeyBefore, maxIdxBefore, sentUserIdx)
		latestNewRows = newRows
		for _, row := range newRows {
			key := row.Key
			sig := grokRowSignature(row)
			if sig == "|" {
				continue
			}
			prev, ok := rowStates[key]
			if !ok || prev.sig != sig {
				rowStates[key] = rowState{sig: sig, changedAt: now, idx: row.Idx}
			}
		}
		if opts.OnBubble != nil && len(newRows) > 0 {
			maxNewIdx := -1
			for _, row := range newRows {
				if row.Idx > maxNewIdx {
					maxNewIdx = row.Idx
				}
			}
			for _, row := range newRows {
				key := row.Key
				if streamedKeys[key] {
					continue
				}
				state, ok := rowStates[key]
				if !ok {
					continue
				}
				hasNewer := state.idx < maxNewIdx
				elapsed := now.Sub(state.changedAt)
				if (hasNewer && elapsed >= time.Second) || (busy && elapsed >= stableSec) {
					streamedKeys[key] = true
					opts.OnBubble(key, strings.TrimSpace(row.Text), append([]GrokMedia(nil), row.Media...))
				}
			}
		}
		sigParts := []string{}
		for _, row := range newRows {
			if sig := grokRowSignature(row); sig != "|" {
				sigParts = append(sigParts, sig)
			}
		}
		joinedSigs := strings.TrimSpace(strings.Join(sigParts, "\n\n"))
		joinedText := joinGrokRowsText(newRows)
		if joinedSigs != "" && joinedSigs != lastJoined {
			lastJoined = joinedSigs
			lastChange = now
			if opts.OnProgress != nil && !busy {
				detail := botName + " 응답 작성 중…"
				if detail != lastProgressLabel {
					lastProgressLabel = detail
					opts.OnProgress(detail)
				}
			}
			continue
		}
		reactionParts := []string{}
		for _, row := range userReactions {
			if len(row.Emojis) > 0 && isNewUserReaction(row, beforeUserKeys, newUserKeys, maxKeyBefore, hasMaxKeyBefore, maxIdxBefore, sentUserIdx) {
				reactionParts = append(reactionParts, strings.Join(row.Emojis, " "))
			}
		}
		reactionText := strings.TrimSpace(strings.Join(reactionParts, " "))
		if reactionText != "" && reactionText != lastReaction {
			lastReaction = reactionText
			lastReactionChange = now
		}
		if busy {
			continue
		}
		quietAfterBusy := stableSec
		if sawBusy {
			quietAfterBusy = now.Sub(lastBusyAt)
		}
		if lastJoined != "" {
			if now.Sub(lastChange) >= stableSec && quietAfterBusy >= postBusyGrace {
				flushRemaining(newRows)
				res.Text = joinedText
				res.Media = collectGrokMedia(newRows)
				return res, nil
			}
		} else if lastReaction != "" {
			if now.Sub(lastReactionChange) >= stableSec && quietAfterBusy >= postBusyGrace {
				c.LastReplyWasReaction = true
				res.IsReactionOnly = true
				res.Text = lastReaction
				return res, nil
			}
		}
	}
	if lastJoined != "" {
		flushRemaining(latestNewRows)
		res.Text = joinGrokRowsText(latestNewRows)
		res.Media = collectGrokMedia(latestNewRows)
		return res, nil
	}
	if lastReaction != "" {
		c.LastReplyWasReaction = true
		res.IsReactionOnly = true
		res.Text = lastReaction
		return res, nil
	}
	return nil, fmt.Errorf("Grok Bot %q did not reply within %ds", botName, int(timeout/time.Second))
}

const grokInterruptExpr = `(() => {
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    const cs = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden';
  };
  const re = /stop|cancel|중지|중단/i;
  for (const b of document.querySelectorAll('button')) {
    const label = ((b.getAttribute('aria-label') || '') + ' ' + (b.innerText || b.textContent || '')).trim();
    if (!re.test(label) || b.disabled || !visible(b)) continue;
    b.click();
    return true;
  }
  return false;
})()`

func (c *GrokBotCDPClient) Interrupt(ctx context.Context) bool {
	var clicked bool
	if err := evalCDPJSON(ctx, c.RPC, &clicked, grokInterruptExpr); err == nil && clicked {
		return true
	}
	key := map[string]any{"key": "Escape", "code": "Escape", "windowsVirtualKeyCode": 27, "nativeVirtualKeyCode": 27}
	down := map[string]any{"type": "keyDown"}
	for k, v := range key {
		down[k] = v
	}
	if _, err := c.RPC.Call(ctx, "Input.dispatchKeyEvent", down); err != nil {
		return false
	}
	up := map[string]any{"type": "keyUp"}
	for k, v := range key {
		up[k] = v
	}
	_, err := c.RPC.Call(ctx, "Input.dispatchKeyEvent", up)
	return err == nil
}

func extensionForMime(mimeType, fallbackKind string) string {
	if exts, err := mime.ExtensionsByType(strings.Split(mimeType, ";")[0]); err == nil && len(exts) > 0 {
		return exts[0]
	}
	switch fallbackKind {
	case "video":
		return ".mp4"
	case "audio":
		return ".mp3"
	default:
		return ".png"
	}
}

func decodeDataURI(src string) ([]byte, string, error) {
	header, encoded, ok := strings.Cut(src, ",")
	if !ok || !strings.HasPrefix(header, "data:") {
		return nil, "", errors.New("invalid data URI")
	}
	mimeType := strings.TrimPrefix(header, "data:")
	if i := strings.Index(mimeType, ";"); i >= 0 {
		mimeType = mimeType[:i]
	}
	if mimeType == "" {
		mimeType = "application/octet-stream"
	}
	if strings.Contains(header, ";base64") {
		data, err := base64.StdEncoding.DecodeString(encoded)
		return data, mimeType, err
	}
	data, err := url.PathUnescape(encoded)
	if err != nil {
		return nil, mimeType, err
	}
	return []byte(data), mimeType, nil
}

func (c *GrokBotCDPClient) FetchMediaBytes(ctx context.Context, src, fallbackKind string) ([]byte, string, string, error) {
	src = strings.TrimSpace(src)
	if src == "" {
		return nil, "", "", errors.New("empty media source")
	}
	if strings.HasPrefix(src, "data:") {
		if len(src) > grokBotInlineDataURICap {
			return nil, "", "", fmt.Errorf("inline data URI exceeds 45MB bridge cap")
		}
		data, mimeType, err := decodeDataURI(src)
		if err != nil {
			return nil, "", "", err
		}
		ext := extensionForMime(mimeType, fallbackKind)
		return data, "grokbot-media" + ext, mimeType, nil
	}
	res, err := c.RPC.Call(ctx, "Page.getFrameTree", map[string]any{})
	if err != nil {
		return nil, "", "", err
	}
	var tree struct {
		FrameTree struct {
			Frame struct {
				ID string `json:"id"`
			} `json:"frame"`
		} `json:"frameTree"`
	}
	if err := json.Unmarshal(res, &tree); err != nil {
		return nil, "", "", err
	}
	if tree.FrameTree.Frame.ID == "" {
		return nil, "", "", errors.New("Page.getFrameTree returned no frame id")
	}
	res, err = c.RPC.Call(ctx, "Network.loadNetworkResource", map[string]any{
		"frameId": tree.FrameTree.Frame.ID,
		"url":     src,
		"options": map[string]any{"disableCache": false, "includeCredentials": true},
	})
	if err != nil {
		return nil, "", "", err
	}
	var load struct {
		Resource struct {
			Success bool              `json:"success"`
			Stream  string            `json:"stream"`
			Headers map[string]string `json:"headers"`
		} `json:"resource"`
	}
	if err := json.Unmarshal(res, &load); err != nil {
		return nil, "", "", err
	}
	if !load.Resource.Success || load.Resource.Stream == "" {
		raw, _ := json.Marshal(load.Resource)
		return nil, "", "", fmt.Errorf("CDP loadNetworkResource failed for %.80s: %s", src, raw)
	}
	stream := load.Resource.Stream
	defer func() { _, _ = c.RPC.Call(context.Background(), "IO.close", map[string]any{"handle": stream}) }()
	mimeType := ""
	for k, v := range load.Resource.Headers {
		if strings.EqualFold(k, "content-type") {
			mimeType = strings.TrimSpace(strings.Split(v, ";")[0])
			break
		}
	}
	chunks := [][]byte{}
	total := 0
	for {
		res, err = c.RPC.Call(ctx, "IO.read", map[string]any{"handle": stream, "size": grokBotMediaIOReadChunk})
		if err != nil {
			return nil, "", "", err
		}
		var part struct {
			Data          string `json:"data"`
			Base64Encoded bool   `json:"base64Encoded"`
			EOF           bool   `json:"eof"`
		}
		if err := json.Unmarshal(res, &part); err != nil {
			return nil, "", "", err
		}
		if part.Data != "" {
			var chunk []byte
			if part.Base64Encoded {
				chunk, err = base64.StdEncoding.DecodeString(part.Data)
				if err != nil {
					return nil, "", "", err
				}
			} else {
				chunk = []byte(part.Data)
			}
			total += len(chunk)
			if total > grokBotOutboundMediaCap {
				return nil, "", "", fmt.Errorf("media exceeds 95MB bridge cap (%d bytes)", total)
			}
			chunks = append(chunks, chunk)
		}
		if part.EOF {
			break
		}
	}
	var data []byte
	for _, chunk := range chunks {
		data = append(data, chunk...)
	}
	base := ""
	if parsed, parseErr := url.Parse(src); parseErr == nil && parsed != nil {
		base = path.Base(strings.TrimSuffix(parsed.Path, "/"))
		if base == "." || base == "/" {
			base = ""
		}
	}
	if mimeType == "" {
		mimeType = mime.TypeByExtension(path.Ext(base))
	}
	if mimeType == "" {
		switch fallbackKind {
		case "video":
			mimeType = "video/mp4"
		case "audio":
			mimeType = "audio/mpeg"
		default:
			mimeType = "image/png"
		}
	}
	if base == "" || !strings.Contains(base, ".") {
		sum := sha1.Sum([]byte(src))
		base = "grokbot-" + hex.EncodeToString(sum[:])[:10] + extensionForMime(mimeType, fallbackKind)
	}
	return data, base, mimeType, nil
}
