package config

import (
	"crypto/sha256"
	"encoding/hex"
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

func TestR2SlugifyNonASCIISuffixPreventsCollisions(t *testing.T) {
	for input, want := range map[string]string{
		"My-Bot_1":        "my-bot_1",
		"  spaced name  ": "spaced-name",
		"agent":           "agent",
	} {
		if got := slugify(input); got != want {
			t.Fatalf("ASCII slugify(%q)=%q want %q", input, got, want)
		}
	}

	names := []string{"맥비서", "돌쇠", "리서처", "bot-맥비서", "bot-돌쇠"}
	seen := map[string]string{}
	for _, name := range names {
		got := slugify(name)
		sum := sha256.Sum256([]byte(strings.ToLower(strings.TrimSpace(name))))
		suffix := hex.EncodeToString(sum[:4])
		if len(suffix) != 8 || !strings.HasSuffix(got, "-"+suffix) {
			t.Fatalf("slugify(%q)=%q does not end with deterministic sha256 suffix %q", name, got, suffix)
		}
		if prev, exists := seen[got]; exists {
			t.Fatalf("slug collision for %q and %q: %q", prev, name, got)
		}
		seen[got] = name
		if again := slugify(name); again != got {
			t.Fatalf("slugify(%q) is not deterministic: %q then %q", name, got, again)
		}
	}
	for _, name := range []string{"맥비서", "돌쇠", "리서처"} {
		if got := slugify(name); !strings.HasPrefix(got, "agent-") {
			t.Fatalf("pure non-ASCII slugify(%q)=%q does not use agent prefix", name, got)
		}
	}
	for _, name := range []string{"bot-맥비서", "bot-돌쇠"} {
		if got := slugify(name); !strings.HasPrefix(got, "bot-") {
			t.Fatalf("mixed non-ASCII slugify(%q)=%q does not preserve ASCII prefix", name, got)
		}
	}
	if slugify("맥비서") == slugify("돌쇠") || slugify("bot-맥비서") == slugify("bot-돌쇠") {
		t.Fatal("non-ASCII slugs collided")
	}
}
