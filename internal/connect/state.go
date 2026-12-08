package connect

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"

	"github.com/insightflo/peers-bridge/internal/config"
)

type StateStore struct {
	Dir  string
	mu   sync.Mutex
	data map[string]any
}

func NewStateStore(dir string) *StateStore {
	s := &StateStore{Dir: dir}
	s.load()
	return s
}

func (s *StateStore) path() string { return filepath.Join(s.Dir, "sessions.json") }

func (s *StateStore) load() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.data = map[string]any{"sessions": map[string]any{}}
	b, err := os.ReadFile(s.path())
	if err != nil {
		return
	}
	var v map[string]any
	if json.Unmarshal(b, &v) == nil && v != nil {
		s.data = v
	}
}

func (s *StateStore) saveLocked() { _ = config.WriteJSONAtomic(s.path(), s.data, 0600) }

func (s *StateStore) Session(agentKey, room string) map[string]string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[string]string{}
	root, _ := s.data["sessions"].(map[string]any)
	agent, _ := root[agentKey].(map[string]any)
	rv, _ := agent[room].(map[string]any)
	for k, v := range rv {
		if str, ok := v.(string); ok {
			out[k] = str
		}
	}
	return out
}

func (s *StateStore) SetSession(agentKey, room string, sess map[string]string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	root, _ := s.data["sessions"].(map[string]any)
	if root == nil {
		root = map[string]any{}
		s.data["sessions"] = root
	}
	agent, _ := root[agentKey].(map[string]any)
	if agent == nil {
		agent = map[string]any{}
		root[agentKey] = agent
	}
	m := map[string]any{}
	for k, v := range sess {
		m[k] = v
	}
	agent[room] = m
	s.saveLocked()
}

func (s *StateStore) ResetSession(agentKey, room string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	root, _ := s.data["sessions"].(map[string]any)
	if agent, _ := root[agentKey].(map[string]any); agent != nil {
		delete(agent, room)
		s.saveLocked()
	}
}
