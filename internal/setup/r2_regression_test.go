package setup

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestR2RedactEmptyAuthAndBearerVariants(t *testing.T) {
	input := "Bearer token visible"
	if got := Redact(input, ""); got != input {
		t.Fatalf("empty auth corrupted output: %q", got)
	}
	if got := Redact(input, "bearer token"); strings.Contains(strings.ToLower(got), "token") {
		t.Fatalf("lowercase bearer token not redacted: %q", got)
	}
	if got := Redact("no secrets", "   "); got != "no secrets" {
		t.Fatalf("whitespace auth corrupted output: %q", got)
	}
}

func TestR2ConfigureCodexRealTOMLAndCleanRerun(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	orig := "[other]\nvalue = 1\n\n[mcp_servers.peers-bridge]\nurl = \"old\"\nheaders = { Authorization = \"Bearer old\" }\n\n[mcp_servers.peers-bridge.http_headers]\nAuthorization = \"Bearer old\"\n\n[keep]\nvalue = 2\n"
	dir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "config.toml")
	if err := os.WriteFile(path, []byte(orig), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := ConfigureCodex(context.Background(), "http://hub", "Bearer secret", "peer1", "alias"); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	text := string(b)
	if !strings.Contains(text, "[mcp_servers.peers-bridge]\nurl = \"http://hub/mcp?peer=peer1\"") {
		t.Fatalf("missing real Codex url table: %s", text)
	}
	if !strings.Contains(text, "[mcp_servers.peers-bridge.http_headers]\nAuthorization = \"Bearer secret\"") {
		t.Fatalf("missing real Codex headers subtable: %s", text)
	}
	if strings.Contains(text, "headers = {") || strings.Contains(text, "Bearer old") {
		t.Fatalf("old/inline Codex config survived rerun: %s", text)
	}
	if !strings.Contains(text, "[other]") || !strings.Contains(text, "[keep]") {
		t.Fatalf("unrelated TOML sections were lost: %s", text)
	}
	st, _ := os.Stat(path)
	if st.Mode().Perm() != 0600 {
		t.Fatalf("perm=%o", st.Mode().Perm())
	}
}

func TestR2SetupMCPTargetErrorPropagates(t *testing.T) {
	_, err := SetupMCP(context.Background(), "not-a-cli", "http://hub", "", "p", "alias")
	if err == nil || !strings.Contains(err.Error(), "unsupported MCP target") {
		t.Fatalf("expected unsupported target error, got %v", err)
	}
}

func TestR2DoctorBrokerDetailAndDefaultCDPProbe(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(503) }))
	defer ts.Close()
	out, ok := Doctor(context.Background(), ts.URL, "", "", true)
	if ok {
		t.Fatal("unhealthy broker reported ok")
	}
	var rep Report
	if err := json.Unmarshal([]byte(out), &rep); err != nil {
		t.Fatal(err)
	}
	var hubCheck, cdpCheck *Check
	for i := range rep.Checks {
		if rep.Checks[i].Name == "hub" {
			hubCheck = &rep.Checks[i]
		}
		if rep.Checks[i].Name == "cdp" {
			cdpCheck = &rep.Checks[i]
		}
	}
	if hubCheck == nil || hubCheck.Status != "error" || hubCheck.Detail == "broker reachable" {
		t.Fatalf("bad failed hub detail: %+v", hubCheck)
	}
	if cdpCheck == nil {
		t.Fatal("default CDP endpoint was not probed")
	}

	tsOK := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			fmt.Fprint(w, "ok")
			return
		}
		w.WriteHeader(404)
	}))
	defer tsOK.Close()
	out, ok = Doctor(context.Background(), tsOK.URL, "", "disabled", true)
	if !ok {
		t.Fatalf("healthy broker not ok: %s", out)
	}
	if err := json.Unmarshal([]byte(out), &rep); err != nil {
		t.Fatal(err)
	}
	for _, c := range rep.Checks {
		if c.Name == "hub" && c.Detail != "broker reachable" {
			t.Fatalf("healthy hub detail=%q", c.Detail)
		}
		if c.Name == "cdp" {
			t.Fatal("CDP probe ran despite disabled endpoint")
		}
	}
}
