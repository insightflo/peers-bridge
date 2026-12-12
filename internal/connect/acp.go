// Package connect implements peers-bridge adapters, including the standard ACP
// (Agent Client Protocol) line-delimited JSON-RPC 2.0 stdio transport and agent.
//
// Reference attribution: ACP stdio protocol handling and session lifecycle
// design are inspired by get-bb/bb (packages/provider-bridge-acp), MIT License,
// Copyright (c) 2026 Michael Yong.
package connect

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
	"github.com/insightflo/peers-bridge/internal/version"
)

const (
	// DefaultACPTimeout is the default per-turn timeout for ACP prompt execution.
	DefaultACPTimeout = 5 * time.Minute

	acpProtocolVersion      = 1
	acpMethodNotFoundCode   = -32601
	acpMaxStderrLineBytes   = 512
	acpMaxStrayLineBytes    = 256
	acpMaxReplyRunes        = 12000
	acpShutdownGracePeriod  = 300 * time.Millisecond
	acpDefaultStateAgentKey = "acp"
)

var (
	errACPClientClosed  = errors.New("acp client closed")
	errACPProcessExited = errors.New("acp subprocess exited")
)

type acpCancelSentCtxKey struct{}

// ACPClientConfig configures an ACPClient subprocess and protocol behavior.
type ACPClientConfig struct {
	Command     string
	Args        []string
	Cwd         string
	Env         []string
	AutoApprove bool
	State       *StateStore
	StateKey    string
	Logger      func(string)
}

type acpRPCError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Data    any    `json:"data,omitempty"`
}

func (e *acpRPCError) Error() string {
	if e == nil {
		return ""
	}
	return fmt.Sprintf("acp rpc error %d: %s", e.Code, e.Message)
}

type acpRPCResponse struct {
	Result json.RawMessage
	Err    error
}

type acpIncomingMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *acpRPCError    `json:"error,omitempty"`
}

type acpTurnSink struct {
	mu         sync.Mutex
	text       strings.Builder
	onProgress func(stage, detail string)
}

func (s *acpTurnSink) appendText(chunk string) {
	if chunk == "" {
		return
	}
	s.mu.Lock()
	s.text.WriteString(chunk)
	s.mu.Unlock()
}

func (s *acpTurnSink) Text() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.text.String()
}

type acpProcess struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	stdout io.ReadCloser
	stderr io.ReadCloser
	pid    int

	writeMu     sync.Mutex
	stdinClosed bool

	pendingMu sync.Mutex
	pending   map[int64]chan acpRPCResponse
	failErr   error

	exited    atomic.Bool
	closeOnce sync.Once
	ioWG      sync.WaitGroup
	done      chan struct{}
}

