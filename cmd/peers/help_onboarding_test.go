package main

import (
	"bytes"
	"errors"
	"flag"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestOnboardingRootUsageHasGroupsAndQuickstartExamples(t *testing.T) {
	var out, errBuf bytes.Buffer
	code := runCLI([]string{"help"}, &out, &errBuf)
	if code != 0 {
		t.Fatalf("peers help exited %d, stderr=%q", code, errBuf.String())
	}
	if errBuf.Len() != 0 {
		t.Fatalf("unexpected stderr on peers help: %q", errBuf.String())
	}
	text := out.String()
	for _, section := range []string{
		"Connect & Bridges:",
		"Messaging & Rooms:",
		"Tasks & Approvals:",
		"Setup & Diagnostics:",
	} {
		if !strings.Contains(text, section) {
			t.Fatalf("root usage missing section %q:\n%s", section, text)
		}
	}
	for _, example := range []string{
		"peers doctor --env-file",
		"peers connect --cli auto --env-file",
		"peers setup-mcp --dry-run",
	} {
		if !strings.Contains(text, example) {
			t.Fatalf("root usage missing quickstart example %q:\n%s", example, text)
		}
	}
}

func TestOnboardingSubcommandHelpExitsZeroAndPrintsFlags(t *testing.T) {
	tests := []struct {
		name      string
		args      []string
		wantParts []string
	}{
		{
			name:      "send --help",
			args:      []string{"send", "--help"},
			wantParts: []string{"Usage: peers send", "-room", "-file", "-reply-to", "-proactive"},
		},
		{
			name:      "doctor --help",
			args:      []string{"doctor", "--help"},
			wantParts: []string{"Usage: peers doctor", "-json", "-cdp"},
		},
		{
			name:      "setup-mcp --help",
			args:      []string{"setup-mcp", "--help"},
			wantParts: []string{"Usage: peers setup-mcp", "-cli", "-dry-run", "-json"},
		},
		{
			name:      "help send",
			args:      []string{"help", "send"},
			wantParts: []string{"Usage: peers send", "-room", "-file"},
		},
		{
			name:      "help doctor",
			args:      []string{"help", "doctor"},
			wantParts: []string{"Usage: peers doctor", "-json", "-cdp"},
		},
		{
			name:      "help task create",
			args:      []string{"help", "task", "create"},
			wantParts: []string{"Usage: peers task create", "-title", "-assignee", "-priority"},
		},
		{
			name:      "task create --help",
			args:      []string{"task", "create", "--help"},
			wantParts: []string{"Usage: peers task create", "-title", "-status"},
		},
		{
			name:      "root -h",
			args:      []string{"-h"},
			wantParts: []string{"Connect & Bridges:", "Setup & Diagnostics:"},
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var out, errBuf bytes.Buffer
			code := runCLI(tc.args, &out, &errBuf)
			if code != 0 {
				t.Fatalf("args=%v exited %d, stdout=%q stderr=%q", tc.args, code, out.String(), errBuf.String())
			}
			if strings.Contains(errBuf.String(), "flag: help requested") {
				t.Fatalf("stderr leaked raw flag help error: %q", errBuf.String())
			}
			for _, part := range tc.wantParts {
				if !strings.Contains(out.String(), part) {
					t.Fatalf("args=%v stdout missing %q:\n%s", tc.args, part, out.String())
				}
			}
		})
	}
}

func TestOnboardingHelpUnknownCommandExitsTwo(t *testing.T) {
	var out, errBuf bytes.Buffer
	code := runCLI([]string{"help", "does-not-exist"}, &out, &errBuf)
	if code != 2 {
		t.Fatalf("expected exit 2 for unknown help command, got %d", code)
	}
	if !strings.Contains(errBuf.String(), "unknown command") || !strings.Contains(errBuf.String(), "peers help") {
		t.Fatalf("expected helpful hint on stderr, got %q", errBuf.String())
	}
}

func TestOnboardingHelpNeverCreatesStateDirOrFailsOnBadEnvFile(t *testing.T) {
	tmp := t.TempDir()
	stateDir := filepath.Join(tmp, "must-not-be-created")
	// Use a directory path as --env-file (reading a directory fails in config.Resolve).
	badEnvFile := tmp

	for _, args := range [][]string{
		{"--env-file", badEnvFile, "--state-dir", stateDir, "help"},
		{"--env-file", badEnvFile, "--state-dir", stateDir, "help", "send"},
		{"--env-file", badEnvFile, "--state-dir", stateDir, "send", "--help"},
		{"--env-file", badEnvFile, "--state-dir", stateDir, "doctor", "-h"},
	} {
		var out, errBuf bytes.Buffer
		code := runCLI(args, &out, &errBuf)
		if code != 0 {
			t.Fatalf("args=%v exited %d (expected 0); stderr=%q", args, code, errBuf.String())
		}
		if _, err := os.Stat(stateDir); !os.IsNotExist(err) {
			t.Fatalf("args=%v unexpectedly created state dir %s", args, stateDir)
		}
	}
}

func TestOnboardingParseFlagsReturnsErrHelpShown(t *testing.T) {
	var out bytes.Buffer
	_, _, err := parseFlagsTo("sample", []string{"--help"}, &out, func(f *flag.FlagSet) {
		_ = f.Bool("dry-run", false, "preview changes")
	})
	if !errors.Is(err, errHelpShown) {
		t.Fatalf("expected errHelpShown, got %v", err)
	}
	if !strings.Contains(out.String(), "Usage: peers sample") || !strings.Contains(out.String(), "-dry-run") {
		t.Fatalf("unexpected help output: %q", out.String())
	}
}

func TestOnboardingSetupMCPDryRunViaRunCLICreatesNoFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	stateDir := filepath.Join(home, "state-must-not-exist")
	t.Setenv("PATH", t.TempDir())

	var out, errBuf bytes.Buffer
	code := runCLI([]string{
		"--broker-url", "http://127.0.0.1:7899",
		"--broker-auth", "Bearer super-secret-tok",
		"--name", "demo-peer",
		"--state-dir", stateDir,
		"setup-mcp", "--dry-run",
	}, &out, &errBuf)
	if code != 0 {
		t.Fatalf("setup-mcp --dry-run exited %d, stderr=%q", code, errBuf.String())
	}
	if _, err := os.Stat(stateDir); !os.IsNotExist(err) {
		t.Fatalf("setup-mcp --dry-run created state dir %s", stateDir)
	}
	if _, err := os.Stat(filepath.Join(home, ".codex", "config.toml")); !os.IsNotExist(err) {
		t.Fatalf("setup-mcp --dry-run created codex config")
	}
	if strings.Contains(out.String(), "super-secret-tok") {
		t.Fatalf("setup-mcp --dry-run leaked secret token in stdout")
	}
	if !strings.Contains(out.String(), "CLI") || !strings.Contains(out.String(), "Status") || !strings.Contains(out.String(), "Action / Manual Fallback") {
		t.Fatalf("expected aligned MCP table header, got:\n%s", out.String())
	}
}
