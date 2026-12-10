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

func unsetEnvForTest(t *testing.T, key string) {
	t.Helper()
	old, existed := os.LookupEnv(key)
	if err := os.Unsetenv(key); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if existed {
			_ = os.Setenv(key, old)
		} else {
			_ = os.Unsetenv(key)
		}
	})
}

func TestResolveExportsAdapterEnvFileValues(t *testing.T) {
	keys := []string{
		"OPENBOT_AUTOMATION_DIR",
		"OPENBOT_TRANSPORT",
		"OPENBOT_AGENTS_REFRESH_SECONDS",
		"PEERS_BRIDGE_ATTACHMENT_DIR",
		"HERMES_API_URL",
		"GROKBOT_CDP_URL",
		"PEERS_STATE_DIR",
	}
	for _, key := range keys {
		unsetEnvForTest(t, key)
	}
	stateDir := filepath.Join(t.TempDir(), "state")
	envPath := filepath.Join(t.TempDir(), "hub.env")
	text := "OPENBOT_AUTOMATION_DIR=/tmp/openbot-automation\n" +
		"OPENBOT_TRANSPORT=api\n" +
		"OPENBOT_AGENTS_REFRESH_SECONDS=17\n" +
		"PEERS_BRIDGE_ATTACHMENT_DIR=/tmp/peers-attachments\n" +
		"HERMES_API_URL=http://hermes-file.test\n" +
		"GROKBOT_CDP_URL=http://grok-file.test\n" +
		"PEERS_STATE_DIR=" + stateDir + "\n"
	if err := os.WriteFile(envPath, []byte(text), 0600); err != nil {
		t.Fatal(err)
	}
	cfg, err := Resolve(Options{EnvFile: envPath})
	if err != nil {
		t.Fatal(err)
	}
	for key, want := range map[string]string{
		"OPENBOT_AUTOMATION_DIR":         "/tmp/openbot-automation",
		"OPENBOT_TRANSPORT":              "api",
		"OPENBOT_AGENTS_REFRESH_SECONDS": "17",
		"PEERS_BRIDGE_ATTACHMENT_DIR":    "/tmp/peers-attachments",
		"HERMES_API_URL":                 "http://hermes-file.test",
		"GROKBOT_CDP_URL":                "http://grok-file.test",
		"PEERS_STATE_DIR":                stateDir,
	} {
		if got := os.Getenv(key); got != want {
			t.Fatalf("%s=%q want %q", key, got, want)
		}
	}
	if cfg.StateDir != stateDir {
		t.Fatalf("state dir=%q want %q", cfg.StateDir, stateDir)
	}
}

