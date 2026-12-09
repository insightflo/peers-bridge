package connect

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

const (
	// DefaultHcCmdTimeout bounds individual `hc` CLI invocations so a hung
	// terminal daemon cannot deadlock the bridge context.
	DefaultHcCmdTimeout = 15 * time.Second

	// DefaultHerdrStatusSyncInterval is the default period for host `hc ls`
	// terminal status & summary synchronization.
	DefaultHerdrStatusSyncInterval = 30 * time.Second

	herdrRecentRepliesMax = 10
	herdrMaxFollowupTurns = 5
)

var herdrBackoffSchedule = []time.Duration{
	1 * time.Second,
	2 * time.Second,
	5 * time.Second,
	15 * time.Second,
}

// HcRunner invokes the `hc` (Herdr) CLI binary with per-call timeouts.
type HcRunner struct {
	HcBin      string
	CmdTimeout time.Duration
}

func NewHcRunner(bin string) HcRunner {
	b := strings.TrimSpace(bin)
	if b == "" {
		b = "hc"
	}
	return HcRunner{HcBin: b, CmdTimeout: DefaultHcCmdTimeout}
}

func (h HcRunner) bin() string {
	if b := strings.TrimSpace(h.HcBin); b != "" {
		return b
	}
	return "hc"
}

func (h HcRunner) cmdTimeout() time.Duration {
	if h.CmdTimeout > 0 {
		return h.CmdTimeout
	}
	return DefaultHcCmdTimeout
}

