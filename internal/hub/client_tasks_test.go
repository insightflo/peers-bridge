package hub

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"unicode/utf8"
)

func boolPtr(v bool) *bool { return &v }

func TestMessageAdditiveFieldsJSONRoundTrip(t *testing.T) {
	orig := Message{
		ID:        101,
		FromID:    "human-1",
		ToID:      "bot-1",
		RoomID:    "task:42",
		RoomName:  "Core Architecture",
		TaskID:    42,
		TaskTitle: "Build RoomContextTracker",
		Text:      "hello",
		Extra:     map[string]string{"room_goal": "stay local"},
	}

	raw, err := json.Marshal(orig)
	if err != nil {
		t.Fatalf("marshal failed: %v", err)
	}
	s := string(raw)
	for _, want := range []string{`"room_name":"Core Architecture"`, `"task_id":42`, `"task_title":"Build RoomContextTracker"`} {
		if !strings.Contains(s, want) {
			t.Fatalf("expected JSON %s to contain %s", s, want)
		}
	}
	if strings.Contains(s, "room_goal") {
		t.Fatalf("Extra must remain json:\"-\", got %s", s)
	}

	var decoded Message
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("unmarshal failed: %v", err)
	}
	if decoded.RoomName != orig.RoomName || decoded.TaskID != orig.TaskID || decoded.TaskTitle != orig.TaskTitle {
		t.Fatalf("round-trip mismatch: got %+v", decoded)
	}

	// Zero-value additive fields must be omitted for backward compatibility.
	minimal := Message{ID: 1, FromID: "a", ToID: "b", RoomID: "direct:b", Text: "hi"}
	minRaw, err := json.Marshal(minimal)
	if err != nil {
		t.Fatalf("marshal minimal failed: %v", err)
	}
	minStr := string(minRaw)
	for _, forbidden := range []string{`"room_name"`, `"task_id"`, `"task_title"`} {
		if strings.Contains(minStr, forbidden) {
			t.Fatalf("expected %s to be omitted when empty, got %s", forbidden, minStr)
		}
	}
}

func TestSplitTaskFromRoomPrimaryAndFallback(t *testing.T) {
	t.Run("primary endpoint full payload", func(t *testing.T) {
		var gotBody map[string]any
		var gotPath string
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			gotPath = r.URL.Path
			if r.Method != http.MethodPost {
				t.Errorf("method=%s", r.Method)
			}
			_ = json.NewDecoder(r.Body).Decode(&gotBody)
			w.WriteHeader(http.StatusCreated)
			fmt.Fprint(w, `{
				"ok": true,
				"task": {"id": 77, "title": "Split Job", "status": "in_progress", "room_id": "task:77", "assignees": ["bot-1"]},
				"room": {"id": "task:77", "name": "Split Job", "members": ["bot-1"], "bot_relay": true},
				"source_room_id": "grp:eng",
				"context_count": 3,
				"dispatched": [501, 502],
				"briefing_message_id": 501,
				"source_notice_id": 503
			}`)
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()

		res, err := c.SplitTaskFromRoom(context.Background(), SplitTaskFromRoomRequest{
			SourceRoomID:         "grp:eng",
			Title:                "Split Job",
			Assignees:            []string{"bot-1"},
			ContextMode:          "from_message",
			RecentCount:          5,
			AnchorMessageID:      123,
			NotifyBots:           boolPtr(false),
			SkipRequesterTrigger: true,
			PostSourceNotice:     boolPtr(false),
			FromID:               "human-1",
			Priority:             "high",
		})
		if err != nil {
			t.Fatalf("SplitTaskFromRoom error: %v", err)
		}
		if gotPath != "/tasks/split-from-room" {
			t.Fatalf("path=%q", gotPath)
		}
		if gotBody["source_room_id"] != "grp:eng" || gotBody["skip_requester_trigger"] != true {
			t.Fatalf("unexpected request body: %+v", gotBody)
		}
		if gotBody["notify_bots"] != false || gotBody["post_source_notice"] != false {
			t.Fatalf("explicit false booleans were not serialized: %+v", gotBody)
		}
		if !res.OK || res.Task.ID != 77 || res.Room.ID != "task:77" || res.ContextCount != 3 || res.BriefingMessageID != 501 {
			t.Fatalf("unexpected result: %+v", res)
		}
		if res.SourceNoticeID == nil || *res.SourceNoticeID != 503 {
			t.Fatalf("unexpected source_notice_id: %v", res.SourceNoticeID)
		}
	})

	for _, status := range []int{http.StatusNotFound, http.StatusMethodNotAllowed} {
		t.Run(fmt.Sprintf("fallback on %d", status), func(t *testing.T) {
			var paths []string
			ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				paths = append(paths, r.URL.Path)
				if r.URL.Path == "/tasks/split-from-room" {
					w.WriteHeader(status)
					fmt.Fprint(w, `{"error":"not_found"}`)
					return
				}
				w.WriteHeader(http.StatusCreated)
				fmt.Fprint(w, `{"ok":true,"task":{"id":88,"title":"Fallback"},"room":{"id":"task:88","name":"Fallback"},"source_room_id":"direct:bot-1"}`)
			}))
			defer ts.Close()

			c := testClient(ts.URL)
			defer c.close()

			res, err := c.SplitTaskFromRoom(context.Background(), SplitTaskFromRoomRequest{SourceRoomID: "direct:bot-1"})
			if err != nil {
				t.Fatalf("fallback failed: %v", err)
			}
			if len(paths) != 2 || paths[0] != "/tasks/split-from-room" || paths[1] != "/api/tasks/split-from-room" {
				t.Fatalf("unexpected call sequence: %v", paths)
			}
			if res.Task.ID != 88 || res.Room.ID != "task:88" {
				t.Fatalf("unexpected fallback result: %+v", res)
			}
		})
	}

	t.Run("no fallback on 400 and validation error", func(t *testing.T) {
		var calls int
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls++
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, `{"error":"no assignees"}`)
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()

		if _, err := c.SplitTaskFromRoom(context.Background(), SplitTaskFromRoomRequest{}); err == nil {
			t.Fatal("expected error for empty source_room_id")
		}
		if calls != 0 {
			t.Fatalf("validation should fail before HTTP call, got %d calls", calls)
		}
		_, err := c.SplitTaskFromRoom(context.Background(), SplitTaskFromRoomRequest{SourceRoomID: "direct:bot-1"})
		if !IsHTTPStatus(err, http.StatusBadRequest) {
			t.Fatalf("expected 400 HTTPError, got %v", err)
		}
		if calls != 1 {
			t.Fatalf("must not fallback on 400, got %d calls", calls)
		}
	})
}

