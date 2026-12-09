package transcripts

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var (
	claudeSlugRe = regexp.MustCompile(`[^A-Za-z0-9_-]`)
	piSlugRe     = regexp.MustCompile(`[^A-Za-z0-9._-]`)
)

// ---------------------------------------------------------------------------
// Claude Code (`claude`): ~/.claude/projects/<cwd-slug>/*.jsonl
// ---------------------------------------------------------------------------

func encodeClaudeCWD(cwd string) string {
	norm := normalizeCWD(cwd)
	if norm == "" {
		return ""
	}
	return claudeSlugRe.ReplaceAllString(norm, "-")
}

func findClaudeTranscript(home, sessionID, cwd string, snapshotAt time.Time, promptMarker string) string {
	projRoot := filepath.Join(home, ".claude", "projects")
	if !isDir(projRoot) {
		return ""
	}
	sid := strings.TrimSpace(sessionID)
	enc := encodeClaudeCWD(cwd)

	var searchDirs []string
	if enc != "" {
		encDir := filepath.Join(projRoot, enc)
		if isDir(encDir) {
			searchDirs = append(searchDirs, encDir)
		}
	}

	if sid != "" {
		for _, d := range searchDirs {
			cand := filepath.Join(d, sid+".jsonl")
			if isRegularFile(cand) {
				return cand
			}
		}
		matches, _ := filepath.Glob(filepath.Join(projRoot, "*", sid+".jsonl"))
		for _, cand := range matches {
			if isRegularFile(cand) {
				return cand
			}
		}
	}

	var rawCandidates []string
	for _, d := range searchDirs {
		m, _ := filepath.Glob(filepath.Join(d, "*.jsonl"))
		rawCandidates = append(rawCandidates, m...)
	}
	if len(rawCandidates) == 0 {
		m, _ := filepath.Glob(filepath.Join(projRoot, "*", "*.jsonl"))
		rawCandidates = append(rawCandidates, m...)
	}
	candidates := sortPathsByMtimeDesc(rawCandidates)
	if len(candidates) == 0 {
		return ""
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		limit := len(candidates)
		if limit > 10 {
			limit = 10
		}
		for _, cand := range candidates[:limit] {
			if !withinMarkerWindow(cand, snapshotAt) {
				continue
			}
			if strings.Contains(readFileTail(cand, 32768), marker) {
				return cand
			}
		}
	}

	if enc != "" && filepath.Base(filepath.Dir(candidates[0])) == enc {
		return candidates[0]
	}
	return ""
}

func extractClaudeTextAndTools(content any) (string, []map[string]any) {
	if s, ok := content.(string); ok {
		return strings.TrimSpace(s), nil
	}
	items := asSlice(content)
	if len(items) == 0 {
		return "", nil
	}
	var texts []string
	var tools []map[string]any
	for _, raw := range items {
		item := asMap(raw)
		if item == nil {
			continue
		}
		switch asString(item["type"]) {
		case "text":
			if t := strings.TrimSpace(asString(item["text"])); t != "" {
				texts = append(texts, t)
			}
		case "tool_use":
			tools = append(tools, item)
		}
	}
	return strings.TrimSpace(strings.Join(texts, "\n\n")), tools
}

func claudeUserText(obj map[string]any) (string, bool) {
	msg := asMap(obj["message"])
	if msg == nil {
		return "", false
	}
	content := msg["content"]
	if s, ok := content.(string); ok {
		return s, false
	}
	items := asSlice(content)
	if len(items) == 0 {
		return "", false
	}
	hasToolRes := false
	var texts []string
	for _, raw := range items {
		item := asMap(raw)
		if item == nil {
			continue
		}
		switch asString(item["type"]) {
		case "tool_result":
			hasToolRes = true
		case "text":
			if t := asString(item["text"]); strings.TrimSpace(t) != "" {
				texts = append(texts, t)
			}
		}
	}
	joined := strings.Join(texts, "\n")
	return joined, hasToolRes && strings.TrimSpace(joined) == ""
}