func (h HcRunner) runWithTimeout(ctx context.Context, timeout time.Duration, args ...string) (string, error) {
	runCtx := ctx
	var cancel context.CancelFunc
	if timeout > 0 {
		runCtx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	cmd := exec.CommandContext(runCtx, h.bin(), args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err != nil {
		if errors.Is(runCtx.Err(), context.DeadlineExceeded) && ctx.Err() == nil {
			sub := ""
			if len(args) > 0 {
				sub = args[0]
			}
			return "", fmt.Errorf("hc %s timed out after %s", sub, timeout)
		}
		detail := strings.TrimSpace(stderr.String())
		if detail == "" {
			detail = strings.TrimSpace(stdout.String())
		}
		if detail == "" {
			detail = err.Error()
		}
		return "", errors.New(detail)
	}
	return stdout.String(), nil
}

func (h HcRunner) run(ctx context.Context, args ...string) (string, error) {
	return h.runWithTimeout(ctx, h.cmdTimeout(), args...)
}

// HcTerminal describes a terminal returned by `hc ls --json`.
type HcTerminal struct {
	Address string
	Name    string
	Status  string
	State   string
	Cwd     string
	Agent   string
	Parent  string
}

// HcRunnerInterface is the minimal contract required by HerdrAgent and
// RunHerdrHost. Additional capabilities (List, Wait, Interrupt) are detected
// via optional interfaces (HcLister, HcWaiter, HcInterrupter) to remain 100%
// backward-compatible with existing test fakes.
type HcRunnerInterface interface {
	Find(context.Context, string) (HcTerminal, error)
	Read(context.Context, string, int) (string, error)
	Send(context.Context, string, string) error
}

// HcLister is an optional extension of HcRunnerInterface for listing all terminals.
type HcLister interface {
	List(context.Context) ([]HcTerminal, error)
}

// HcWaiter is an optional extension of HcRunnerInterface for `hc wait`.
type HcWaiter interface {
	Wait(context.Context, string, time.Duration) error
}

// HcInterrupter is an optional extension of HcRunnerInterface for `hc interrupt`.
type HcInterrupter interface {
	Interrupt(context.Context, string) error
}

func (h HcRunner) List(ctx context.Context) ([]HcTerminal, error) {
	out, err := h.run(ctx, "ls", "--json")
	if err != nil {
		return nil, err
	}
	var arr []map[string]any
	if json.Unmarshal([]byte(out), &arr) != nil {
		var obj map[string]any
		if json.Unmarshal([]byte(out), &obj) != nil {
			return nil, errors.New("invalid hc ls JSON")
		}
		arr, _ = obj["terminals"].([]map[string]any)
		if arr == nil {
			if raw, ok := obj["terminals"].([]any); ok {
				arr = []map[string]any{}
				for _, x := range raw {
					if m, ok := x.(map[string]any); ok {
						arr = append(arr, m)
					}
				}
			}
		}
	}
	out2 := make([]HcTerminal, 0, len(arr))
	for _, m := range arr {
		out2 = append(out2, HcTerminal{
			Address: strv(m, "address", "id"),
			Name:    strv(m, "name", "title"),
			Status:  strv(m, "status"),
			State:   strv(m, "state"),
			Cwd:     strv(m, "cwd"),
			Agent:   strv(m, "agent", "cli"),
			Parent:  strv(m, "parent"),
		})
	}
	return out2, nil
}

func findTerminalInSlice(list []HcTerminal, ref string) (HcTerminal, bool) {
	want := strings.TrimSpace(ref)
	if want == "" {
		return HcTerminal{}, false
	}
	for _, t := range list {
		if t.Address == want {
			return t, true
		}
	}
	for _, t := range list {
		if t.Name == want {
			return t, true
		}
	}
	for _, t := range list {
		if strings.EqualFold(t.Address, want) || strings.EqualFold(t.Name, want) {
			return t, true
		}
	}
	return HcTerminal{}, false
}

func (h HcRunner) Find(ctx context.Context, ref string) (HcTerminal, error) {
	list, err := h.List(ctx)
	if err != nil {
		return HcTerminal{}, err
	}
	if t, ok := findTerminalInSlice(list, ref); ok {
		return t, nil
	}
	return HcTerminal{}, errors.New("terminal not found")
}

func (h HcRunner) Read(ctx context.Context, terminal string, lines int) (string, error) {
	return h.run(ctx, "read", terminal, "--lines", itoa(lines))
}

func (h HcRunner) Send(ctx context.Context, terminal, prompt string) error {
	_, err := h.run(ctx, "send", terminal, prompt)
	return err
}

// Wait runs `hc wait <terminal> --timeout <sec>` with a bounded process timeout.
func (h HcRunner) Wait(ctx context.Context, terminal string, timeout time.Duration) error {
	secs := int(timeout.Seconds())
	if secs < 1 {
		secs = 1
	}
	cmdTimeout := time.Duration(secs)*time.Second + h.cmdTimeout()
	_, err := h.runWithTimeout(ctx, cmdTimeout, "wait", terminal, "--timeout", strconv.Itoa(secs))
	return err
}

// Interrupt interrupts a running terminal via `hc interrupt <term>`, falling
// back to `hc keys <term> esc` on failure.
func (h HcRunner) Interrupt(ctx context.Context, terminal string) error {
	to := h.cmdTimeout()
	if to > 10*time.Second {
		to = 10 * time.Second
	}
	_, err := h.runWithTimeout(ctx, to, "interrupt", terminal)
	if err == nil {
		return nil
	}
	_, err2 := h.runWithTimeout(ctx, to, "keys", terminal, "esc")
	if err2 == nil {
		return nil
	}
	return fmt.Errorf("interrupt failed (%v); esc fallback failed (%w)", err, err2)
}

func itoa(n int) string {
	if n <= 0 {
		n = 200
	}
	return strconv.Itoa(n)
}

var forceRe = regexp.MustCompile(`(?i)^\s*(?:!!\s*|(?:!강제|\[예약\])(?:\s*[:：]?\s*|\s+|$)|(?:!force|/force|/queue)(?:[\s:：]+|$))`)

// StripForcePrefix reports whether text starts with a force/queue override
// prefix (`!!`, `!강제`, `[예약]`, `!force`, `/force`, `/queue`) and returns
// the cleaned remainder.
func StripForcePrefix(text string) (bool, string) {
	loc := forceRe.FindStringIndex(text)
	if loc == nil {
		return false, text
	}
	return true, strings.TrimSpace(text[loc[1]:])
}

func IsLiveTerminal(t HcTerminal) bool { return strings.EqualFold(t.State, "live") }

func IsBusyTerminal(t HcTerminal) bool {
	s := strings.ToLower(t.Status)
	return s == "working" || s == "running" || s == "busy"
}

func isHerdrHumanMessage(m hub.Message) bool {
	if strings.EqualFold(strings.TrimSpace(m.FromRole), "human") {
		return true
	}
	kind := strings.ToLower(strings.TrimSpace(m.FromKind))
	if kind == "system" || kind == "human" {
		return true
	}
	fromID := strings.ToLower(strings.TrimSpace(m.FromID))
	return fromID == "dashboard" || fromID == "human"
}

func isHerdrBotPeerMessage(m hub.Message) bool {
	if isHerdrHumanMessage(m) {
		return false
	}
	if strings.HasPrefix(strings.TrimSpace(m.RoomID), "peer:") {
		return true
	}
	role := strings.ToLower(strings.TrimSpace(m.FromRole))
	return role != "" && role != "human"
}

func formatHerdrBusyReply(alias, terminal string) string {
	name := strings.TrimSpace(alias)
	if name == "" {
		name = strings.TrimSpace(terminal)
	}
	return fmt.Sprintf(
		"⏳ [%s] 현재 터미널(%s)에서 다른 작업 진행 중이라 바로 받기 어렵습니다. 작업이 끝나면 다시 보내주세요 (바로 보내려면 앞에 !! 또는 !force 입력).",
		name, terminal,
	)
}

// FormatHerdrPrompt formats an incoming hub message and optional local
// attachment file paths into the prompt injected into `hc send` / `agy -p`,
// returning `(prompt, promptMarker)` matching `herdr_bridge.py:461-503`.
func FormatHerdrPrompt(m hub.Message, localFiles []string) (string, string) {
	sender := firstNonEmptyString(
		strings.TrimSpace(m.FromAlias),
		strings.TrimSpace(m.FromDisplayName),
		strings.TrimSpace(m.FromID),
		"unknown",
	)
	marker := fmt.Sprintf("[peers-bridge · %s]", sender)
	bodyText := strings.TrimSpace(m.Text)

	parts := make([]string, 0, 4)
	if bodyText != "" {
		parts = append(parts, marker+" "+bodyText)
	} else {
		parts = append(parts, marker)
	}

	replyToText := strings.TrimSpace(m.ReplyToText)
	if replyToText != "" {
		quotedSender := firstNonEmptyString(strings.TrimSpace(m.ReplyToAlias), "이전 메시지")
		lines := strings.Split(strings.ReplaceAll(replyToText, "\r\n", "\n"), "\n")
		quotedLine := strings.TrimSpace(strings.Join(lines, " "))
		if rs := []rune(quotedLine); len(rs) > 200 {
			quotedLine = string(rs[:200])
		}
		parts = append(parts, fmt.Sprintf("(참고 인용 · %s: %s)", quotedSender, quotedLine))
	}

	if isHerdrBotPeerMessage(m) {
		parts = append(parts, "If human confirmation or approval is needed, call MCP request_approval or run `peers_client.py approval-request`, or send `[승인요청]` directly to the human operator.")
	}

	if len(localFiles) > 0 {
		attLines := make([]string, 0, len(localFiles)+1)
		attLines = append(attLines, "첨부파일:")
		for _, p := range localFiles {
			trimmed := strings.TrimSpace(p)
			if trimmed == "" {
				continue
			}
			attLines = append(attLines, fmt.Sprintf("- %s (%s)", trimmed, filepath.Base(trimmed)))
		}
		if len(attLines) > 1 {
			parts = append(parts, strings.Join(attLines, "\n"))
		}
	} else if m.LocalFileError != "" && len(m.Attachments) > 0 {
		attLines := []string{"첨부파일:"}
		for _, att := range m.Attachments {
			name := firstNonEmptyString(strings.TrimSpace(att.Name), att.ID, "attachment")
			attLines = append(attLines, fmt.Sprintf("- %s: 다운로드 실패 (%s)", name, m.LocalFileError))
		}
		parts = append(parts, strings.Join(attLines, "\n"))
	}

	return strings.Join(parts, "\n"), marker
}

func normalizeReplyWhitespace(s string) string { return strings.Join(strings.Fields(s), " ") }

// StripAlreadySentReply removes reply text that is only a repeat of a reply
// already sent to peers. It accepts several recent replies; the variadic form
// keeps the old one-string call sites source-compatible. Matching is tolerant
// to terminal whitespace reflow and to the beginning of an earlier reply having
// scrolled out of the visible terminal buffer.
func StripAlreadySentReply(reply string, recentSent ...string) string {
	r := strings.TrimSpace(reply)
	if r == "" {
		return ""
	}
	for _, sent := range recentSent {
		r = stripOneAlreadySent(r, strings.TrimSpace(sent))
		if r == "" {
			return ""
		}
	}
	return strings.TrimSpace(r)
}

type replyWordSpan struct {
	text       string
	start, end int
}

func replyWordSpans(s string) []replyWordSpan {
	out := []replyWordSpan{}
	start := -1
	for i, r := range s {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			if start >= 0 {
				out = append(out, replyWordSpan{text: s[start:i], start: start, end: i})
				start = -1
			}
			continue
		}
		if start < 0 {
			start = i
		}
	}
	if start >= 0 {
		out = append(out, replyWordSpan{text: s[start:], start: start, end: len(s)})
	}
	return out
}

func sameWordSlice(a, b []replyWordSpan, ai, bi, n int) bool {
	if ai+n > len(a) || bi+n > len(b) {
		return false
	}
	for j := 0; j < n; j++ {
		if a[ai+j].text != b[bi+j].text {
			return false
		}
	}
	return true
}

func cutAfterWord(s string, spans []replyWordSpan, idx int) string {
	if idx < 0 || idx >= len(spans) {
		return ""
	}
	return strings.TrimSpace(s[spans[idx].end:])
}

func stripWordSequence(reply string, rws, sws []replyWordSpan, sentWords int, sentStart int) string {
	if sentWords <= 0 || sentStart+sentWords > len(sws) || len(rws) < sentWords {
		return reply
	}
	// Prefer the last occurrence: terminal output can quote or echo the same
	// text earlier, while the already-sent prefix is the latest full block.
	for i := len(rws) - sentWords; i >= 0; i-- {
		if sameWordSlice(rws, sws, i, sentStart, sentWords) {
			return cutAfterWord(reply, rws, i+sentWords-1)
		}
	}
	return reply
}

func stripOneAlreadySent(reply, sent string) string {
	r := strings.TrimSpace(reply)
	if sent == "" || r == "" {
		return r
	}
	if r == sent {
		return ""
	}
	if idx := strings.LastIndex(r, sent); idx >= 0 {
		return strings.TrimSpace(r[idx+len(sent):])
	}
	rws, sws := replyWordSpans(r), replyWordSpans(sent)
	if len(rws) == 0 || len(sws) == 0 {
		return r
	}
	if len(rws) == len(sws) && sameWordSlice(rws, sws, 0, 0, len(sws)) {
		return ""
	}
	if out := stripWordSequence(r, rws, sws, len(sws), 0); out != r {
		return out
	}
	// If the terminal buffer scrolled, only the tail of the previously sent
	// reply remains visible. Try long-to-short trailing word anchors, mirroring
	// the Python bridge's 160/100/60/36-character anchor behavior without
	// depending on byte offsets.
	for _, n := range []int{12, 8, 5, 3} {
		if len(sws) < n {
			continue
		}
		if out := stripWordSequence(r, rws, sws, n, len(sws)-n); out != r {
			return out
		}
	}
	return r
}

func ExtractHcReply(before, after string) string {
	b := strings.TrimSpace(before)
	a := strings.TrimSpace(after)
	if b == "" {
		return a
	}
	if strings.HasPrefix(a, b) {
		return strings.TrimSpace(strings.TrimPrefix(a, b))
	}
	linesA := strings.Split(a, "\n")
	linesB := strings.Split(b, "\n")
	if len(linesA) > len(linesB) {
		return strings.TrimSpace(strings.Join(linesA[len(linesB):], "\n"))
	}
	return a
}

// DefaultHerdrReplyRefiner strips ANSI escape codes, slices after promptMarker
// when echoed in `after`, and always falls back to ExtractHcReply(before, after)
// when promptMarker is absent in `after`.
func DefaultHerdrReplyRefiner(before, after, promptMarker string) string {
	cleanBefore := StripANSI(before)
	cleanAfter := StripANSI(after)
	marker := strings.TrimSpace(promptMarker)
	if marker != "" {
		if idx := strings.LastIndex(cleanAfter, marker); idx >= 0 {
			tail := cleanAfter[idx+len(marker):]
			if nl := strings.IndexByte(tail, '\n'); nl >= 0 {
				tail = tail[nl+1:]
			} else {
				tail = ""
			}
			if trimmed := strings.TrimSpace(tail); trimmed != "" {
				return trimmed
			}
		}
	}
	return ExtractHcReply(cleanBefore, cleanAfter)
}

// HerdrTranscriptState is the opaque state returned by a structured CLI
// transcript tracker (Track A integration seam).
type HerdrTranscriptState struct {
	Found          bool
	IsWorking      bool
	LiveStatus     string
	FinalReply     string
	LocalUserInput bool
	NextCursor     any
}

// HerdrTranscriptTracker is the Track A seam interface for reading structured
// CLI transcripts alongside live `hc` terminals without nominal type coupling.
type HerdrTranscriptTracker interface {
	SnapshotCursor(cliHint, cwd, conversationID string) any
	Poll(cursor any, promptMarker string) HerdrTranscriptState
	AdvanceCursor(cursor any, st HerdrTranscriptState) any
}

type herdrCoalesceItem struct {
	msg         hub.Message
	cleanedText string
}

type herdrFollowup struct {
	msg    hub.Message
	prompt string
	marker string
}

type HerdrAgent struct {
	Hub               *hub.Client
	Runner            HcRunnerInterface
	Terminal, Alias   string
	CLI               string
	Cwd               string
	ConversationID    string
	Summary           string
	AgyRunner         AgyRunner
	BusyPolicy        string
	QueueAck          bool
	CoalesceSec       float64
	AttachmentsDir    string
	ReplyWait         time.Duration
	ReplyPollInterval time.Duration
	Transcripts       HerdrTranscriptTracker
	ReplyRefiner      func(before, after, promptMarker string) string
	ScreenActivityFn  func(string) bool
	LiveStatusFn      func(string) string
	Logger            func(string)

	dispatchMu         sync.Mutex
	mu                 sync.Mutex
	recentReplies      []string
	deliveredIDs       map[int64]bool
	dispatching        bool
	dispatchingLive    bool
	interruptGen       int64
	coalesceGen        int64
	coalesceBuf        []herdrCoalesceItem
	coalesceBuffered   map[int64]bool
	coalesceDeadline   time.Time
	coalesceFlushing   bool
	coalesceInjecting  bool
	coalesceNotifyCh   chan struct{}
	pendingFollowups   []herdrFollowup
	lastSummary        string
	lastActivityState  string
	lastActivityDetail string
}

func (a *HerdrAgent) effectiveAlias() string {
	return firstNonEmptyString(strings.TrimSpace(a.Alias), strings.TrimSpace(a.Terminal), "herdr")
}

func (a *HerdrAgent) effectiveBusyPolicy() string {
	if strings.EqualFold(strings.TrimSpace(a.BusyPolicy), "queue") {
		return "queue"
	}
	return "reject"
}

func (a *HerdrAgent) canUseAgyFallback() bool {
	if a.AgyRunner == nil {
		return false
	}
	cli := strings.TrimSpace(a.CLI)
	return cli == "" || strings.EqualFold(cli, "agy")
}

func (a *HerdrAgent) log(msg string) {
	if a.Logger != nil {
		a.Logger(msg)
	}
}

func (a *HerdrAgent) broadcastCoalesceLocked() {
	if a.coalesceNotifyCh != nil {
		close(a.coalesceNotifyCh)
		a.coalesceNotifyCh = nil
	}
}

func (a *HerdrAgent) coalesceNotifyChanLocked() <-chan struct{} {
	if a.coalesceNotifyCh == nil {
		a.coalesceNotifyCh = make(chan struct{})
	}
	return a.coalesceNotifyCh
}

func (a *HerdrAgent) Interrupt(reason string) {
	a.mu.Lock()
	a.interruptGen++
	a.coalesceGen++
	cleared := append([]herdrCoalesceItem(nil), a.coalesceBuf...)
	a.coalesceBuf = nil
	a.pendingFollowups = nil
	for _, it := range cleared {
		for _, id := range messageIDs(it.msg) {
			delete(a.coalesceBuffered, id)
		}
	}
	a.broadcastCoalesceLocked()
	a.mu.Unlock()

	for _, it := range cleared {
		a.markDelivered(context.Background(), it.msg)
	}

	if interrupter, ok := a.Runner.(HcInterrupter); ok && strings.TrimSpace(a.Terminal) != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		err := interrupter.Interrupt(ctx, a.Terminal)
		cancel()
		if err != nil {
			a.log(fmt.Sprintf("[herdr:%s] interrupt (%s) error: %v", a.effectiveAlias(), reason, err))
		}
	}
	a.safeSetActivity(context.Background(), "idle", "", true)
}

