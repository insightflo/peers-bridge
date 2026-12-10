package connect

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"unicode"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
	_ "modernc.org/sqlite"
)

const (
	defaultRoutineMaxChars = 4000
	maxReportedRoutineIDs  = 500
)

type openBotRoutineRun struct {
	RunID       string
	RoutineID   string
	RoutineName string
	AgentID     string
	AgentName   string
	DeliveryID  string
	Status      string
	Output      string
	Error       string
	IsQuiet     bool
	UpdatedAt   string
}

func openBotRoutineDBPath(automationDir string) string {
	automationDir = strings.TrimSpace(automationDir)
	if automationDir == "" {
		automationDir = DefaultAutomationDir()
	}
	automationDir = config.ExpandPath(automationDir)
	return filepath.Join(filepath.Dir(filepath.Clean(automationDir)), "openbot.db")
}

func openBotRoutineDBExists(automationDir string) bool {
	st, err := os.Stat(openBotRoutineDBPath(automationDir))
	return err == nil && st.Mode().IsRegular()
}

var zeroWidthReplacer = strings.NewReplacer(
	"\u200b", "",
	"\u200c", "",
	"\u200d", "",
	"\ufeff", "",
	"\u2060", "",
)

func stripZeroWidth(text string) string {
	return strings.TrimSpace(zeroWidthReplacer.Replace(text))
}

func nullStringValue(v sql.NullString) string {
	if !v.Valid {
		return ""
	}
	return v.String
}

func sqliteTableNames(ctx context.Context, db *sql.DB) (map[string]bool, error) {
	rows, err := db.QueryContext(ctx, "SELECT name FROM sqlite_master WHERE type='table'")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return nil, err
		}
		out[name] = true
	}
	return out, rows.Err()
}

func sqliteTableColumns(ctx context.Context, db *sql.DB, table string) (map[string]bool, error) {
	rows, err := db.QueryContext(ctx, "PRAGMA table_info("+table+")")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var cid, name, typ, notNull, defaultValue, pk any
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return nil, err
		}
		if s, ok := name.(string); ok {
			out[s] = true
		} else if b, ok := name.([]byte); ok {
			out[string(b)] = true
		}
	}
	return out, rows.Err()
}

func hasSQLiteColumns(cols map[string]bool, required ...string) bool {
	for _, col := range required {
		if !cols[col] {
			return false
		}
	}
	return true
}

func scanRoutineStepOutput(ctx context.Context, db *sql.DB, runID string, stepCols map[string]bool) (string, string) {
	stepOrder := "rowid DESC"
	if stepCols["updated_at"] && stepCols["created_at"] {
		stepOrder = "COALESCE(updated_at, created_at) DESC, rowid DESC"
	}
	stepErrCol := "NULL"
	if stepCols["error"] {
		stepErrCol = "error"
	}
	rows, err := db.QueryContext(ctx, "SELECT output, "+stepErrCol+" FROM routine_flow_steps WHERE run_id = ? ORDER BY "+stepOrder, runID)
	if err != nil {
		return "", ""
	}
	defer rows.Close()
	outputText := ""
	stepErr := ""
	for rows.Next() {
		var rawOut, rawErr sql.NullString
		if err := rows.Scan(&rawOut, &rawErr); err != nil {
			continue
		}
		cleanedOut := stripZeroWidth(nullStringValue(rawOut))
		if cleanedOut != "" && outputText == "" {
			outputText = cleanedOut
		}
		cleanedErr := stripZeroWidth(nullStringValue(rawErr))
		if cleanedErr != "" && stepErr == "" {
			stepErr = cleanedErr
		}
		if outputText != "" && stepErr != "" {
			break
		}
	}
	return outputText, stepErr
}

func jsonTextValue(v any) string {
	switch x := v.(type) {
	case nil:
		return ""
	case string:
		return x
	default:
		return fmt.Sprint(x)
	}
}

