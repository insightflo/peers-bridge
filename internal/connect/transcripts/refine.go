package transcripts

import (
	"regexp"
	"strings"
	"unicode"
)

var (
	ansiEscapeRe = regexp.MustCompile(`\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~]|[@-Z\\-_])`)

	horizontalRuleRe = regexp.MustCompile(`^\s*(?:[─━═┄┈]{8,}|[-_=]{12,})\s*$`)
	boxDrawingOnlyRe = regexp.MustCompile(`^\s*[\x{2500}-\x{257f}\s]*[\x{2500}-\x{257f}][\x{2500}-\x{257f}\s]*$`)
	hcSystemNoiseRe  = regexp.MustCompile(`(?i)^\s*(?:</?hc(?:\b[^>]*)?>.*|\[hc(?:\s+[^\]]*)?\]\s+.*)$`)

	barePromptRe = regexp.MustCompile(`^\s*[>❯›]\s*(?:(?:Type a message|Ask anything|Send a message|Message)\.{0,3})?\s*$`)

	backgroundTaskFooterRe = regexp.MustCompile(
		`(?i)^\s*[●•·◦○]\s+\[\d{2}:\d{2}:\d{2}\]\s+.*\b(?:running|queued|waiting|pending|done|failed|completed)\s*$`,
	)
	activeForegroundToolRe = regexp.MustCompile(
		`(?i)^\s*(?:[●○◯◉◎▸▾▶▼]|[\x{2800}-\x{28ff}])\s*` +
			`(?:Running|Reading|Editing|Writing|Searching|Listing|Checking|Fetching|Exploring|Waiting|Thinking)\b`,
	)
	footerLineRe = regexp.MustCompile(
		`(?i)^\s*(?:\?\s*for shortcuts\b|ctrl\+c to exit\b|esc to (?:interrupt|cancel)\b|shift\+tab\b)`,
	)
	thoughtChromeRe = regexp.MustCompile(
		`(?i)^\s*[○◯▸▾▶▼●•·◦]\s*(?:Thought for\b|Thinking\b).*$`,
	)
	toolChromeRe = regexp.MustCompile(
		`^\s*(?:[●○◯◉◎▸▾▶▼✓✔✗✘◆◇]|[\x{2800}-\x{28ff}])\s*` +
			`(?:Ran|Read|Reading|Edited|Editing|Wrote|Writing|Created|Deleted|Updated|` +
			`Searched|Searching|Listed|Listing|Checked|Checking|Fetched|Fetching|` +
			`Called|Viewed|Moved|Copied|Patched|Applied|Explored|Exploring|Found|` +
			`Analyzed|Inspected|Started|Finished|Completed|Invoked|Executed|Running|` +
			`Waiting|Launched|Spawned|Watched|Bash|Shell|Grep|Glob|Tool|Subagent|` +
			`Agent|MCP|Task|Skill)\b.*$`,
	)
	actionsSummaryChromeRe = regexp.MustCompile(
		`(?i)^\s*(?:…|\.{3})\s*\d+\s+more\s+(?:actions?|steps?|tools?|calls?|events?|lines?)\b.*$`,
	)
	stepChecklistHeaderRe = regexp.MustCompile(
		`(?i)^\s*(?:[\x{2800}-\x{28ff}]|[●○◯◉◎✓✔✗✘▸▾▶▼])\s*\d+/\d+\s+steps?\b.*$`,
	)
	stepChecklistItemRe = regexp.MustCompile(
		`^\s+(?:[○◯●◉◎✓✔✗✘⊘▸▾▶▼]|[\x{2800}-\x{28ff}])\s+\S.*$`,
	)
	spinnerChromeRe = regexp.MustCompile(
		`(?i)^\s*[\x{2800}-\x{28ff}](?:\s+(?:Working|Thinking|Running|Loading|Reading|Editing|Writing|Searching|Planning|Checking|Executing|Waiting|Connecting|\d+/\d+\s+steps?).*|\s*)$`,
	)
	expandChromeRe      = regexp.MustCompile(`(?i)\(ctrl\+[or]\s+to\s+expand\)\s*$`)
	toolResultPreviewRe = regexp.MustCompile(`^\s*⎿.*$`)

	// tipChromeRe matches CLI footer tip/hint chrome such as Antigravity CLI's
	// `└ Tip: Use /diff to view uncommitted changes in your workspace.`. It
	// requires an explicit Tip:/Hint: label so normal ASCII/box directory trees
	// (`├─ cmd`, `└─ internal`) are preserved.
	tipChromeRe = regexp.MustCompile(`(?i)^\s*[└⎿├│╰]\s*(?:Tip|Hint)\s*:.*$`)

	col0UserPromptRe   = regexp.MustCompile(`^[>❯›]\s+\S`)
	anyUserPromptRe    = regexp.MustCompile(`^\s*[>❯›]\s+`)
	leadingPromptGlyph = regexp.MustCompile(`^[>❯›]\s*`)
	col0PromptPrefixRe = regexp.MustCompile(`^[>❯›]\s`)

	braillePrefixRe        = regexp.MustCompile(`^\s*[\x{2800}-\x{28ff}]`)
	activeStepItemPrefixRe = regexp.MustCompile(`^\s*(?:[\x{2800}-\x{28ff}]|[●◉◎])`)
	stripStepHeaderRe      = regexp.MustCompile(`^[\x{2800}-\x{28ff}●○◯◉◎✓✔✗✘▸▾▶▼\s]+`)
	stripActiveStepRe      = regexp.MustCompile(`^[\x{2800}-\x{28ff}●◉◎\s]+`)
	stripBraillePrefixRe   = regexp.MustCompile(`^[\x{2800}-\x{28ff}\s]+`)
	stripToolPrefixRe      = regexp.MustCompile(`^[\x{2800}-\x{28ff}●○◯◉◎▸▾▶▼✓✔✗✘◆◇\s]+`)
	stripBgBulletRe        = regexp.MustCompile(`^[●•·◦○\s]+`)
	multiBlankLinesRe      = regexp.MustCompile(`\n{3,}`)

	// shellCommandLineRe detects raw shell/orchestrator command dumps that must
	// never leak into chat status lines or be mistaken for live agent activity.
	shellCommandLineRe = regexp.MustCompile(`(?i)(?:\bset\s+-[a-z]*[eu]\b|\b(?:bash|sh)\s+-[a-z]*c\b|\$\(|&&|\|\||\s\|\s)`)
	shellEnvAssignRe   = regexp.MustCompile(`^(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*=\S`)
	shellBarePromptRe  = regexp.MustCompile(`^(?:\$\s+\S|#!/)`)
)