func (a *HerdrAgent) recentReplySnapshot() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.recentReplies...)
}

func (a *HerdrAgent) rememberReply(reply string) {
	r := strings.TrimSpace(reply)
	if r == "" {
		return
	}
	a.mu.Lock()
	a.recentReplies = append(a.recentReplies, r)
	if len(a.recentReplies) > herdrRecentRepliesMax {
		a.recentReplies = append([]string(nil), a.recentReplies[len(a.recentReplies)-herdrRecentRepliesMax:]...)
	}
	a.mu.Unlock()
}

func (a *HerdrAgent) isDeliveredOrBuffered(m hub.Message) bool {
	ids := messageIDs(m)
	if len(ids) == 0 {
		return false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	for _, id := range ids {
		if a.deliveredIDs[id] || a.coalesceBuffered[id] {
			return true
		}
	}
	return false
}

func (a *HerdrAgent) markDelivered(ctx context.Context, m hub.Message) {
	ids := messageIDs(m)
	if len(ids) == 0 {
		return
	}
	toMark := make([]int64, 0, len(ids))
	a.mu.Lock()
	if a.deliveredIDs == nil {
		a.deliveredIDs = map[int64]bool{}
	}
	if len(a.deliveredIDs) > 2048 {
		a.deliveredIDs = map[int64]bool{}
	}
	for _, id := range ids {
		if !a.deliveredIDs[id] {
			a.deliveredIDs[id] = true
			toMark = append(toMark, id)
		}
	}
	a.mu.Unlock()

	if a.Hub == nil || len(toMark) == 0 {
		return
	}
	for _, id := range toMark {
		_ = a.Hub.MarkMessageDelivered(ctx, id)
	}
}

func (a *HerdrAgent) isDispatching() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.dispatching
}

func (a *HerdrAgent) isDispatchingLive() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.dispatching && a.dispatchingLive
}

func (a *HerdrAgent) safeSetActivity(ctx context.Context, state, detail string, force bool) {
	if a.Hub == nil || a.Hub.PeerID() == "" {
		return
	}
	a.mu.Lock()
	if !force && a.lastActivityState == state && a.lastActivityDetail == detail {
		a.mu.Unlock()
		return
	}
	a.mu.Unlock()

	actCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if _, err := a.Hub.SetActivity(actCtx, state, detail); err == nil {
		a.mu.Lock()
		a.lastActivityState = state
		a.lastActivityDetail = detail
		a.mu.Unlock()
	}
}

func (a *HerdrAgent) safeSetSummary(ctx context.Context, live bool) {
	if a.Hub == nil || a.Hub.PeerID() == "" {
		return
	}
	summary := EffectiveHerdrSummary(a.Summary, a.Terminal, live)
	a.mu.Lock()
	if a.lastSummary == summary {
		a.mu.Unlock()
		return
	}
	a.mu.Unlock()

	sumCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := setHerdrPeerSummary(sumCtx, a.Hub, a.Hub.PeerID(), summary); err == nil {
		a.mu.Lock()
		a.lastSummary = summary
		a.mu.Unlock()
	}
}

func setHerdrPeerSummary(ctx context.Context, c *hub.Client, peerID, summary string) error {
	if c == nil || strings.TrimSpace(peerID) == "" {
		return nil
	}
	return c.JSON(ctx, "POST", "/set-summary", map[string]any{
		"id":      strings.TrimSpace(peerID),
		"summary": summary,
	}, nil)
}

func stageAttachmentFile(src, destDir, sanitizedName string) (string, error) {
	srcInfo, err := os.Stat(src)
	if err != nil {
		return "", err
	}
	if err := config.SecureDir(destDir); err != nil {
		return "", err
	}
	dest := filepath.Join(destDir, sanitizedName)
	if filepath.Clean(src) == filepath.Clean(dest) {
		return dest, nil
	}
	if dstInfo, err := os.Stat(dest); err == nil && dstInfo.Size() == srcInfo.Size() {
		return dest, nil
	}
	in, err := os.Open(src)
	if err != nil {
		return "", err
	}
	defer in.Close()

	part := dest + ".part"
	out, err := os.OpenFile(part, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0600)
	if err != nil {
		return "", err
	}
	if err := out.Chmod(0600); err != nil {
		_ = out.Close()
		_ = os.Remove(part)
		return "", err
	}
	if _, err := io.Copy(out, in); err != nil {
		_ = out.Close()
		_ = os.Remove(part)
		return "", err
	}
	if err := out.Close(); err != nil {
		_ = os.Remove(part)
		return "", err
	}
	if err := os.Rename(part, dest); err != nil {
		_ = os.Remove(part)
		return "", err
	}
	return dest, nil
}

func (a *HerdrAgent) prepareAttachments(ctx context.Context, m hub.Message) []string {
	files := append([]string(nil), m.LocalFiles...)
	if len(files) == 0 && len(m.Attachments) > 0 && a.Hub != nil {
		// Hub.DownloadAttachments takes value hub.Message (not pointer).
		if downloaded, err := a.Hub.DownloadAttachments(ctx, m); err == nil {
			files = downloaded
		}
	}
	if len(files) == 0 {
		return nil
	}
	stageRoot := strings.TrimSpace(a.AttachmentsDir)
	if stageRoot == "" {
		return files
	}
	stageRoot = config.ExpandPath(stageRoot)
	msgKey := "0"
	if m.ID > 0 {
		msgKey = strconv.FormatInt(m.ID, 10)
	}
	destDir := filepath.Join(stageRoot, msgKey)
	staged := make([]string, 0, len(files))
	for _, src := range files {
		trimmed := strings.TrimSpace(src)
		if trimmed == "" {
			continue
		}
		safeName := hub.SanitizeAttachmentName(filepath.Base(trimmed))
		dst, err := stageAttachmentFile(trimmed, destDir, safeName)
		if err != nil {
			staged = append(staged, trimmed)
			continue
		}
		staged = append(staged, dst)
	}
	return staged
}

func (a *HerdrAgent) buildTranscriptNeedle(marker, prompt string) string {
	for _, line := range strings.Split(prompt, "\n") {
		if s := strings.TrimSpace(line); s != "" {
			if rs := []rune(s); len(rs) > 96 {
				return string(rs[:96])
			}
			return s
		}
	}
	return strings.TrimSpace(marker)
}

func (a *HerdrAgent) refineReply(before, after, promptMarker string) string {
	if a.ReplyRefiner != nil {
		return strings.TrimSpace(a.ReplyRefiner(before, after, promptMarker))
	}
	return strings.TrimSpace(DefaultHerdrReplyRefiner(before, after, promptMarker))
}

func (a *HerdrAgent) replyPollInterval() time.Duration {
	if a.ReplyPollInterval > 0 {
		return a.ReplyPollInterval
	}
	return 500 * time.Millisecond
}

type herdrWaitOutcome struct {
	reply        string
	timedOut     bool
	interrupted  bool
	stillWorking bool
	liveDetail   string
	waitErr      error
	lastScreen   string
	nextCursor   any
}

