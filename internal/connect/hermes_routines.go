package connect

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
)

const maxReportedHermesRoutineEntries = 500

type HermesJobExecution struct {
	ID          string `json:"id"`
	ExecutionID string `json:"execution_id"`
	Status      string `json:"status"`
	Output      string `json:"output"`
	Error       string `json:"error"`
	StartedAt   string `json:"started_at"`
	FinishedAt  string `json:"finished_at"`
	UpdatedAt   string `json:"updated_at"`
}

type HermesJob struct {
	ID              string              `json:"id"`
	JobID           string              `json:"job_id"`
	Name            string              `json:"name"`
	Title           string              `json:"title"`
	Enabled         bool                `json:"enabled"`
	LatestExecution *HermesJobExecution `json:"latest_execution"`
}

func hermesMapString(m map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := m[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

func hermesMapBool(m map[string]any, keys ...string) bool {
	for _, key := range keys {
		switch value := m[key].(type) {
		case bool:
			return value
		case string:
			parsed, err := strconvParseBoolLoose(value)
			if err == nil {
				return parsed
			}
		}
	}
	return false
}

func strconvParseBoolLoose(raw string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "1", "true", "yes", "on", "enabled":
		return true, nil
	case "0", "false", "no", "off", "disabled":
		return false, nil
	default:
		return false, fmt.Errorf("not a bool")
	}
}

func hermesMapObject(m map[string]any, keys ...string) map[string]any {
	for _, key := range keys {
		if nested, ok := m[key].(map[string]any); ok {
			return nested
		}
	}
	return nil
}

func hermesJobExecutionFromMap(raw map[string]any) *HermesJobExecution {
	if raw == nil {
		return nil
	}
	return &HermesJobExecution{
		ID:          hermesMapString(raw, "id", "execution_id", "executionId", "run_id", "runId"),
		ExecutionID: hermesMapString(raw, "execution_id", "executionId", "id", "run_id", "runId"),
		Status:      hermesMapString(raw, "status", "state"),
		Output:      hermesMapString(raw, "output", "output_text", "text", "result", "response"),
		Error:       hermesMapString(raw, "error", "error_message", "errorMessage", "message"),
		StartedAt:   hermesMapString(raw, "started_at", "startedAt", "created_at", "createdAt"),
		FinishedAt:  hermesMapString(raw, "finished_at", "finishedAt", "completed_at", "completedAt", "ended_at", "endedAt"),
		UpdatedAt:   hermesMapString(raw, "updated_at", "updatedAt"),
	}
}

func hermesJobFromMap(raw map[string]any) HermesJob {
	job := HermesJob{
		ID:      hermesMapString(raw, "id", "job_id", "jobId"),
		JobID:   hermesMapString(raw, "job_id", "jobId", "id"),
		Name:    hermesMapString(raw, "name", "title", "job_name", "jobName"),
		Title:   hermesMapString(raw, "title", "name", "job_name", "jobName"),
		Enabled: hermesMapBool(raw, "enabled"),
	}
	if job.ID == "" {
		job.ID = job.JobID
	}
	if job.JobID == "" {
		job.JobID = job.ID
	}
	if job.Name == "" {
		job.Name = job.Title
	}
	if job.Title == "" {
		job.Title = job.Name
	}
	latest := hermesMapObject(raw, "latest_execution", "latestExecution", "last_execution", "lastExecution")
	if latest != nil {
		job.LatestExecution = hermesJobExecutionFromMap(latest)
	} else {
		latestID := hermesMapString(raw, "latest_execution_id", "latestExecutionId", "last_execution_id", "lastExecutionId")
		latestStatus := hermesMapString(raw, "latest_status", "latestStatus", "status", "state")
		latestOutput := hermesMapString(raw, "latest_output", "latestOutput", "output", "result")
		latestError := hermesMapString(raw, "latest_error", "latestError", "error")
		latestUpdated := hermesMapString(raw, "latest_updated_at", "latestUpdatedAt", "updated_at", "updatedAt", "finished_at", "finishedAt")
		if latestID != "" || latestStatus != "" || latestOutput != "" || latestError != "" || latestUpdated != "" {
			job.LatestExecution = &HermesJobExecution{
				ID: latestID, ExecutionID: latestID, Status: latestStatus, Output: latestOutput,
				Error: latestError, FinishedAt: latestUpdated, UpdatedAt: latestUpdated,
			}
		}
	}
	return job
}

func hermesJobList(raw []byte) []HermesJob {
	var arr []map[string]any
	if json.Unmarshal(raw, &arr) != nil {
		var obj map[string]any
		if json.Unmarshal(raw, &obj) != nil {
			return nil
		}
		arr = nil
		for _, key := range []string{"jobs", "items", "data", "results", "value"} {
			if items, ok := obj[key].([]any); ok {
				for _, item := range items {
					if m, ok := item.(map[string]any); ok {
						arr = append(arr, m)
					}
				}
				break
			}
		}
	}
	jobs := make([]HermesJob, 0, len(arr))
	for _, item := range arr {
		jobs = append(jobs, hermesJobFromMap(item))
	}
	return jobs
}

func (c *HermesClient) ListJobs(ctx context.Context, profile string) ([]HermesJob, error) {
	b, err := c.do(ctx, profile, "GET", "/api/jobs?include_disabled=0", nil, nil)
	if err != nil {
		return nil, err
	}
	return hermesJobList(b), nil
}

type hermesRoutineReportedEntry struct {
	ExecutionKey string `json:"execution_key"`
	UpdatedAt    string `json:"updated_at"`
}

type hermesRoutineState struct {
	Entries   map[string]hermesRoutineReportedEntry `json:"entries"`
	Order     []string                              `json:"order"`
	UpdatedAt string                                `json:"updated_at"`
}

func hermesRoutineStatePath(stateDir, hostAlias string) string {
	aliasSlug := slug(hostAlias, "hermes")
	return filepath.Join(stateDir, "hermes-routines-reported-"+aliasSlug+".json")
}

func normalizeHermesRoutineState(st *hermesRoutineState) {
	if st.Entries == nil {
		st.Entries = map[string]hermesRoutineReportedEntry{}
	}
	if st.Order == nil {
		st.Order = []string{}
	}
	seen := map[string]bool{}
	order := make([]string, 0, len(st.Order))
	for _, key := range st.Order {
		if key == "" || seen[key] {
			continue
		}
		if _, ok := st.Entries[key]; !ok {
			continue
		}
		seen[key] = true
		order = append(order, key)
	}
	missing := []string{}
	for key := range st.Entries {
		if !seen[key] {
			missing = append(missing, key)
		}
	}
	sort.Strings(missing)
	order = append(order, missing...)
	for len(order) > maxReportedHermesRoutineEntries {
		oldest := order[0]
		order = order[1:]
		delete(st.Entries, oldest)
	}
	st.Order = order
}

func loadHermesRoutineState(path string) (*hermesRoutineState, bool) {
	st := &hermesRoutineState{Entries: map[string]hermesRoutineReportedEntry{}, Order: []string{}}
	b, err := os.ReadFile(path)
	if err != nil {
		normalizeHermesRoutineState(st)
		return st, false
	}
	_ = json.Unmarshal(b, st)
	normalizeHermesRoutineState(st)
	return st, true
}

func saveHermesRoutineState(path string, st *hermesRoutineState) error {
	normalizeHermesRoutineState(st)
	st.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	return config.WriteJSONAtomic(path, st, 0600)
}

func hermesJobKey(profile string, job HermesJob) string {
	jobID := firstNonEmptyString(job.JobID, job.ID, job.Name, job.Title)
	if jobID == "" {
		jobID = "job"
	}
	return canonicalHermesProfileName(profile) + "/" + jobID
}

func hermesExecutionKey(execution *HermesJobExecution) string {
	if execution == nil {
		return ""
	}
	id := firstNonEmptyString(execution.ExecutionID, execution.ID)
	stamp := firstNonEmptyString(execution.FinishedAt, execution.UpdatedAt, execution.StartedAt)
	status := strings.ToLower(strings.TrimSpace(execution.Status))
	return id + "|" + status + "|" + stamp
}

func hermesExecutionTerminal(execution *HermesJobExecution) (failed bool, terminal bool) {
	if execution == nil {
		return false, false
	}
	switch strings.ToLower(strings.TrimSpace(execution.Status)) {
	case "completed", "complete", "done", "succeeded", "success":
		return false, true
	case "failed", "failure", "error", "cancelled", "canceled":
		return true, true
	default:
		return false, false
	}
}

func markHermesRoutineEntry(st *hermesRoutineState, key, executionKey string) bool {
	if key == "" || executionKey == "" {
		return false
	}
	if st.Entries[key].ExecutionKey == executionKey {
		return false
	}
	if _, exists := st.Entries[key]; !exists {
		st.Order = append(st.Order, key)
	}
	st.Entries[key] = hermesRoutineReportedEntry{ExecutionKey: executionKey, UpdatedAt: time.Now().UTC().Format(time.RFC3339)}
	for len(st.Order) > maxReportedHermesRoutineEntries {
		oldest := st.Order[0]
		st.Order = st.Order[1:]
		delete(st.Entries, oldest)
	}
	return true
}

func (h *DynamicHermesHost) hermesRoutineSender(profile string) string {
	profile = canonicalHermesProfileName(profile)
	h.mu.RLock()
	childID := h.children[profile]
	h.mu.RUnlock()
	if childID != "" {
		return childID
	}
	return h.PeerID()
}

func (h *DynamicHermesHost) collectHermesJobs(ctx context.Context) map[string][]HermesJob {
	out := map[string][]HermesJob{}
	if h.Client == nil {
		return out
	}
	for _, profile := range h.ProfilesSnapshot() {
		jobs, err := h.Client.ListJobs(ctx, profile.Name)
		if err != nil {
			h.log("Hermes job list failed for profile " + profile.Name + ": " + err.Error())
			continue
		}
		out[profile.Name] = jobs
	}
	return out
}

func seedHermesRoutineState(st *hermesRoutineState, jobsByProfile map[string][]HermesJob) bool {
	changed := false
	for profile, jobs := range jobsByProfile {
		for _, job := range jobs {
			key := hermesJobKey(profile, job)
			executionKey := hermesExecutionKey(job.LatestExecution)
			changed = markHermesRoutineEntry(st, key, executionKey) || changed
		}
	}
	return changed
}

func truncateHermesRoutineText(text string, maxChars int) string {
	return truncateRoutineText(text, maxChars)
}

func (h *DynamicHermesHost) PollRoutineResults(ctx context.Context) int {
	if h == nil || h.Client == nil || !h.ReportRoutines {
		return 0
	}
	h.routineMu.Lock()
	defer h.routineMu.Unlock()
	jobsByProfile := h.collectHermesJobs(ctx)
	path := hermesRoutineStatePath(h.Hub.StateDir, h.Alias)
	state, existed := loadHermesRoutineState(path)
	if !existed {
		if seedHermesRoutineState(state, jobsByProfile) || len(jobsByProfile) >= 0 {
			if err := saveHermesRoutineState(path, state); err != nil {
				h.log("Hermes routine state save failed: " + err.Error())
			}
		}
		return 0
	}
	changed := false
	sent := 0
	for profile, jobs := range jobsByProfile {
		for _, job := range jobs {
			if ctx.Err() != nil {
				break
			}
			execution := job.LatestExecution
			executionKey := hermesExecutionKey(execution)
			if executionKey == "" {
				continue
			}
			key := hermesJobKey(profile, job)
			if state.Entries[key].ExecutionKey == executionKey {
				continue
			}
			failed, terminal := hermesExecutionTerminal(execution)
			if !terminal {
				changed = markHermesRoutineEntry(state, key, executionKey) || changed
				continue
			}
			jobName := firstNonEmptyString(job.Name, job.Title, job.JobID, job.ID, "루틴")
			fromPeerID := h.hermesRoutineSender(profile)
			if fromPeerID == "" {
				continue
			}
			var text string
			if failed {
				detail := strings.TrimSpace(firstNonEmptyString(execution.Error, execution.Output, "실행 중 오류가 발생했습니다."))
				text = "⚠️ [루틴 실패 · " + jobName + "]\n" + truncateHermesRoutineText(detail, defaultRoutineMaxChars)
			} else {
				body := strings.TrimSpace(execution.Output)
				if body == "" {
					body = "(이상 없음 · 조용히 완료)"
				} else {
					body = truncateHermesRoutineText(body, defaultRoutineMaxChars)
				}
				text = "⏰ [루틴 완료 · " + jobName + "]\n\n" + body
			}
			res, err := h.Hub.SendMessageAs(ctx, fromPeerID, "human", "direct:"+fromPeerID, text, true, nil)
			if err != nil {
				h.log("Hermes routine report failed: " + err.Error())
				continue
			}
			if routineResponseOK(res) {
				changed = markHermesRoutineEntry(state, key, executionKey) || changed
				sent++
			}
		}
	}
	if changed {
		if err := saveHermesRoutineState(path, state); err != nil {
			h.log("Hermes routine state save failed: " + err.Error())
		}
	}
	return sent
}