func (p *acpProcess) isDead() bool {
	if p == nil {
		return true
	}
	if p.exited.Load() {
		return true
	}
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

func (p *acpProcess) registerPending(id int64) (chan acpRPCResponse, error) {
	p.pendingMu.Lock()
	defer p.pendingMu.Unlock()
	if p.failErr != nil {
		return nil, p.failErr
	}
	if p.pending == nil {
		p.pending = make(map[int64]chan acpRPCResponse)
	}
	ch := make(chan acpRPCResponse, 1)
	p.pending[id] = ch
	return ch, nil
}

func (p *acpProcess) removePending(id int64) {
	p.pendingMu.Lock()
	delete(p.pending, id)
	p.pendingMu.Unlock()
}

func (p *acpProcess) popPending(id int64) (chan acpRPCResponse, bool) {
	p.pendingMu.Lock()
	ch, ok := p.pending[id]
	if ok {
		delete(p.pending, id)
	}
	p.pendingMu.Unlock()
	return ch, ok
}

func (p *acpProcess) failAllPending(err error) {
	if err == nil {
		err = errACPProcessExited
	}
	p.exited.Store(true)
	p.pendingMu.Lock()
	if p.failErr == nil {
		p.failErr = err
	}
	pending := p.pending
	p.pending = nil
	finalErr := p.failErr
	p.pendingMu.Unlock()

	for _, ch := range pending {
		select {
		case ch <- acpRPCResponse{Err: finalErr}:
		default:
		}
	}
}

func (p *acpProcess) writeJSON(v any) error {
	payload, err := json.Marshal(v)
	if err != nil {
		return err
	}
	payload = append(payload, '\n')

	p.writeMu.Lock()
	defer p.writeMu.Unlock()
	if p.stdinClosed || p.stdin == nil {
		return errACPProcessExited
	}
	_, err = p.stdin.Write(payload)
	if err != nil {
		return fmt.Errorf("%w: %v", errACPProcessExited, err)
	}
	return nil
}

func (p *acpProcess) closeStdin() {
	p.writeMu.Lock()
	if !p.stdinClosed && p.stdin != nil {
		p.stdinClosed = true
		_ = p.stdin.Close()
	}
	p.writeMu.Unlock()
}

func (p *acpProcess) close(reason error) {
	if p == nil {
		return
	}
	p.closeOnce.Do(func() {
		p.failAllPending(reason)
		p.closeStdin()

		select {
		case <-p.done:
			return
		case <-time.After(acpShutdownGracePeriod):
		}

		if p.pid > 0 {
			_ = proc.TerminateGroup(p.pid)
		}
		select {
		case <-p.done:
			return
		case <-time.After(acpShutdownGracePeriod):
		}

		if p.pid > 0 {
			_ = proc.KillGroup(p.pid)
		}
		if p.cmd != nil && p.cmd.Process != nil {
			_ = p.cmd.Process.Kill()
		}
		<-p.done
	})
}

// ACPClient manages a line-delimited JSON-RPC 2.0 stdio connection to an ACP
// subprocess, handling lazy spawn, crash respawn, per-room session caching,
// streaming updates, permission replies, and turn cancellation.
type ACPClient struct {
	cfg ACPClientConfig

	procMu sync.Mutex
	proc   *acpProcess
	closed bool

	nextID atomic.Int64

	sessionsMu sync.RWMutex
	sessions   map[string]string
	roomLocks  sync.Map // roomKey -> chan struct{} (cap 1)

	sinksMu sync.RWMutex
	sinks   map[string]*acpTurnSink
}

// NewACPClient creates a new ACPClient. The underlying subprocess is spawned
// lazily on first Initialize, EnsureSession, or Prompt call.
func NewACPClient(cfg ACPClientConfig) *ACPClient {
	return &ACPClient{
		cfg:      cfg,
		sessions: make(map[string]string),
		sinks:    make(map[string]*acpTurnSink),
	}
}

func (c *ACPClient) log(msg string) {
	if c != nil && c.cfg.Logger != nil && msg != "" {
		c.cfg.Logger(msg)
	}
}

func (c *ACPClient) stateKey() string {
	if k := strings.TrimSpace(c.cfg.StateKey); k != "" {
		return k
	}
	return acpDefaultStateAgentKey
}

func (c *ACPClient) effectiveCwd() string {
	if cwd := strings.TrimSpace(c.cfg.Cwd); cwd != "" {
		return cwd
	}
	if wd, err := os.Getwd(); err == nil {
		return wd
	}
	return "."
}

// ProcessPID returns the PID of the currently running ACP subprocess, or 0 if
// no subprocess is alive.
func (c *ACPClient) ProcessPID() int {
	c.procMu.Lock()
	defer c.procMu.Unlock()
	if c.proc == nil || c.proc.isDead() {
		return 0
	}
	return c.proc.pid
}

func (c *ACPClient) spawnProcess() (*acpProcess, error) {
	cmdPath := strings.TrimSpace(c.cfg.Command)
	if cmdPath == "" {
		return nil, errors.New("acp command is required")
	}
	cmd := exec.Command(cmdPath, c.cfg.Args...)
	if cwd := strings.TrimSpace(c.cfg.Cwd); cwd != "" {
		cmd.Dir = cwd
	}
	if len(c.cfg.Env) > 0 {
		cmd.Env = append(os.Environ(), c.cfg.Env...)
	}
	proc.PrepareCommand(cmd)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("acp stdin pipe: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return nil, fmt.Errorf("acp stdout pipe: %w", err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		return nil, fmt.Errorf("acp stderr pipe: %w", err)
	}

	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		_ = stderr.Close()
		return nil, fmt.Errorf("acp start %q: %w", cmdPath, err)
	}

	p := &acpProcess{
		cmd:     cmd,
		stdin:   stdin,
		stdout:  stdout,
		stderr:  stderr,
		pid:     cmd.Process.Pid,
		pending: make(map[int64]chan acpRPCResponse),
		done:    make(chan struct{}),
	}

	p.ioWG.Add(2)
	go c.readStdout(p)
	go c.readStderr(p)
	go func() {
		p.ioWG.Wait()
		_ = p.cmd.Wait()
		close(p.done)
	}()

	return p, nil
}

func (c *ACPClient) onProcessExit(dead *acpProcess) {
	c.procMu.Lock()
	if c.proc == dead {
		c.proc = nil
		c.sessionsMu.Lock()
		c.sessions = make(map[string]string)
		c.sessionsMu.Unlock()
	}
	c.procMu.Unlock()
}

func (c *ACPClient) readStdout(p *acpProcess) {
	defer p.ioWG.Done()
	reader := bufio.NewReaderSize(p.stdout, 64*1024)
	var readErr error
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			c.handleStdoutLine(p, line)
		}
		if err != nil {
			if !errors.Is(err, io.EOF) {
				readErr = err
			}
			break
		}
	}
	exitErr := errACPProcessExited
	if readErr != nil {
		exitErr = fmt.Errorf("%w: %v", errACPProcessExited, readErr)
	}
	p.failAllPending(exitErr)
	c.onProcessExit(p)
}