func (a *HerdrAgent) waitForLiveReply(ctx context.Context, terminal, before, prompt, marker string, turnGen int64, txCursor any) (herdrWaitOutcome, error) {
	wait := a.ReplyWait
	if wait <= 0 {
		wait = 30 * time.Second
	}
	needle := a.buildTranscriptNeedle(marker, prompt)
	deadline := time.Now().Add(wait)
	pollInterval := a.replyPollInterval()

	var waitDone chan error
	var cancelWait context.CancelFunc
	if waiter, ok := a.Runner.(HcWaiter); ok {
		var waitCtx context.Context
		waitCtx, cancelWait = context.WithTimeout(ctx, wait)
		defer cancelWait()
		waitDone = make(chan error, 1)
		go func() {
			waitDone <- waiter.Wait(waitCtx, terminal, wait)
		}()
	}

	isInterrupted := func() bool {
		a.mu.Lock()
		defer a.mu.Unlock()
		return a.interruptGen != turnGen
	}

	pollTranscript := func() (HerdrTranscriptState, bool) {
		if a.Transcripts == nil || txCursor == nil {
			return HerdrTranscriptState{}, false
		}
		st := a.Transcripts.Poll(txCursor, needle)
		return st, st.Found
	}

	last := ""
	stableReads := 0
	lastScreen := before
	var lastTx HerdrTranscriptState
	var hasLastTx bool

	postWaitMode := false
	var postWaitIdleDeadline time.Time
	settleWindow := func() time.Duration {
		window := 4 * pollInterval
		if window <= 0 {
			window = 2 * time.Second
		}
		if rem := time.Until(deadline); rem < window {
			return rem
		}
		return window
	}
	notePostWaitActive := func() {
		if postWaitMode {
			postWaitIdleDeadline = time.Time{}
		}
	}
	notePostWaitIdle := func() {
		if postWaitMode && postWaitIdleDeadline.IsZero() {
			if window := settleWindow(); window > 0 {
				postWaitIdleDeadline = time.Now().Add(window)
			}
		}
	}
	settleOutcome := func() (herdrWaitOutcome, bool) {
		if !postWaitMode || postWaitIdleDeadline.IsZero() || time.Now().Before(postWaitIdleDeadline) {
			return herdrWaitOutcome{}, false
		}
		stillWorking := (hasLastTx && lastTx.IsWorking) || (a.ScreenActivityFn != nil && a.ScreenActivityFn(lastScreen))
		if !stillWorking {
			if term, err := a.Runner.Find(ctx, terminal); err == nil && IsBusyTerminal(term) {
				stillWorking = true
			}
		}
		if stillWorking {
			postWaitIdleDeadline = time.Time{}
			return herdrWaitOutcome{}, false
		}
		liveDetail := ""
		if hasLastTx && lastTx.LiveStatus != "" {
			liveDetail = lastTx.LiveStatus
		} else if a.LiveStatusFn != nil {
			liveDetail = a.LiveStatusFn(lastScreen)
		}
		return herdrWaitOutcome{
			timedOut:   false,
			liveDetail: liveDetail,
			lastScreen: lastScreen,
			nextCursor: txCursor,
		}, true
	}

	for {
		if isInterrupted() {
			return herdrWaitOutcome{interrupted: true, lastScreen: lastScreen, nextCursor: txCursor}, nil
		}
		rem := time.Until(deadline)
		if rem <= 0 {
			break
		}
		step := pollInterval
		if step > rem {
			step = rem
		}
		timer := time.NewTimer(step)
		if waitDone != nil {
			select {
			case <-ctx.Done():
				timer.Stop()
				return herdrWaitOutcome{}, ctx.Err()
			case waitErr := <-waitDone:
				timer.Stop()
				if isInterrupted() {
					return herdrWaitOutcome{interrupted: true, lastScreen: lastScreen, nextCursor: txCursor}, nil
				}
				if st, ok := pollTranscript(); ok {
					lastTx, hasLastTx = st, true
					if st.LocalUserInput {
						return herdrWaitOutcome{
							timedOut:   waitErr == nil,
							waitErr:    waitErr,
							lastScreen: lastScreen,
							nextCursor: a.Transcripts.AdvanceCursor(txCursor, st),
						}, nil
					}
					if !st.IsWorking && strings.TrimSpace(st.FinalReply) != "" {
						nextCur := a.Transcripts.AdvanceCursor(txCursor, st)
						return herdrWaitOutcome{
							reply:      strings.TrimSpace(st.FinalReply),
							lastScreen: lastScreen,
							nextCursor: nextCur,
						}, nil
					}
				}
				after, readErr := a.Runner.Read(ctx, terminal, 300)
				if readErr == nil {
					lastScreen = after
					raw := a.refineReply(before, after, marker)
					reply := StripAlreadySentReply(raw, a.recentReplySnapshot()...)
					if strings.TrimSpace(reply) != "" {
						return herdrWaitOutcome{reply: reply, lastScreen: after, nextCursor: txCursor}, nil
					}
				}
				stillWorking := (hasLastTx && lastTx.IsWorking) || (a.ScreenActivityFn != nil && a.ScreenActivityFn(lastScreen))
				liveDetail := ""
				if hasLastTx && lastTx.LiveStatus != "" {
					liveDetail = lastTx.LiveStatus
				} else if a.LiveStatusFn != nil {
					liveDetail = a.LiveStatusFn(lastScreen)
				}
				if waitErr == nil && time.Until(deadline) > 0 {
					waitDone = nil
					postWaitMode = true
					if stillWorking {
						notePostWaitActive()
					} else {
						notePostWaitIdle()
					}
					continue
				}
				return herdrWaitOutcome{
					timedOut:     waitErr == nil,
					stillWorking: stillWorking,
					liveDetail:   liveDetail,
					waitErr:      waitErr,
					lastScreen:   lastScreen,
					nextCursor:   txCursor,
				}, nil
			case <-timer.C:
			}
		} else {
			select {
			case <-ctx.Done():
				timer.Stop()
				return herdrWaitOutcome{}, ctx.Err()
			case <-timer.C:
			}
		}

		if isInterrupted() {
			return herdrWaitOutcome{interrupted: true, lastScreen: lastScreen, nextCursor: txCursor}, nil
		}

		if st, ok := pollTranscript(); ok {
			lastTx, hasLastTx = st, true
			if st.LocalUserInput {
				stableReads = 0
				last = ""
				continue
			}
			if st.IsWorking {
				notePostWaitActive()
				if st.LiveStatus != "" {
					a.safeSetActivity(ctx, "working", st.LiveStatus, false)
				}
				stableReads = 0
				last = ""
				continue
			}
			if strings.TrimSpace(st.FinalReply) != "" {
				nextCur := a.Transcripts.AdvanceCursor(txCursor, st)
				return herdrWaitOutcome{
					reply:      strings.TrimSpace(st.FinalReply),
					lastScreen: lastScreen,
					nextCursor: nextCur,
				}, nil
			}
		}

		term, termErr := a.Runner.Find(ctx, terminal)
		busy := termErr == nil && IsBusyTerminal(term)
		after, readErr := a.Runner.Read(ctx, terminal, 300)
		if readErr != nil {
			notePostWaitIdle()
			if out, done := settleOutcome(); done {
				return out, nil
			}
			continue
		}
		lastScreen = after
		if a.ScreenActivityFn != nil && a.ScreenActivityFn(after) {
			notePostWaitActive()
			if a.LiveStatusFn != nil {
				if detail := strings.TrimSpace(a.LiveStatusFn(after)); detail != "" {
					a.safeSetActivity(ctx, "working", detail, false)
				}
			}
			stableReads = 0
			last = ""
			continue
		}
		raw := a.refineReply(before, after, marker)
		reply := StripAlreadySentReply(raw, a.recentReplySnapshot()...)
		if reply == "" || busy {
			if busy {
				notePostWaitActive()
			} else {
				notePostWaitIdle()
			}
			if out, done := settleOutcome(); done {
				return out, nil
			}
			stableReads = 0
			last = reply
			continue
		}
		if reply == last {
			stableReads++
		} else {
			stableReads = 0
			last = reply
		}
		// Require the same idle output on two consecutive reads so a partial
		// streaming answer is not returned as final.
		if stableReads >= 1 {
			return herdrWaitOutcome{reply: reply, lastScreen: after, nextCursor: txCursor}, nil
		}
	}

	if st, ok := pollTranscript(); ok {
		lastTx, hasLastTx = st, true
		if !st.IsWorking && strings.TrimSpace(st.FinalReply) != "" {
			nextCur := a.Transcripts.AdvanceCursor(txCursor, st)
			return herdrWaitOutcome{
				reply:      strings.TrimSpace(st.FinalReply),
				lastScreen: lastScreen,
				nextCursor: nextCur,
			}, nil
		}
	}

	stillWorking := (hasLastTx && lastTx.IsWorking) || (a.ScreenActivityFn != nil && a.ScreenActivityFn(lastScreen))
	if !stillWorking {
		if term, err := a.Runner.Find(ctx, terminal); err == nil && IsBusyTerminal(term) {
			stillWorking = true
		}
	}
	liveDetail := ""
	if hasLastTx && lastTx.LiveStatus != "" {
		liveDetail = lastTx.LiveStatus
	} else if a.LiveStatusFn != nil {
		liveDetail = a.LiveStatusFn(lastScreen)
	}
	return herdrWaitOutcome{
		timedOut:     true,
		stillWorking: stillWorking,
		liveDetail:   liveDetail,
		lastScreen:   lastScreen,
		nextCursor:   txCursor,
	}, nil
}

func (a *HerdrAgent) formatOutcomeFallback(terminal string, out herdrWaitOutcome) string {
	alias := a.effectiveAlias()
	if out.stillWorking {
		if out.liveDetail != "" {
			return fmt.Sprintf("⏳ [%s] 아직 작업 진행 중입니다 (%s). 완료되면 바로 답변 보낼게요.", alias, out.liveDetail)
		}
		return fmt.Sprintf("⏳ [%s] 아직 작업 진행 중입니다. 완료되면 바로 답변 보낼게요.", alias)
	}
	if out.waitErr != nil {
		return fmt.Sprintf("⚠️ [%s] 터미널(%s) 응답 대기 실패: %v", alias, terminal, out.waitErr)
	}
	if out.timedOut {
		return fmt.Sprintf("⏳ [%s] 터미널(%s) 응답이 지연되고 있습니다 (시간 초과).", alias, terminal)
	}
	return fmt.Sprintf("⚠️ [%s] 터미널(%s)에서 새 응답을 감지하지 못했습니다.", alias, terminal)
}