func parseClaudeTranscript(path string, cursor Cursor, promptMarker string) State {
	lines := readJSONLLines(path)
	var fileSize int64
	if fi, err := os.Stat(path); err == nil {
		fileSize = fi.Size()
	}

	nextCur := cursor
	nextCur.CLI = "claude"
	nextCur.Path = path
	nextCur.Offset = fileSize
	nextCur.LineCount = len(lines)
	nextCur.MessageCount = len(lines)

	state := State{Found: true, NextCursor: nextCur}

	startIdx := cursor.LineCount
	if startIdx < 0 || startIdx > len(lines) {
		startIdx = 0
	}

	events := make([]indexedEvent, 0, len(lines)-startIdx)
	for idx := startIdx; idx < len(lines); idx++ {
		if obj := parseJSONLine(lines[idx]); obj != nil && !asBool(obj["isSidechain"]) {
			events = append(events, indexedEvent{idx: idx, obj: obj})
		}
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		markerPos := -1
		for pos := len(events) - 1; pos >= 0; pos-- {
			ev := events[pos]
			if asString(ev.obj["type"]) == "user" {
				utxt, _ := claudeUserText(ev.obj)
				if strings.Contains(utxt, marker) {
					markerPos = pos
					break
				}
			}
		}
		if markerPos >= 0 {
			state.TurnStarted = true
			events = events[markerPos+1:]
		} else if len(events) > 0 {
			lookbackStart := startIdx - 1
			if lookbackStart >= len(lines) {
				lookbackStart = len(lines) - 1
			}
			lookbackFloor := startIdx - 25
			if lookbackFloor < 0 {
				lookbackFloor = 0
			}
			for idx := lookbackStart; idx >= lookbackFloor; idx-- {
				obj := parseJSONLine(lines[idx])
				if obj != nil && asString(obj["type"]) == "user" && !asBool(obj["isSidechain"]) {
					utxt, _ := claudeUserText(obj)
					if strings.Contains(utxt, marker) {
						state.TurnStarted = true
						break
					}
				}
			}
			if !state.TurnStarted {
				for _, ev := range events {
					if asString(ev.obj["type"]) == "user" {
						utxt, isToolRes := claudeUserText(ev.obj)
						if !isToolRes && strings.TrimSpace(utxt) != "" {
							state.LastUserPrompt = strings.TrimSpace(utxt)
							if !isPeersBridgeUserInput(utxt) {
								state.LocalUserInput = true
							}
						}
					}
				}
				return state
			}
		} else {
			return state
		}
	} else {
		if len(events) == 0 {
			return state
		}
		state.TurnStarted = true
	}

	lastFinalText := ""
	lastFinalID := ""
	lastLive := ""
	working := false
	sawAssistant := false

	for _, ev := range events {
		switch asString(ev.obj["type"]) {
		case "user":
			utxt, isToolRes := claudeUserText(ev.obj)
			if !isToolRes && strings.TrimSpace(utxt) != "" {
				trimmed := strings.TrimSpace(utxt)
				state.LastUserPrompt = trimmed
				if !isPeersBridgeUserInput(trimmed) {
					state.LocalUserInput = true
				} else {
					state.LocalUserInput = false
				}
			}
			working = true
			if isToolRes || marker == "" {
				lastFinalText = ""
				lastFinalID = ""
			}

		case "assistant":
			msg := asMap(ev.obj["message"])
			if msg == nil {
				continue
			}
			sawAssistant = true
			stopReason := strings.ToLower(strings.TrimSpace(asString(msg["stop_reason"])))
			text, tools := extractClaudeTextAndTools(msg["content"])
			if stopReason == "tool_use" || len(tools) > 0 {
				working = true
				lastFinalText = ""
				lastFinalID = ""
				if len(tools) > 0 {
					tLast := tools[len(tools)-1]
					tname := strings.TrimSpace(asString(tLast["name"]))
					inp := asMap(tLast["input"])
					desc := ""
					if inp != nil {
						desc = strings.TrimSpace(asString(inp["description"]))
						if desc == "" {
							desc = strings.TrimSpace(asString(inp["command"]))
						}
						if desc == "" {
							desc = strings.TrimSpace(asString(inp["file_path"]))
						}
					}
					if desc != "" {
						lastLive = shortSummary(fmt.Sprintf("%s: %s", tname, desc), 110)
					} else if tname != "" {
						lastLive = shortSummary(fmt.Sprintf("%s 실행 중", tname), 110)
					}
				}
			} else if text != "" {
				lastFinalText = text
				lastFinalID = "claude:" + formatStepID(ev.obj["uuid"], ev.idx)
				working = false
			}
		}
	}

	if !sawAssistant && state.TurnStarted && marker != "" {
		working = true
	}

	state.IsWorking = working
	state.LiveStatus = lastLive
	if !working && lastFinalText != "" && !state.LocalUserInput {
		state.FinalReply = lastFinalText
		state.FinalEventID = lastFinalID
	}
	return state
}