func (c *ACPClient) readStderr(p *acpProcess) {
	defer p.ioWG.Done()
	reader := bufio.NewReaderSize(p.stderr, 16*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			trimmed := strings.TrimSpace(string(line))
			if trimmed != "" {
				if len(trimmed) > acpMaxStderrLineBytes {
					trimmed = trimmed[:acpMaxStderrLineBytes] + "..."
				}
				c.log("[acp stderr] " + trimmed)
			}
		}
		if err != nil {
			return
		}
	}
}

func hasRPCID(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	return len(trimmed) > 0 && !bytes.Equal(trimmed, []byte("null"))
}

func parseRPCIntID(raw json.RawMessage) (int64, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return 0, false
	}
	var n int64
	if err := json.Unmarshal(trimmed, &n); err == nil {
		return n, true
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err == nil {
		if parsed, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64); err == nil {
			return parsed, true
		}
	}
	return 0, false
}

func (c *ACPClient) handleStdoutLine(p *acpProcess, raw []byte) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return
	}
	if trimmed[0] != '{' {
		preview := string(trimmed)
		if len(preview) > acpMaxStrayLineBytes {
			preview = preview[:acpMaxStrayLineBytes] + "..."
		}
		c.log("[acp stdout non-json] " + preview)
		return
	}

	var msg acpIncomingMessage
	if err := json.Unmarshal(trimmed, &msg); err != nil {
		preview := string(trimmed)
		if len(preview) > acpMaxStrayLineBytes {
			preview = preview[:acpMaxStrayLineBytes] + "..."
		}
		c.log(fmt.Sprintf("[acp stdout invalid json] %v: %s", err, preview))
		return
	}

	hasID := hasRPCID(msg.ID)
	switch {
	case msg.Method != "" && hasID:
		c.handleServerRequest(p, msg)
	case msg.Method != "":
		c.handleServerNotification(msg)
	case hasID:
		id, ok := parseRPCIntID(msg.ID)
		if !ok {
			return
		}
		ch, found := p.popPending(id)
		if !found {
			return
		}
		resp := acpRPCResponse{Result: msg.Result}
		if msg.Error != nil {
			resp.Err = msg.Error
		}
		select {
		case ch <- resp:
		default:
		}
	}
}

type acpPermissionOption struct {
	OptionID string `json:"optionId"`
	ID       string `json:"id"`
	Name     string `json:"name"`
	Kind     string `json:"kind"`
}

func (o acpPermissionOption) effectiveID() string {
	if s := strings.TrimSpace(o.OptionID); s != "" {
		return s
	}
	return strings.TrimSpace(o.ID)
}

type acpPermissionParams struct {
	SessionID string                `json:"sessionId"`
	Options   []acpPermissionOption `json:"options"`
}

func selectACPPermissionOutcome(options []acpPermissionOption, autoApprove bool) map[string]any {
	if autoApprove {
		for _, wantKind := range []string{"allow_once", "allow_always"} {
			for _, opt := range options {
				if strings.EqualFold(strings.TrimSpace(opt.Kind), wantKind) || strings.EqualFold(opt.effectiveID(), wantKind) {
					if id := opt.effectiveID(); id != "" {
						return map[string]any{"outcome": "selected", "optionId": id}
					}
				}
			}
		}
		for _, opt := range options {
			haystack := strings.ToLower(opt.Kind + " " + opt.effectiveID() + " " + opt.Name)
			if strings.Contains(haystack, "allow") || strings.Contains(haystack, "approve") {
				if id := opt.effectiveID(); id != "" {
					return map[string]any{"outcome": "selected", "optionId": id}
				}
			}
		}
		for _, opt := range options {
			if id := opt.effectiveID(); id != "" {
				return map[string]any{"outcome": "selected", "optionId": id}
			}
		}
		return map[string]any{"outcome": "selected", "optionId": "allow_once"}
	}

	for _, wantKind := range []string{"reject_once", "reject_always"} {
		for _, opt := range options {
			if strings.EqualFold(strings.TrimSpace(opt.Kind), wantKind) || strings.EqualFold(opt.effectiveID(), wantKind) {
				if id := opt.effectiveID(); id != "" {
					return map[string]any{"outcome": "selected", "optionId": id}
				}
			}
		}
	}
	for _, opt := range options {
		haystack := strings.ToLower(opt.Kind + " " + opt.effectiveID() + " " + opt.Name)
		if strings.Contains(haystack, "reject") || strings.Contains(haystack, "deny") || strings.Contains(haystack, "cancel") {
			if id := opt.effectiveID(); id != "" {
				return map[string]any{"outcome": "selected", "optionId": id}
			}
		}
	}
	return map[string]any{"outcome": "cancelled"}
}

