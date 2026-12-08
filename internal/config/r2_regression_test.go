package config

import (
	"os"
	"path/filepath"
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
