package transcripts

import (
	"encoding/json"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// SnapshotCursor captures the baseline transcript position right before a new
// prompt is sent to a CLI session.
func (t *Tracker) SnapshotCursor(cliHint, cwd, conversationID string) Cursor {
	now := time.Now()
	normKind := NormalizeCLIKind(cliHint)
	cid := strings.TrimSpace(conversationID)
	cleanCWD := strings.TrimSpace(cwd)

	resolvedKind, path := t.resolveSource(normKind, cid, cleanCWD, now, "")
	if resolvedKind == "" {
		resolvedKind = normKind
	}

	cur := Cursor{
		CLI:            resolvedKind,
		Path:           path,
		ConversationID: cid,
		CWD:            cleanCWD,
		SnapshotAt:     now,
	}
	if path == "" || !isRegularFile(path) {
		return cur
	}

	if fi, err := os.Stat(path); err == nil {
		cur.Offset = fi.Size()
	}

	switch cur.CLI {
	case "agy":
		lines := readJSONLLines(path)
		cur.LineCount = len(lines)
		cur.MessageCount = len(lines)
		cur.LastEventID = agyLastEventID(lines)
	case "claude", "codex", "pi":
		lines := readJSONLLines(path)
		cur.LineCount = len(lines)
		cur.MessageCount = len(lines)
	case "gemini":
		if msgs, ok := readGeminiMessages(path); ok {
			cur.LineCount = len(msgs)
			cur.MessageCount = len(msgs)
		}
	}
	return cur
}

type trackerReprobeCache struct {
	mu   sync.Mutex
	last map[string]time.Time
}

var trackerReprobeCaches sync.Map

func (t *Tracker) shouldReprobe(path, promptMarker string, now time.Time) bool {
	marker := normalizePromptMarker(promptMarker)
	if marker == "" {
		return false
	}
	v, _ := trackerReprobeCaches.LoadOrStore(t, &trackerReprobeCache{})
	cache := v.(*trackerReprobeCache)
	cache.mu.Lock()
	defer cache.mu.Unlock()
	if cache.last == nil {
		cache.last = map[string]time.Time{}
	}
	key := path + "\x00" + marker
	last, seen := cache.last[key]
	if seen && now.Sub(last) < time.Second {
		return false
	}
	cache.last[key] = now
	return true
}

func parseTranscriptByKind(kind, path string, cursor Cursor, promptMarker string) State {
	switch kind {
	case "agy":
		return parseAgyTranscript(path, cursor, promptMarker)
	case "claude":
		return parseClaudeTranscript(path, cursor, promptMarker)
	case "codex":
		return parseCodexTranscript(path, cursor, promptMarker)
	case "pi":
		return parsePiTranscript(path, cursor, promptMarker)
	case "gemini":
		return parseGeminiTranscript(path, cursor, promptMarker)
	default:
		return State{Found: false, NextCursor: cursor}
	}
}

// Poll inspects the CLI session transcript starting from cursor and returns
// live progress, final reply, or local-user-input detection.
func (t *Tracker) Poll(cursor Cursor, promptMarker string) State {
	kind := NormalizeCLIKind(cursor.CLI)
	origPath := strings.TrimSpace(cursor.Path)
	path := origPath
	hasMarker := strings.TrimSpace(promptMarker) != ""

	if path == "" || !isRegularFile(path) {
		resolvedKind, resolvedPath := t.resolveSource(
			kind,
			cursor.ConversationID,
			cursor.CWD,
			cursor.SnapshotAt,
			promptMarker,
		)
		if resolvedPath != "" && isRegularFile(resolvedPath) {
			if origPath != "" && resolvedPath != origPath {
				// Pinned file disappeared and a different candidate was found:
				// re-resolve with zeroed offsets only when the candidate safely
				// matches the promptMarker or explicit ConversationID.
				reprobeKind := NormalizeCLIKind(resolvedKind)
				if reprobeKind == "" {
					reprobeKind = kind
				}
				reprobeCursor := Cursor{
					CLI:            reprobeKind,
					Path:           resolvedPath,
					ConversationID: cursor.ConversationID,
					CWD:            cursor.CWD,
					SnapshotAt:     cursor.SnapshotAt,
				}
				reprobed := parseTranscriptByKind(reprobeKind, resolvedPath, reprobeCursor, promptMarker)
				if (hasMarker && reprobed.Found && reprobed.TurnStarted) ||
					(!hasMarker && strings.TrimSpace(cursor.ConversationID) != "" && reprobed.Found) {
					return reprobed
				}
				return State{Found: false, NextCursor: cursor}
			}
			kind = resolvedKind
			path = resolvedPath
			cursor.CLI = kind
			cursor.Path = path
		}
	}

	if kind == "" || path == "" || !isRegularFile(path) {
		return State{Found: false, NextCursor: cursor}
	}

	st := parseTranscriptByKind(kind, path, cursor, promptMarker)
	if !hasMarker || st.TurnStarted || st.LocalUserInput || strings.TrimSpace(st.FinalReply) != "" {
		return st
	}
	if !isEmptyFile(path) && !t.shouldReprobe(path, promptMarker, time.Now()) {
		return st
	}

	resolvedKind, resolvedPath := t.resolveSource(
		kind,
		cursor.ConversationID,
		cursor.CWD,
		cursor.SnapshotAt,
		promptMarker,
	)
	resolvedKind = NormalizeCLIKind(resolvedKind)
	if resolvedKind == "" || resolvedPath == "" || resolvedPath == path || !isRegularFile(resolvedPath) {
		return st
	}

	reprobeCursor := Cursor{
		CLI:            resolvedKind,
		Path:           resolvedPath,
		ConversationID: cursor.ConversationID,
		CWD:            cursor.CWD,
		SnapshotAt:     cursor.SnapshotAt,
	}
	reprobed := parseTranscriptByKind(resolvedKind, resolvedPath, reprobeCursor, promptMarker)
	if reprobed.Found && reprobed.TurnStarted {
		return reprobed
	}
	return st
}

// AdvanceCursor returns a new Cursor positioned past the observed State so
// subsequent follow-up polls only inspect newly appended events.
func (t *Tracker) AdvanceCursor(cursor Cursor, st State) Cursor {
	next := cursor
	if st.NextCursor.CLI != "" {
		next.CLI = st.NextCursor.CLI
	}
	if st.NextCursor.Path != "" {
		next.Path = st.NextCursor.Path
	}
	if st.NextCursor.ConversationID != "" {
		next.ConversationID = st.NextCursor.ConversationID
	}
	if st.NextCursor.CWD != "" {
		next.CWD = st.NextCursor.CWD
	}
	if st.NextCursor.Offset > 0 {
		next.Offset = st.NextCursor.Offset
	}
	if st.NextCursor.LineCount > 0 {
		next.LineCount = st.NextCursor.LineCount
	}
	if st.NextCursor.MessageCount > 0 {
		next.MessageCount = st.NextCursor.MessageCount
	}
	if st.NextCursor.LastEventID != "" {
		next.LastEventID = st.NextCursor.LastEventID
	} else if st.FinalEventID != "" {
		next.LastEventID = st.FinalEventID
	}
	next.SnapshotAt = time.Now()
	return next
}

func (t *Tracker) resolveSource(
	cliKind string,
	conversationID string,
	cwd string,
	snapshotAt time.Time,
	promptMarker string,
) (string, string) {
	home := t.homeDir()
	kind := NormalizeCLIKind(cliKind)
	switch kind {
	case "agy":
		return "agy", findAgyTranscript(home, conversationID, cwd, snapshotAt, promptMarker, true)
	case "claude":
		return "claude", findClaudeTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
	case "codex":
		return "codex", findCodexTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
	case "pi":
		return "pi", findPiTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
	case "gemini":
		return "gemini", findGeminiTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
	case "opencode":
		// Pure-Go stdlib-only package: OpenCode SQLite DB is intentionally unsupported without CGO.
		return "opencode", ""
	}

	// Auto-detect across all supported file-based CLIs.
	type candidate struct {
		kind  string
		path  string
		mtime time.Time
	}
	var best *candidate
	for _, k := range SupportedCLIs {
		var p string
		switch k {
		case "agy":
			p = findAgyTranscript(home, conversationID, cwd, snapshotAt, promptMarker, false)
		case "claude":
			p = findClaudeTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
		case "codex":
			p = findCodexTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
		case "pi":
			p = findPiTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
		case "gemini":
			p = findGeminiTranscript(home, conversationID, cwd, snapshotAt, promptMarker)
		}
		if p == "" || !isRegularFile(p) {
			continue
		}
		fi, err := os.Stat(p)
		if err != nil {
			continue
		}
		if k == "agy" && conversationID != "" && strings.Contains(p, conversationID) {
			return k, p
		}
		if best == nil || fi.ModTime().After(best.mtime) {
			best = &candidate{kind: k, path: p, mtime: fi.ModTime()}
		}
	}
	if best != nil {
		return best.kind, best.path
	}
	return "", ""
}

func isRegularFile(path string) bool {
	if path == "" {
		return false
	}
	fi, err := os.Stat(path)
	return err == nil && !fi.IsDir()
}

func isEmptyFile(path string) bool {
	if path == "" {
		return false
	}
	fi, err := os.Stat(path)
	return err == nil && !fi.IsDir() && fi.Size() == 0
}

func isDir(path string) bool {
	if path == "" {
		return false
	}
	fi, err := os.Stat(path)
	return err == nil && fi.IsDir()
}

type timedPath struct {
	path  string
	mtime time.Time
}

func sortPathsByMtimeDesc(paths []string) []string {
	items := make([]timedPath, 0, len(paths))
	for _, p := range paths {
		fi, err := os.Stat(p)
		if err != nil || fi.IsDir() {
			continue
		}
		items = append(items, timedPath{path: p, mtime: fi.ModTime()})
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].mtime.Equal(items[j].mtime) {
			return items[i].path < items[j].path
		}
		return items[i].mtime.After(items[j].mtime)
	})
	out := make([]string, len(items))
	for i, it := range items {
		out[i] = it.path
	}
	return out
}