// ---------------------------------------------------------------------------
// OpenAI Codex CLI (`codex`): ~/.codex/sessions/**/rollout-*.jsonl
// ---------------------------------------------------------------------------

func codexSessionMatches(path, sessionID, normCWD string) bool {
	if sessionID != "" && strings.Contains(filepath.Base(path), sessionID) {
		return true
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()

	reader := bufio.NewReaderSize(f, 32*1024)
	for i := 0; i < 5; i++ {
		raw, err := reader.ReadString('\n')
		if raw != "" {
			obj := parseJSONLine(raw)
			if obj != nil && asString(obj["type"]) == "session_meta" {
				payload := asMap(obj["payload"])
				if payload != nil {
					pid := strings.TrimSpace(asString(payload["id"]))
					if pid == "" {
						pid = strings.TrimSpace(asString(payload["session_id"]))
					}
					if sessionID != "" && pid == sessionID {
						return true
					}
					if normCWD != "" && normalizeCWD(asString(payload["cwd"])) == normCWD {
						return true
					}
				}
			}
		}
		if err != nil {
			break
		}
	}
	return false
}

func findCodexTranscript(home, sessionID, cwd string, snapshotAt time.Time, promptMarker string) string {
	root := filepath.Join(home, ".codex", "sessions")
	if !isDir(root) {
		return ""
	}
	var rawCandidates []string
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		name := d.Name()
		if strings.HasPrefix(name, "rollout-") && strings.HasSuffix(name, ".jsonl") {
			rawCandidates = append(rawCandidates, p)
		}
		return nil
	})
	candidates := sortPathsByMtimeDesc(rawCandidates)
	if len(candidates) == 0 {
		return ""
	}

	normCWD := normalizeCWD(cwd)
	sid := strings.TrimSpace(sessionID)
	marker := normalizePromptMarker(promptMarker)

	if marker != "" {
		limit := len(candidates)
		if limit > 12 {
			limit = 12
		}
		for _, cand := range candidates[:limit] {
			if !withinMarkerWindow(cand, snapshotAt) {
				continue
			}
			if strings.Contains(readFileTail(cand, 32768), marker) {
				return cand
			}
		}
	}

	limit := len(candidates)
	if limit > 15 {
		limit = 15
	}
	for _, cand := range candidates[:limit] {
		if codexSessionMatches(cand, sid, normCWD) {
			return cand
		}
	}
	return ""
}

