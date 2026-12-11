package transcripts

import (
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"
)

// SupportedCLIs lists the canonical CLI identifiers supported by this package.
var SupportedCLIs = []string{"agy", "claude", "codex", "pi", "gemini"}

type cliAlias struct {
	prefix    string
	canonical string
}

// Ordered deterministically for prefix fallback matching (longer prefixes first
// where one alias is a prefix of another).
var cliAliases = []cliAlias{
	{prefix: "antigravity-cli", canonical: "agy"},
	{prefix: "antigravity", canonical: "agy"},
	{prefix: "agy", canonical: "agy"},
	{prefix: "claude-code", canonical: "claude"},
	{prefix: "claude", canonical: "claude"},
	{prefix: "openai-codex", canonical: "codex"},
	{prefix: "codex", canonical: "codex"},
	{prefix: "pi-coding-agent", canonical: "pi"},
	{prefix: "pi", canonical: "pi"},
	{prefix: "gemini-cli", canonical: "gemini"},
	{prefix: "gemini", canonical: "gemini"},
	{prefix: "opencode", canonical: "opencode"},
}

// NormalizeCLIKind normalizes a Herdr agent name or CLI binary path to a
// canonical CLI identifier ("agy", "claude", "codex", "pi", "gemini", "opencode")
// or "" if unrecognized.
func NormalizeCLIKind(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return ""
	}
	for _, a := range cliAliases {
		if s == a.prefix {
			return a.canonical
		}
	}
	base := strings.ToLower(filepath.Base(strings.ReplaceAll(s, "\\", "/")))
	for _, a := range cliAliases {
		if base == a.prefix {
			return a.canonical
		}
	}
	for _, a := range cliAliases {
		if strings.HasPrefix(base, a.prefix) {
			return a.canonical
		}
	}
	return ""
}

// Cursor captures a baseline position in a CLI session transcript right before
// injecting a new prompt or right after delivering a reply.
type Cursor struct {
	CLI            string
	Path           string
	ConversationID string
	CWD            string
	Offset         int64
	LineCount      int
	MessageCount   int
	LastEventID    string
	SnapshotAt     time.Time
}

// State represents the parsed status and extracted reply for a transcript poll.
type State struct {
	Found          bool
	IsWorking      bool
	LiveStatus     string
	FinalReply     string
	LocalUserInput bool
	NextCursor     Cursor

	TurnStarted       bool
	FinalEventID      string
	LastUserPrompt    string
	SawUserInput      bool
	SawLocalUserInput bool
	UserInputCount    int
}

// Tracker reads local structured CLI transcripts across supported coding CLIs.
// All methods are concurrency-safe and never mutate caller-provided Cursors.
type Tracker struct {
	HomeDir string
}

// NewTracker creates a Tracker rooted at the current user's home directory.
func NewTracker() *Tracker {
	home, _ := os.UserHomeDir()
	return &Tracker{HomeDir: home}
}

func (t *Tracker) homeDir() string {
	if t != nil {
		if h := strings.TrimSpace(t.HomeDir); h != "" {
			return expandHome(h)
		}
	}
	home, _ := os.UserHomeDir()
	return home
}

func expandHome(p string) string {
	s := strings.TrimSpace(p)
	if s == "" {
		return ""
	}
	if s == "~" || strings.HasPrefix(s, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if s == "~" {
				return home
			}
			return filepath.Join(home, s[2:])
		}
	}
	return s
}

func normalizeCWD(cwd string) string {
	s := expandHome(cwd)
	if s == "" {
		return ""
	}
	if real, err := filepath.EvalSymlinks(s); err == nil && real != "" {
		return filepath.Clean(real)
	}
	if abs, err := filepath.Abs(s); err == nil && abs != "" {
		return filepath.Clean(abs)
	}
	return strings.TrimRight(s, "/")
}

// normalizePromptMarker returns the per-turn matching needle (first non-empty
// trimmed line, capped at 96 runes to mirror herdr_bridge.py's needle builder).
func normalizePromptMarker(promptMarker string) string {
	for _, raw := range splitLines(promptMarker) {
		s := strings.TrimSpace(raw)
		if s == "" {
			continue
		}
		return truncateRunes(s, 96)
	}
	return ""
}

// isPeersBridgeUserInput reports whether a transcript USER_INPUT text originated
// from peers-bridge (allowing optional <USER_REQUEST> wrapper or leading prompt glyph).
func isPeersBridgeUserInput(text string) bool {
	s := strings.TrimSpace(text)
	if s == "" {
		return false
	}
	if strings.HasPrefix(s, "[peers-bridge · ") {
		return true
	}
	for _, raw := range splitLines(s) {
		ln := strings.TrimSpace(raw)
		if ln == "" {
			continue
		}
		if ln == "<USER_REQUEST>" || ln == "</USER_REQUEST>" {
			continue
		}
		ln = strings.TrimLeft(ln, ">❯› \t")
		return strings.HasPrefix(ln, "[peers-bridge · ")
	}
	return false
}

// isAutomatedSystemUserInput reports whether a transcript USER_INPUT text was
// injected by local automation/orchestration (hc worker notifications, dgate
// wakeups, or wrapped SYSTEM_MESSAGE payloads) rather than a human typing
// directly into the local terminal.
func isAutomatedSystemUserInput(text string) bool {
	s := strings.TrimSpace(text)
	if s == "" {
		return false
	}
	hasPrefix := func(ln string) bool {
		return strings.HasPrefix(ln, "<hc>") ||
			strings.HasPrefix(ln, "<hc ") ||
			strings.HasPrefix(ln, "[dgate ") ||
			strings.HasPrefix(ln, "[dgate]") ||
			strings.HasPrefix(ln, "<SYSTEM_MESSAGE>") ||
			strings.HasPrefix(ln, "<SYSTEM_MESSAGE ")
	}
	if hasPrefix(s) {
		return true
	}
	for _, raw := range splitLines(s) {
		ln := strings.TrimSpace(raw)
		if ln == "" {
			continue
		}
		if ln == "<USER_REQUEST>" || ln == "</USER_REQUEST>" {
			continue
		}
		ln = strings.TrimLeft(ln, ">❯› \t")
		return hasPrefix(ln)
	}
	return false
}

func truncateRunes(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	r := []rune(s)
	if len(r) <= maxRunes {
		return s
	}
	return string(r[:maxRunes])
}

func shortSummary(text string, limit int) string {
	clean := strings.Join(strings.Fields(text), " ")
	if limit <= 0 {
		limit = 110
	}
	r := []rune(clean)
	if len(r) <= limit {
		return clean
	}
	if limit == 1 {
		return "…"
	}
	prefix := strings.TrimRightFunc(string(r[:limit-1]), unicode.IsSpace)
	return prefix + "…"
}

func splitLines(s string) []string {
	if s == "" {
		return nil
	}
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	s = strings.TrimSuffix(s, "\n")
	if s == "" {
		return nil
	}
	return strings.Split(s, "\n")
}
