package main

import (
	"flag"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestHermesBoolFlagsAreNormalized(t *testing.T) {
	for _, name := range []string{"hermes", "no-auto-register"} {
		if !boolFlags[name] {
			t.Fatalf("expected boolFlags[%q] to be true", name)
		}
	}
	norm := normalizeArgs([]string{"connect", "--hermes", "--no-auto-register", "--hermes-url", "http://127.0.0.1:8642"})
	joined := strings.Join(norm, " ")
	if !strings.Contains(joined, "--hermes") || !strings.Contains(joined, "--no-auto-register") || !strings.Contains(joined, "--hermes-url http://127.0.0.1:8642") {
		t.Fatalf("hermes bool flags consumed following values: %v", norm)
	}
}

func TestHermesConnectFlagsParsingAndEnvFallbacks(t *testing.T) {
	t.Setenv("HERMES_HOME", "/tmp/hermes-home")
	t.Setenv("HERMES_API_URL", "http://hermes.example:8642")
	t.Setenv("HERMES_API_KEY", "env-secret-123456")

	var hf hermesConnectFlags
	fs := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	registerHermesConnectFlags(fs, &hf)
	if err := fs.Parse(normalizeArgsForFlagSet(nil, fs)); err != nil {
		t.Fatal(err)
	}
	explicit := map[string]bool{}
	fs.Visit(func(f *flag.Flag) { explicit[f.Name] = true })
	applyHermesFlagEnvFallbacks(explicit, &hf)
	if hf.home != "/tmp/hermes-home" || hf.url != "http://hermes.example:8642" || hf.key != "env-secret-123456" {
		t.Fatalf("env fallbacks not applied: %+v", hf)
	}
	if hf.timeout != "10m" {
		t.Fatalf("default timeout = %q", hf.timeout)
	}

	var hf2 hermesConnectFlags
	fs2 := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs2.SetOutput(io.Discard)
	registerHermesConnectFlags(fs2, &hf2)
	args := []string{
		"--hermes-url", "http://explicit:8642/",
		"--hermes-home", "/tmp/explicit-home",
		"--hermes-key", "explicit-secret-123456",
		"--profile", "coder",
		"--profiles", "coder,research",
		"--hermes-timeout", "90",
		"--no-auto-register",
	}
	if err := fs2.Parse(normalizeArgsForFlagSet(args, fs2)); err != nil {
		t.Fatal(err)
	}
	explicit2 := map[string]bool{}
	fs2.Visit(func(f *flag.Flag) { explicit2[f.Name] = true })
	applyHermesFlagEnvFallbacks(explicit2, &hf2)
	if hf2.url != "http://explicit:8642/" || hf2.home != "/tmp/explicit-home" || hf2.key != "explicit-secret-123456" ||
		hf2.profile != "coder" || hf2.profiles != "coder,research" || hf2.timeout != "90" || !hf2.noAutoRegister {
		t.Fatalf("explicit flags mismatch: %+v", hf2)
	}
}

func TestParseHermesTimeoutMain(t *testing.T) {
	if d, err := parseHermesTimeout("120"); err != nil || d != 120*time.Second {
		t.Fatalf("integer timeout = %v, %v", d, err)
	}
	if d, err := parseHermesTimeout("15m"); err != nil || d != 15*time.Minute {
		t.Fatalf("duration timeout = %v, %v", d, err)
	}
	if _, err := parseHermesTimeout("bad"); err == nil {
		t.Fatal("expected invalid timeout error")
	}
}

func TestSingleHermesHubClientCloneTagsPeerRole(t *testing.T) {
	base := &hub.Client{Name: "Hermes", Kind: "openbot-host", Role: "host", StateDir: t.TempDir()}
	single := newSingleHermesHubClient(base)
	if single == base {
		t.Fatal("single Hermes client was not cloned")
	}
	if single.Kind != "peer" || single.Role != "hermes" {
		t.Fatalf("single Hermes identity = kind %q role %q", single.Kind, single.Role)
	}
	if base.Kind != "openbot-host" || base.Role != "host" {
		t.Fatalf("source hub client mutated: kind %q role %q", base.Kind, base.Role)
	}
}