func parseCodexTranscript(path string, cursor Cursor, promptMarker string) State {
	lines := readJSONLLines(path)
	var fileSize int64
	if fi, err := os.Stat(path); err == nil {
		fileSize = fi.Size()
	}

	nextCur := cursor
	nextCur.CLI = "codex"
	nextCur.Path = path
	nextCur.Offset = fileSize
	nextCur.LineCount = len(lines)
	nextCur.MessageCount = len(lines)

	state := State{Found: true, NextCursor: nextCur}

	startIdx := cursor.LineCount
	if startIdx < 0 || startIdx > len(lines) {
		startIdx = 0
	}

	events := make([]indexedEvent, 0, len(lines)-startIdx)
	for idx := startIdx; idx < len(lines); idx++ {
		if obj := parseJSONLine(lines[idx]); obj != nil {
			events = append(events, indexedEvent{idx: idx, obj: obj})
		}
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		markerPos := -1
		for pos := len(events) - 1; pos >= 0; pos-- {
			ev := events[pos]
			payload := asMap(ev.obj["payload"])
			if payload == nil {
				continue
			}
			etype := asString(ev.obj["type"])
			if etype == "event_msg" && asString(payload["type"]) == "user_message" {
				if strings.Contains(asString(payload["message"]), marker) {
					markerPos = pos
					break
				}
			}
			if etype == "response_item" && asString(payload["role"]) == "user" {
				rawContent, _ := json.Marshal(payload["content"])
				if strings.Contains(string(rawContent), marker) {
					markerPos = pos
					break
				}
			}
		}
		if markerPos >= 0 {
			state.TurnStarted = true
			events = events[markerPos+1:]
		} else if len(events) > 0 {
			lookbackStart := startIdx - 1
			if lookbackStart >= len(lines) {
				lookbackStart = len(lines) - 1
			}
			lookbackFloor := startIdx - 25
			if lookbackFloor < 0 {
				lookbackFloor = 0
			}
			for idx := lookbackStart; idx >= lookbackFloor; idx-- {
				if strings.Contains(lines[idx], marker) {
					state.TurnStarted = true
					break
				}
			}
			if !state.TurnStarted {
				for _, ev := range events {
					payload := asMap(ev.obj["payload"])
					if asString(ev.obj["type"]) == "event_msg" && payload != nil && asString(payload["type"]) == "user_message" {
						umsg := strings.TrimSpace(asString(payload["message"]))
						if umsg != "" {
							state.LastUserPrompt = umsg
							if !isPeersBridgeUserInput(umsg) {
								state.LocalUserInput = true
							}
						}
					}
				}
				return state
			}
		} else {
			return state
		}
	} else {
		if len(events) == 0 {
			return state
		}
		state.TurnStarted = true
	}

	lastFinalText := ""
	lastFinalID := ""
	lastAssistantFallback := ""
	lastLive := ""
	working := false
	sawEvent := false

	for _, ev := range events {
		etype := asString(ev.obj["type"])
		payload := asMap(ev.obj["payload"])
		if payload == nil {
			continue
		}
		ptype := asString(payload["type"])

		switch etype {
		case "event_msg":
			switch ptype {
			case "user_message":
				if umsg := strings.TrimSpace(asString(payload["message"])); umsg != "" {
					state.LastUserPrompt = umsg
					if !isPeersBridgeUserInput(umsg) {
						state.LocalUserInput = true
					} else {
						state.LocalUserInput = false
					}
				}
			case "task_started":
				sawEvent = true
				working = true
				lastFinalText = ""
				lastFinalID = ""
			case "task_complete":
				sawEvent = true
				msg := strings.TrimSpace(asString(payload["last_agent_message"]))
				if msg == "" {
					msg = lastAssistantFallback
				}
				if msg != "" {
					lastFinalText = msg
					lastFinalID = "codex:" + formatStepID(payload["turn_id"], ev.idx)
				}
				working = false
			case "agent_message":
				if msg := strings.TrimSpace(asString(payload["message"])); msg != "" {
					lastAssistantFallback = msg
				}
			}

		case "response_item":
			switch ptype {
			case "function_call", "custom_tool_call", "web_search_call", "function_call_output":
				sawEvent = true
				working = true
				lastFinalText = ""
				lastFinalID = ""
				if name := strings.TrimSpace(asString(payload["name"])); name != "" {
					lastLive = shortSummary(fmt.Sprintf("%s 실행 중", name), 110)
				}
			default:
				if asString(payload["role"]) == "assistant" {
					if parts := asSlice(payload["content"]); len(parts) > 0 {
						var texts []string
						for _, raw := range parts {
							p := asMap(raw)
							if p == nil {
								continue
							}
							pt := asString(p["type"])
							if pt == "output_text" || pt == "text" {
								if t := strings.TrimSpace(asString(p["text"])); t != "" {
									texts = append(texts, t)
								}
							}
						}
						if joined := strings.Join(texts, "\n\n"); joined != "" {
							lastAssistantFallback = joined
						}
					}
				}
			}
		}
	}

	if !sawEvent && state.TurnStarted && marker != "" {
		working = true
	}

	state.IsWorking = working
	state.LiveStatus = lastLive
	if !working && lastFinalText != "" && !state.LocalUserInput {
		state.FinalReply = lastFinalText
		state.FinalEventID = lastFinalID
	}
	return state
}

