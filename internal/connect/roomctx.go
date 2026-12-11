package connect

import (
	"fmt"
	"strconv"
	"strings"
	"sync"

	"github.com/insightflo/peers-bridge/internal/hub"
)

// RoomScope categorizes a peers-bridge chat room ID.
type RoomScope string

const (
	RoomScopeDirect    RoomScope = "direct"
	RoomScopeGroup     RoomScope = "group"
	RoomScopeTask      RoomScope = "task"
	RoomScopePeer      RoomScope = "peer"
	RoomScopeBroadcast RoomScope = "broadcast"
	RoomScopeOther     RoomScope = "other"
)

// RoomRef describes a normalized room context derived from a message or room ID.
type RoomRef struct {
	ID        string
	Scope     RoomScope
	Label     string
	Name      string
	TaskID    int64
	TaskTitle string
	Goal      string
}

// ClassifyRoomScope classifies roomID into a normalized RoomScope and human-readable label.
func ClassifyRoomScope(roomID string) (RoomScope, string) {
	roomID = strings.TrimSpace(roomID)
	switch {
	case roomID == "":
		return RoomScopeOther, ""
	case roomID == "all":
		return RoomScopeBroadcast, "Broadcast"
	case strings.HasPrefix(roomID, "direct:"):
		return RoomScopeDirect, "1:1 DM"
	case strings.HasPrefix(roomID, "grp:"):
		return RoomScopeGroup, "Group Chat"
	case strings.HasPrefix(roomID, "task:"):
		return RoomScopeTask, "Task Topic Room"
	case strings.HasPrefix(roomID, "peer:"):
		return RoomScopePeer, "Bot-to-Bot DM"
	default:
		return RoomScopeOther, ""
	}
}

// RoomRefFromMessage extracts room metadata from a hub.Message with an optional fallback room ID.
func RoomRefFromMessage(m hub.Message, fallbackRoomID string) RoomRef {
	roomID := strings.TrimSpace(m.RoomID)
	if roomID == "" {
		roomID = strings.TrimSpace(fallbackRoomID)
	}
	scope, label := ClassifyRoomScope(roomID)
	taskID := m.TaskID
	if taskID <= 0 && scope == RoomScopeTask {
		if parsed, err := strconv.ParseInt(strings.TrimSpace(strings.TrimPrefix(roomID, "task:")), 10, 64); err == nil && parsed > 0 {
			taskID = parsed
		}
	}
	goal := ""
	if m.Extra != nil {
		goal = strings.TrimSpace(m.Extra["room_goal"])
	}
	return RoomRef{
		ID:        roomID,
		Scope:     scope,
		Label:     label,
		Name:      strings.TrimSpace(m.RoomName),
		TaskID:    taskID,
		TaskTitle: strings.TrimSpace(m.TaskTitle),
		Goal:      goal,
	}
}

// FormatRoomContextHeader formats a concise room context header and, when switched,
// an explicit room-isolation notice so replies stay strictly within the current room.
func FormatRoomContextHeader(prev, curr RoomRef, switched bool, includeReplyFlag bool) string {
	currID := strings.TrimSpace(curr.ID)
	prevID := strings.TrimSpace(prev.ID)
	isSwitch := switched && prevID != "" && currID != "" && prevID != currID
	if !isSwitch && currID == "" {
		return ""
	}

	label := strings.TrimSpace(curr.Label)
	if label == "" && currID != "" {
		_, label = ClassifyRoomScope(currID)
	}

	var lines []string
	if currID != "" {
		header := ""
		if label != "" {
			header = fmt.Sprintf("[Room: %s (%s)]", currID, label)
		} else {
			header = fmt.Sprintf("[Room: %s]", currID)
		}
		title := strings.TrimSpace(curr.TaskTitle)
		if title == "" {
			title = strings.TrimSpace(curr.Name)
		}
		if title != "" {
			header += " · " + title
		}
		lines = append(lines, header)
	}

	if goal := strings.TrimSpace(curr.Goal); goal != "" {
		lines = append(lines, fmt.Sprintf("[ROOM GOAL: %s]", goal))
	}

	if isSwitch {
		currLabel := currID
		if label != "" {
			currLabel = currID + " · " + label
		}
		if includeReplyFlag {
			lines = append(lines, fmt.Sprintf(
				"[ROOM SWITCH: 이전 방(%s) → 현재 방(%s) — 이전 방 대화/작업 내용을 이 방 답장에 절대 섞지 말고, 오직 현재 방(%s) 맥락에만 응답하세요. 반드시 --room %s로 회신하세요.]",
				prevID, currLabel, currID, strconv.Quote(currID),
			))
		} else {
			lines = append(lines, fmt.Sprintf(
				"[ROOM SWITCH: 이전 방(%s) → 현재 방(%s) — 이전 방 대화/작업/결정 내용을 이 방 답장에 절대 섞지 말고, 오직 현재 방(%s) 맥락에만 응답하세요.]",
				prevID, currLabel, currID,
			))
		}
	}

	return strings.Join(lines, "\n")
}

// RoomContextTracker tracks the last committed room per agent key in a thread-safe manner.
// Begin observes without mutating; Commit advances state only after successful delivery.
type RoomContextTracker struct {
	mu       sync.RWMutex
	lastRoom map[string]string
}

// NewRoomContextTracker returns an initialized RoomContextTracker.
func NewRoomContextTracker() *RoomContextTracker {
	return &RoomContextTracker{
		lastRoom: make(map[string]string),
	}
}

// Begin observes the previous room for agentKey and reports whether roomID represents a room switch.
// It strictly does NOT mutate tracker state so failed turns never fabricate a switch on retry.
func (t *RoomContextTracker) Begin(agentKey, roomID string) (prevID string, switched bool) {
	if t == nil {
		return "", false
	}
	agentKey = strings.TrimSpace(agentKey)
	roomID = strings.TrimSpace(roomID)
	if agentKey == "" {
		return "", false
	}
	t.mu.RLock()
	prevID = t.lastRoom[agentKey]
	t.mu.RUnlock()
	switched = prevID != "" && roomID != "" && prevID != roomID
	return prevID, switched
}

// Commit records roomID as the last committed room for agentKey after successful handling/delivery.
func (t *RoomContextTracker) Commit(agentKey, roomID string) {
	if t == nil {
		return
	}
	agentKey = strings.TrimSpace(agentKey)
	roomID = strings.TrimSpace(roomID)
	if agentKey == "" || roomID == "" {
		return
	}
	t.mu.Lock()
	if t.lastRoom == nil {
		t.lastRoom = make(map[string]string)
	}
	t.lastRoom[agentKey] = roomID
	t.mu.Unlock()
}

// Reset clears the tracked last room for agentKey (e.g. on interrupt or session reset).
func (t *RoomContextTracker) Reset(agentKey string) {
	if t == nil {
		return
	}
	agentKey = strings.TrimSpace(agentKey)
	if agentKey == "" {
		return
	}
	t.mu.Lock()
	delete(t.lastRoom, agentKey)
	t.mu.Unlock()
}

// LastRoom returns the last committed room ID for agentKey, or "" if none.
func (t *RoomContextTracker) LastRoom(agentKey string) string {
	if t == nil {
		return ""
	}
	agentKey = strings.TrimSpace(agentKey)
	if agentKey == "" {
		return ""
	}
	t.mu.RLock()
	id := t.lastRoom[agentKey]
	t.mu.RUnlock()
	return id
}