func scanRoutineMessageOutput(ctx context.Context, db *sql.DB, deliveryID string, msgCols map[string]bool) (string, bool) {
	itemCol := "''"
	if msgCols["item_type"] {
		itemCol = "item_type"
	}
	orderCol := "rowid DESC"
	if msgCols["ordinal"] {
		orderCol = "ordinal DESC, rowid DESC"
	}
	rows, err := db.QueryContext(ctx, "SELECT "+itemCol+", message_json FROM projection_thread_messages WHERE turn_id = ? AND author = 'assistant' ORDER BY "+orderCol+" LIMIT 12", deliveryID)
	if err != nil {
		return "", false
	}
	defer rows.Close()
	outputText := ""
	sawQuietMarker := false
	for rows.Next() {
		var rawItemType, rawMessage sql.NullString
		if err := rows.Scan(&rawItemType, &rawMessage); err != nil {
			continue
		}
		itemType := strings.TrimSpace(nullStringValue(rawItemType))
		parsed := map[string]any{}
		if rawMessage.Valid && strings.TrimSpace(rawMessage.String) != "" {
			_ = json.Unmarshal([]byte(rawMessage.String), &parsed)
		}
		parsedItemType, _ := parsed["itemType"].(string)
		if itemType == "routine_quiet_answer" || strings.TrimSpace(parsedItemType) == "routine_quiet_answer" {
			sawQuietMarker = true
			continue
		}
		candidate := stripZeroWidth(jsonTextValue(parsed["text"]))
		if candidate != "" {
			outputText = candidate
			break
		}
	}
	return outputText, sawQuietMarker
}

func readCompletedRoutineRuns(automationDir string, limit int) []openBotRoutineRun {
	return readCompletedRoutineRunsContext(context.Background(), automationDir, limit)
}

func (o *OpenBotClient) readCompletedRoutineRuns(limit int) []openBotRoutineRun {
	if o == nil {
		return []openBotRoutineRun{}
	}
	return readCompletedRoutineRuns(o.AutomationDir, limit)
}

func readCompletedRoutineRunsContext(ctx context.Context, automationDir string, limit int) []openBotRoutineRun {
	empty := []openBotRoutineRun{}
	if limit < 1 {
		limit = 1
	}
	dbPath := openBotRoutineDBPath(automationDir)
	if st, err := os.Stat(dbPath); err != nil || !st.Mode().IsRegular() {
		return empty
	}
	db, err := sql.Open("sqlite", "file:"+filepath.ToSlash(dbPath)+"?mode=ro&_pragma=busy_timeout(800)")
	if err != nil {
		return empty
	}
	defer db.Close()
	db.SetMaxOpenConns(1)

	tables, err := sqliteTableNames(ctx, db)
	if err != nil || !tables["projection_routine_runs"] {
		return empty
	}
	rrCols, err := sqliteTableColumns(ctx, db, "projection_routine_runs")
	if err != nil || !hasSQLiteColumns(rrCols, "run_id", "agent_id", "status") {
		return empty
	}

	selRoutineID := "''"
	if rrCols["routine_id"] {
		selRoutineID = "routine_id"
	}
	selRoutineName := "''"
	if rrCols["routine_name"] {
		selRoutineName = "routine_name"
	}
	selAgentName := "''"
	if rrCols["agent_name"] {
		selAgentName = "agent_name"
	}
	selDeliveryID := "NULL"
	if rrCols["delivery_id"] {
		selDeliveryID = "delivery_id"
	}
	selError := "NULL"
	if rrCols["error"] {
		selError = "error"
	}
	selUpdated := "''"
	if rrCols["updated_at"] {
		selUpdated = "updated_at"
	} else if rrCols["created_at"] {
		selUpdated = "created_at"
	}
	selCreated := "''"
	if rrCols["created_at"] {
		selCreated = "created_at"
	}
	orderExpr := selUpdated
	if rrCols["updated_at"] && rrCols["created_at"] {
		orderExpr = "COALESCE(updated_at, created_at)"
	}

	query := "SELECT run_id, " + selRoutineID + ", " + selRoutineName + ", agent_id, " + selAgentName + ", " +
		selDeliveryID + ", status, " + selError + ", " + selUpdated + ", " + selCreated +
		" FROM projection_routine_runs WHERE status IN ('succeeded', 'failed', 'error') ORDER BY " + orderExpr + " DESC, rowid DESC LIMIT ?"
	rows, err := db.QueryContext(ctx, query, limit)
	if err != nil {
		return empty
	}
	type routineRow struct {
		runID, routineID, routineName, agentID, agentName, deliveryID, status, runErr, updatedAt, createdAt sql.NullString
	}
	scanned := []routineRow{}
	for rows.Next() {
		var row routineRow
		if err := rows.Scan(&row.runID, &row.routineID, &row.routineName, &row.agentID, &row.agentName, &row.deliveryID, &row.status, &row.runErr, &row.updatedAt, &row.createdAt); err != nil {
			rows.Close()
			return empty
		}
		scanned = append(scanned, row)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return empty
	}
	rows.Close()
	for left, right := 0, len(scanned)-1; left < right; left, right = left+1, right-1 {
		scanned[left], scanned[right] = scanned[right], scanned[left]
	}

	stepCols := map[string]bool{}
	if tables["routine_flow_steps"] {
		stepCols, _ = sqliteTableColumns(ctx, db, "routine_flow_steps")
	}
	msgCols := map[string]bool{}
	if tables["projection_thread_messages"] {
		msgCols, _ = sqliteTableColumns(ctx, db, "projection_thread_messages")
	}

	results := make([]openBotRoutineRun, 0, len(scanned))
	for _, row := range scanned {
		runID := nullStringValue(row.runID)
		agentID := nullStringValue(row.agentID)
		if runID == "" || agentID == "" {
			continue
		}
		status := strings.ToLower(strings.TrimSpace(nullStringValue(row.status)))
		deliveryID := nullStringValue(row.deliveryID)
		outputText := ""
		stepErr := ""
		sawQuietMarker := false

		if hasSQLiteColumns(stepCols, "run_id", "output") {
			outputText, stepErr = scanRoutineStepOutput(ctx, db, runID, stepCols)
		}
		if outputText == "" && deliveryID != "" && hasSQLiteColumns(msgCols, "turn_id", "author", "message_json") {
			outputText, sawQuietMarker = scanRoutineMessageOutput(ctx, db, deliveryID, msgCols)
		}

		errorText := stripZeroWidth(nullStringValue(row.runErr))
		if errorText == "" {
			errorText = stepErr
		}
		isFailed := status == "failed" || status == "error"
		routineName := strings.TrimSpace(nullStringValue(row.routineName))
		if routineName == "" {
			routineName = "루틴"
		}
		updatedAt := nullStringValue(row.updatedAt)
		if updatedAt == "" {
			updatedAt = nullStringValue(row.createdAt)
		}
		results = append(results, openBotRoutineRun{
			RunID:       runID,
			RoutineID:   nullStringValue(row.routineID),
			RoutineName: routineName,
			AgentID:     agentID,
			AgentName:   strings.TrimSpace(nullStringValue(row.agentName)),
			DeliveryID:  deliveryID,
			Status:      status,
			Output:      outputText,
			Error:       errorText,
			IsQuiet:     !isFailed && (sawQuietMarker || outputText == ""),
			UpdatedAt:   updatedAt,
		})
	}
	return results
}

