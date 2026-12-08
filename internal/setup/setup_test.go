package setup

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDoctorHubAndRedaction(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			w.Write([]byte("ok"))
			return
		}
		w.WriteHeader(404)
	}))
	defer ts.Close()
	out, ok := Doctor(context.Background(), ts.URL, "Bearer secret", "", true)
	if !ok || !strings.Contains(out, "\"version\"") || strings.Contains(out, "secret") {
		t.Fatalf("doctor ok=%v out=%s", ok, out)
	}
	if Redact("Bearer secret and secret", "Bearer secret") != "" && strings.Contains(Redact("Bearer secret and secret", "Bearer secret"), "secret") {
		t.Fatal("redaction failed")
	}
}

func TestMCPURLAndCodexConfig(t *testing.T) {
	if MCPURL("http://h", "p1", "a") != "http://h/mcp?peer=p1" {
		t.Fatal("peer url")
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	_, err := ConfigureCodex(context.Background(), "http://h", "Bearer tok", "p1", "a")
	if err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(home, ".codex", "config.toml")
	b, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	st, _ := os.Stat(p)
	if st.Mode().Perm() != 0600 {
		t.Fatalf("perm=%o", st.Mode().Perm())
	}
	if !strings.Contains(string(b), "[mcp_servers.peers-bridge]") || !strings.Contains(string(b), "http://h/mcp?peer=p1") {
		t.Fatalf("config=%s", b)
	}
}

func TestMCPURLQueryEscapesPeerAndAlias(t *testing.T) {
	got := MCPURL("http://h/", "peer/with space&", "ignored")
	if got != "http://h/mcp?peer=peer%2Fwith+space%26" {
		t.Fatalf("escaped peer MCPURL=%q", got)
	}
	got = MCPURL("http://h", "", "맥 비서&dev")
	if !strings.HasPrefix(got, "http://h/mcp?alias=") || !strings.Contains(got, "%EB%A7%A5") || !strings.Contains(got, "%26") {
		t.Fatalf("escaped alias MCPURL=%q", got)
	}
}