func readFileTail(path string, maxBytes int64) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || fi.IsDir() {
		return ""
	}
	size := fi.Size()
	if size == 0 {
		return ""
	}
	start := int64(0)
	if maxBytes > 0 && size > maxBytes {
		start = size - maxBytes
	}
	if start > 0 {
		if _, err := f.Seek(start, 0); err != nil {
			return ""
		}
	}
	buf := make([]byte, size-start)
	n, err := f.Read(buf)
	if err != nil && n == 0 {
		return ""
	}
	return string(buf[:n])
}

func readFileHead(path string, maxBytes int64) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || fi.IsDir() {
		return ""
	}
	size := fi.Size()
	if size == 0 {
		return ""
	}
	if maxBytes > 0 && size > maxBytes {
		size = maxBytes
	}
	buf := make([]byte, size)
	n, err := f.Read(buf)
	if err != nil && n == 0 {
		return ""
	}
	return string(buf[:n])
}

func readJSONLLines(path string) []string {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	return splitLines(string(raw))
}

func parseJSONLine(line string) map[string]any {
	s := strings.TrimSpace(line)
	if s == "" {
		return nil
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(s), &obj); err != nil || obj == nil {
		return nil
	}
	return obj
}

func asString(v any) string {
	if v == nil {
		return ""
	}
	switch x := v.(type) {
	case string:
		return x
	default:
		return ""
	}
}

func asMap(v any) map[string]any {
	if m, ok := v.(map[string]any); ok {
		return m
	}
	return nil
}

func asSlice(v any) []any {
	if s, ok := v.([]any); ok {
		return s
	}
	return nil
}

func asBool(v any) bool {
	if b, ok := v.(bool); ok {
		return b
	}
	return false
}

func withinMarkerWindow(path string, snapshotAt time.Time) bool {
	if snapshotAt.IsZero() {
		return true
	}
	fi, err := os.Stat(path)
	if err != nil {
		return false
	}
	return !fi.ModTime().Before(snapshotAt.Add(-120 * time.Second))
}

func formatStepID(v any, fallbackIdx int) string {
	switch x := v.(type) {
	case float64:
		if x == float64(int64(x)) {
			return itoa64(int64(x))
		}
	case int:
		return itoa64(int64(x))
	case int64:
		return itoa64(x)
	case string:
		if s := strings.TrimSpace(x); s != "" {
			return s
		}
	}
	return itoa64(int64(fallbackIdx))
}

func itoa64(n int64) string {
	return strconv.FormatInt(n, 10)
}