// ---------------------------------------------------------------------------
// Pi Coding Agent (`pi`): ~/.pi/agent/sessions/--<cwd-slug>--/*.jsonl
// ---------------------------------------------------------------------------

func encodePiCWDDir(cwd string) string {
	norm := strings.TrimLeft(normalizeCWD(cwd), "/")
	if norm == "" {
		return ""
	}
	slug := piSlugRe.ReplaceAllString(norm, "-")
	return "--" + slug + "--"
}

func findPiTranscript(home, sessionID, cwd string, snapshotAt time.Time, promptMarker string) string {
	root := filepath.Join(home, ".pi", "agent", "sessions")
	if !isDir(root) {
		return ""
	}
	enc := encodePiCWDDir(cwd)
	sid := strings.TrimSpace(sessionID)

	var rawCandidates []string
	if enc != "" {
		encDir := filepath.Join(root, enc)
		if isDir(encDir) {
			m, _ := filepath.Glob(filepath.Join(encDir, "*.jsonl"))
			rawCandidates = append(rawCandidates, m...)
		}
	}
	if len(rawCandidates) == 0 {
		m, _ := filepath.Glob(filepath.Join(root, "*", "*.jsonl"))
		rawCandidates = append(rawCandidates, m...)
	}
	candidates := sortPathsByMtimeDesc(rawCandidates)
	if len(candidates) == 0 {
		return ""
	}

	if sid != "" {
		for _, cand := range candidates {
			if strings.Contains(filepath.Base(cand), sid) {
				return cand
			}
		}
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		limit := len(candidates)
		if limit > 10 {
			limit = 10
		}
		for _, cand := range candidates[:limit] {
			if !withinMarkerWindow(cand, snapshotAt) {
				continue
			}
			if strings.Contains(readFileTail(cand, 32768), marker) {
				return cand
			}
		}
	}

	if enc != "" && filepath.Base(filepath.Dir(candidates[0])) == enc {
		return candidates[0]
	}
	return ""
}

func extractPiTextAndTools(content any) (string, []map[string]any) {
	if s, ok := content.(string); ok {
		return strings.TrimSpace(s), nil
	}
	items := asSlice(content)
	if len(items) == 0 {
		return "", nil
	}
	var texts []string
	var tools []map[string]any
	for _, raw := range items {
		item := asMap(raw)
		if item == nil {
			continue
		}
		switch asString(item["type"]) {
		case "text":
			if t := strings.TrimSpace(asString(item["text"])); t != "" {
				texts = append(texts, t)
			}
		case "toolCall", "tool_use":
			tools = append(tools, item)
		}
	}
	return strings.TrimSpace(strings.Join(texts, "\n\n")), tools
}

