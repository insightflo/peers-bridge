package transcripts

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func findAgyTranscript(
	home string,
	conversationID string,
	cwd string,
	snapshotAt time.Time,
	promptMarker string,
	allowRecentFallback bool,
) string {
	brainRoot := filepath.Join(home, ".gemini", "antigravity-cli", "brain")
	cid := strings.TrimSpace(conversationID)
	if cid != "" {
		direct := filepath.Join(brainRoot, cid, ".system_generated", "logs", "transcript.jsonl")
		if isRegularFile(direct) {
			return direct
		}
	}

	if !isDir(brainRoot) {
		return ""
	}
	matches, _ := filepath.Glob(filepath.Join(brainRoot, "*", ".system_generated", "logs", "transcript.jsonl"))
	candidates := sortPathsByMtimeDesc(matches)
	if len(candidates) == 0 {
		return ""
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		limit := len(candidates)
		if limit > 8 {
			limit = 8
		}
		for _, cand := range candidates[:limit] {
			if !withinMarkerWindow(cand, snapshotAt) {
				continue
			}
			tail := readFileTail(cand, 32768)
			if strings.Contains(tail, marker) {
				return cand
			}
		}
		return ""
	}

	// If an explicit conversationID was requested but not found on disk yet,
	// do not attach to an unrelated conversation's transcript.
	if cid != "" {
		return ""
	}

	rawCWD := strings.TrimSpace(cwd)
	normCWD := normalizeCWD(rawCWD)
	if normCWD != "" || rawCWD != "" {
		limit := len(candidates)
		if limit > 12 {
			limit = 12
		}
		for _, cand := range candidates[:limit] {
			if agyTranscriptMatchesCWD(cand, normCWD, rawCWD) {
				return cand
			}
		}
	}

	if allowRecentFallback {
		return candidates[0]
	}
	return ""
}

func agyTranscriptMatchesCWD(transcriptPath, normCWD, rawCWD string) bool {
	head := readFileHead(transcriptPath, 32768)
	if containsCWD(head, normCWD, rawCWD) {
		return true
	}
	tail := readFileTail(transcriptPath, 32768)
	if containsCWD(tail, normCWD, rawCWD) {
		return true
	}
	// Check optional sibling brain-dir metadata files if present.
	brainDir := filepath.Dir(filepath.Dir(filepath.Dir(transcriptPath)))
	for _, name := range []string{"metadata.json", "conversation.json"} {
		meta := readFileHead(filepath.Join(brainDir, name), 16384)
		if containsCWD(meta, normCWD, rawCWD) {
			return true
		}
	}
	return false
}

func containsCWD(haystack, normCWD, rawCWD string) bool {
	if haystack == "" {
		return false
	}
	if normCWD != "" && strings.Contains(haystack, normCWD) {
		return true
	}
	if rawCWD != "" && rawCWD != normCWD && strings.Contains(haystack, rawCWD) {
		return true
	}
	return false
}

func readFullJSONLLine(compactPath string, lineIdx int) map[string]any {
	if lineIdx < 0 {
		return nil
	}
	fullPath := filepath.Join(filepath.Dir(compactPath), "transcript_full.jsonl")
	if !isRegularFile(fullPath) {
		return nil
	}
	f, err := os.Open(fullPath)
	if err != nil {
		return nil
	}
	defer f.Close()

	reader := bufio.NewReaderSize(f, 64*1024)
	for idx := 0; ; idx++ {
		raw, err := reader.ReadString('\n')
		if idx == lineIdx {
			if raw != "" {
				return parseJSONLine(raw)
			}
			return nil
		}
		if err != nil {
			if err == io.EOF {
				return nil
			}
			return nil
		}
	}
}

func hasTruncatedField(obj map[string]any, field string) bool {
	trunc := asSlice(obj["truncated_fields"])
	for _, item := range trunc {
		if asString(item) == field {
			return true
		}
	}
	return false
}

func agyEventContent(compactPath string, lineIdx int, obj map[string]any) string {
	content := asString(obj["content"])
	if hasTruncatedField(obj, "content") {
		if fullObj := readFullJSONLLine(compactPath, lineIdx); fullObj != nil {
			if fullContent, ok := fullObj["content"].(string); ok {
				content = fullContent
			}
		}
	}
	return content
}

