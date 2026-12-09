package connect

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
)

// HerdrStateEntry matches the Python herdr_bridge.py StateStore entry schema.
type HerdrStateEntry struct {
	PeerID    string `json:"peer_id"`
	Terminal  string `json:"terminal,omitempty"`
	UpdatedAt string `json:"updated_at,omitempty"`
}

// HerdrStateStore exclusively owns `<herdrStateDir>/state.json` using the
// Python-compatible schema:
//
//	{
//	  "sessions": {
//	    "__host__:<hostName>": {"peer_id": "...", "terminal": "host", "updated_at": "..."},
//	    "<alias>": {"peer_id": "...", "terminal": "<term>", "updated_at": "..."}
//	  },
//	  "updated_at": "..."
//	}
//
// Hub clients for the host and children must use subdirectories (`host/` and
// `children/<agentID>/`) so hub.Client.SavePeerID never clobbers this file.
type HerdrStateStore struct {
	Dir       string
	mu        sync.Mutex
	sessions  map[string]HerdrStateEntry
	updatedAt string
}

// NewHerdrStateStore creates a thread-safe store backed by `<dir>/state.json`.
func NewHerdrStateStore(dir string) *HerdrStateStore {
	expanded := config.ExpandPath(strings.TrimSpace(dir))
	s := &HerdrStateStore{
		Dir:      expanded,
		sessions: map[string]HerdrStateEntry{},
	}
	s.load()
	return s
}

// StatePath returns the absolute path to `<dir>/state.json`.
func (s *HerdrStateStore) StatePath() string {
	return filepath.Join(s.Dir, "state.json")
}

// HerdrHostStateKey returns the Python-compatible state key for a host group.
func HerdrHostStateKey(hostName string) string {
	return "__host__:" + strings.TrimSpace(hostName)
}

func (s *HerdrStateStore) load() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sessions = map[string]HerdrStateEntry{}
	if strings.TrimSpace(s.Dir) == "" {
		return
	}
	b, err := os.ReadFile(s.StatePath())
	if err != nil {
		return
	}
	var raw struct {
		Sessions  map[string]json.RawMessage `json:"sessions"`
		UpdatedAt string                     `json:"updated_at"`
	}
	if err := json.Unmarshal(b, &raw); err != nil {
		return
	}
	s.updatedAt = strings.TrimSpace(raw.UpdatedAt)
	for alias, entryRaw := range raw.Sessions {
		var legacy string
		if json.Unmarshal(entryRaw, &legacy) == nil {
			if pid := strings.TrimSpace(legacy); pid != "" {
				s.sessions[alias] = HerdrStateEntry{PeerID: pid}
			}
			continue
		}
		var entry HerdrStateEntry
		if json.Unmarshal(entryRaw, &entry) == nil {
			entry.PeerID = strings.TrimSpace(entry.PeerID)
			entry.Terminal = strings.TrimSpace(entry.Terminal)
			entry.UpdatedAt = strings.TrimSpace(entry.UpdatedAt)
			if entry.PeerID != "" || entry.Terminal != "" {
				s.sessions[alias] = entry
			}
		}
	}
}

// GetPeerID returns the stored peer_id for alias (or "" if absent).
func (s *HerdrStateStore) GetPeerID(alias string) string {
	if s == nil {
		return ""
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return strings.TrimSpace(s.sessions[alias].PeerID)
}

// GetHostPeerID returns the stored peer_id for `__host__:<hostName>`.
func (s *HerdrStateStore) GetHostPeerID(hostName string) string {
	return s.GetPeerID(HerdrHostStateKey(hostName))
}

// SetPeerID updates `sessions[alias]` and atomically persists `state.json`
// with 0600 permissions via `<dir>/state.json.tmp` + `os.Rename`.
func (s *HerdrStateStore) SetPeerID(alias, peerID, terminal string) error {
	if s == nil || strings.TrimSpace(s.Dir) == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions == nil {
		s.sessions = map[string]HerdrStateEntry{}
	}
	now := time.Now().UTC().Format(time.RFC3339)
	s.sessions[alias] = HerdrStateEntry{
		PeerID:    strings.TrimSpace(peerID),
		Terminal:  strings.TrimSpace(terminal),
		UpdatedAt: now,
	}
	s.updatedAt = now
	return s.saveLocked()
}

// SetHostPeerID persists `__host__:<hostName>` with `terminal: "host"`.
func (s *HerdrStateStore) SetHostPeerID(hostName, peerID string) error {
	return s.SetPeerID(HerdrHostStateKey(hostName), peerID, "host")
}

// Snapshot returns a shallow copy of all session entries.
func (s *HerdrStateStore) Snapshot() map[string]HerdrStateEntry {
	if s == nil {
		return map[string]HerdrStateEntry{}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make(map[string]HerdrStateEntry, len(s.sessions))
	for k, v := range s.sessions {
		out[k] = v
	}
	return out
}

func (s *HerdrStateStore) saveLocked() error {
	if err := config.SecureDir(s.Dir); err != nil {
		return fmt.Errorf("herdr state dir: %w", err)
	}
	doc := struct {
		Sessions  map[string]HerdrStateEntry `json:"sessions"`
		UpdatedAt string                     `json:"updated_at"`
	}{
		Sessions:  s.sessions,
		UpdatedAt: s.updatedAt,
	}
	b, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	b = append(b, '\n')
	statePath := s.StatePath()
	tmpPath := statePath + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0600)
	if err != nil {
		return err
	}
	if err := f.Chmod(0600); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if _, err := f.Write(b); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, statePath); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}