func parsePiTranscript(path string, cursor Cursor, promptMarker string) State {
	lines := readJSONLLines(path)
	var fileSize int64
	if fi, err := os.Stat(path); err == nil {
		fileSize = fi.Size()
	}

	nextCur := cursor
	nextCur.CLI = "pi"
	nextCur.Path = path
	nextCur.Offset = fileSize
	nextCur.LineCount = len(lines)
	nextCur.MessageCount = len(lines)

	state := State{Found: true, NextCursor: nextCur}

	startIdx := cursor.LineCount
	if startIdx < 0 || startIdx > len(lines) {
		startIdx = 0
	}

	events := make([]indexedEvent, 0, len(lines)-startIdx)
	for idx := startIdx; idx < len(lines); idx++ {
		if obj := parseJSONLine(lines[idx]); obj != nil {
			events = append(events, indexedEvent{idx: idx, obj: obj})
		}
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		markerPos := -1
		for pos := len(events) - 1; pos >= 0; pos-- {
			ev := events[pos]
			if asString(ev.obj["type"]) == "message" {
				msg := asMap(ev.obj["message"])
				if msg != nil && asString(msg["role"]) == "user" {
					utxt, _ := extractPiTextAndTools(msg["content"])
					if strings.Contains(utxt, marker) {
						markerPos = pos
						break
					}
				}
			}
		}
		if markerPos >= 0 {
			state.TurnStarted = true
			events = events[markerPos+1:]
		} else if len(events) > 0 {
			lookbackStart := startIdx - 1
			if lookbackStart >= len(lines) {
				lookbackStart = len(lines) - 1
			}
			lookbackFloor := startIdx - 25
			if lookbackFloor < 0 {
				lookbackFloor = 0
			}
			for idx := lookbackStart; idx >= lookbackFloor; idx-- {
				if strings.Contains(lines[idx], marker) {
					state.TurnStarted = true
					break
				}
			}
			if !state.TurnStarted {
				for _, ev := range events {
					if asString(ev.obj["type"]) == "message" {
						msg := asMap(ev.obj["message"])
						if msg != nil && asString(msg["role"]) == "user" {
							utxt, _ := extractPiTextAndTools(msg["content"])
							if trimmed := strings.TrimSpace(utxt); trimmed != "" {
								state.LastUserPrompt = trimmed
								if !isPeersBridgeUserInput(trimmed) {
									state.LocalUserInput = true
								}
							}
						}
					}
				}
				return state
			}
		} else {
			return state
		}
	} else {
		if len(events) == 0 {
			return state
		}
		state.TurnStarted = true
	}

	lastFinalText := ""
	lastFinalID := ""
	lastLive := ""
	working := false
	sawAssistant := false

	for _, ev := range events {
		if asString(ev.obj["type"]) != "message" {
			continue
		}
		msg := asMap(ev.obj["message"])
		if msg == nil {
			continue
		}
		role := asString(msg["role"])
		switch role {
		case "user", "toolResult":
			if role == "user" {
				utxt, _ := extractPiTextAndTools(msg["content"])
				if trimmed := strings.TrimSpace(utxt); trimmed != "" {
					state.LastUserPrompt = trimmed
					if !isPeersBridgeUserInput(trimmed) {
						state.LocalUserInput = true
					} else {
						state.LocalUserInput = false
					}
				}
			}
			working = true
			lastFinalText = ""
			lastFinalID = ""

		case "assistant":
			sawAssistant = true
			stopReason := strings.ToLower(strings.TrimSpace(asString(msg["stopReason"])))
			if stopReason == "" {
				stopReason = strings.ToLower(strings.TrimSpace(asString(msg["stop_reason"])))
			}
			text, tools := extractPiTextAndTools(msg["content"])
			if stopReason == "tooluse" || stopReason == "tool_use" || len(tools) > 0 {
				working = true
				lastFinalText = ""
				lastFinalID = ""
				if len(tools) > 0 {
					if tname := strings.TrimSpace(asString(tools[len(tools)-1]["name"])); tname != "" {
						lastLive = shortSummary(fmt.Sprintf("%s 실행 중", tname), 110)
					}
				}
			} else if text != "" {
				lastFinalText = text
				lastFinalID = "pi:" + formatStepID(ev.obj["id"], ev.idx)
				working = false
			}
		}
	}

	if !sawAssistant && state.TurnStarted && marker != "" {
		working = true
	}

	state.IsWorking = working
	state.LiveStatus = lastLive
	if !working && lastFinalText != "" && !state.LocalUserInput {
		state.FinalReply = lastFinalText
		state.FinalEventID = lastFinalID
	}
	return state
}