func extractAgyLiveStatus(toolCalls []any) string {
	for i := len(toolCalls) - 1; i >= 0; i-- {
		call := asMap(toolCalls[i])
		if call == nil {
			continue
		}
		name := strings.TrimSpace(asString(call["name"]))
		if name == "" {
			name = strings.TrimSpace(asString(call["function"]))
		}

		rawArgs := call["arguments"]
		if rawArgs == nil {
			rawArgs = call["args"]
		}
		args := asMap(rawArgs)
		if args == nil {
			if s, ok := rawArgs.(string); ok && strings.TrimSpace(s) != "" {
				var parsed map[string]any
				if json.Unmarshal([]byte(s), &parsed) == nil {
					args = parsed
				}
			}
		}
		if args == nil {
			args = map[string]any{}
		}

		if name == "update_steps" {
			if rawSteps := asSlice(args["steps"]); rawSteps != nil {
				validCount := 0
				doneCount := 0
				inProg := ""
				for _, item := range rawSteps {
					step := asMap(item)
					if step == nil {
						continue
					}
					validCount++
					status := strings.TrimSpace(asString(step["status"]))
					if status == "done" {
						doneCount++
					} else if status == "in_progress" && inProg == "" {
						inProg = strings.TrimSpace(asString(step["title"]))
					}
				}
				if inProg != "" {
					return shortSummary(fmt.Sprintf("%d/%d단계 · %s", doneCount, validCount, inProg), 110)
				}
				if validCount > 0 {
					return shortSummary(fmt.Sprintf("%d/%d단계 진행 중", doneCount, validCount), 110)
				}
			}
		}

		summary := strings.TrimSpace(asString(args["toolSummary"]))
		if summary == "" {
			summary = strings.TrimSpace(asString(args["Description"]))
		}
		if summary != "" {
			return shortSummary(summary, 110)
		}

		pathArg := strings.TrimSpace(asString(args["Path"]))
		if name != "" && pathArg != "" {
			return shortSummary(fmt.Sprintf("%s: %s", name, filepath.Base(pathArg)), 110)
		}
		if name != "" {
			return shortSummary(fmt.Sprintf("%s 실행 중", name), 110)
		}
	}
	return ""
}

type indexedEvent struct {
	idx int
	obj map[string]any
}

func parseAgyTranscript(path string, cursor Cursor, promptMarker string) State {
	lines := readJSONLLines(path)
	var fileSize int64
	if fi, err := os.Stat(path); err == nil {
		fileSize = fi.Size()
	}

	nextCur := cursor
	nextCur.CLI = "agy"
	nextCur.Path = path
	nextCur.Offset = fileSize
	nextCur.LineCount = len(lines)
	nextCur.MessageCount = len(lines)

	state := State{
		Found:      true,
		NextCursor: nextCur,
	}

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

	// Scan every USER_INPUT event after the cursor before marker filtering so
	// background follow-up privacy checks can distinguish the single original
	// peers-bridge prompt from any later/local input.
	for _, ev := range events {
		if asString(ev.obj["type"]) != "USER_INPUT" {
			continue
		}
		uText := strings.TrimSpace(agyEventContent(path, ev.idx, ev.obj))
		state.SawUserInput = true
		state.UserInputCount++
		if uText != "" {
			state.LastUserPrompt = uText
			if !isPeersBridgeUserInput(uText) {
				state.SawLocalUserInput = true
			}
		}
	}

	marker := normalizePromptMarker(promptMarker)
	if marker != "" {
		markerPos := -1
		for pos := len(events) - 1; pos >= 0; pos-- {
			ev := events[pos]
			if asString(ev.obj["type"]) == "USER_INPUT" {
				content := agyEventContent(path, ev.idx, ev.obj)
				if strings.Contains(content, marker) {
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
				if obj != nil && asString(obj["type"]) == "USER_INPUT" {
					if strings.Contains(agyEventContent(path, idx, obj), marker) {
						state.TurnStarted = true
						break
					}
				}
			}
			if !state.TurnStarted {
				// Record local user input if a non-peers-bridge USER_INPUT happened after cursor.
				for _, ev := range events {
					if asString(ev.obj["type"]) == "USER_INPUT" {
						uText := strings.TrimSpace(agyEventContent(path, ev.idx, ev.obj))
						if uText != "" {
							state.LastUserPrompt = uText
							if !isPeersBridgeUserInput(uText) {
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
	sawAnyResponse := false

	for _, ev := range events {
		etype := asString(ev.obj["type"])
		switch etype {
		case "USER_INPUT":
			uText := strings.TrimSpace(agyEventContent(path, ev.idx, ev.obj))
			if uText != "" {
				state.LastUserPrompt = uText
				if !isPeersBridgeUserInput(uText) {
					state.LocalUserInput = true
				} else {
					state.LocalUserInput = false
				}
			}
			working = true
			lastFinalText = ""
			lastFinalID = ""

		case "PLANNER_RESPONSE":
			sawAnyResponse = true
			tcalls := asSlice(ev.obj["tool_calls"])
			if len(tcalls) == 0 {
				tcalls = asSlice(ev.obj["toolCalls"])
			}
			if len(tcalls) > 0 {
				working = true
				lastFinalText = ""
				lastFinalID = ""
				if st := extractAgyLiveStatus(tcalls); st != "" {
					lastLive = st
				}
			} else {
				text := strings.TrimSpace(agyEventContent(path, ev.idx, ev.obj))
				if text != "" {
					lastFinalText = text
					lastFinalID = "agy:" + formatStepID(ev.obj["step_index"], ev.idx)
					working = false
				}
			}

		case "GENERIC", "SYSTEM_MESSAGE", "TOOL_RESULT":
			if sawAnyResponse || state.TurnStarted {
				working = true
				lastFinalText = ""
				lastFinalID = ""
			}
		}
	}

	if !sawAnyResponse && state.TurnStarted && marker != "" {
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