func (c *ACPClient) handleServerRequest(p *acpProcess, msg acpIncomingMessage) {
	if msg.Method == "session/request_permission" {
		var params acpPermissionParams
		if len(msg.Params) > 0 {
			_ = json.Unmarshal(msg.Params, &params)
		}
		outcome := selectACPPermissionOutcome(params.Options, c.cfg.AutoApprove)
		reply := map[string]any{
			"jsonrpc": "2.0",
			"id":      msg.ID,
			"result": map[string]any{
				"outcome": outcome,
			},
		}
		if err := p.writeJSON(reply); err != nil {
			c.log(fmt.Sprintf("[acp] failed to reply to session/request_permission: %v", err))
		}
		return
	}

	errReply := map[string]any{
		"jsonrpc": "2.0",
		"id":      msg.ID,
		"error": map[string]any{
			"code":    acpMethodNotFoundCode,
			"message": "Method not found: " + msg.Method,
		},
	}
	if err := p.writeJSON(errReply); err != nil {
		c.log(fmt.Sprintf("[acp] failed to send -32601 for %s: %v", msg.Method, err))
	}
}

func (c *ACPClient) handleServerNotification(msg acpIncomingMessage) {
	if msg.Method != "session/update" || len(msg.Params) == 0 {
		return
	}
	var params map[string]any
	if err := json.Unmarshal(msg.Params, &params); err != nil || params == nil {
		return
	}
	sessionID := extractStringField(params, "sessionId", "session_id")
	updateObj := params
	if nested, ok := params["update"].(map[string]any); ok && nested != nil {
		updateObj = nested
		if sessionID == "" {
			sessionID = extractStringField(nested, "sessionId", "session_id")
		}
	}

	sink := c.lookupSink(sessionID)
	if sink == nil {
		return
	}

	kind := extractStringField(updateObj, "sessionUpdate", "session_update", "type", "kind")
	switch kind {
	case "agent_message_chunk":
		chunk := extractACPTextFromUpdate(updateObj)
		sink.appendText(chunk)
	case "tool_call":
		if sink.onProgress != nil {
			detail := formatACPToolProgress(updateObj, "tool_call")
			sink.onProgress("tool_call", detail)
		}
	case "tool_call_update":
		if sink.onProgress != nil {
			detail := formatACPToolProgress(updateObj, "tool_call_update")
			sink.onProgress("tool_call_update", detail)
		}
	case "agent_thought_chunk":
		if sink.onProgress != nil {
			detail := strings.TrimSpace(extractACPTextFromUpdate(updateObj))
			if detail == "" {
				detail = "Thinking..."
			} else {
				detail = truncate(detail, 80)
			}
			sink.onProgress("agent_thought_chunk", detail)
		}
	}
}

func (c *ACPClient) lookupSink(sessionID string) *acpTurnSink {
	c.sinksMu.RLock()
	defer c.sinksMu.RUnlock()
	if sessionID != "" {
		return c.sinks[sessionID]
	}
	if len(c.sinks) == 1 {
		for _, s := range c.sinks {
			return s
		}
	}
	return nil
}

func (c *ACPClient) setSink(sessionID string, sink *acpTurnSink) {
	c.sinksMu.Lock()
	if c.sinks == nil {
		c.sinks = make(map[string]*acpTurnSink)
	}
	c.sinks[sessionID] = sink
	c.sinksMu.Unlock()
}

func (c *ACPClient) removeSink(sessionID string, sink *acpTurnSink) {
	c.sinksMu.Lock()
	if c.sinks[sessionID] == sink {
		delete(c.sinks, sessionID)
	}
	c.sinksMu.Unlock()
}