func TestListRoomsShapesAndErrors(t *testing.T) {
	t.Run("wrapped rooms object", func(t *testing.T) {
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet || r.URL.Path != "/api/rooms" {
				t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			}
			fmt.Fprint(w, `{"rooms":[{"id":"grp:alpha","name":"Alpha","members":["bot-1"],"bot_relay":true}]}`)
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()

		rooms, err := c.ListRooms(context.Background())
		if err != nil {
			t.Fatalf("ListRooms failed: %v", err)
		}
		if len(rooms) != 1 || rooms[0].ID != "grp:alpha" || rooms[0].Name != "Alpha" || !rooms[0].BotRelay {
			t.Fatalf("unexpected rooms: %+v", rooms)
		}
	})

	t.Run("bare array", func(t *testing.T) {
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			fmt.Fprint(w, `[{"id":"task:5","name":"Task 5"}]`)
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()

		rooms, err := c.ListRooms(context.Background())
		if err != nil {
			t.Fatalf("ListRooms bare array failed: %v", err)
		}
		if len(rooms) != 1 || rooms[0].ID != "task:5" {
			t.Fatalf("unexpected rooms: %+v", rooms)
		}
	})

	t.Run("http error", func(t *testing.T) {
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusForbidden)
			fmt.Fprint(w, `{"error":"forbidden"}`)
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()

		if _, err := c.ListRooms(context.Background()); !IsHTTPStatus(err, http.StatusForbidden) {
			t.Fatalf("expected 403 error, got %v", err)
		}
	})
}