func safeRoutineStateAlias(alias string) string {
	alias = strings.TrimSpace(alias)
	var b strings.Builder
	pendingInvalid := false
	writeInvalid := func() {
		if pendingInvalid {
			b.WriteByte('_')
			pendingInvalid = false
		}
	}
	for _, r := range alias {
		valid := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-'
		if valid {
			writeInvalid()
			b.WriteRune(r)
		} else {
			pendingInvalid = true
		}
	}
	writeInvalid()
	out := strings.Trim(b.String(), "_")
	if out == "" {
		return "openbot"
	}
	return out
}

func defaultRoutineStatePath(alias string) string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "peers-bridge", "routine-reported-"+safeRoutineStateAlias(alias)+".json")
}

func (h *DynamicOpenBotHost) routineStateFilePath() string {
	if h != nil && strings.TrimSpace(h.RoutineStatePath) != "" {
		return config.ExpandPath(strings.TrimSpace(h.RoutineStatePath))
	}
	alias := "openbot"
	if h != nil {
		if strings.TrimSpace(h.Alias) != "" {
			alias = h.Alias
		} else if h.Hub != nil && strings.TrimSpace(h.Hub.Name) != "" {
			alias = h.Hub.Name
		}
	}
	return defaultRoutineStatePath(alias)
}

func (h *DynamicOpenBotHost) trimReportedRoutineStateLocked() {
	if len(h.reportedRoutineOrder) <= maxReportedRoutineIDs {
		return
	}
	overflow := len(h.reportedRoutineOrder) - maxReportedRoutineIDs
	h.reportedRoutineOrder = h.reportedRoutineOrder[overflow:]
	h.reportedRoutineSet = make(map[string]bool, len(h.reportedRoutineOrder))
	for _, id := range h.reportedRoutineOrder {
		h.reportedRoutineSet[id] = true
	}
}

func (h *DynamicOpenBotHost) saveRoutineStateLocked() {
	if h.reportedRoutineSet == nil {
		h.reportedRoutineSet = map[string]bool{}
	}
	h.trimReportedRoutineStateLocked()
	reported := make([]string, len(h.reportedRoutineOrder))
	copy(reported, h.reportedRoutineOrder)
	payload := struct {
		Version  int      `json:"version"`
		Reported []string `json:"reported"`
	}{Version: 1, Reported: reported}
	if err := config.WriteJSONAtomic(h.routineStateFilePath(), payload, 0644); err != nil {
		h.log("[openbot-bridge] failed to save routine state: " + err.Error())
	}
}

