package hub

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"

	"github.com/insightflo/peers-bridge/internal/textutil"
)

// SplitTaskFromRoomRequest configures POST /tasks/split-from-room.
type SplitTaskFromRoomRequest struct {
	SourceRoomID         string   `json:"source_room_id"`
	Title                string   `json:"title,omitempty"`
	Assignees            []string `json:"assignees,omitempty"`
	ContextMode          string   `json:"context_mode,omitempty"`
	RecentCount          int      `json:"recent_count,omitempty"`
	AnchorMessageID      int64    `json:"anchor_message_id,omitempty"`
	MessageIDs           []int64  `json:"message_ids,omitempty"`
	NotifyBots           *bool    `json:"notify_bots,omitempty"`
	SkipRequesterTrigger bool     `json:"skip_requester_trigger,omitempty"`
	PostSourceNotice     *bool    `json:"post_source_notice,omitempty"`
	FromID               string   `json:"from_id,omitempty"`
	Priority             string   `json:"priority,omitempty"`
}

// ChatRoomSummary represents a chat room returned by GET /api/rooms or split responses.
type ChatRoomSummary struct {
	ID        string   `json:"id"`
	Name      string   `json:"name"`
	Members   []string `json:"members,omitempty"`
	BotRelay  bool     `json:"bot_relay,omitempty"`
	CreatedAt string   `json:"created_at,omitempty"`
	UpdatedAt string   `json:"updated_at,omitempty"`
}

// SplitTaskFromRoomResult is the response payload from POST /tasks/split-from-room.
type SplitTaskFromRoomResult struct {
	OK                bool            `json:"ok"`
	Task              Task            `json:"task"`
	Room              ChatRoomSummary `json:"room"`
	SourceRoomID      string          `json:"source_room_id"`
	ContextCount      int             `json:"context_count"`
	Dispatched        []int64         `json:"dispatched"`
	BriefingMessageID int64           `json:"briefing_message_id"`
	SourceNoticeID    *int64          `json:"source_notice_id,omitempty"`
}

// ChildActivityUpdate represents one child peer's activity inside a host batch update.
type ChildActivityUpdate struct {
	ID       string `json:"id"`
	Activity string `json:"activity"`
	Detail   string `json:"detail,omitempty"`
}

func (c *Client) postJSONWith404Or405Fallback(ctx context.Context, primaryPath, fallbackPath string, body any, out any) error {
	headers := c.headers(body != nil)
	b, err := c.do(ctx, "POST", primaryPath, body, headers)
	if err != nil {
		if !IsHTTPStatus(err, http.StatusNotFound) && !IsHTTPStatus(err, http.StatusMethodNotAllowed) {
			return err
		}
		b, err = c.do(ctx, "POST", fallbackPath, body, headers)
		if err != nil {
			return err
		}
	}
	return decodeJSONBody(b, out)
}

// SplitTaskFromRoom splits a source chat room into a dedicated task topic room (task:<id>).
// It posts to /tasks/split-from-room and falls back to /api/tasks/split-from-room only on 404/405.
func (c *Client) SplitTaskFromRoom(ctx context.Context, req SplitTaskFromRoomRequest) (SplitTaskFromRoomResult, error) {
	req.SourceRoomID = strings.TrimSpace(req.SourceRoomID)
	if req.SourceRoomID == "" {
		return SplitTaskFromRoomResult{}, errors.New("source_room_id is required")
	}
	req.Title = strings.TrimSpace(req.Title)
	req.ContextMode = strings.TrimSpace(req.ContextMode)
	req.FromID = strings.TrimSpace(req.FromID)
	req.Priority = strings.TrimSpace(req.Priority)

	var out SplitTaskFromRoomResult
	err := c.postJSONWith404Or405Fallback(ctx, "/tasks/split-from-room", "/api/tasks/split-from-room", req, &out)
	if err != nil {
		return SplitTaskFromRoomResult{}, err
	}
	return out, nil
}

// ListRooms fetches the broker's chat room list via GET /api/rooms.
// It accepts either {"rooms":[...]} or a bare JSON array [...].
func (c *Client) ListRooms(ctx context.Context) ([]ChatRoomSummary, error) {
	b, err := c.do(ctx, "GET", "/api/rooms", nil, c.headers(false))
	if err != nil {
		return nil, err
	}
	trimmed := bytes.TrimSpace(b)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil, nil
	}
	if trimmed[0] == '[' {
		var arr []ChatRoomSummary
		if err := json.Unmarshal(trimmed, &arr); err != nil {
			return nil, err
		}
		return arr, nil
	}
	var obj struct {
		Rooms []ChatRoomSummary `json:"rooms"`
	}
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return nil, err
	}
	return obj.Rooms, nil
}

// SetChildActivities reports host and child peer activities in a single POST /activity
// request using the broker's child_activities object payload.
func (c *Client) SetChildActivities(ctx context.Context, hostID, hostActivity, hostDetail string, children []ChildActivityUpdate) error {
	hostID = strings.TrimSpace(hostID)
	if hostID == "" {
		hostID = strings.TrimSpace(c.PeerID())
	}
	if hostID == "" {
		return errors.New("host peer id is required")
	}

	payload := map[string]any{
		"id": hostID,
	}
	hostActivity = strings.TrimSpace(hostActivity)
	if hostActivity != "" {
		detail := ""
		if hostActivity != "idle" {
			detail = textutil.TruncateRunes(hostDetail, 120)
		}
		payload["activity"] = hostActivity
		payload["activity_detail"] = detail
	}

	childMap := make(map[string]map[string]string, len(children))
	for _, ch := range children {
		id := strings.TrimSpace(ch.ID)
		act := strings.TrimSpace(ch.Activity)
		if id == "" || act == "" {
			continue
		}
		det := ""
		if act != "idle" {
			det = textutil.TruncateRunes(ch.Detail, 120)
		}
		childMap[id] = map[string]string{
			"activity": act,
			"detail":   det,
		}
	}
	payload["child_activities"] = childMap

	var out map[string]any
	return c.JSON(ctx, "POST", "/activity", payload, &out)
}

// TaskFollowup posts a follow-up instruction to a task via POST /api/tasks/<id>/followup.
// If the broker returns 404 or 405, it falls back to SendMessageAs in room task:<id>.
func (c *Client) TaskFollowup(ctx context.Context, taskID int64, fromID, text string) error {
	if taskID <= 0 {
		return errors.New("task id must be positive")
	}
	text = strings.TrimSpace(text)
	if text == "" {
		return errors.New("followup text is required")
	}
	fromID = strings.TrimSpace(fromID)
	if fromID == "" {
		fromID = strings.TrimSpace(c.PeerID())
	}

	body := map[string]any{
		"text": text,
	}
	if fromID != "" {
		body["from_id"] = fromID
	}

	path := fmt.Sprintf("/api/tasks/%d/followup", taskID)
	err := c.JSON(ctx, "POST", path, body, nil)
	if err == nil {
		return nil
	}
	if !IsHTTPStatus(err, http.StatusNotFound) && !IsHTTPStatus(err, http.StatusMethodNotAllowed) {
		return err
	}
	_, fallbackErr := c.SendMessageAs(ctx, fromID, "human", fmt.Sprintf("task:%d", taskID), text, false, nil)
	return fallbackErr
}