func TestSetChildActivitiesPayloadShapeAndTruncation(t *testing.T) {
	var gotPayload map[string]any
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/activity" {
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
		}
		if err := json.NewDecoder(r.Body).Decode(&gotPayload); err != nil {
			t.Errorf("decode payload: %v", err)
		}
		fmt.Fprint(w, `{"ok":true}`)
	}))
	defer ts.Close()

	c := testClient(ts.URL)
	defer c.close()

	longDetail := strings.Repeat("가", 150)
	err := c.SetChildActivities(context.Background(), "host-1", "working", longDetail, []ChildActivityUpdate{
		{ID: "child-1", Activity: "working", Detail: longDetail},
		{ID: "child-2", Activity: "idle", Detail: "should-be-cleared"},
		{ID: "", Activity: "working", Detail: "ignored"},
	})
	if err != nil {
		t.Fatalf("SetChildActivities failed: %v", err)
	}
	if gotPayload["id"] != "host-1" || gotPayload["activity"] != "working" {
		t.Fatalf("unexpected host payload: %+v", gotPayload)
	}
	if hostDet, _ := gotPayload["activity_detail"].(string); utf8.RuneCountInString(hostDet) != 120 {
		t.Fatalf("expected host detail truncated to 120 runes, got %d", utf8.RuneCountInString(hostDet))
	}

	childObj, ok := gotPayload["child_activities"].(map[string]any)
	if !ok {
		t.Fatalf("child_activities must be a JSON object, got %T (%v)", gotPayload["child_activities"], gotPayload["child_activities"])
	}
	if len(childObj) != 2 {
		t.Fatalf("expected 2 valid children, got %+v", childObj)
	}
	ch1 := childObj["child-1"].(map[string]any)
	if ch1["activity"] != "working" || utf8.RuneCountInString(ch1["detail"].(string)) != 120 {
		t.Fatalf("unexpected child-1: %+v", ch1)
	}
	ch2 := childObj["child-2"].(map[string]any)
	if ch2["activity"] != "idle" || ch2["detail"] != "" {
		t.Fatalf("idle child must clear detail, got %+v", ch2)
	}

	// Missing hostID and empty peerID must return error.
	if err := c.SetChildActivities(context.Background(), "", "working", "x", nil); err == nil {
		t.Fatal("expected error when hostID and client peerID are both empty")
	}
}

func TestTaskFollowupPrimaryAndFallback(t *testing.T) {
	t.Run("primary endpoint", func(t *testing.T) {
		var gotPath string
		var gotBody map[string]any
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			gotPath = r.URL.Path
			_ = json.NewDecoder(r.Body).Decode(&gotBody)
			fmt.Fprint(w, `{"ok":true}`)
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()

		if err := c.TaskFollowup(context.Background(), 19, "bot-1", "please continue"); err != nil {
			t.Fatalf("TaskFollowup error: %v", err)
		}
		if gotPath != "/api/tasks/19/followup" || gotBody["from_id"] != "bot-1" || gotBody["text"] != "please continue" {
			t.Fatalf("unexpected request: path=%q body=%+v", gotPath, gotBody)
		}
	})

	for _, status := range []int{http.StatusNotFound, http.StatusMethodNotAllowed} {
		t.Run(fmt.Sprintf("fallback on %d", status), func(t *testing.T) {
			var fallbackBody SendMessageRequest
			var paths []string
			ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				paths = append(paths, r.URL.Path)
				if r.URL.Path == "/api/tasks/25/followup" {
					w.WriteHeader(status)
					fmt.Fprint(w, `{"error":"unsupported"}`)
					return
				}
				if r.URL.Path == "/send-message" {
					_ = json.NewDecoder(r.Body).Decode(&fallbackBody)
					fmt.Fprint(w, `{"ok":true}`)
					return
				}
				w.WriteHeader(http.StatusNotFound)
			}))
			defer ts.Close()

			c := testClient(ts.URL)
			defer c.close()

			if err := c.TaskFollowup(context.Background(), 25, "bot-2", "follow-up note"); err != nil {
				t.Fatalf("TaskFollowup fallback error: %v", err)
			}
			if len(paths) != 2 || paths[0] != "/api/tasks/25/followup" || paths[1] != "/send-message" {
				t.Fatalf("unexpected paths: %v", paths)
			}
			if fallbackBody.FromID != "bot-2" || fallbackBody.RoomID != "task:25" || fallbackBody.Text != "follow-up note" {
				t.Fatalf("unexpected fallback SendMessageRequest: %+v", fallbackBody)
			}
		})
	}

	t.Run("validation and non-fallback error", func(t *testing.T) {
		var calls int
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls++
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, `{"error":"bad request"}`)
		}))
		defer ts.Close()

		c := testClient(ts.URL)
		defer c.close()

		if err := c.TaskFollowup(context.Background(), 0, "bot-1", "hi"); err == nil {
			t.Fatal("expected error for taskID <= 0")
		}
		if err := c.TaskFollowup(context.Background(), 1, "bot-1", "   "); err == nil {
			t.Fatal("expected error for empty text")
		}
		if calls != 0 {
			t.Fatalf("expected 0 HTTP calls on validation failures, got %d", calls)
		}
		err := c.TaskFollowup(context.Background(), 1, "bot-1", "hi")
		if !IsHTTPStatus(err, http.StatusBadRequest) || calls != 1 {
			t.Fatalf("expected 400 without fallback, err=%v calls=%d", err, calls)
		}
	})
}
