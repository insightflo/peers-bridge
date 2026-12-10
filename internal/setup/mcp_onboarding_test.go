package setup

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func findMCPEntry(entries []MCPEntry, cli string) *MCPEntry {
	for i := range entries {
		if entries[i].CLI == cli {
			return &entries[i]
		}
	}
	return nil
}

func TestSetupMCPDistinguishesMissingVsSkippedAndAlignedTable(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	emptyPath := t.TempDir()
	t.Setenv("PATH", emptyPath)

	rep, err := SetupMCPWithOptions(context.Background(), MCPOptions{
		Target: "auto",
		Broker: "https://hub.example.test",
		Auth:   "Bearer secret-token-123",
		PeerID: "peer-1",
		Alias:  "dev",
		DryRun: true,
		LookPath: func(name string) (string, error) {
			return "", os.ErrNotExist
		},
	})
	if err != nil {
		t.Fatalf("SetupMCPWithOptions auto dry-run failed: %v", err)
	}

	for _, cli := range []string{"codex", "claude", "gemini", "agy"} {
		e := findMCPEntry(rep.Entries, cli)
		if e == nil || e.Status != "missing" {
			t.Fatalf("expected %s status=missing, got %+v", cli, e)
		}
	}
	for _, cli := range []string{"pi", "opencode"} {
		e := findMCPEntry(rep.Entries, cli)
		if e == nil || e.Status != "skipped" {
			t.Fatalf("expected %s status=skipped, got %+v", cli, e)
		}
		if !strings.Contains(e.Action, "manual-only") {
			t.Fatalf("expected manual-only guidance for %s, got %q", cli, e.Action)
		}
	}

	table := rep.String()
	if strings.Contains(table, "secret-token-123") {
		t.Fatalf("table leaked auth token:\n%s", table)
	}
	if !strings.Contains(table, "CLI") || !strings.Contains(table, "Status") || !strings.Contains(table, "Action / Manual Fallback") {
		t.Fatalf("table missing header columns:\n%s", table)
	}
	// Verify every data row aligns its pipe separators at the exact same indices.
	lines := strings.Split(strings.TrimSpace(table), "\n")
	var pipeIdx1, pipeIdx2 int = -1, -1
	for _, line := range lines {
		if !strings.Contains(line, "|") {
			continue
		}
		first := strings.Index(line, "|")
		second := strings.Index(line[first+1:], "|")
		if second < 0 {
			t.Fatalf("expected two '|' separators in row %q", line)
		}
		second += first + 1
		if pipeIdx1 == -1 {
			pipeIdx1, pipeIdx2 = first, second
		} else if first != pipeIdx1 || second != pipeIdx2 {
			t.Fatalf("unaligned table row %q (pipes at %d,%d want %d,%d)\n%s", line, first, second, pipeIdx1, pipeIdx2, table)
		}
	}
}

func TestSetupMCPDryRunModifiesZeroFilesAndInvokesZeroExternalCLIs(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	binDir := t.TempDir()
	marker := filepath.Join(home, "cli-was-executed")

	// Install fake executable shims for every supported auto-configured CLI.
	// If dry-run accidentally executes any of them, marker file will be created.
	for _, name := range []string{"codex", "claude", "gemini", "agy"} {
		script := "#!/bin/sh\necho " + name + " >> \"" + marker + "\"\nexit 0\n"
		p := filepath.Join(binDir, name)
		if err := os.WriteFile(p, []byte(script), 0755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", binDir)

	rep, err := SetupMCPWithOptions(context.Background(), MCPOptions{
		Target: "auto",
		Broker: "https://hub.example.test",
		Auth:   "Bearer top-secret-xyz",
		PeerID: "peer-42",
		Alias:  "worker",
		DryRun: true,
	})
	if err != nil {
		t.Fatalf("dry-run failed: %v", err)
	}

	// Zero files created in HOME/.codex and zero external CLI invocations.
	if _, err := os.Stat(filepath.Join(home, ".codex")); !os.IsNotExist(err) {
		t.Fatalf("dry-run unexpectedly created ~/.codex")
	}
	if _, err := os.Stat(marker); !os.IsNotExist(err) {
		t.Fatalf("dry-run unexpectedly executed an external CLI binary")
	}

	for _, cli := range []string{"codex", "claude", "gemini", "agy"} {
		e := findMCPEntry(rep.Entries, cli)
		if e == nil || e.Status != "dry-run" {
			t.Fatalf("expected %s status=dry-run, got %+v", cli, e)
		}
	}
	if e := findMCPEntry(rep.Entries, "codex"); !strings.Contains(e.Action, "config.toml") {
		t.Fatalf("expected codex dry-run to preview config.toml path, got %q", e.Action)
	}
	if e := findMCPEntry(rep.Entries, "claude"); !strings.Contains(e.Action, "would run: claude mcp add") {
		t.Fatalf("expected claude dry-run planned command, got %q", e.Action)
	}
	if strings.Contains(rep.String(), "top-secret-xyz") {
		t.Fatalf("dry-run output leaked auth secret:\n%s", rep.String())
	}
}