// ---------------------------------------------------------------------------
// Gemini CLI (`gemini`): ~/.gemini/tmp/*/chats/session-*.json
// ---------------------------------------------------------------------------

func findGeminiTranscript(home, sessionID, cwd string, snapshotAt time.Time, promptMarker string) string {
	root := filepath.Join(home, ".gemini", "tmp")
	if !isDir(root) {
		return ""
	}
	matches, _ := filepath.Glob(filepath.Join(root, "*", "chats", "session-*.json"))
	candidates := sortPathsByMtimeDesc(matches)
	if len(candidates) == 0 {
		return ""
	}

	sid := strings.TrimSpace(sessionID)
	if sid != "" {
		for _, cand := range candidates {
			if strings.Contains(filepath.Base(cand), sid) {
				return cand
			}
		}
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		limit := len(candidates)
		if limit > 12 {
			limit = 12
		}
		for _, cand := range candidates[:limit] {
			if !withinMarkerWindow(cand, snapshotAt) {
				continue
			}
			raw, err := os.ReadFile(cand)
			if err != nil {
				continue
			}
			if strings.Contains(string(raw), marker) {
				return cand
			}
		}
	}

	if normCWD := normalizeCWD(cwd); normCWD != "" {
		cwdBase := strings.ToLower(filepath.Base(normCWD))
		limit := len(candidates)
		if limit > 12 {
			limit = 12
		}
		for _, cand := range candidates[:limit] {
			projDir := filepath.Base(filepath.Dir(filepath.Dir(cand)))
			if strings.ToLower(projDir) == cwdBase {
				return cand
			}
		}
	}
	return ""
}

func readGeminiMessages(path string) ([]any, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, false
	}
	var data map[string]any
	if err := json.Unmarshal(raw, &data); err != nil || data == nil {
		return nil, false
	}
	msgs, ok := data["messages"].([]any)
	return msgs, ok
}