func (a *HerdrAgent) enqueueLiveFollowup(ctx context.Context, m hub.Message, cleanedText string) error {
	if a.CoalesceSec <= 0 {
		a.mu.Lock()
		gen := a.coalesceGen
		if a.coalesceBuffered == nil {
			a.coalesceBuffered = map[int64]bool{}
		}
		for _, id := range messageIDs(m) {
			a.coalesceBuffered[id] = true
		}
		a.coalesceInjecting = true
		a.mu.Unlock()
		defer func() {
			a.mu.Lock()
			a.coalesceInjecting = false
			a.broadcastCoalesceLocked()
			a.mu.Unlock()
		}()
		return a.injectCoalescedFollowups(ctx, []herdrCoalesceItem{{msg: m, cleanedText: cleanedText}}, gen)
	}

	window := time.Duration(a.CoalesceSec * float64(time.Second))
	a.mu.Lock()
	gen := a.coalesceGen
	a.coalesceBuf = append(a.coalesceBuf, herdrCoalesceItem{msg: m, cleanedText: cleanedText})
	if a.coalesceBuffered == nil {
		a.coalesceBuffered = map[int64]bool{}
	}
	for _, id := range messageIDs(m) {
		a.coalesceBuffered[id] = true
	}
	a.coalesceDeadline = time.Now().Add(window)
	if a.coalesceFlushing {
		a.broadcastCoalesceLocked()
		a.mu.Unlock()
		return nil
	}
	a.coalesceFlushing = true
	a.mu.Unlock()

	var batch []herdrCoalesceItem
	for {
		a.mu.Lock()
		if a.coalesceGen != gen {
			a.coalesceFlushing = false
			a.broadcastCoalesceLocked()
			a.mu.Unlock()
			return nil
		}
		rem := time.Until(a.coalesceDeadline)
		if rem <= 0 {
			batch = append([]herdrCoalesceItem(nil), a.coalesceBuf...)
			a.coalesceBuf = nil
			a.coalesceFlushing = false
			a.coalesceInjecting = true
			a.mu.Unlock()
			break
		}
		ch := a.coalesceNotifyChanLocked()
		a.mu.Unlock()

		timer := time.NewTimer(rem)
		select {
		case <-ctx.Done():
			timer.Stop()
			a.mu.Lock()
			a.coalesceFlushing = false
			a.broadcastCoalesceLocked()
			a.mu.Unlock()
			return ctx.Err()
		case <-ch:
			timer.Stop()
		case <-timer.C:
		}
	}
	defer func() {
		a.mu.Lock()
		a.coalesceInjecting = false
		a.broadcastCoalesceLocked()
		a.mu.Unlock()
	}()
	if len(batch) == 0 {
		return nil
	}
	return a.injectCoalescedFollowups(ctx, batch, gen)
}

func (a *HerdrAgent) injectCoalescedFollowups(ctx context.Context, batch []herdrCoalesceItem, gen int64) error {
	if len(batch) == 0 {
		return nil
	}
	var groups [][]herdrCoalesceItem
	for _, item := range batch {
		keyFrom := strings.TrimSpace(item.msg.FromID)
		keyRoom := strings.TrimSpace(item.msg.RoomID)
		if len(groups) > 0 {
			prev := groups[len(groups)-1][0].msg
			if strings.TrimSpace(prev.FromID) == keyFrom && strings.TrimSpace(prev.RoomID) == keyRoom {
				groups[len(groups)-1] = append(groups[len(groups)-1], item)
				continue
			}
		}
		groups = append(groups, []herdrCoalesceItem{item})
	}

	for _, grp := range groups {
		a.mu.Lock()
		stale := a.coalesceGen != gen
		a.mu.Unlock()
		if stale {
			a.mu.Lock()
			for _, it := range grp {
				for _, id := range messageIDs(it.msg) {
					delete(a.coalesceBuffered, id)
				}
			}
			a.mu.Unlock()
			return nil
		}

		textParts := make([]string, 0, len(grp))
		mergedFiles := []string{}
		for _, it := range grp {
			if t := strings.TrimSpace(it.cleanedText); t != "" {
				textParts = append(textParts, t)
			}
			if files := a.prepareAttachments(ctx, it.msg); len(files) > 0 {
				mergedFiles = append(mergedFiles, files...)
			}
		}

		baseMsg := grp[len(grp)-1].msg
		baseMsg.Text = strings.Join(textParts, "\n\n")
		prompt, marker := FormatHerdrPrompt(baseMsg, mergedFiles)

		sendErr := a.Runner.Send(ctx, a.Terminal, prompt)
		for _, it := range grp {
			a.markDelivered(ctx, it.msg)
			a.mu.Lock()
			for _, id := range messageIDs(it.msg) {
				delete(a.coalesceBuffered, id)
			}
			a.mu.Unlock()
		}
		if sendErr != nil {
			_, _ = a.Hub.SendMessage(ctx, baseMsg.FromID, fmt.Sprintf("⚠️ [%s] 터미널(%s) 전송 실패: %v", a.effectiveAlias(), a.Terminal, sendErr), baseMsg.RoomID, baseMsg.ID, false, nil)
			continue
		}

		a.mu.Lock()
		if a.coalesceGen == gen {
			a.pendingFollowups = append(a.pendingFollowups, herdrFollowup{msg: baseMsg, prompt: prompt, marker: marker})
			a.broadcastCoalesceLocked()
		}
		a.mu.Unlock()

		if a.QueueAck {
			hasHuman := false
			for _, it := range grp {
				if isHerdrHumanMessage(it.msg) {
					hasHuman = true
					break
				}
			}
			if hasHuman {
				_, _ = a.Hub.SendMessage(ctx, baseMsg.FromID, fmt.Sprintf("📨 [%s] 현재 턴 진행 중이라 터미널(%s) 입력 대기열에 전달했습니다.", a.effectiveAlias(), a.Terminal), baseMsg.RoomID, baseMsg.ID, false, nil)
			}
		}
	}
	return nil
}

func (a *HerdrAgent) popPendingFollowup(ctx context.Context, turnGen int64) (herdrFollowup, bool) {
	for {
		a.mu.Lock()
		if a.interruptGen != turnGen {
			a.mu.Unlock()
			return herdrFollowup{}, false
		}
		if !a.coalesceFlushing && !a.coalesceInjecting {
			if len(a.pendingFollowups) == 0 {
				a.mu.Unlock()
				return herdrFollowup{}, false
			}
			last := a.pendingFollowups[len(a.pendingFollowups)-1]
			a.pendingFollowups = nil
			a.mu.Unlock()
			return last, true
		}
		ch := a.coalesceNotifyChanLocked()
		a.mu.Unlock()

		select {
		case <-ctx.Done():
			return herdrFollowup{}, false
		case <-ch:
		}
	}
}

func (a *HerdrAgent) dispatchLiveHC(ctx context.Context, m hub.Message, t HcTerminal, prompt, marker string, forced bool) error {
	acquired := false
	if !(forced && a.isDispatchingLive()) {
		a.dispatchMu.Lock()
		acquired = true
	}
	a.mu.Lock()
	turnGen := a.interruptGen
	a.dispatching = true
	a.dispatchingLive = true
	a.mu.Unlock()
	defer func() {
		if acquired {
			a.mu.Lock()
			a.dispatching = false
			a.dispatchingLive = false
			a.mu.Unlock()
			a.dispatchMu.Unlock()
		}
		a.safeSetActivity(ctx, "idle", "", true)
	}()

	senderLabel := firstNonEmptyString(strings.TrimSpace(m.FromAlias), strings.TrimSpace(m.FromID), "user")
	a.safeSetSummary(ctx, true)
	a.safeSetActivity(ctx, "working", fmt.Sprintf("%s 요청 처리 중…", senderLabel), true)

	var txCursor any
	if a.Transcripts != nil {
		cliHint := firstNonEmptyString(strings.TrimSpace(a.CLI), strings.TrimSpace(t.Agent))
		effectiveCWD := strings.TrimSpace(t.Cwd)
		if effectiveCWD == "" {
			effectiveCWD = strings.TrimSpace(a.Cwd)
		}
		if cliHint != "" || effectiveCWD != "" || strings.TrimSpace(a.ConversationID) != "" {
			txCursor = a.Transcripts.SnapshotCursor(cliHint, effectiveCWD, strings.TrimSpace(a.ConversationID))
		}
	}

	targetAddr := firstNonEmptyString(strings.TrimSpace(t.Address), strings.TrimSpace(a.Terminal))
	before, _ := a.Runner.Read(ctx, targetAddr, 200)
	if err := a.Runner.Send(ctx, targetAddr, prompt); err != nil {
		a.markDelivered(ctx, m)
		_, _ = a.Hub.SendMessage(ctx, m.FromID, fmt.Sprintf("⚠️ [%s] 터미널(%s) 전송 실패: %v", a.effectiveAlias(), targetAddr, err), m.RoomID, m.ID, false, nil)
		return nil
	}
	// Mark delivered immediately after prompt injection before long wait.
	a.markDelivered(ctx, m)

	outcome, err := a.waitForLiveReply(ctx, targetAddr, before, prompt, marker, turnGen, txCursor)
	if err != nil {
		return err
	}
	if outcome.interrupted {
		return nil
	}
	reply := StripAlreadySentReply(outcome.reply, a.recentReplySnapshot()...)
	isFallback := false
	if strings.TrimSpace(reply) == "" {
		reply = a.formatOutcomeFallback(targetAddr, outcome)
		isFallback = true
	}
	if _, err := a.Hub.SendMessage(ctx, m.FromID, reply, m.RoomID, m.ID, false, nil); err != nil {
		return err
	}
	if !isFallback {
		a.rememberReply(reply)
	}

	currentScreen := outcome.lastScreen
	currentCursor := outcome.nextCursor
	for i := 0; i < herdrMaxFollowupTurns; i++ {
		fu, ok := a.popPendingFollowup(ctx, turnGen)
		if !ok {
			break
		}
		fuSender := firstNonEmptyString(strings.TrimSpace(fu.msg.FromAlias), strings.TrimSpace(fu.msg.FromID), senderLabel)
		a.safeSetActivity(ctx, "working", fmt.Sprintf("%s 후속 요청 처리 중…", fuSender), true)
		fuOut, fuErr := a.waitForLiveReply(ctx, targetAddr, currentScreen, fu.prompt, fu.marker, turnGen, currentCursor)
		if fuErr != nil {
			return fuErr
		}
		if fuOut.interrupted {
			return nil
		}
		fuReply := StripAlreadySentReply(fuOut.reply, a.recentReplySnapshot()...)
		fuFallback := false
		if strings.TrimSpace(fuReply) == "" {
			fuReply = a.formatOutcomeFallback(targetAddr, fuOut)
			fuFallback = true
		}
		if _, err := a.Hub.SendMessage(ctx, fu.msg.FromID, fuReply, fu.msg.RoomID, fu.msg.ID, false, nil); err != nil {
			return err
		}
		if !fuFallback {
			a.rememberReply(fuReply)
		}
		currentScreen = fuOut.lastScreen
		currentCursor = fuOut.nextCursor
	}
	return nil
}

