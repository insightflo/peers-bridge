package connect

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func openRoutineTestDB(t *testing.T, dbPath string) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	var mode string
	if err := db.QueryRow("PRAGMA journal_mode=WAL").Scan(&mode); err != nil {
		t.Fatal(err)
	}
	if strings.ToLower(mode) != "wal" {
		t.Fatalf("journal_mode=%q want wal", mode)
	}
	return db
}

func execRoutineSQL(t *testing.T, db *sql.DB, query string, args ...any) {
	t.Helper()
	if _, err := db.Exec(query, args...); err != nil {
		t.Fatalf("exec %q: %v", query, err)
	}
}

func createFullRoutineSchema(t *testing.T, db *sql.DB) {
	t.Helper()
	execRoutineSQL(t, db, `CREATE TABLE projection_routine_runs (
		run_id TEXT PRIMARY KEY,
		routine_id TEXT,
		routine_name TEXT,
		agent_id TEXT,
		delivery_id TEXT,
		status TEXT,
		error TEXT,
		updated_at TEXT,
		created_at TEXT
	)`)
	execRoutineSQL(t, db, `CREATE TABLE routine_flow_steps (
		run_id TEXT,
		output TEXT,
		error TEXT,
		updated_at TEXT,
		created_at TEXT
	)`)
	execRoutineSQL(t, db, `CREATE TABLE projection_thread_messages (
		turn_id TEXT,
		author TEXT,
		message_json TEXT,
		item_type TEXT,
		ordinal INTEGER
	)`)
}