func extractStringField(m map[string]any, keys ...string) string {
	if m == nil {
		return ""
	}
	for _, k := range keys {
		if v, ok := m[k].(string); ok && strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

func extractACPTextFromValue(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case map[string]any:
		if t, ok := x["text"].(string); ok {
			return t
		}
		if d, ok := x["delta"].(string); ok {
			return d
		}
		if nested, ok := x["content"]; ok {
			return extractACPTextFromValue(nested)
		}
		if msg, ok := x["message"]; ok {
			return extractACPTextFromValue(msg)
		}
		if out, ok := x["output"].(string); ok {
			return out
		}
	case []any:
		var b strings.Builder
		for _, item := range x {
			b.WriteString(extractACPTextFromValue(item))
		}
		return b.String()
	}
	return ""
}

func extractACPTextFromUpdate(updateObj map[string]any) string {
	if content, ok := updateObj["content"]; ok {
		if text := extractACPTextFromValue(content); text != "" {
			return text
		}
	}
	if text, ok := updateObj["text"].(string); ok && text != "" {
		return text
	}
	if delta, ok := updateObj["delta"].(string); ok && delta != "" {
		return delta
	}
	return ""
}

func extractACPTextFromResult(raw json.RawMessage) string {
	if len(bytes.TrimSpace(raw)) == 0 {
		return ""
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil || m == nil {
		return ""
	}
	for _, key := range []string{"text", "output", "content", "message"} {
		if val, ok := m[key]; ok {
			if s := extractACPTextFromValue(val); strings.TrimSpace(s) != "" {
				return s
			}
		}
	}
	return ""
}

func formatACPToolProgress(updateObj map[string]any, fallback string) string {
	title := strings.TrimSpace(extractStringField(updateObj, "title", "name", "toolName", "tool_name", "toolCallId"))
	status := strings.TrimSpace(extractStringField(updateObj, "status"))
	switch {
	case title != "" && status != "":
		return truncate(fmt.Sprintf("%s (%s)", title, status), 100)
	case title != "":
		return truncate(title, 100)
	case status != "":
		return truncate(fmt.Sprintf("%s (%s)", fallback, status), 100)
	default:
		return fallback
	}
}

func (c *ACPClient) callOnProcess(ctx context.Context, p *acpProcess, method string, params any) (json.RawMessage, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	id := c.nextID.Add(1)
	ch, err := p.registerPending(id)
	if err != nil {
		return nil, err
	}
	defer p.removePending(id)

	req := map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	}
	if err := p.writeJSON(req); err != nil {
		return nil, err
	}

	select {
	case resp := <-ch:
		if resp.Err != nil {
			return nil, resp.Err
		}
		return resp.Result, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (c *ACPClient) sendNotification(p *acpProcess, method string, params any) error {
	if p == nil || p.isDead() {
		return errACPProcessExited
	}
	note := map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	}
	return p.writeJSON(note)
}

func (c *ACPClient) ensureInitialized(ctx context.Context) (*acpProcess, error) {
	if ctx == nil {
		ctx = context.Background()
	}

	c.procMu.Lock()
	if c.closed {
		c.procMu.Unlock()
		return nil, errACPClientClosed
	}
	if c.proc != nil && !c.proc.isDead() {
		p := c.proc
		c.procMu.Unlock()
		return p, nil
	}
	if c.proc != nil {
		c.proc = nil
		c.sessionsMu.Lock()
		c.sessions = make(map[string]string)
		c.sessionsMu.Unlock()
	}

	p, err := c.spawnProcess()
	if err != nil {
		c.procMu.Unlock()
		return nil, err
	}

	initParams := map[string]any{
		"protocolVersion": acpProtocolVersion,
		"clientInfo": map[string]any{
			"name":    "peers-bridge",
			"version": version.Version,
		},
		"clientCapabilities": map[string]any{},
	}
	if _, err := c.callOnProcess(ctx, p, "initialize", initParams); err != nil {
		c.procMu.Unlock()
		p.close(err)
		return nil, fmt.Errorf("acp initialize: %w", err)
	}

	if c.closed {
		c.procMu.Unlock()
		p.close(errACPClientClosed)
		return nil, errACPClientClosed
	}
	c.proc = p
	c.procMu.Unlock()
	return p, nil
}

// Initialize ensures the ACP subprocess is running and initialized.
func (c *ACPClient) Initialize(ctx context.Context) error {
	_, err := c.ensureInitialized(ctx)
	return err
}

func normalizeACPRoomKey(roomKey string) string {
	roomKey = strings.TrimSpace(roomKey)
	if roomKey == "" {
		return "default"
	}
	return roomKey
}

func (c *ACPClient) acquireRoomLock(ctx context.Context, room string) (func(), error) {
	if ctx == nil {
		ctx = context.Background()
	}
	chVal, _ := c.roomLocks.LoadOrStore(room, make(chan struct{}, 1))
	ch := chVal.(chan struct{})
	select {
	case ch <- struct{}{}:
		return func() { <-ch }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (c *ACPClient) ensureSessionLocked(ctx context.Context, room string) (*acpProcess, string, bool, error) {
	for attempt := 0; attempt < 2; attempt++ {
		p, err := c.ensureInitialized(ctx)
		if err != nil {
			return nil, "", false, err
		}

		c.sessionsMu.RLock()
		existing := c.sessions[room]
		c.sessionsMu.RUnlock()
		if existing != "" && !p.isDead() {
			return p, existing, true, nil
		}

		params := map[string]any{
			"cwd":        c.effectiveCwd(),
			"mcpServers": []any{},
		}
		raw, err := c.callOnProcess(ctx, p, "session/new", params)
		if err != nil {
			if attempt == 0 && errors.Is(err, errACPProcessExited) && ctx.Err() == nil {
				c.onProcessExit(p)
				continue
			}
			return nil, "", false, fmt.Errorf("acp session/new: %w", err)
		}

		var out map[string]any
		if err := json.Unmarshal(raw, &out); err != nil {
			return nil, "", false, fmt.Errorf("acp session/new invalid result: %w", err)
		}
		sessionID := strings.TrimSpace(extractStringField(out, "sessionId", "session_id", "id"))
		if sessionID == "" {
			return nil, "", false, errors.New("acp session/new returned empty sessionId")
		}

		c.procMu.Lock()
		sameProc := c.proc == p
		if sameProc {
			c.sessionsMu.Lock()
			if c.sessions == nil {
				c.sessions = make(map[string]string)
			}
			c.sessions[room] = sessionID
			c.sessionsMu.Unlock()
		}
		c.procMu.Unlock()

		if sameProc && c.cfg.State != nil {
			c.cfg.State.SetSession(c.stateKey(), room, map[string]string{"session_id": sessionID})
		}
		return p, sessionID, false, nil
	}
	return nil, "", false, errACPProcessExited
}

// EnsureSession returns the cached ACP session ID for roomKey, creating a new
// session via session/new when none exists for the live subprocess. Distinct
// rooms do not block each other, while calls for the same room serialize.
func (c *ACPClient) EnsureSession(ctx context.Context, roomKey string) (string, error) {
	room := normalizeACPRoomKey(roomKey)
	unlock, err := c.acquireRoomLock(ctx, room)
	if err != nil {
		return "", err
	}
	defer unlock()

	_, sessionID, _, err := c.ensureSessionLocked(ctx, room)
	return sessionID, err
}

// ResetSession removes the cached and persisted session mapping for roomKey.
func (c *ACPClient) ResetSession(roomKey string) {
	room := normalizeACPRoomKey(roomKey)
	c.sessionsMu.Lock()
	delete(c.sessions, room)
	c.sessionsMu.Unlock()
	if c.cfg.State != nil {
		c.cfg.State.ResetSession(c.stateKey(), room)
	}
}

// Prompt executes a session/prompt turn for sessionID, collecting streamed
// agent_message_chunk notifications (with result text fallback) and invoking
// onProgress for tool/thought updates. If ctx is cancelled mid-turn, a
// session/cancel notification is sent to the ACP subprocess.
func (c *ACPClient) Prompt(ctx context.Context, sessionID, text string, onProgress func(stage, detail string)) (string, error) {
	p, err := c.ensureInitialized(ctx)
	if err != nil {
		return "", err
	}
	reply, _, err := c.promptOnProcess(ctx, p, sessionID, text, onProgress)
	return reply, err
}

func (c *ACPClient) promptOnProcess(ctx context.Context, p *acpProcess, sessionID, text string, onProgress func(stage, detail string)) (string, bool, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	sessionID = strings.TrimSpace(sessionID)
	if sessionID == "" {
		return "", false, errors.New("acp sessionID is required")
	}

	sink := &acpTurnSink{onProgress: onProgress}
	c.setSink(sessionID, sink)
	defer c.removeSink(sessionID, sink)

	params := map[string]any{
		"sessionId": sessionID,
		"prompt": []map[string]any{
			{
				"type": "text",
				"text": text,
			},
		},
	}

	id := c.nextID.Add(1)
	ch, err := p.registerPending(id)
	if err != nil {
		return "", false, err
	}
	defer p.removePending(id)

	req := map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  "session/prompt",
		"params":  params,
	}
	if err := p.writeJSON(req); err != nil {
		return "", sink.Text() != "", err
	}

	select {
	case resp := <-ch:
		if resp.Err != nil {
			return "", sink.Text() != "", resp.Err
		}
		collected := sink.Text()
		received := collected != ""
		if strings.TrimSpace(collected) == "" {
			collected = extractACPTextFromResult(resp.Result)
		}
		return collected, received, nil
	case <-ctx.Done():
		shouldSend := true
		if flag, ok := ctx.Value(acpCancelSentCtxKey{}).(*atomic.Bool); ok && flag != nil {
			shouldSend = flag.CompareAndSwap(false, true)
		}
		if shouldSend {
			_ = c.sendNotification(p, "session/cancel", map[string]any{"sessionId": sessionID})
		}
		return "", sink.Text() != "", ctx.Err()
	}
}

// RunRoomPrompt serializes turns within the same roomKey while allowing
// distinct rooms to execute concurrently.
func (c *ACPClient) RunRoomPrompt(ctx context.Context, roomKey, text string, onSession func(sessionID string), onProgress func(stage, detail string)) (string, error) {
	room := normalizeACPRoomKey(roomKey)
	unlock, err := c.acquireRoomLock(ctx, room)
	if err != nil {
		return "", err
	}
	defer unlock()

	for attempt := 0; attempt < 2; attempt++ {
		p, sessionID, reused, err := c.ensureSessionLocked(ctx, room)
		if err != nil {
			return "", err
		}
		if onSession != nil {
			onSession(sessionID)
		}
		reply, receivedText, err := c.promptOnProcess(ctx, p, sessionID, text, onProgress)
		if err != nil && attempt == 0 && reused && !receivedText && errors.Is(err, errACPProcessExited) && ctx.Err() == nil {
			c.onProcessExit(p)
			continue
		}
		return reply, err
	}
	return "", errACPProcessExited
}

// Cancel sends a session/cancel JSON-RPC notification for sessionID on the
// currently running subprocess without spawning a new process.
func (c *ACPClient) Cancel(sessionID string) error {
	sessionID = strings.TrimSpace(sessionID)
	if sessionID == "" {
		return nil
	}
	c.procMu.Lock()
	p := c.proc
	c.procMu.Unlock()
	if p == nil || p.isDead() {
		return nil
	}
	return c.sendNotification(p, "session/cancel", map[string]any{"sessionId": sessionID})
}

// Close terminates the ACP subprocess and waits for all background goroutines
// to exit cleanly.
func (c *ACPClient) Close() error {
	c.procMu.Lock()
	c.closed = true
	p := c.proc
	c.proc = nil
	c.procMu.Unlock()

	c.sessionsMu.Lock()
	c.sessions = make(map[string]string)
	c.sessionsMu.Unlock()

	if p != nil {
		p.close(errACPClientClosed)
	}
	return nil
}

type acpActiveTurn struct {
	roomKey    string
	sessionID  string
	cancel     context.CancelFunc
	cancelSent *atomic.Bool
}

// ACPAgent implements connect.Handler for any ACP-compatible stdio agent CLI.
type ACPAgent struct {
	Hub         *hub.Client
	Command     string
	Args        []string
	Cwd         string
	Env         []string
	Alias       string
	AutoApprove bool
	Timeout     time.Duration
	State       *StateStore
	Activity    *ActivityStreamer
	Logger      func(string)

	clientMu sync.Mutex
	client   *ACPClient

	activeMu    sync.Mutex
	activeTurns map[uint64]*acpActiveTurn
	nextTurnID  uint64
}

var _ Handler = (*ACPAgent)(nil)

func (a *ACPAgent) ensureClient() *ACPClient {
	a.clientMu.Lock()
	defer a.clientMu.Unlock()
	if a.client == nil {
		a.client = NewACPClient(ACPClientConfig{
			Command:     a.Command,
			Args:        append([]string(nil), a.Args...),
			Cwd:         a.Cwd,
			Env:         append([]string(nil), a.Env...),
			AutoApprove: a.AutoApprove,
			State:       a.State,
			StateKey:    slug(first(a.Alias, filepath.Base(strings.TrimSpace(a.Command))), acpDefaultStateAgentKey),
			Logger:      a.Logger,
		})
	}
	return a.client
}

// Client returns the underlying ACPClient, creating it lazily if needed.
func (a *ACPAgent) Client() *ACPClient {
	return a.ensureClient()
}

func (a *ACPAgent) registerActiveTurn(room string, cancel context.CancelFunc, cancelSent *atomic.Bool) uint64 {
	a.activeMu.Lock()
	defer a.activeMu.Unlock()
	if a.activeTurns == nil {
		a.activeTurns = make(map[uint64]*acpActiveTurn)
	}
	a.nextTurnID++
	id := a.nextTurnID
	a.activeTurns[id] = &acpActiveTurn{
		roomKey:    room,
		cancel:     cancel,
		cancelSent: cancelSent,
	}
	return id
}

func (a *ACPAgent) setActiveTurnSession(turnID uint64, sessionID string) {
	a.activeMu.Lock()
	if t := a.activeTurns[turnID]; t != nil {
		t.sessionID = sessionID
	}
	a.activeMu.Unlock()
}

func (a *ACPAgent) unregisterActiveTurn(turnID uint64) {
	a.activeMu.Lock()
	delete(a.activeTurns, turnID)
	a.activeMu.Unlock()
}

// Interrupt cancels all active turn contexts and sends session/cancel
// notifications for active sessions in a race-free manner.
func (a *ACPAgent) Interrupt(reason string) {
	a.activeMu.Lock()
	cancels := make([]context.CancelFunc, 0, len(a.activeTurns))
	sessionIDs := make([]string, 0, len(a.activeTurns))
	seenSessions := make(map[string]struct{}, len(a.activeTurns))
	for _, t := range a.activeTurns {
		if t.cancel != nil {
			cancels = append(cancels, t.cancel)
		}
		if t.sessionID != "" && (t.cancelSent == nil || t.cancelSent.CompareAndSwap(false, true)) {
			if _, ok := seenSessions[t.sessionID]; !ok {
				seenSessions[t.sessionID] = struct{}{}
				sessionIDs = append(sessionIDs, t.sessionID)
			}
		}
	}
	a.activeMu.Unlock()

	a.clientMu.Lock()
	client := a.client
	a.clientMu.Unlock()

	if client != nil {
		for _, sid := range sessionIDs {
			_ = client.Cancel(sid)
		}
	}
	for _, cancel := range cancels {
		cancel()
	}
}

// Close shuts down the underlying ACPClient subprocess.
func (a *ACPAgent) Close() error {
	a.clientMu.Lock()
	client := a.client
	a.client = nil
	a.clientMu.Unlock()

	if client != nil {
		return client.Close()
	}
	return nil
}

func formatACPPrompt(m hub.Message, localFiles []string, downloadErr string) string {
	parts := make([]string, 0, 4)
	if strings.TrimSpace(m.ReplyToText) != "" {
		parts = append(parts, "[replying to] "+truncate(m.ReplyToText, 800))
	}
	if strings.TrimSpace(m.Text) != "" {
		parts = append(parts, m.Text)
	}
	if len(localFiles) > 0 {
		lines := make([]string, 0, len(localFiles)+1)
		lines = append(lines, "Downloaded attachments:")
		for _, p := range localFiles {
			lines = append(lines, "- "+filepath.Base(p)+": "+p)
		}
		parts = append(parts, strings.Join(lines, "\n"))
	}
	if strings.TrimSpace(downloadErr) != "" {
		parts = append(parts, "[attachment download error] "+downloadErr)
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

// HandleMessages processes incoming peers-bridge messages through the ACP
// subprocess, preserving per-room sessions and reply routing.
func (a *ACPAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	if ctx == nil {
		ctx = context.Background()
	}
	var firstErr error
	for _, m := range msgs {
		if a.Hub == nil {
			return errors.New("ACP agent requires hub client")
		}
		room := roomKey(m)
		if hub.IsResetText(m.Text) {
			a.clientMu.Lock()
			client := a.client
			a.clientMu.Unlock()
			if client != nil {
				client.ResetSession(room)
			} else if a.State != nil {
				a.State.ResetSession(slug(first(a.Alias, filepath.Base(strings.TrimSpace(a.Command))), acpDefaultStateAgentKey), room)
			}
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "이 방의 ACP 세션을 초기화했습니다.", m.RoomID, m.ID, false, nil)
			continue
		}

		if err := a.processMessage(ctx, m, room); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func (a *ACPAgent) processMessage(ctx context.Context, m hub.Message, room string) error {
	// A turn auto-split into task:#N must answer in that room, not the source room.
	replyRoom := AsyncReplyRoom(ctx, m.RoomID)
	localFiles := append([]string(nil), m.LocalFiles...)
	downloadErr := ""
	if len(m.Attachments) > 0 && len(localFiles) == 0 {
		files, err := a.Hub.DownloadAttachments(ctx, m)
		localFiles = files
		if err != nil {
			downloadErr = err.Error()
		}
	}

	peerID := strings.TrimSpace(a.Hub.PeerID())
	var lease *ActivityLease
	if a.Activity != nil && peerID != "" {
		lease = a.Activity.Begin(ctx, peerID, "ACP 응답 생성 중")
		defer a.Activity.End(context.Background(), lease)
	} else {
		_, _ = a.Hub.SetActivity(ctx, "working", "ACP 응답 생성 중")
		defer a.Hub.SetActivity(context.Background(), "idle", "")
	}

	timeout := a.Timeout
	if timeout <= 0 {
		timeout = DefaultACPTimeout
	}
	cancelSent := &atomic.Bool{}
	turnBaseCtx := context.WithValue(ctx, acpCancelSentCtxKey{}, cancelSent)
	turnCtx, turnCancel := context.WithTimeout(turnBaseCtx, timeout)
	turnID := a.registerActiveTurn(room, turnCancel, cancelSent)
	defer func() {
		a.unregisterActiveTurn(turnID)
		turnCancel()
	}()

	prompt := formatACPPrompt(m, localFiles, downloadErr)
	client := a.ensureClient()

	reply, err := client.RunRoomPrompt(
		turnCtx,
		room,
		prompt,
		func(sessionID string) {
			a.setActiveTurnSession(turnID, sessionID)
		},
		func(stage, detail string) {
			detail = strings.TrimSpace(detail)
			if detail == "" {
				return
			}
			if a.Activity != nil && peerID != "" {
				a.Activity.Update(peerID, detail)
				// Update only mutates the in-memory phase; flush so the hub sees
				// tool progress promptly instead of waiting for the next ticker beat.
				_ = a.Activity.FlushHost(ctx)
				return
			}
			_, _ = a.Hub.SetActivity(ctx, "working", detail)
		},
	)
	if err != nil {
		if errors.Is(err, context.Canceled) && ctx.Err() == nil {
			replyCtx, cancelReply := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancelReply()
			_, _ = a.Hub.SendMessage(replyCtx, m.FromID, "중단했습니다.", replyRoom, m.ID, false, nil)
			return nil
		}
		replyCtx := ctx
		if replyCtx.Err() != nil {
			var cancelReply context.CancelFunc
			replyCtx, cancelReply = context.WithTimeout(context.Background(), 5*time.Second)
			defer cancelReply()
		}
		_, _ = a.Hub.SendMessage(replyCtx, m.FromID, "⚠️ [ACP] 처리 중 오류: "+truncate(err.Error(), 700), replyRoom, m.ID, false, nil)
		return err
	}

	text := strings.TrimSpace(reply)
	if text == "" {
		return nil
	}
	_, err = a.Hub.SendMessage(ctx, m.FromID, truncate(text, acpMaxReplyRunes), replyRoom, m.ID, false, nil)
	return err
}