func (a *HerdrAgent) dispatchClosedAgy(ctx context.Context, m hub.Message, prompt string) error {
	a.dispatchMu.Lock()
	a.mu.Lock()
	a.dispatching = true
	a.dispatchingLive = false
	a.mu.Unlock()
	defer func() {
		a.mu.Lock()
		a.dispatching = false
		a.dispatchingLive = false
		a.mu.Unlock()
		a.dispatchMu.Unlock()
		a.safeSetActivity(ctx, "idle", "", true)
	}()

	senderLabel := firstNonEmptyString(strings.TrimSpace(m.FromAlias), strings.TrimSpace(m.FromID), "user")
	a.safeSetSummary(ctx, false)
	a.safeSetActivity(ctx, "working", fmt.Sprintf("%s 요청 처리 중 (자동 재개)…", senderLabel), true)

	reply, runErr := a.AgyRunner.RunResume(ctx, a.Cwd, a.ConversationID, prompt)
	a.markDelivered(ctx, m)

	isFallback := false
	reply = strings.TrimSpace(reply)
	if runErr != nil && reply == "" {
		reply = fmt.Sprintf("⚠️ [%s] 자동 재개 실행 실패: %v", a.effectiveAlias(), runErr)
		isFallback = true
	} else if reply == "" {
		reply = fmt.Sprintf("⚠️ [%s] 자동 재개 응답이 비어 있습니다.", a.effectiveAlias())
		isFallback = true
	}
	if _, err := a.Hub.SendMessage(ctx, m.FromID, reply, m.RoomID, m.ID, false, nil); err != nil {
		return err
	}
	if !isFallback {
		a.rememberReply(reply)
	}
	return nil
}

func (a *HerdrAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		fromID := strings.TrimSpace(m.FromID)
		if fromID == "" {
			continue
		}
		if a.Hub != nil && a.Hub.PeerID() != "" && fromID == a.Hub.PeerID() {
			continue
		}
		if a.isDeliveredOrBuffered(m) {
			continue
		}

		forced, cleanedText := StripForcePrefix(m.Text)
		t, findErr := a.Runner.Find(ctx, a.Terminal)
		live := findErr == nil && IsLiveTerminal(t)

		if live {
			policy := a.effectiveBusyPolicy()
			busyLive := a.isDispatchingLive()
			termWorking := IsBusyTerminal(t)

			if policy == "reject" && (termWorking || busyLive) && !forced {
				a.markDelivered(ctx, m)
				_, _ = a.Hub.SendMessage(ctx, m.FromID, formatHerdrBusyReply(a.effectiveAlias(), a.Terminal), m.RoomID, m.ID, false, nil)
				continue
			}
			if policy == "queue" && busyLive {
				if err := a.enqueueLiveFollowup(ctx, m, cleanedText); err != nil {
					return err
				}
				continue
			}

			localFiles := a.prepareAttachments(ctx, m)
			msgForPrompt := m
			if forced {
				msgForPrompt.Text = cleanedText
			}
			prompt, marker := FormatHerdrPrompt(msgForPrompt, localFiles)

			if a.QueueAck && policy == "queue" && termWorking && isHerdrHumanMessage(m) {
				_, _ = a.Hub.SendMessage(ctx, m.FromID, fmt.Sprintf("📨 [%s] 메인 세션 작업 중이라 터미널(%s) 입력 대기열에 전달했습니다. 현재 턴이 끝나면 이어서 답변할게요.", a.effectiveAlias(), a.Terminal), m.RoomID, m.ID, false, nil)
			}

			if err := a.dispatchLiveHC(ctx, m, t, prompt, marker, forced); err != nil {
				return err
			}
			continue
		}

		if a.canUseAgyFallback() {
			localFiles := a.prepareAttachments(ctx, m)
			msgForPrompt := m
			if forced {
				msgForPrompt.Text = cleanedText
			}
			prompt, _ := FormatHerdrPrompt(msgForPrompt, localFiles)
			if err := a.dispatchClosedAgy(ctx, m, prompt); err != nil {
				return err
			}
			continue
		}

		a.markDelivered(ctx, m)
		_, _ = a.Hub.SendMessage(ctx, m.FromID, "터미널을 찾지 못했습니다.", m.RoomID, m.ID, false, nil)
	}
	return nil
}

// HerdrHostSessionConfig configures one session managed by RunHerdrHost.
type HerdrHostSessionConfig struct {
	Alias          string `json:"alias"`
	Terminal       string `json:"terminal"`
	Summary        string `json:"summary"`
	CLI            string `json:"cli,omitempty"`
	Cwd            string `json:"cwd,omitempty"`
	ConversationID string `json:"conversation_id,omitempty"`
	PeerID         string `json:"peer_id,omitempty"`
}

// HerdrHostConfig is the top-level JSON schema loaded by LoadHerdrHostConfig.
type HerdrHostConfig struct {
	HostName    string                   `json:"host_name"`
	HostSummary string                   `json:"host_summary"`
	Sessions    []HerdrHostSessionConfig `json:"sessions"`
}

func parseHerdrSessionEntry(raw json.RawMessage, idx int) (HerdrHostSessionConfig, error) {
	var asString string
	if json.Unmarshal(raw, &asString) == nil {
		asString = strings.TrimSpace(asString)
		if asString == "" {
			return HerdrHostSessionConfig{}, fmt.Errorf("sessions[%d] is empty", idx)
		}
		return HerdrHostSessionConfig{Alias: asString, Terminal: asString}, nil
	}
	var wire struct {
		Alias          string `json:"alias"`
		Terminal       string `json:"terminal"`
		Summary        string `json:"summary"`
		CLI            string `json:"cli"`
		Agent          string `json:"agent"`
		Cwd            string `json:"cwd"`
		ConversationID string `json:"conversation_id"`
		PeerID         string `json:"peer_id"`
	}
	if err := json.Unmarshal(raw, &wire); err != nil {
		return HerdrHostSessionConfig{}, fmt.Errorf("sessions[%d]: %w", idx, err)
	}
	obj := HerdrHostSessionConfig{
		Alias:          strings.TrimSpace(wire.Alias),
		Terminal:       strings.TrimSpace(wire.Terminal),
		Summary:        strings.TrimSpace(wire.Summary),
		CLI:            firstNonEmptyString(strings.TrimSpace(wire.CLI), strings.TrimSpace(wire.Agent)),
		Cwd:            strings.TrimSpace(wire.Cwd),
		ConversationID: strings.TrimSpace(wire.ConversationID),
		PeerID:         strings.TrimSpace(wire.PeerID),
	}
	if obj.Alias == "" {
		obj.Alias = obj.Terminal
	}
	if obj.Terminal == "" {
		obj.Terminal = obj.Alias
	}
	if obj.Alias == "" || obj.Terminal == "" {
		return HerdrHostSessionConfig{}, fmt.Errorf("sessions[%d] requires alias/terminal", idx)
	}
	return obj, nil
}

func LoadHerdrHostConfig(path string) (*HerdrHostConfig, error) {
	b, err := os.ReadFile(config.ExpandPath(path))
	if err != nil {
		return nil, err
	}
	var wire struct {
		HostName    string            `json:"host_name"`
		HostSummary string            `json:"host_summary"`
		Sessions    []json.RawMessage `json:"sessions"`
		Agents      []json.RawMessage `json:"agents"`
	}
	if err := json.Unmarshal(b, &wire); err != nil {
		var arr []json.RawMessage
		if err2 := json.Unmarshal(b, &arr); err2 != nil {
			return nil, err
		}
		wire.Sessions = arr
	}
	if len(wire.Sessions) == 0 {
		wire.Sessions = wire.Agents
	}
	cfg := &HerdrHostConfig{
		HostName:    strings.TrimSpace(wire.HostName),
		HostSummary: strings.TrimSpace(wire.HostSummary),
	}
	for i, raw := range wire.Sessions {
		sess, err := parseHerdrSessionEntry(raw, i)
		if err != nil {
			return nil, err
		}
		cfg.Sessions = append(cfg.Sessions, sess)
	}
	if len(cfg.Sessions) == 0 {
		return nil, errors.New("herdr config must contain a non-empty sessions array")
	}
	if cfg.HostName == "" {
		cfg.HostName = "Herdr-Host"
	}
	return cfg, nil
}