func (h *DynamicOpenBotHost) loadOrSeedRoutineStateLocked(runs []openBotRoutineRun) bool {
	if h.routineStateInitialized {
		return false
	}
	h.routineStateInitialized = true
	if h.reportedRoutineSet == nil {
		h.reportedRoutineSet = map[string]bool{}
	}
	path := h.routineStateFilePath()
	if st, err := os.Stat(path); err == nil && st.Mode().IsRegular() {
		b, err := os.ReadFile(path)
		if err == nil {
			var raw struct {
				Reported []string `json:"reported"`
			}
			if json.Unmarshal(b, &raw) == nil && raw.Reported != nil {
				cleaned := make([]string, 0, len(raw.Reported))
				for _, id := range raw.Reported {
					id = strings.TrimSpace(id)
					if id != "" {
						cleaned = append(cleaned, id)
					}
				}
				if len(cleaned) > maxReportedRoutineIDs {
					cleaned = cleaned[len(cleaned)-maxReportedRoutineIDs:]
				}
				h.reportedRoutineOrder = append([]string(nil), cleaned...)
				h.reportedRoutineSet = map[string]bool{}
				for _, id := range h.reportedRoutineOrder {
					h.reportedRoutineSet[id] = true
				}
				return false
			}
		}
		if err != nil {
			h.log("[openbot-bridge] failed to read routine state: " + err.Error())
		} else {
			h.log("[openbot-bridge] failed to read routine state: invalid JSON")
		}
	}
	for _, run := range runs {
		runID := strings.TrimSpace(run.RunID)
		if runID != "" && !h.reportedRoutineSet[runID] {
			h.reportedRoutineOrder = append(h.reportedRoutineOrder, runID)
			h.reportedRoutineSet[runID] = true
		}
	}
	h.trimReportedRoutineStateLocked()
	h.saveRoutineStateLocked()
	return true
}

func (h *DynamicOpenBotHost) markRoutineReportedLocked(runID string) {
	runID = strings.TrimSpace(runID)
	if runID == "" {
		return
	}
	if h.reportedRoutineSet == nil {
		h.reportedRoutineSet = map[string]bool{}
	}
	if !h.reportedRoutineSet[runID] {
		h.reportedRoutineOrder = append(h.reportedRoutineOrder, runID)
		h.reportedRoutineSet[runID] = true
		h.trimReportedRoutineStateLocked()
	}
	h.saveRoutineStateLocked()
}

func (h *DynamicOpenBotHost) resolveRoutineSender(agentID string) (string, string) {
	return h.resolveRoutineSenderWithName(agentID, "")
}

func (h *DynamicOpenBotHost) resolveRoutineSenderWithName(agentID, agentName string) (string, string) {
	if h == nil || h.Hub == nil {
		return "", ""
	}
	hostID := strings.TrimSpace(h.Hub.PeerID())
	if hostID == "" {
		return "", ""
	}
	agentID = strings.TrimSpace(agentID)
	agentName = strings.TrimSpace(agentName)
	h.mu.RLock()
	served := make(map[string]hub.ServedPeer, len(h.served))
	servedIDs := make([]string, 0, len(h.served))
	for childID, peer := range h.served {
		served[childID] = peer
		servedIDs = append(servedIDs, childID)
	}
	agents := append([]openBotAgentInfo(nil), h.agents...)
	h.mu.RUnlock()

	sort.Strings(servedIDs)

	subAgent := agentName
	if subAgent == "" && agentID != "" {
		for _, agent := range agents {
			if strings.EqualFold(strings.TrimSpace(agent.ID), agentID) {
				subAgent = strings.TrimSpace(agent.Name)
				break
			}
		}
	}

	// 1. Exact served.AgentID == run.AgentID (case-insensitive)
	if agentID != "" {
		for _, childID := range servedIDs {
			peer := served[childID]
			if strings.EqualFold(strings.TrimSpace(peer.AgentID), agentID) {
				return childID, ""
			}
		}
	}

	matchName := subAgent
	if matchName == "" {
		matchName = agentID
	}
	if matchName != "" {
		// 2. Exact served.Alias == run.AgentName (case-insensitive)
		for _, childID := range servedIDs {
			peer := served[childID]
			if strings.EqualFold(strings.TrimSpace(peer.Alias), matchName) {
				return childID, ""
			}
		}
		// 3. Suffix match on served.Alias (e.g. "OpenBot-Mac-시스" ends with "-시스" or " 시스")
		nameLower := strings.ToLower(matchName)
		for _, childID := range servedIDs {
			peer := served[childID]
			aliasLower := strings.ToLower(strings.TrimSpace(peer.Alias))
			if aliasLower == "" {
				continue
			}
			if strings.HasSuffix(aliasLower, "-"+nameLower) || strings.HasSuffix(aliasLower, " "+nameLower) {
				return childID, ""
			}
		}
	}

	// 4. Fall back to (hostID, subAgentLabel) only when no served child peer matches
	if subAgent == "" {
		subAgent = agentID
	}
	return hostID, subAgent
}