var shellCommandMarkers = []string{
	"dg dispatch",
	"dg wrap",
	"--brief-file",
	".herdr/",
	"hc run",
	"hc wait",
	"hc send",
	"hc spawn",
}

// looksLikeShellCommandLine reports whether a terminal line is a raw shell or
// orchestrator command dump rather than human-readable agent prose or a real
// agent tool spinner.
func looksLikeShellCommandLine(line string) bool {
	s := strings.TrimSpace(StripANSI(line))
	if s == "" {
		return false
	}
	if shellCommandLineRe.MatchString(s) {
		return true
	}
	if shellEnvAssignRe.MatchString(s) || shellBarePromptRe.MatchString(s) {
		return true
	}
	lower := strings.ToLower(s)
	for _, marker := range shellCommandMarkers {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

// SanitizeLiveStatusDetail collapses raw shell/orchestrator command dumps in a
// live status detail into a concise human-readable Korean phase label so raw
// bash scripts are never exposed in chat rooms.
func SanitizeLiveStatusDetail(detail string) string {
	detail = strings.TrimSpace(detail)
	if detail == "" {
		return ""
	}
	kept := make([]string, 0, len(shellCommandMarkers))
	for _, rawLine := range splitRawLines(detail) {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		if looksLikeShellCommandLine(line) {
			continue
		}
		if tipChromeRe.MatchString(line) {
			continue
		}
		kept = append(kept, line)
	}
	if len(kept) == 0 {
		return "작업 실행 중"
	}
	joined := strings.Join(kept, " ")
	if looksLikeShellCommandLine(joined) {
		return "작업 실행 중"
	}
	return joined
}

// StripANSI removes ANSI CSI/OSC escape sequences and normalizes CRLF/CR line endings.
func StripANSI(s string) string {
	if s == "" {
		return ""
	}
	cleaned := ansiEscapeRe.ReplaceAllString(s, "")
	cleaned = strings.ReplaceAll(cleaned, "\r\n", "\n")
	cleaned = strings.ReplaceAll(cleaned, "\r", "\n")
	return cleaned
}

func splitRawLines(s string) []string {
	if s == "" {
		return nil
	}
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	return strings.Split(s, "\n")
}

// StripTUIFooter trims bottom TUI prompt boxes, horizontal dividers, background
// task footers, and shortcut hints from a terminal screen snapshot.
func StripTUIFooter(s string) string {
	if s == "" {
		return ""
	}
	lines := splitRawLines(s)
	trimmed := stripTUIFooterLines(lines)
	return strings.Join(trimmed, "\n")
}

func stripTUIFooterLines(lines []string) []string {
	end := len(lines)
	sawFooterChrome := false
	sawTipChrome := false
	for end > 0 {
		raw := lines[end-1]
		plain := StripANSI(raw)
		stripped := strings.TrimSpace(plain)
		if stripped == "" {
			end--
			continue
		}
		if footerLineRe.MatchString(stripped) || strings.Contains(strings.ToLower(stripped), "? for shortcuts") {
			sawFooterChrome = true
			end--
			continue
		}
		if tipChromeRe.MatchString(plain) {
			// Antigravity CLI renders a rotating tip directly above the bottom
			// prompt rule; it must never survive footer stripping as a fake reply.
			sawFooterChrome = true
			sawTipChrome = true
			end--
			continue
		}
		if sawTipChrome && spinnerChromeRe.MatchString(plain) {
			// The live spinner line sits directly above the tip footer and is not
			// finished assistant prose either.
			end--
			continue
		}
		if backgroundTaskFooterRe.MatchString(plain) {
			sawFooterChrome = true
			end--
			continue
		}
		if horizontalRuleRe.MatchString(stripped) || boxDrawingOnlyRe.MatchString(stripped) {
			sawFooterChrome = true
			end--
			continue
		}
		if barePromptRe.MatchString(plain) {
			sawFooterChrome = true
			end--
			continue
		}
		if !sawFooterChrome && strings.Contains(stripped, " · ") && end >= 2 {
			prevStripped := strings.TrimSpace(StripANSI(lines[end-2]))
			if horizontalRuleRe.MatchString(prevStripped) || boxDrawingOnlyRe.MatchString(prevStripped) {
				sawFooterChrome = true
				end--
				continue
			}
		}
		break
	}
	return lines[:end]
}

func isChromeLine(line string) bool {
	stripped := strings.TrimSpace(line)
	if stripped == "" {
		return false
	}
	if horizontalRuleRe.MatchString(stripped) || boxDrawingOnlyRe.MatchString(stripped) {
		return true
	}
	if tipChromeRe.MatchString(line) {
		return true
	}
	if hcSystemNoiseRe.MatchString(line) {
		return true
	}
	if footerLineRe.MatchString(stripped) || strings.Contains(strings.ToLower(stripped), "? for shortcuts") {
		return true
	}
	if barePromptRe.MatchString(line) || backgroundTaskFooterRe.MatchString(line) {
		return true
	}
	if thoughtChromeRe.MatchString(line) {
		return true
	}
	if toolChromeRe.MatchString(line) || expandChromeRe.MatchString(line) {
		return true
	}
	if actionsSummaryChromeRe.MatchString(line) || stepChecklistHeaderRe.MatchString(line) {
		return true
	}
	if spinnerChromeRe.MatchString(line) {
		return true
	}
	if toolResultPreviewRe.MatchString(line) {
		return true
	}
	return false
}

// StripTUIChrome removes TUI spinners, box-drawing chrome, status/shortcut hints,
// thought/tool execution headers, step checklists, and <hc> system noise lines
// while preserving assistant prose, bullets, and code formatting.
func StripTUIChrome(s string) string {
	if s == "" {
		return ""
	}
	lines := splitRawLines(StripANSI(s))
	return stripTUIChromeLines(lines)
}

func stripTUIChromeLines(candidate []string) string {
	cleaned := make([]string, 0, len(candidate))
	inWrappedTool := false
	parenBalance := 0
	inStepChecklist := false
	checklistIndent := 0
	justSawChrome := false
	lastChromeSplit := 0

	for _, line := range candidate {
		if inWrappedTool {
			parenBalance += strings.Count(line, "(") - strings.Count(line, ")")
			if parenBalance <= 0 || expandChromeRe.MatchString(line) || strings.TrimSpace(line) == "" {
				inWrappedTool = false
			}
			justSawChrome = true
			lastChromeSplit = len(cleaned)
			continue
		}

		if stepChecklistHeaderRe.MatchString(line) {
			inStepChecklist = true
			checklistIndent = 0
			justSawChrome = true
			lastChromeSplit = len(cleaned)
			continue
		}

		if inStepChecklist {
			if strings.TrimSpace(line) == "" {
				inStepChecklist = false
				checklistIndent = 0
				lastChromeSplit = len(cleaned)
				continue
			}
			if stepChecklistItemRe.MatchString(line) {
				checklistIndent = leadingSpaceCount(line)
				justSawChrome = true
				lastChromeSplit = len(cleaned)
				continue
			}
			if checklistIndent > 0 && leadingSpaceCount(line) > checklistIndent {
				lastChromeSplit = len(cleaned)
				continue
			}
			inStepChecklist = false
			checklistIndent = 0
		}

		if justSawChrome && stepChecklistItemRe.MatchString(line) {
			inStepChecklist = true
			checklistIndent = leadingSpaceCount(line)
			lastChromeSplit = len(cleaned)
			continue
		}

		if isChromeLine(line) {
			if (toolChromeRe.MatchString(line) || thoughtChromeRe.MatchString(line)) && !expandChromeRe.MatchString(line) {
				bal := strings.Count(line, "(") - strings.Count(line, ")")
				if bal > 0 {
					inWrappedTool = true
					parenBalance = bal
				}
			}
			justSawChrome = true
			if toolChromeRe.MatchString(line) ||
				thoughtChromeRe.MatchString(line) ||
				actionsSummaryChromeRe.MatchString(line) ||
				stepChecklistHeaderRe.MatchString(line) ||
				spinnerChromeRe.MatchString(line) ||
				toolResultPreviewRe.MatchString(line) {
				lastChromeSplit = len(cleaned)
			}
			continue
		}

		if strings.TrimSpace(line) != "" {
			justSawChrome = false
		}
		cleaned = append(cleaned, strings.TrimRightFunc(line, unicode.IsSpace))
	}

	if lastChromeSplit > 0 && hasNonEmptyLine(cleaned[lastChromeSplit:]) {
		cleaned = cleaned[lastChromeSplit:]
	}

	cleaned = trimOuterBlankLines(cleaned)
	if len(cleaned) == 0 {
		return ""
	}

	dedented := dedentLines(cleaned)
	collapsed := multiBlankLinesRe.ReplaceAllString(dedented, "\n\n")
	return strings.TrimSpace(collapsed)
}

func leadingSpaceCount(s string) int {
	trimmed := strings.TrimLeftFunc(s, unicode.IsSpace)
	return len(s) - len(trimmed)
}

func hasNonEmptyLine(lines []string) bool {
	for _, l := range lines {
		if strings.TrimSpace(l) != "" {
			return true
		}
	}
	return false
}

func trimOuterBlankLines(lines []string) []string {
	start := 0
	for start < len(lines) && strings.TrimSpace(lines[start]) == "" {
		start++
	}
	end := len(lines)
	for end > start && strings.TrimSpace(lines[end-1]) == "" {
		end--
	}
	return lines[start:end]
}

func trimLeadingBlankLines(lines []string) []string {
	start := 0
	for start < len(lines) && strings.TrimSpace(lines[start]) == "" {
		start++
	}
	return lines[start:]
}

// dedentLines mimics Python's textwrap.dedent: strips the longest common
// leading whitespace prefix shared across all non-blank lines.
func dedentLines(lines []string) string {
	margin := ""
	marginSet := false
	for _, line := range lines {
		if strings.TrimSpace(line) == "" {
			continue
		}
		indent := line[:leadingSpaceCount(line)]
		if !marginSet {
			margin = indent
			marginSet = true
		} else {
			margin = commonPrefix(margin, indent)
			if margin == "" {
				break
			}
		}
	}

	out := make([]string, len(lines))
	for i, line := range lines {
		if strings.TrimSpace(line) == "" {
			out[i] = ""
			continue
		}
		if margin != "" && strings.HasPrefix(line, margin) {
			out[i] = line[len(margin):]
		} else {
			out[i] = line
		}
	}
	return strings.Join(out, "\n")
}

func commonPrefix(a, b string) string {
	n := len(a)
	if len(b) < n {
		n = len(b)
	}
	i := 0
	for i < n && a[i] == b[i] {
		i++
	}
	return a[:i]
}

func normalizeLinesWithMap(lines []string) ([]rune, []int) {
	var chars []rune
	var lineMap []int
	inSpace := true
	for lineIdx, raw := range lines {
		stripped := strings.TrimSpace(raw)
		if stripped == "" || horizontalRuleRe.MatchString(stripped) || boxDrawingOnlyRe.MatchString(stripped) || barePromptRe.MatchString(raw) {
			continue
		}
		for _, r := range stripped {
			if unicode.IsSpace(r) {
				if !inSpace {
					chars = append(chars, ' ')
					lineMap = append(lineMap, lineIdx)
					inSpace = true
				}
			} else {
				chars = append(chars, r)
				lineMap = append(lineMap, lineIdx)
				inSpace = false
			}
		}
		if !inSpace {
			chars = append(chars, ' ')
			lineMap = append(lineMap, lineIdx)
			inSpace = true
		}
	}
	for len(chars) > 0 && chars[len(chars)-1] == ' ' {
		chars = chars[:len(chars)-1]
		lineMap = lineMap[:len(lineMap)-1]
	}
	return chars, lineMap
}

func lastIndexRunes(haystack, needle []rune) int {
	if len(needle) == 0 || len(needle) > len(haystack) {
		return -1
	}
	for i := len(haystack) - len(needle); i >= 0; i-- {
		match := true
		for j := 0; j < len(needle); j++ {
			if haystack[i+j] != needle[j] {
				match = false
				break
			}
		}
		if match {
			return i
		}
	}
	return -1
}

func findBeforeTailEndNormalized(beforeLines, afterLines []string) int {
	beforeNorm, _ := normalizeLinesWithMap(beforeLines)
	afterNorm, afterMap := normalizeLinesWithMap(afterLines)
	if len(beforeNorm) < 12 || len(afterNorm) == 0 {
		return -1
	}

	var candidateLens []int
	hasFull := false
	for _, n := range []int{180, 120, 80, 48, 28, 16} {
		if len(beforeNorm) >= n {
			candidateLens = append(candidateLens, n)
			if n == len(beforeNorm) {
				hasFull = true
			}
		}
	}
	if !hasFull {
		candidateLens = append(candidateLens, len(beforeNorm))
	}

	for _, length := range candidateLens {
		needle := []rune(strings.TrimSpace(string(beforeNorm[len(beforeNorm)-length:])))
		if len(needle) < 12 {
			continue
		}
		pos := lastIndexRunes(afterNorm, needle)
		if pos != -1 {
			endIdx := pos + len(needle) - 1
			if endIdx >= 0 && endIdx < len(afterMap) {
				return afterMap[endIdx] + 1
			}
		}
	}
	return -1
}

func findBeforeTailEnd(beforeLines, afterLines []string) int {
	trimmedBefore := make([]string, len(beforeLines))
	copy(trimmedBefore, beforeLines)
	for len(trimmedBefore) > 0 && strings.TrimSpace(trimmedBefore[len(trimmedBefore)-1]) == "" {
		trimmedBefore = trimmedBefore[:len(trimmedBefore)-1]
	}
	if len(trimmedBefore) == 0 || len(afterLines) == 0 {
		return -1
	}

	normBefore := make([]string, len(trimmedBefore))
	for i, ln := range trimmedBefore {
		normBefore[i] = strings.TrimRightFunc(ln, unicode.IsSpace)
	}
	normAfter := make([]string, len(afterLines))
	for i, ln := range afterLines {
		normAfter[i] = strings.TrimRightFunc(ln, unicode.IsSpace)
	}

	maxWindow := 12
	if len(normBefore) < maxWindow {
		maxWindow = len(normBefore)
	}
	if len(normAfter) < maxWindow {
		maxWindow = len(normAfter)
	}

	for window := maxWindow; window >= 2; window-- {
		suffix := normBefore[len(normBefore)-window:]
		meaningful := false
		for _, s := range suffix {
			st := strings.TrimSpace(s)
			if st != "" && !horizontalRuleRe.MatchString(st) && !boxDrawingOnlyRe.MatchString(st) {
				meaningful = true
				break
			}
		}
		if !meaningful {
			continue
		}
		for pos := len(normAfter) - window; pos >= 0; pos-- {
			match := true
			for k := 0; k < window; k++ {
				if normAfter[pos+k] != suffix[k] {
					match = false
					break
				}
			}
			if match {
				return pos + window
			}
		}
	}

	// Single-line anchor fallback: use the last meaningful non-divider line from beforeLines.
	for idx := len(normBefore) - 1; idx >= 0; idx-- {
		anchor := normBefore[idx]
		st := strings.TrimSpace(anchor)
		if st == "" || horizontalRuleRe.MatchString(st) || boxDrawingOnlyRe.MatchString(st) || barePromptRe.MatchString(anchor) {
			continue
		}
		for pos := len(normAfter) - 1; pos >= 0; pos-- {
			if normAfter[pos] == anchor {
				return pos + 1
			}
		}
		break
	}

	// Reflow-safe fallback when terminal width changed and lines re-wrapped.
	return findBeforeTailEndNormalized(trimmedBefore, afterLines)
}

func findLastUserPromptIdx(lines []string) int {
	for i := len(lines) - 1; i >= 0; i-- {
		raw := lines[i]
		if col0UserPromptRe.MatchString(raw) {
			return i
		}
		if strings.Contains(raw, "[peers-bridge · ") && anyUserPromptRe.MatchString(raw) {
			return i
		}
	}
	return -1
}

func skipEchoedPromptIdx(lines []string, startIdx int, promptText string) int {
	idx := startIdx + 1
	firstLineClean := leadingPromptGlyph.ReplaceAllString(strings.TrimSpace(StripANSI(lines[startIdx])), "")

	var promptLines []string
	if promptText != "" {
		for _, ln := range splitLines(StripANSI(promptText)) {
			if s := strings.TrimSpace(ln); s != "" {
				promptLines = append(promptLines, s)
			}
		}
	}
	promptJoined := strings.Join(promptLines, " ")
	consumedPos := 0
	if promptJoined != "" && firstLineClean != "" {
		if pos := strings.Index(promptJoined, firstLineClean); pos != -1 {
			consumedPos = pos + len(firstLineClean)
		}
	}
	fullyConsumed := promptJoined != "" && (strings.Contains(firstLineClean, promptJoined) || consumedPos >= len(promptJoined))

	matchesRemainingPrompt := func(rawLine string) (int, bool) {
		if fullyConsumed || promptJoined == "" {
			return 0, false
		}
		plain := StripANSI(rawLine)
		strippedLn := strings.TrimSpace(plain)
		if strippedLn == "" ||
			horizontalRuleRe.MatchString(strippedLn) ||
			boxDrawingOnlyRe.MatchString(strippedLn) ||
			thoughtChromeRe.MatchString(plain) ||
			toolChromeRe.MatchString(plain) ||
			expandChromeRe.MatchString(plain) {
			return 0, false
		}
		unquoted := leadingPromptGlyph.ReplaceAllString(strippedLn, "")
		if unquoted == "" {
			return 0, false
		}
		if consumedPos > len(promptJoined) {
			return 0, false
		}
		posInRem := strings.Index(promptJoined[consumedPos:], unquoted)
		if posInRem != -1 {
			return consumedPos + posInRem + len(unquoted), true
		}
		return 0, false
	}

	for idx < len(lines) {
		raw := lines[idx]
		plain := StripANSI(raw)
		stripped := strings.TrimSpace(plain)
		if stripped == "" {
			if !fullyConsumed && promptJoined != "" {
				peek := idx + 1
				for peek < len(lines) && strings.TrimSpace(StripANSI(lines[peek])) == "" {
					peek++
				}
				if peek < len(lines) {
					if _, ok := matchesRemainingPrompt(lines[peek]); ok {
						idx++
						continue
					}
				}
			}
			idx++
			break
		}
		if horizontalRuleRe.MatchString(stripped) ||
			boxDrawingOnlyRe.MatchString(stripped) ||
			thoughtChromeRe.MatchString(plain) ||
			toolChromeRe.MatchString(plain) ||
			expandChromeRe.MatchString(plain) {
			break
		}
		if col0PromptPrefixRe.MatchString(plain) {
			if nextPos, ok := matchesRemainingPrompt(raw); ok {
				consumedPos = nextPos
				if consumedPos >= len(promptJoined) {
					fullyConsumed = true
				}
			}
			idx++
			continue
		}
		if nextPos, ok := matchesRemainingPrompt(raw); ok {
			consumedPos = nextPos
			if consumedPos >= len(promptJoined) {
				fullyConsumed = true
			}
			idx++
			continue
		}
		break
	}
	return idx
}

func stripLeadingPromptBlock(lines []string) []string {
	idx := 0
	for idx < len(lines) {
		st := strings.TrimSpace(StripANSI(lines[idx]))
		if st == "" || horizontalRuleRe.MatchString(st) || boxDrawingOnlyRe.MatchString(st) {
			idx++
			continue
		}
		break
	}
	if idx < len(lines) && col0UserPromptRe.MatchString(StripANSI(lines[idx])) {
		idx++
		for idx < len(lines) {
			plain := StripANSI(lines[idx])
			stripped := strings.TrimSpace(plain)
			if stripped == "" {
				idx++
				break
			}
			if horizontalRuleRe.MatchString(stripped) ||
				boxDrawingOnlyRe.MatchString(stripped) ||
				thoughtChromeRe.MatchString(plain) ||
				toolChromeRe.MatchString(plain) ||
				expandChromeRe.MatchString(plain) {
				break
			}
			if col0PromptPrefixRe.MatchString(plain) {
				idx++
				continue
			}
			break
		}
		return lines[idx:]
	}
	return lines
}

// SkipEchoedPrompt removes an echoed user prompt block (matched by promptMarker,
// or a leading `> ...` prompt block if promptMarker is absent) from text.
func SkipEchoedPrompt(text, promptMarker string) string {
	if text == "" {
		return ""
	}
	lines := splitRawLines(text)
	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		for i := len(lines) - 1; i >= 0; i-- {
			if strings.Contains(StripANSI(lines[i]), marker) {
				nextIdx := skipEchoedPromptIdx(lines, i, promptMarker)
				return strings.Join(trimLeadingBlankLines(lines[nextIdx:]), "\n")
			}
		}
	}
	stripped := stripLeadingPromptBlock(lines)
	if len(stripped) != len(lines) {
		return strings.Join(trimLeadingBlankLines(stripped), "\n")
	}
	return text
}

func linesContain(lines []string, needle string) bool {
	if needle == "" {
		return false
	}
	for _, ln := range lines {
		if strings.Contains(ln, needle) {
			return true
		}
	}
	return false
}

// ExtractRefinedHcReply extracts clean assistant prose from an `hc read` after
// snapshot compared against a before snapshot.
//
// When promptMarker is empty or absent in after, it cleanly falls back to the
// before/after diff (preserving non-echoed terminal captures such as
// before: "prompt>", after: "prompt>\nold reply\nnew answer").
func ExtractRefinedHcReply(before, after, promptMarker string) string {
	var beforeLines []string
	if before != "" {
		beforeLines = stripTUIFooterLines(splitRawLines(StripANSI(before)))
	}
	var afterLines []string
	if after != "" {
		afterLines = stripTUIFooterLines(splitRawLines(StripANSI(after)))
	}
	if len(afterLines) == 0 {
		return ""
	}

	// 1) Narrow by before-snapshot tail when available.
	cutIdx := findBeforeTailEnd(beforeLines, afterLines)
	var candidate []string
	if cutIdx >= 0 {
		candidate = afterLines[cutIdx:]
	} else {
		candidate = afterLines
	}

	// 2) Narrow by promptMarker (searching backwards so repeated prompts pick the newest turn).
	marker := normalizePromptMarker(promptMarker)
	markerFound := false
	if marker != "" {
		for i := len(candidate) - 1; i >= 0; i-- {
			if strings.Contains(candidate[i], marker) {
				candidate = candidate[skipEchoedPromptIdx(candidate, i, promptMarker):]
				markerFound = true
				break
			}
		}
		if !markerFound && cutIdx >= 0 && !linesContain(beforeLines, marker) {
			for i := len(afterLines) - 1; i >= 0; i-- {
				if strings.Contains(afterLines[i], marker) {
					candidate = afterLines[skipEchoedPromptIdx(afterLines, i, promptMarker):]
					markerFound = true
					break
				}
			}
		}
	}

	if !markerFound {
		lastPromptIdx := findLastUserPromptIdx(candidate)
		if lastPromptIdx >= 0 {
			candidate = candidate[skipEchoedPromptIdx(candidate, lastPromptIdx, promptMarker):]
		} else {
			candidate = stripLeadingPromptBlock(candidate)
		}
	}

	// 3) Strip TUI chrome lines and isolate final assistant prose.
	return stripTUIChromeLines(candidate)
}

// ScreenHasForegroundActivity reports whether the TUI above the bottom prompt
// bar still shows active foreground work (spinners, active tools, thinking).
// Background tasks rendered below the prompt are ignored.
func ScreenHasForegroundActivity(screen string) bool {
	if screen == "" {
		return false
	}
	lines := stripTUIFooterLines(splitRawLines(StripANSI(screen)))
	if len(lines) == 0 {
		return false
	}
	lastPrompt := findLastUserPromptIdx(lines)
	var tail []string
	if lastPrompt >= 0 {
		tail = lines[lastPrompt+1:]
	} else if len(lines) > 20 {
		tail = lines[len(lines)-20:]
	} else {
		tail = lines
	}

	for i := len(tail) - 1; i >= 0; i-- {
		raw := tail[i]
		stripped := strings.TrimSpace(raw)
		if stripped == "" || horizontalRuleRe.MatchString(stripped) || boxDrawingOnlyRe.MatchString(stripped) {
			continue
		}
		// Historical/bare shell command echo lines (including background dg/hc
		// jobs) are not foreground agent activity; skip them so a settled short
		// reply on the same screen can still be extracted.
		if looksLikeShellCommandLine(raw) {
			continue
		}
		if spinnerChromeRe.MatchString(raw) {
			return true
		}
		if stepChecklistHeaderRe.MatchString(raw) {
			return braillePrefixRe.MatchString(raw)
		}
		if stepChecklistItemRe.MatchString(raw) {
			continue
		}
		if activeForegroundToolRe.MatchString(raw) {
			return true
		}
		if thoughtChromeRe.MatchString(raw) && strings.Contains(strings.ToLower(stripped), "thinking") {
			return true
		}
		if toolChromeRe.MatchString(raw) || actionsSummaryChromeRe.MatchString(raw) || toolResultPreviewRe.MatchString(raw) {
			return true
		}
		return false
	}
	return false
}

// ExtractHcLiveStatus extracts a concise one-line status summary of what a
// working Herdr terminal is doing right now.
func ExtractHcLiveStatus(screen string) string {
	if screen == "" {
		return ""
	}
	rawLines := splitRawLines(StripANSI(screen))
	bodyLines := stripTUIFooterLines(rawLines)
	lastPrompt := findLastUserPromptIdx(bodyLines)

	var tail []string
	if lastPrompt >= 0 {
		tail = bodyLines[lastPrompt+1:]
	} else if len(bodyLines) > 25 {
		tail = bodyLines[len(bodyLines)-25:]
	} else {
		tail = bodyLines
	}

	stepHeader := ""
	activeStepItem := ""
	activeSpinner := ""
	activeTool := ""

	for _, line := range tail {
		s := strings.TrimSpace(line)
		if s == "" {
			continue
		}
		if tipChromeRe.MatchString(line) {
			// CLI tip/hint footers are chrome, never live activity status.
			continue
		}
		switch {
		case stepChecklistHeaderRe.MatchString(line):
			stepHeader = strings.TrimSpace(stripStepHeaderRe.ReplaceAllString(s, ""))
		case stepChecklistItemRe.MatchString(line) && activeStepItemPrefixRe.MatchString(line):
			activeStepItem = strings.TrimSpace(stripActiveStepRe.ReplaceAllString(s, ""))
		case spinnerChromeRe.MatchString(line):
			activeSpinner = strings.TrimSpace(stripBraillePrefixRe.ReplaceAllString(s, ""))
		case activeForegroundToolRe.MatchString(line) || toolChromeRe.MatchString(line):
			tool := strings.TrimSpace(stripToolPrefixRe.ReplaceAllString(s, ""))
			tool = strings.TrimSpace(expandChromeRe.ReplaceAllString(tool, ""))
			activeTool = tool
		}
	}

	if stepHeader != "" {
		summary := stepHeader
		if activeStepItem != "" {
			summary = stepHeader + " (" + activeStepItem + ")"
		}
		return truncateRunes(SanitizeLiveStatusDetail(summary), 140)
	}
	if activeSpinner != "" {
		return truncateRunes(SanitizeLiveStatusDetail(activeSpinner), 140)
	}
	if activeTool != "" {
		return truncateRunes(SanitizeLiveStatusDetail(activeTool), 140)
	}

	start := len(rawLines) - 10
	if start < 0 {
		start = 0
	}
	for i := len(rawLines) - 1; i >= start; i-- {
		if backgroundTaskFooterRe.MatchString(rawLines[i]) {
			bg := strings.TrimSpace(stripBgBulletRe.ReplaceAllString(strings.TrimSpace(rawLines[i]), ""))
			return truncateRunes(SanitizeLiveStatusDetail("백그라운드 작업: "+bg), 140)
		}
	}
	return ""
}
