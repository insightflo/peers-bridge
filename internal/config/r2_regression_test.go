package config

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func TestR2LoadEnvFileExpandsTildeThroughUserHome(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	path := filepath.Join(home, "hub.env")
	if err := os.WriteFile(path, []byte("PEERS_BROKER_URL=http://example\n"), 0600); err != nil {
		t.Fatal(err)
	}
	got, err := LoadEnvFile("~/hub.env")
	if err != nil {
		t.Fatal(err)
	}
	if got["PEERS_BROKER_URL"] != "http://example" {
		t.Fatalf("env=%v", got)
	}
}

func TestR2WriteJSONAtomicConcurrent(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "state", "shared.json")
	const workers = 8
	const iterations = 30

	var wg sync.WaitGroup
	errCh := make(chan error, workers)
	for worker := 0; worker < workers; worker++ {
		wg.Add(1)
		go func(worker int) {
			defer wg.Done()
			for i := 0; i < iterations; i++ {
				value := map[string]int{"worker": worker, "seq": i}
				if err := WriteJSONAtomic(path, value, 0600); err != nil {
					errCh <- fmt.Errorf("worker %d write %d: %w", worker, i, err)
					return
				}
			}
		}(worker)
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Error(err)
	}
	if t.Failed() {
		return
	}

	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]int
	if err := json.Unmarshal(b, &decoded); err != nil {
		t.Fatalf("final state is not valid JSON: %v", err)
	}
	entries, err := os.ReadDir(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	tmpPrefix := filepath.Base(path) + ".tmp."
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), tmpPrefix) {
			t.Fatalf("temporary state file remained: %s", entry.Name())
		}
	}
}