func insertFullRoutineRun(t *testing.T, db *sql.DB, runID, routineName, agentID, deliveryID, status, runErr, updatedAt string) {
	t.Helper()
	execRoutineSQL(t, db, `INSERT INTO projection_routine_runs
		(run_id, routine_id, routine_name, agent_id, delivery_id, status, error, updated_at, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		runID, "routine-"+runID, routineName, agentID, deliveryID, status, runErr, updatedAt, updatedAt)
}

func insertRoutineStep(t *testing.T, db *sql.DB, runID, output, stepErr, updatedAt string) {
	t.Helper()
	execRoutineSQL(t, db, `INSERT INTO routine_flow_steps (run_id, output, error, updated_at, created_at) VALUES (?, ?, ?, ?, ?)`,
		runID, output, stepErr, updatedAt, updatedAt)
}

func insertRoutineMessage(t *testing.T, db *sql.DB, turnID, messageJSON, itemType string, ordinal int) {
	t.Helper()
	execRoutineSQL(t, db, `INSERT INTO projection_thread_messages (turn_id, author, message_json, item_type, ordinal) VALUES (?, 'assistant', ?, ?, ?)`,
		turnID, messageJSON, itemType, ordinal)
}

func routineTestPaths(t *testing.T) (string, string, string) {
	t.Helper()
	root := t.TempDir()
	automationDir := filepath.Join(root, "automation")
	if err := os.MkdirAll(automationDir, 0700); err != nil {
		t.Fatal(err)
	}
	return root, automationDir, filepath.Join(root, "openbot.db")
}

func TestReadCompletedRoutineRunsWALSchemaAndFallback(t *testing.T) {
	_, automationDir, dbPath := routineTestPaths(t)
	writer := openRoutineTestDB(t, dbPath)
	defer writer.Close()
	createFullRoutineSchema(t, writer)

	insertFullRoutineRun(t, writer, "run-step", "Step Routine", "agent-a", "turn-step", "succeeded", "", "2026-12-08T00:00:01Z")
	insertRoutineStep(t, writer, "run-step", "\u200b step output \u2060", "", "2026-12-08T00:00:01Z")
	insertRoutineMessage(t, writer, "turn-step", `{"text":"message must not win"}`, "", 1)

	insertFullRoutineRun(t, writer, "run-message", "Message Routine", "agent-b", "turn-message", "succeeded", "", "2026-12-08T00:00:02Z")
	insertRoutineMessage(t, writer, "turn-message", `{"text":"older message"}`, "", 1)
	insertRoutineMessage(t, writer, "turn-message", `{"text":"message output"}`, "", 2)

	insertFullRoutineRun(t, writer, "run-quiet", "Quiet Routine", "agent-a", "turn-quiet", "succeeded", "", "2026-12-08T00:00:03Z")
	insertRoutineMessage(t, writer, "turn-quiet", `{"text":""}`, "routine_quiet_answer", 1)

	insertFullRoutineRun(t, writer, "run-quiet-json", "Quiet JSON Routine", "agent-a", "turn-quiet-json", "succeeded", "", "2026-12-08T00:00:04Z")
	insertRoutineMessage(t, writer, "turn-quiet-json", `{"itemType":"routine_quiet_answer","text":"ignored"}`, "", 1)

	insertFullRoutineRun(t, writer, "run-failed", "Failed Routine", "agent-b", "turn-failed", "failed", "boom", "2026-12-08T00:00:05Z")

	if !openBotRoutineDBExists(automationDir) {
		t.Fatal("openBotRoutineDBExists returned false for fixture DB")
	}
	runs := readCompletedRoutineRuns(automationDir, 50)
	if len(runs) != 5 {
		t.Fatalf("len(runs)=%d want 5: %+v", len(runs), runs)
	}
	gotIDs := make([]string, 0, len(runs))
	for _, run := range runs {
		gotIDs = append(gotIDs, run.RunID)
	}
	wantIDs := []string{"run-step", "run-message", "run-quiet", "run-quiet-json", "run-failed"}
	if strings.Join(gotIDs, ",") != strings.Join(wantIDs, ",") {
		t.Fatalf("run order=%v want %v", gotIDs, wantIDs)
	}
	if runs[0].Output != "step output" {
		t.Fatalf("step output=%q", runs[0].Output)
	}
	if runs[1].Output != "message output" {
		t.Fatalf("fallback output=%q", runs[1].Output)
	}
	if !runs[2].IsQuiet || !runs[3].IsQuiet {
		t.Fatalf("quiet markers not detected: %+v %+v", runs[2], runs[3])
	}
	if runs[4].Error != "boom" || runs[4].IsQuiet {
		t.Fatalf("failed run=%+v", runs[4])
	}
	if runs[0].RoutineName != "Step Routine" || runs[0].AgentID != "agent-a" || runs[0].DeliveryID != "turn-step" {
		t.Fatalf("first run metadata=%+v", runs[0])
	}
}

func TestReadCompletedRoutineRunsMissingAndVariableSchema(t *testing.T) {
	_, automationDir, _ := routineTestPaths(t)
	if got := readCompletedRoutineRuns(automationDir, 50); len(got) != 0 {
		t.Fatalf("missing db len=%d", len(got))
	}

	t.Run("minimal schema", func(t *testing.T) {
		_, automationDir, dbPath := routineTestPaths(t)
		writer := openRoutineTestDB(t, dbPath)
		defer writer.Close()
		execRoutineSQL(t, writer, `CREATE TABLE projection_routine_runs (run_id TEXT, agent_id TEXT, status TEXT)`)
		execRoutineSQL(t, writer, `INSERT INTO projection_routine_runs (run_id, agent_id, status) VALUES ('r1', 'agent-a', 'succeeded')`)
		runs := readCompletedRoutineRuns(automationDir, 50)
		if len(runs) != 1 || runs[0].RunID != "r1" || runs[0].RoutineName != "루틴" || !runs[0].IsQuiet {
			t.Fatalf("minimal schema runs=%+v", runs)
		}
	})

	t.Run("missing required column", func(t *testing.T) {
		_, automationDir, dbPath := routineTestPaths(t)
		writer := openRoutineTestDB(t, dbPath)
		defer writer.Close()
		execRoutineSQL(t, writer, `CREATE TABLE projection_routine_runs (run_id TEXT, status TEXT)`)
		execRoutineSQL(t, writer, `INSERT INTO projection_routine_runs (run_id, status) VALUES ('r1', 'succeeded')`)
		if got := readCompletedRoutineRuns(automationDir, 50); len(got) != 0 {
			t.Fatalf("missing required column len=%d", len(got))
		}
	})
}

func TestPollRoutineResultsSeedIncrementalRoutingAndState(t *testing.T) {
	_, automationDir, dbPath := routineTestPaths(t)
	writer := openRoutineTestDB(t, dbPath)
	defer writer.Close()
	createFullRoutineSchema(t, writer)
	insertFullRoutineRun(t, writer, "hist-1", "Old One", "agent-a", "", "succeeded", "", "2026-12-08T00:00:01Z")
	insertFullRoutineRun(t, writer, "hist-2", "Old Two", "agent-b", "", "succeeded", "", "2026-12-08T00:00:02Z")

	var mu sync.Mutex
	payloads := []map[string]any{}
	broker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/send-message" {
			w.WriteHeader(404)
			return
		}
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Errorf("decode send payload: %v", err)
		}
		mu.Lock()
		payloads = append(payloads, body)
		mu.Unlock()
		fmt.Fprint(w, `{"ok":true}`)
	}))
	defer broker.Close()

	stateDir := t.TempDir()
	hc := hub.New(config.Config{BrokerURL: broker.URL, BrokerAuth: "tok", Name: "OpenBot-Mac", StateDir: stateDir})
	if err := hc.SavePeerID("host-1"); err != nil {
		t.Fatal(err)
	}
	ob := NewOpenBotClient("", "", automationDir, "api")
	host := NewDynamicOpenBotHost(hc, ob, "OpenBot-Mac")
	host.RoutineStatePath = filepath.Join(t.TempDir(), "routine-state", "routine-reported-test.json")
	host.UpdateServed([]hub.ServedPeer{{ID: "child-1", Alias: "Alpha-Bot", AgentID: "agent-a"}})
	host.mu.Lock()
	host.agents = []openBotAgentInfo{{ID: "agent-a", Name: "Alpha"}, {ID: "agent-b", Name: "Beta"}}
	host.mu.Unlock()

	if sent := host.PollRoutineResults(context.Background()); sent != 0 {
		t.Fatalf("first-boot sent=%d want 0", sent)
	}
	mu.Lock()
	if len(payloads) != 0 {
		t.Fatalf("first-boot replayed payloads: %v", payloads)
	}
	mu.Unlock()
	stateBytes, err := os.ReadFile(host.RoutineStatePath)
	if err != nil {
		t.Fatal(err)
	}
	var state struct {
		Version  int      `json:"version"`
		Reported []string `json:"reported"`
	}
	if err := json.Unmarshal(stateBytes, &state); err != nil {
		t.Fatal(err)
	}
	if state.Version != 1 || strings.Join(state.Reported, ",") != "hist-1,hist-2" {
		t.Fatalf("seeded state=%+v", state)
	}
	st, err := os.Stat(host.RoutineStatePath)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0644 {
		t.Fatalf("routine state perm=%o want 644", st.Mode().Perm())
	}

	insertFullRoutineRun(t, writer, "run-new", "Morning", "agent-a", "", "succeeded", "", "2026-12-08T00:00:03Z")
	insertRoutineStep(t, writer, "run-new", "new output", "", "2026-12-08T00:00:03Z")
	if sent := host.PollRoutineResults(context.Background()); sent != 1 {
		t.Fatalf("incremental sent=%d want 1", sent)
	}
	mu.Lock()
	if len(payloads) != 1 {
		t.Fatalf("payload count=%d want 1", len(payloads))
	}
	successPayload := payloads[0]
	mu.Unlock()
	if successPayload["from_id"] != "child-1" || successPayload["to_id"] != "human" || successPayload["room_id"] != "direct:child-1" || successPayload["proactive"] != true {
		t.Fatalf("success routing payload=%v", successPayload)
	}
	if successPayload["text"] != "⏰ [루틴 완료 · Morning]\n\nnew output" {
		t.Fatalf("success text=%q", successPayload["text"])
	}

	insertFullRoutineRun(t, writer, "run-failed", "Broken", "agent-b", "", "error", "boom", "2026-12-08T00:00:04Z")
	if sent := host.PollRoutineResults(context.Background()); sent != 1 {
		t.Fatalf("failure sent=%d want 1", sent)
	}
	mu.Lock()
	if len(payloads) != 2 {
		t.Fatalf("payload count=%d want 2", len(payloads))
	}
	failurePayload := payloads[1]
	mu.Unlock()
	if failurePayload["from_id"] != "host-1" || failurePayload["room_id"] != "direct:host-1" || failurePayload["proactive"] != true {
		t.Fatalf("failure routing payload=%v", failurePayload)
	}
	if failurePayload["text"] != "⚠️ [루틴 실패 · Broken · Beta]\nboom" {
		t.Fatalf("failure text=%q", failurePayload["text"])
	}

	insertFullRoutineRun(t, writer, "run-quiet-skip", "Quiet", "agent-a", "turn-quiet-skip", "succeeded", "", "2026-12-08T00:00:05Z")
	insertRoutineMessage(t, writer, "turn-quiet-skip", `{"text":""}`, "routine_quiet_answer", 1)
	if sent := host.PollRoutineResults(context.Background()); sent != 0 {
		t.Fatalf("quiet sent=%d want 0", sent)
	}
	mu.Lock()
	if len(payloads) != 2 {
		t.Fatalf("quiet payload count=%d want 2", len(payloads))
	}
	mu.Unlock()

	host.ReportQuietRoutines = true
	insertFullRoutineRun(t, writer, "run-quiet-send", "Quiet Two", "agent-a", "turn-quiet-send", "succeeded", "", "2026-12-08T00:00:06Z")
	insertRoutineMessage(t, writer, "turn-quiet-send", `{"text":""}`, "routine_quiet_answer", 1)
	if sent := host.PollRoutineResults(context.Background()); sent != 1 {
		t.Fatalf("report-quiet sent=%d want 1", sent)
	}
	mu.Lock()
	quietPayload := payloads[len(payloads)-1]
	mu.Unlock()
	if !strings.Contains(quietPayload["text"].(string), "(이상 없음 · 조용히 완료)") {
		t.Fatalf("quiet text=%q", quietPayload["text"])
	}
}

func TestRoutineStateCapAtomicWrite(t *testing.T) {
	statePath := filepath.Join(t.TempDir(), "state", "routine.json")
	host := NewDynamicOpenBotHost(nil, nil, "OpenBot-Mac")
	host.RoutineStatePath = statePath
	for i := 0; i < 505; i++ {
		id := fmt.Sprintf("run-%03d", i)
		host.reportedRoutineOrder = append(host.reportedRoutineOrder, id)
		host.reportedRoutineSet[id] = true
	}
	host.markRoutineReportedLocked("run-new")
	if len(host.reportedRoutineOrder) != maxReportedRoutineIDs || len(host.reportedRoutineSet) != maxReportedRoutineIDs {
		t.Fatalf("state len order=%d set=%d", len(host.reportedRoutineOrder), len(host.reportedRoutineSet))
	}
	if host.reportedRoutineSet["run-000"] || host.reportedRoutineSet["run-005"] {
		t.Fatal("oldest ids were not evicted")
	}
	if !host.reportedRoutineSet["run-006"] || !host.reportedRoutineSet["run-new"] {
		t.Fatal("expected boundary and new ids missing")
	}
	b, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatal(err)
	}
	var state struct {
		Version  int      `json:"version"`
		Reported []string `json:"reported"`
	}
	if err := json.Unmarshal(b, &state); err != nil {
		t.Fatal(err)
	}
	if state.Version != 1 || len(state.Reported) != maxReportedRoutineIDs || state.Reported[len(state.Reported)-1] != "run-new" {
		t.Fatalf("state=%+v", state)
	}
	st, err := os.Stat(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0644 {
		t.Fatalf("perm=%o want 644", st.Mode().Perm())
	}
	entries, err := os.ReadDir(filepath.Dir(statePath))
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.Contains(entry.Name(), ".tmp") {
			t.Fatalf("temporary state file left behind: %s", entry.Name())
		}
	}
}

func TestRoutineHelpers(t *testing.T) {
	if got := safeRoutineStateAlias("OpenBot Mac/ö대표"); strings.ContainsAny(got, "/ö") {
		t.Fatalf("unsafe alias %q", got)
	}
	if safeRoutineStateAlias("오대표") != "openbot" {
		t.Fatalf("non-ascii alias=%q", safeRoutineStateAlias("오대표"))
	}
	if got := stripZeroWidth("\u200b\u200c\u200d\ufeff\u2060 hello \u200b"); got != "hello" {
		t.Fatalf("stripZeroWidth=%q", got)
	}
	long := strings.Repeat("가", 210)
	truncated := truncateRoutineText(long, 200)
	if !strings.HasSuffix(truncated, "\n\n… (이하 생략)") || len([]rune(strings.TrimSuffix(truncated, "\n\n… (이하 생략)"))) != 200 {
		t.Fatalf("truncated len/suffix invalid: %q", truncated)
	}
}
