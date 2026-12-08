package config

import (
	"os"
	"path/filepath"
	"testing"
)

func TestNormalizeAuth(t *testing.T) {
	if NormalizeAuth("tok") != "Bearer tok" {
		t.Fatal("raw token")
	}
	if NormalizeAuth(" bearer tok ") != "Bearer tok" {
		t.Fatal("prefixed token")
	}
	if NormalizeAuth("") != "" {
		t.Fatal("empty")
	}
}

func TestParseAndDiscovery(t *testing.T) {
	vals := ParseEnvText("#x\nexport A=1\nB='two'\nC=\"three\"\n")
	if vals["A"] != "1" || vals["B"] != "two" || vals["C"] != "three" {
		t.Fatalf("vals=%v", vals)
	}
	home := t.TempDir()
	p := filepath.Join(home, ".peers-bridge", "hub.env")
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte("CLAUDE_PEERS_BROKER_URL=http://x\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := DiscoverEnvFile("", map[string]string{}, home); got != p {
		t.Fatalf("discover=%q want %q", got, p)
	}
	if got := DiscoverEnvFile("", map[string]string{"PEERS_ENV_FILE": "custom.env"}, home); got != "custom.env" {
		t.Fatalf("env discover=%q", got)
	}
}

func TestWriteJSONAtomicPerm(t *testing.T) {
	p := filepath.Join(t.TempDir(), "state", "x.json")
	if err := WriteJSONAtomic(p, map[string]string{"a": "b"}, 0600); err != nil {
		t.Fatal(err)
	}
	st, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0600 {
		t.Fatalf("perm=%o", st.Mode().Perm())
	}
}

func TestParseBoolEnv(t *testing.T) {
	for _, raw := range []string{"1", "true", "TRUE", "yes", "on", " on "} {
		t.Setenv("PEERS_TEST_BOOL", raw)
		if !ParseBoolEnv("PEERS_TEST_BOOL", false) {
			t.Fatalf("%q should parse true", raw)
		}
	}
	for _, raw := range []string{"0", "false", "FALSE", "no", "off", " off "} {
		t.Setenv("PEERS_TEST_BOOL", raw)
		if ParseBoolEnv("PEERS_TEST_BOOL", true) {
			t.Fatalf("%q should parse false", raw)
		}
	}
	t.Setenv("PEERS_TEST_BOOL", "unexpected")
	if !ParseBoolEnv("PEERS_TEST_BOOL", true) {
		t.Fatal("invalid value should preserve true default")
	}
	if ParseBoolEnv("PEERS_TEST_BOOL", false) {
		t.Fatal("invalid value should preserve false default")
	}
}

func TestExpandPath(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	if got := ExpandPath("~/x/y"); got != filepath.Join(home, "x", "y") {
		t.Fatalf("tilde expand=%q", got)
	}
	t.Setenv("PEERS_EXPAND_TARGET", "abc")
	if got := ExpandPath("$PEERS_EXPAND_TARGET/file"); got != "abc/file" {
		t.Fatalf("env expand=%q", got)
	}
}