func TestResolveDoesNotOverrideProcessEnvWithEnvFile(t *testing.T) {
	unsetEnvForTest(t, "OPENBOT_TRANSPORT")
	unsetEnvForTest(t, "HERMES_API_URL")
	t.Setenv("OPENBOT_TRANSPORT", "cli")
	t.Setenv("HERMES_API_URL", "http://hermes-shell.test")
	envPath := filepath.Join(t.TempDir(), "hub.env")
	if err := os.WriteFile(envPath, []byte("OPENBOT_TRANSPORT=api\nHERMES_API_URL=http://hermes-file.test\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := Resolve(Options{EnvFile: envPath}); err != nil {
		t.Fatal(err)
	}
	if got := os.Getenv("OPENBOT_TRANSPORT"); got != "cli" {
		t.Fatalf("OPENBOT_TRANSPORT=%q want shell value", got)
	}
	if got := os.Getenv("HERMES_API_URL"); got != "http://hermes-shell.test" {
		t.Fatalf("HERMES_API_URL=%q want shell value", got)
	}
}

func TestResolveSkipsEmptyEnvFileValuesWhenExporting(t *testing.T) {
	unsetEnvForTest(t, "OPENBOT_AUTOMATION_DIR")
	t.Setenv("OPENBOT_TRANSPORT", "cli")
	envPath := filepath.Join(t.TempDir(), "hub.env")
	text := "OPENBOT_AUTOMATION_DIR=\nOPENBOT_TRANSPORT=api\n"
	if err := os.WriteFile(envPath, []byte(text), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := Resolve(Options{EnvFile: envPath}); err != nil {
		t.Fatal(err)
	}
	if value, exists := os.LookupEnv("OPENBOT_AUTOMATION_DIR"); exists {
		t.Fatalf("empty env-file value exported OPENBOT_AUTOMATION_DIR=%q", value)
	}
	if got := os.Getenv("OPENBOT_TRANSPORT"); got != "cli" {
		t.Fatalf("OPENBOT_TRANSPORT=%q want shell value", got)
	}
}

func TestResolveHerdrTerminalAutoIsolation(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	for _, key := range []string{
		"PEERS_STATE_DIR", "CLAUDE_PEERS_STATE_DIR", "CLAUDE_PEERS_NAME",
		"HC_TERMINAL_ID", "HERDR_TERMINAL_ID", "OPENBOT_AGENT_ID", "PEERS_BRIDGE_AGENT_ID",
		"PEERS_ENV_FILE", "PEERS_BRIDGE_ENV_FILE",
	} {
		unsetEnvForTest(t, key)
	}

	childDir := filepath.Join(home, ".peers-bridge", "herdr-state", "children", "t155")
	if err := os.MkdirAll(childDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(childDir, "state.json"), []byte(`{"peer_id":"brjgrcv7","alias":"paperwork 리드"}`), 0600); err != nil {
		t.Fatal(err)
	}

	t.Run("HC_TERMINAL_ID resolves existing child state", func(t *testing.T) {
		t.Setenv("HC_TERMINAL_ID", "t155")
		cfg, err := Resolve(Options{})
		if err != nil {
			t.Fatal(err)
		}
		if cfg.StateDir != childDir {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, childDir)
		}
		if cfg.Name != "paperwork 리드" {
			t.Fatalf("Name=%q want %q", cfg.Name, "paperwork 리드")
		}
	})

	t.Run("HERDR_TERMINAL_ID fallback resolves existing child state", func(t *testing.T) {
		unsetEnvForTest(t, "HC_TERMINAL_ID")
		t.Setenv("HERDR_TERMINAL_ID", "t155")
		cfg, err := Resolve(Options{})
		if err != nil {
			t.Fatal(err)
		}
		if cfg.StateDir != childDir {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, childDir)
		}
	})

	t.Run("missing child state.json falls back to default client dir", func(t *testing.T) {
		t.Setenv("HC_TERMINAL_ID", "t999")
		cfg, err := Resolve(Options{})
		if err != nil {
			t.Fatal(err)
		}
		want := filepath.Join(home, ".peers-bridge", "client")
		if cfg.StateDir != want {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, want)
		}
	})

	t.Run("unsafe terminal ID is rejected", func(t *testing.T) {
		t.Setenv("HC_TERMINAL_ID", "../escape")
		cfg, err := Resolve(Options{})
		if err != nil {
			t.Fatal(err)
		}
		want := filepath.Join(home, ".peers-bridge", "client")
		if cfg.StateDir != want {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, want)
		}
	})

	t.Run("explicit state-dir overrides herdr terminal auto-isolation", func(t *testing.T) {
		t.Setenv("HC_TERMINAL_ID", "t155")
		explicit := filepath.Join(home, "explicit-state")
		cfg, err := Resolve(Options{StateDir: explicit})
		if err != nil {
			t.Fatal(err)
		}
		if cfg.StateDir != explicit {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, explicit)
		}
	})

	t.Run("explicit mismatched --name isolates away from herdr child state", func(t *testing.T) {
		t.Setenv("HC_TERMINAL_ID", "t155")
		cfg, err := Resolve(Options{Name: "other-bot"})
		if err != nil {
			t.Fatal(err)
		}
		want := filepath.Join(home, ".peers-bridge", "client", "other-bot")
		if cfg.StateDir != want {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, want)
		}
	})
}

func TestResolveOpenBotAgentEnvAutoIsolation(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	for _, key := range []string{
		"PEERS_STATE_DIR", "CLAUDE_PEERS_STATE_DIR", "CLAUDE_PEERS_NAME",
		"HC_TERMINAL_ID", "HERDR_TERMINAL_ID", "OPENBOT_AGENT_ID", "PEERS_BRIDGE_AGENT_ID",
		"PEERS_ENV_FILE", "PEERS_BRIDGE_ENV_FILE",
	} {
		unsetEnvForTest(t, key)
	}

	t.Run("OPENBOT_AGENT_ID isolates under agents dir", func(t *testing.T) {
		t.Setenv("OPENBOT_AGENT_ID", "agent-sis")
		cfg, err := Resolve(Options{})
		if err != nil {
			t.Fatal(err)
		}
		want := filepath.Join(home, ".peers-bridge", "agents", "agent-sis")
		if cfg.StateDir != want {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, want)
		}
	})

	t.Run("PEERS_BRIDGE_AGENT_ID isolates under agents dir", func(t *testing.T) {
		unsetEnvForTest(t, "OPENBOT_AGENT_ID")
		t.Setenv("PEERS_BRIDGE_AGENT_ID", "Worker_One")
		cfg, err := Resolve(Options{})
		if err != nil {
			t.Fatal(err)
		}
		want := filepath.Join(home, ".peers-bridge", "agents", "worker_one")
		if cfg.StateDir != want {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, want)
		}
	})

	t.Run("explicit --name overrides agent env isolation", func(t *testing.T) {
		t.Setenv("OPENBOT_AGENT_ID", "agent-sis")
		cfg, err := Resolve(Options{Name: "custom"})
		if err != nil {
			t.Fatal(err)
		}
		want := filepath.Join(home, ".peers-bridge", "client", "custom")
		if cfg.StateDir != want {
			t.Fatalf("StateDir=%q want %q", cfg.StateDir, want)
		}
	})
}