// HerdrHostOptions holds optional production settings for RunHerdrHost.
type HerdrHostOptions struct {
	AgyRunner         AgyRunner
	BusyPolicy        string
	CoalesceSec       float64
	QueueAck          bool
	AttachmentsDir    string
	StatusSyncSec     time.Duration
	HostName          string
	HostSummary       string
	Transcripts       HerdrTranscriptTracker
	ReplyRefiner      func(before, after, promptMarker string) string
	ScreenActivityFn  func(string) bool
	LiveStatusFn      func(string) string
	Logger            func(string)
	WakeCheckInterval time.Duration
	WakeJumpThreshold time.Duration
	WakeNowFn         func() time.Time
	WakeMonoFn        func() time.Duration
	OnWake            func(jump time.Duration)
}

// HerdrHostOption configures RunHerdrHost without breaking 8-arg callers.
type HerdrHostOption func(*HerdrHostOptions)

func WithHerdrAgyRunner(r AgyRunner) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.AgyRunner = r }
}

func WithHerdrBusyPolicy(policy string) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.BusyPolicy = strings.TrimSpace(policy) }
}

func WithHerdrCoalesceSec(sec float64) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.CoalesceSec = sec }
}

func WithHerdrQueueAck(enabled bool) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.QueueAck = enabled }
}

func WithHerdrAttachmentsDir(dir string) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.AttachmentsDir = strings.TrimSpace(dir) }
}

func WithHerdrStatusSyncInterval(d time.Duration) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.StatusSyncSec = d }
}

func WithHerdrHostIdentity(name, summary string) HerdrHostOption {
	return func(o *HerdrHostOptions) {
		if strings.TrimSpace(name) != "" {
			o.HostName = strings.TrimSpace(name)
		}
		if strings.TrimSpace(summary) != "" {
			o.HostSummary = strings.TrimSpace(summary)
		}
	}
}

func WithHerdrTranscripts(t HerdrTranscriptTracker) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.Transcripts = t }
}

func WithHerdrReplyRefiner(fn func(before, after, promptMarker string) string) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.ReplyRefiner = fn }
}

func WithHerdrScreenActivity(activityFn func(string) bool, liveStatusFn func(string) string) HerdrHostOption {
	return func(o *HerdrHostOptions) {
		o.ScreenActivityFn = activityFn
		o.LiveStatusFn = liveStatusFn
	}
}

func WithHerdrLogger(fn func(string)) HerdrHostOption {
	return func(o *HerdrHostOptions) { o.Logger = fn }
}

func WithHerdrWakeWatch(checkInterval, jumpThreshold time.Duration, nowFn func() time.Time, monoFn func() time.Duration, onWake func(time.Duration)) HerdrHostOption {
	return func(o *HerdrHostOptions) {
		o.WakeCheckInterval = checkInterval
		o.WakeJumpThreshold = jumpThreshold
		o.WakeNowFn = nowFn
		o.WakeMonoFn = monoFn
		o.OnWake = onWake
	}
}

func herdrAgentIDForSession(sess HerdrHostSessionConfig, idx int) string {
	if term := strings.TrimSpace(sess.Terminal); term != "" {
		return term
	}
	return slug(sess.Alias, fmt.Sprintf("terminal-%d", idx+1))
}

func herdrBackoffWait(ctx context.Context, attempt int) bool {
	idx := attempt
	if idx < 0 {
		idx = 0
	}
	if idx >= len(herdrBackoffSchedule) {
		idx = len(herdrBackoffSchedule) - 1
	}
	t := time.NewTimer(herdrBackoffSchedule[idx])
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}

func reclaimOrRegisterHerdrHost(ctx context.Context, host *hub.Client, store *HerdrStateStore, hostName string, logFn func(string)) (string, error) {
	savedID := store.GetHostPeerID(hostName)
	if savedID != "" {
		if hb, err := host.Heartbeat(ctx, savedID, "", ""); err == nil && hb != nil && !hb.Reregister {
			_ = host.SavePeerID(savedID)
			_ = store.SetHostPeerID(hostName, savedID)
			return savedID, nil
		}
		// Seed saved ID into host subdir so Register passes peer_id and can adopt on 409.
		_ = host.SavePeerID(savedID)
	}
	for attempt := 0; ; attempt++ {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		if savedID != "" && attempt > 0 {
			if hb, err := host.Heartbeat(ctx, savedID, "", ""); err == nil && hb != nil && !hb.Reregister {
				_ = host.SavePeerID(savedID)
				_ = store.SetHostPeerID(hostName, savedID)
				return savedID, nil
			}
		}
		id, err := host.Register(ctx)
		if err == nil && strings.TrimSpace(id) != "" {
			_ = store.SetHostPeerID(hostName, id)
			return id, nil
		}
		if logFn != nil && err != nil {
			logFn(fmt.Sprintf("[herdr-host:%s] register failed (%v); retrying", hostName, err))
		}
		if !herdrBackoffWait(ctx, attempt) {
			return "", ctx.Err()
		}
	}
}

func reclaimHerdrChildPeer(ctx context.Context, child *hub.Client, store *HerdrStateStore, sess HerdrHostSessionConfig, hostID, agentID, slugID string, existingPeers []hub.Peer) string {
	candidates := []string{}
	addCand := func(id string) {
		id = strings.TrimSpace(id)
		if id == "" {
			return
		}
		for _, c := range candidates {
			if c == id {
				return
			}
		}
		candidates = append(candidates, id)
	}

	// (a) ListPeers match on (host_id, agent_id) checking exact sess.Terminal and slug fallback.
	for _, p := range existingPeers {
		if strings.TrimSpace(p.HostID) != hostID || strings.TrimSpace(p.ID) == "" {
			continue
		}
		pa := strings.TrimSpace(p.AgentID)
		if pa == agentID || (slugID != "" && pa == slugID) {
			addCand(p.ID)
		}
	}
	// (b) Configured peer_id or saved sessions[alias].peer_id from HerdrStateStore.
	addCand(sess.PeerID)
	addCand(store.GetPeerID(sess.Alias))

	for _, cand := range candidates {
		if hb, err := child.Heartbeat(ctx, cand, "", ""); err == nil && hb != nil && !hb.Reregister {
			_ = child.SavePeerID(cand)
			_ = store.SetPeerID(sess.Alias, cand, sess.Terminal)
			return cand
		}
	}
	return ""
}

type herdrManagedChild struct {
	sess    HerdrHostSessionConfig
	agentID string
	slugID  string
	client  *hub.Client
	agent   *HerdrAgent
	daemon  *Daemon
}

func syncHerdrSessionStatuses(ctx context.Context, runner HcRunnerInterface, store *HerdrStateStore, children []*herdrManagedChild) {
	var terminals []HcTerminal
	hasList := false
	if lister, ok := runner.(HcLister); ok {
		if list, err := lister.List(ctx); err == nil {
			terminals = list
			hasList = true
		}
	}

	for _, ch := range children {
		if curID := ch.client.PeerID(); curID != "" && curID != store.GetPeerID(ch.sess.Alias) {
			_ = store.SetPeerID(ch.sess.Alias, curID, ch.sess.Terminal)
		}

		var entry HcTerminal
		var found bool
		if hasList {
			entry, found = findTerminalInSlice(terminals, ch.sess.Terminal)
		} else if runner != nil {
			if t, err := runner.Find(ctx, ch.sess.Terminal); err == nil {
				entry, found = t, true
			}
		}
		live := found && IsLiveTerminal(entry)
		working := found && IsBusyTerminal(entry)
		ch.agent.safeSetSummary(ctx, live)

		if ch.agent.isDispatching() {
			continue
		}

		var childNames []string
		if hasList {
			for _, t := range terminals {
				if strings.EqualFold(strings.TrimSpace(t.Parent), strings.TrimSpace(ch.sess.Terminal)) && IsLiveTerminal(t) {
					name := firstNonEmptyString(strings.TrimSpace(t.Name), strings.TrimSpace(t.Address))
					if name != "" {
						childNames = append(childNames, name)
					}
				}
			}
		}

		formatPreview := func(names []string) string {
			if len(names) <= 2 {
				return strings.Join(names, ", ")
			}
			return fmt.Sprintf("%s 외 %d개", strings.Join(names[:2], ", "), len(names)-2)
		}

		if live && working {
			detail := fmt.Sprintf("터미널 %s 작업 중", ch.sess.Terminal)
			if len(childNames) > 0 {
				detail = fmt.Sprintf("%s · 하위 워커 %d개 (%s)", detail, len(childNames), formatPreview(childNames))
			}
			ch.agent.safeSetActivity(ctx, "working", detail, false)
		} else if live && len(childNames) > 0 {
			detail := fmt.Sprintf("하위 워커 %d개 실행 중 (%s) · 메인 입력 가능", len(childNames), formatPreview(childNames))
			ch.agent.safeSetActivity(ctx, "working", detail, false)
		} else {
			ch.agent.safeSetActivity(ctx, "idle", "", false)
		}
	}
}