func routineMaxChars(value int) int {
	if value == 0 {
		return defaultRoutineMaxChars
	}
	if value < 200 {
		return 200
	}
	return value
}

func truncateRoutineText(text string, maxChars int) string {
	trimmed := strings.TrimSpace(text)
	runes := []rune(trimmed)
	if len(runes) <= maxChars {
		return trimmed
	}
	prefix := strings.TrimRightFunc(string(runes[:maxChars]), unicode.IsSpace)
	return prefix + "\n\n… (이하 생략)"
}

func routineResponseOK(res map[string]any) bool {
	ok, _ := res["ok"].(bool)
	return ok
}

func (h *DynamicOpenBotHost) PollRoutineResults(ctx context.Context) int {
	if h == nil || h.Client == nil {
		return 0
	}
	return h.pollRoutineResults(ctx, h.Client.automationDirSnapshot())
}

func (h *DynamicOpenBotHost) pollRoutineResults(ctx context.Context, automationDir string) int {
	if h == nil || h.Client == nil || !h.ReportRoutines {
		return 0
	}
	h.routineMu.Lock()
	defer h.routineMu.Unlock()
	limit := 50
	if !h.routineStateInitialized {
		limit = 200
	}
	runs := readCompletedRoutineRunsContext(ctx, automationDir, limit)
	if h.loadOrSeedRoutineStateLocked(runs) {
		return 0
	}
	sentCount := 0
	for _, run := range runs {
		if ctx.Err() != nil {
			break
		}
		runID := strings.TrimSpace(run.RunID)
		if runID == "" || h.reportedRoutineSet[runID] {
			continue
		}
		status := strings.ToLower(strings.TrimSpace(run.Status))
		isFailed := status == "failed" || status == "error"
		if !isFailed && run.IsQuiet && !h.ReportQuietRoutines {
			h.markRoutineReportedLocked(runID)
			continue
		}
		fromPeerID, subAgentLabel := h.resolveRoutineSenderWithName(run.AgentID, run.AgentName)
		if fromPeerID == "" {
			continue
		}
		routineName := strings.TrimSpace(run.RoutineName)
		if routineName == "" {
			routineName = "루틴"
		}
		suffix := ""
		if strings.TrimSpace(subAgentLabel) != "" {
			suffix = " · " + strings.TrimSpace(subAgentLabel)
		}
		maxChars := routineMaxChars(h.RoutineMaxChars)
		var text string
		if isFailed {
			detail := strings.TrimSpace(run.Error)
			if detail == "" {
				detail = strings.TrimSpace(run.Output)
			}
			if detail == "" {
				detail = "실행 중 오류가 발생했습니다."
			}
			detail = truncateRoutineText(detail, maxChars)
			text = "⚠️ [루틴 실패 · " + routineName + suffix + "]\n" + detail
		} else {
			bodyText := strings.TrimSpace(run.Output)
			if bodyText == "" {
				bodyText = "(이상 없음 · 조용히 완료)"
			} else {
				bodyText = truncateRoutineText(bodyText, maxChars)
			}
			text = "⏰ [루틴 완료 · " + routineName + suffix + "]\n\n" + bodyText
		}
		res, err := h.Hub.SendMessageAs(ctx, fromPeerID, "human", "direct:"+fromPeerID, text, true, nil)
		if err != nil {
			h.log("[openbot-bridge] failed to report routine " + runID + ": " + err.Error())
			continue
		}
		if routineResponseOK(res) {
			h.markRoutineReportedLocked(runID)
			sentCount++
			h.log("[openbot-bridge] proactively reported routine='" + routineName + "' run=" + runID + " via " + fromPeerID)
		}
	}
	return sentCount
}