func geminiContentToText(content any) string {
	if s, ok := content.(string); ok {
		return strings.TrimSpace(s)
	}
	items := asSlice(content)
	if len(items) == 0 {
		return ""
	}
	var parts []string
	for _, raw := range items {
		switch x := raw.(type) {
		case string:
			if t := strings.TrimSpace(x); t != "" {
				parts = append(parts, t)
			}
		case map[string]any:
			if t := strings.TrimSpace(asString(x["text"])); t != "" {
				parts = append(parts, t)
			}
		}
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

func parseGeminiTranscript(path string, cursor Cursor, promptMarker string) State {
	raw, err := os.ReadFile(path)
	if err != nil {
		return State{Found: false, NextCursor: cursor}
	}
	var data map[string]any
	if err := json.Unmarshal(raw, &data); err != nil || data == nil {
		return State{Found: false, NextCursor: cursor}
	}

	nextCur := cursor
	nextCur.CLI = "gemini"
	nextCur.Path = path
	nextCur.Offset = int64(len(raw))

	msgs, ok := data["messages"].([]any)
	if !ok {
		return State{Found: true, NextCursor: nextCur}
	}
	nextCur.LineCount = len(msgs)
	nextCur.MessageCount = len(msgs)

	state := State{Found: true, NextCursor: nextCur}

	startIdx := cursor.MessageCount
	if startIdx == 0 && cursor.LineCount > 0 {
		startIdx = cursor.LineCount
	}
	if startIdx < 0 || startIdx > len(msgs) {
		startIdx = 0
	}

	sliceMsgs := make([]indexedEvent, 0, len(msgs)-startIdx)
	for idx := startIdx; idx < len(msgs); idx++ {
		if m := asMap(msgs[idx]); m != nil {
			sliceMsgs = append(sliceMsgs, indexedEvent{idx: idx, obj: m})
		}
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		markerPos := -1
		for pos := len(sliceMsgs) - 1; pos >= 0; pos-- {
			ev := sliceMsgs[pos]
			if asString(ev.obj["type"]) == "user" && strings.Contains(geminiContentToText(ev.obj["content"]), marker) {
				markerPos = pos
				break
			}
		}
		if markerPos >= 0 {
			state.TurnStarted = true
			sliceMsgs = sliceMsgs[markerPos+1:]
		} else if len(sliceMsgs) > 0 {
			lookbackStart := startIdx - 1
			if lookbackStart >= len(msgs) {
				lookbackStart = len(msgs) - 1
			}
			lookbackFloor := startIdx - 10
			if lookbackFloor < 0 {
				lookbackFloor = 0
			}
			for idx := lookbackStart; idx >= lookbackFloor; idx-- {
				m := asMap(msgs[idx])
				if m != nil && asString(m["type"]) == "user" && strings.Contains(geminiContentToText(m["content"]), marker) {
					state.TurnStarted = true
					break
				}
			}
			if !state.TurnStarted {
				for _, ev := range sliceMsgs {
					if asString(ev.obj["type"]) == "user" {
						if utxt := strings.TrimSpace(geminiContentToText(ev.obj["content"])); utxt != "" {
							state.LastUserPrompt = utxt
							if !isPeersBridgeUserInput(utxt) {
								state.LocalUserInput = true
							}
						}
					}
				}
				return state
			}
		} else {
			return state
		}
	} else {
		if len(sliceMsgs) == 0 {
			return state
		}
		state.TurnStarted = true
	}

	lastFinalText := ""
	lastFinalID := ""
	lastLive := ""
	working := false
	sawGemini := false

	for _, ev := range sliceMsgs {
		switch asString(ev.obj["type"]) {
		case "user":
			if utxt := strings.TrimSpace(geminiContentToText(ev.obj["content"])); utxt != "" {
				state.LastUserPrompt = utxt
				if !isPeersBridgeUserInput(utxt) {
					state.LocalUserInput = true
				} else {
					state.LocalUserInput = false
				}
			}
			working = true
			lastFinalText = ""
			lastFinalID = ""

		case "gemini":
			sawGemini = true
			tcalls := asSlice(ev.obj["toolCalls"])
			pendingTool := false
			if len(tcalls) > 0 {
				for _, rawTC := range tcalls {
					tc := asMap(rawTC)
					if tc == nil {
						continue
					}
					st := asString(tc["status"])
					if st != "success" && st != "error" && st != "cancelled" && st != "completed" {
						if _, hasResult := tc["result"]; !hasResult {
							pendingTool = true
						}
					}
				}
				if lastTC := asMap(tcalls[len(tcalls)-1]); lastTC != nil {
					if tname := strings.TrimSpace(asString(lastTC["name"])); tname != "" {
						lastLive = shortSummary(fmt.Sprintf("%s 실행 중", tname), 110)
					}
				}
			}
			text := geminiContentToText(ev.obj["content"])
			if pendingTool || (len(tcalls) > 0 && text == "") {
				working = true
				lastFinalText = ""
				lastFinalID = ""
			} else if text != "" {
				lastFinalText = text
				lastFinalID = "gemini:" + formatStepID(ev.obj["id"], ev.idx)
				working = false
			}
		}
	}

	if !sawGemini && state.TurnStarted && marker != "" {
		working = true
	}

	state.IsWorking = working
	state.LiveStatus = lastLive
	if !working && lastFinalText != "" && !state.LocalUserInput {
		state.FinalReply = lastFinalText
		state.FinalEventID = lastFinalID
	}
	return state
}