// RunHerdrHost supervises the Herdr openbot-host group and one child Daemon
// per configured terminal session with Python-compatible state isolation,
// exact peer ID reclaim, WakeWatch recovery, bounded backoff retry, and
// periodic terminal status sync.
func RunHerdrHost(ctx context.Context, base *hub.Client, cfg *HerdrHostConfig, runner HcRunnerInterface, replyWait, poll, hb time.Duration, hooks HostHooks, opts ...HerdrHostOption) error {
	if cfg == nil || len(cfg.Sessions) == 0 {
		return errors.New("herdr host config is empty")
	}
	if base == nil || strings.TrimSpace(base.StateDir) == "" {
		return errors.New("state dir is required")
	}

	o := HerdrHostOptions{
		BusyPolicy:    "queue",
		StatusSyncSec: DefaultHerdrStatusSyncInterval,
	}
	for _, fn := range opts {
		if fn != nil {
			fn(&o)
		}
	}
	if o.BusyPolicy == "" {
		o.BusyPolicy = "queue"
	}
	if o.StatusSyncSec <= 0 {
		o.StatusSyncSec = DefaultHerdrStatusSyncInterval
	}
	if poll <= 0 {
		poll = 5 * time.Second
	}
	if hb <= 0 {
		hb = 30 * time.Second
	}

	hostName := firstNonEmptyString(o.HostName, cfg.HostName, "Herdr-Host")
	hostSummary := firstNonEmptyString(o.HostSummary, cfg.HostSummary, base.Summary, fmt.Sprintf("Herdr 세션 호스트 (%d개 세션)", len(cfg.Sessions)))

	// CRITICAL Gate 1 safeguard: HerdrStateStore EXCLUSIVELY owns
	// `<herdrStateDir>/state.json`. Host and child hub clients live in
	// `host/` and `children/<agentID>/` subdirs so hub.Client.SavePeerID
	// NEVER clobbers `<herdrStateDir>/state.json`.
	herdrStateDir := config.ExpandPath(strings.TrimSpace(base.StateDir))
	store := NewHerdrStateStore(herdrStateDir)

	specs := make([]hub.AgentSpec, 0, len(cfg.Sessions))
	for i, sess := range cfg.Sessions {
		agentID := herdrAgentIDForSession(sess, i)
		specs = append(specs, hub.AgentSpec{ID: agentID, Name: sess.Alias})
	}

	host := base.Clone()
	host.Name = hostName
	host.Kind = "openbot-host"
	host.Role = ""
	host.Summary = hostSummary
	host.Agents = specs
	host.PID = 0
	host.StateDir = filepath.Join(herdrStateDir, "host")

	hostID, err := reclaimOrRegisterHerdrHost(ctx, host, store, hostName, o.Logger)
	if err != nil {
		if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
			return nil
		}
		return fmt.Errorf("register herdr host: %w", err)
	}

	var hostMu sync.Mutex
	getHostID := func() string {
		hostMu.Lock()
		defer hostMu.Unlock()
		return hostID
	}
	setHostID := func(id string) {
		hostMu.Lock()
		hostID = id
		hostMu.Unlock()
	}

	existingPeers, _ := host.ListPeers(ctx)

	var initialTerms []HcTerminal
	if lister, ok := runner.(HcLister); ok {
		initialTerms, _ = lister.List(ctx)
	}

	children := make([]*herdrManagedChild, 0, len(cfg.Sessions))
	for idx, sess := range cfg.Sessions {
		agentID := specs[idx].ID
		slugID := slug(sess.Terminal, fmt.Sprintf("terminal-%d", idx+1))
		live := false
		if len(initialTerms) > 0 {
			if t, ok := findTerminalInSlice(initialTerms, sess.Terminal); ok {
				live = IsLiveTerminal(t)
			}
		} else if runner != nil {
			if t, err := runner.Find(ctx, sess.Terminal); err == nil {
				live = IsLiveTerminal(t)
			}
		}

		child := base.Clone()
		child.Name = sess.Alias
		child.Kind = "openbot"
		child.Role = ""
		child.HostID = getHostID()
		child.AgentID = agentID
		child.PID = 0
		child.Summary = EffectiveHerdrSummary(sess.Summary, sess.Terminal, live)
		child.StateDir = filepath.Join(herdrStateDir, "children", agentID)

		ag := &HerdrAgent{
			Hub:              child,
			Runner:           runner,
			Terminal:         sess.Terminal,
			Alias:            sess.Alias,
			CLI:              sess.CLI,
			Cwd:              sess.Cwd,
			ConversationID:   sess.ConversationID,
			Summary:          sess.Summary,
			AgyRunner:        o.AgyRunner,
			BusyPolicy:       o.BusyPolicy,
			QueueAck:         o.QueueAck,
			CoalesceSec:      o.CoalesceSec,
			AttachmentsDir:   o.AttachmentsDir,
			ReplyWait:        replyWait,
			Transcripts:      o.Transcripts,
			ReplyRefiner:     o.ReplyRefiner,
			ScreenActivityFn: o.ScreenActivityFn,
			LiveStatusFn:     o.LiveStatusFn,
			Logger:           o.Logger,
		}
		WireHerdrTranscriptDefaults(ag)
		d := NewDaemon(child, ag)
		d.SkipRegisterIfOnline = true
		d.SkipUnregisterOnExit = true
		if o.Logger != nil {
			d.Logger = o.Logger
		}
		if hooks.WireDaemon != nil {
			hooks.WireDaemon(child, d)
		}
		d.PollInterval = poll
		d.HeartbeatInterval = hb

		// Reclaim existing child peer via ListPeers/store + Heartbeat before starting daemon.
		if reclaimedID := reclaimHerdrChildPeer(ctx, child, store, sess, getHostID(), agentID, slugID, existingPeers); reclaimedID != "" {
			ag.safeSetSummary(ctx, live)
		}

		children = append(children, &herdrManagedChild{
			sess:    sess,
			agentID: agentID,
			slugID:  slugID,
			client:  child,
			agent:   ag,
			daemon:  d,
		})
	}

	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	var wg sync.WaitGroup

	hostHeartbeatOnce := func() {
		curID := getHostID()
		resp, err := host.Heartbeat(runCtx, curID, "", "")
		needReregister := false
		if err != nil {
			if hub.IsHTTPStatus(err, 404) || hub.IsHTTPStatus(err, 410) {
				needReregister = true
			} else {
				if o.Logger != nil && runCtx.Err() == nil {
					o.Logger(fmt.Sprintf("[herdr-host:%s] heartbeat error: %v", hostName, err))
				}
				return
			}
		} else if resp != nil && resp.Reregister {
			needReregister = true
		}

		if needReregister {
			_ = host.ClearPeerID()
			if id, rerr := host.Register(runCtx); rerr == nil && strings.TrimSpace(id) != "" {
				setHostID(id)
				_ = store.SetHostPeerID(hostName, id)
			}
			return
		}
		if resp != nil && resp.UpdateRequested {
			if hooks.UpdateRequestWithClient != nil {
				hooks.UpdateRequestWithClient(host)
			} else if hooks.UpdateRequest != nil {
				hooks.UpdateRequest()
			}
		}
	}

	hostWakeCh := make(chan time.Duration, 1)
	ww := NewWakeWatch(o.WakeCheckInterval, o.WakeJumpThreshold, o.WakeNowFn, o.WakeMonoFn)
	wg.Add(1)
	go func() {
		defer wg.Done()
		ww.Run(runCtx, func(jump time.Duration) {
			if o.Logger != nil {
				o.Logger(fmt.Sprintf("[herdr-host:%s] %s", hostName, formatWakeLog(jump)))
			}
			select {
			case hostWakeCh <- jump:
			default:
			}
			for _, ch := range children {
				ch.daemon.TriggerWake(jump)
			}
			if o.OnWake != nil {
				o.OnWake(jump)
			}
		})
	}()

	// Host heartbeat + periodic `hc ls` status sync loop.
	wg.Add(1)
	go func() {
		defer wg.Done()
		hbTicker := time.NewTicker(hb)
		syncTicker := time.NewTicker(o.StatusSyncSec)
		defer hbTicker.Stop()
		defer syncTicker.Stop()
		for {
			select {
			case <-runCtx.Done():
				return
			case <-hostWakeCh:
				hostHeartbeatOnce()
				syncHerdrSessionStatuses(runCtx, runner, store, children)
				hbTicker.Reset(hb)
				syncTicker.Reset(o.StatusSyncSec)
			case <-hbTicker.C:
				hostHeartbeatOnce()
			case <-syncTicker.C:
				syncHerdrSessionStatuses(runCtx, runner, store, children)
			}
		}
	}()

	// Launch one resilient supervisor goroutine per child session with bounded backoff.
	for _, ch := range children {
		ch := ch
		wg.Add(1)
		go func() {
			defer wg.Done()
			for attempt := 0; ; attempt++ {
				if runCtx.Err() != nil {
					return
				}
				// Ensure newly registered child peer IDs are persisted immediately
				// into HerdrStateStore before entering the long-lived daemon loop.
				if attempt > 0 && ch.client.PeerID() == "" {
					if peers, lerr := host.ListPeers(runCtx); lerr == nil {
						reclaimHerdrChildPeer(runCtx, ch.client, store, ch.sess, getHostID(), ch.agentID, ch.slugID, peers)
					}
				}
				if ch.client.PeerID() == "" {
					ch.client.HostID = getHostID()
					if newID, rerr := ch.client.Register(runCtx); rerr == nil && strings.TrimSpace(newID) != "" {
						_ = store.SetPeerID(ch.sess.Alias, newID, ch.sess.Terminal)
					} else if rerr != nil {
						if o.Logger != nil && runCtx.Err() == nil {
							o.Logger(fmt.Sprintf("[herdr:%s] register failed (%v); retrying", ch.sess.Alias, rerr))
						}
						if !herdrBackoffWait(runCtx, attempt) {
							return
						}
						continue
					}
				}

				err := ch.daemon.Run(runCtx)
				if curID := ch.client.PeerID(); curID != "" {
					_ = store.SetPeerID(ch.sess.Alias, curID, ch.sess.Terminal)
				}
				if runCtx.Err() != nil {
					return
				}
				if err != nil {
					if o.Logger != nil {
						o.Logger(fmt.Sprintf("[herdr:%s] daemon exited (%v); retrying", ch.sess.Alias, err))
					}
					if hub.IsHTTPStatus(err, 410) {
						return
					}
				}
				if !herdrBackoffWait(runCtx, attempt) {
					return
				}
			}
		}()
	}

	wg.Wait()
	return nil
}
