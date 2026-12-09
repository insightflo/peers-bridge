package main

import (
	"flag"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHerdrBoolFlagsIncludeQueueAck(t *testing.T) {
	if !boolFlags["queue-ack"] {
		t.Fatal("expected boolFlags[\"queue-ack\"] to be true")
	}
	norm := normalizeArgs([]string{"connect", "--herdr", "--queue-ack", "--config", "herdr.json"})
	joined := strings.Join(norm, " ")
	if !strings.Contains(joined, "--queue-ack") || !strings.Contains(joined, "--config herdr.json") {
		t.Fatalf("queue-ack consumed following flag: %v", norm)
	}
}

func TestHerdrConnectFlagsParsingAndEnvFallbacks(t *testing.T) {
	t.Setenv("PEERS_HERDR_COALESCE_SEC", "2.5")
	t.Setenv("PEERS_HERDR_QUEUE_ACK", "1")

	// 1) Defaults + env fallbacks when flags are omitted.
	var hf herdrConnectFlags
	fs := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	registerHerdrConnectFlags(fs, &hf)
	if err := fs.Parse(normalizeArgsForFlagSet([]string{}, fs)); err != nil {
		t.Fatal(err)
	}
	explicit := map[string]bool{}
	fs.Visit(func(f *flag.Flag) { explicit[f.Name] = true })
	applyHerdrFlagEnvFallbacks(explicit, &hf)

	if hf.hcBin != "hc" || hf.agyBin != "agy" || hf.busyPolicy != "queue" || hf.statusSyncSec != 30 {
		t.Fatalf("unexpected defaults: %+v", hf)
	}
	if hf.coalesceSec != 2.5 || !hf.queueAck {
		t.Fatalf("env fallbacks not applied: %+v", hf)
	}

	// 2) Explicit flags override defaults and env vars.
	var hf2 herdrConnectFlags
	fs2 := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs2.SetOutput(io.Discard)
	registerHerdrConnectFlags(fs2, &hf2)
	args := []string{
		"--hc-bin", "/opt/bin/hc",
		"--agy-bin", "/opt/bin/agy",
		"--busy-policy", "reject",
		"--coalesce-sec", "0.5",
		"--queue-ack=false",
		"--attachments-dir", "/tmp/herdr-atts",
		"--status-sync-sec", "12",
		"--host-name", "Herdr-Mac",
		"--host-summary", "Mac workstation",
	}
	if err := fs2.Parse(normalizeArgsForFlagSet(args, fs2)); err != nil {
		t.Fatal(err)
	}
	explicit2 := map[string]bool{}
	fs2.Visit(func(f *flag.Flag) { explicit2[f.Name] = true })
	applyHerdrFlagEnvFallbacks(explicit2, &hf2)

	if hf2.hcBin != "/opt/bin/hc" ||
		hf2.agyBin != "/opt/bin/agy" ||
		hf2.busyPolicy != "reject" ||
		hf2.coalesceSec != 0.5 ||
		hf2.queueAck != false ||
		hf2.attachmentsDir != "/tmp/herdr-atts" ||
		hf2.statusSyncSec != 12 ||
		hf2.hostName != "Herdr-Mac" ||
		hf2.hostSummary != "Mac workstation" {
		t.Fatalf("parsed flags mismatch: %+v", hf2)
	}
}

func TestResolveHerdrStateDirDefaultAndOverrides(t *testing.T) {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		t.Skip("no home dir")
	}
	t.Setenv("PEERS_STATE_DIR", "")
	t.Setenv("CLAUDE_PEERS_STATE_DIR", "")

	// Default when neither --state-dir nor env vars are set -> ~/.peers-bridge/herdr-state.
	gotDefault := resolveHerdrStateDir("/ignored/default/client", []string{"connect", "--herdr", "--config", "herdr.json"})
	wantDefault := filepath.Join(home, ".peers-bridge", "herdr-state")
	if gotDefault != wantDefault {
		t.Fatalf("default herdr state dir = %q, want %q", gotDefault, wantDefault)
	}

	// Explicit --state-dir flag wins.
	gotFlag := resolveHerdrStateDir("/custom/state", []string{"--state-dir", "/custom/state", "connect", "--herdr"})
	if gotFlag != "/custom/state" {
		t.Fatalf("flag herdr state dir = %q, want /custom/state", gotFlag)
	}

	// Explicit PEERS_STATE_DIR env wins.
	t.Setenv("PEERS_STATE_DIR", "/env/state")
	gotEnv := resolveHerdrStateDir("/env/state", []string{"connect", "--herdr"})
	if gotEnv != "/env/state" {
		t.Fatalf("env herdr state dir = %q, want /env/state", gotEnv)
	}
}
