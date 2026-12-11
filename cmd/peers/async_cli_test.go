package main

import (
	"flag"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/connect"
)

func TestAsyncSilentAckIsRegisteredBoolFlag(t *testing.T) {
	if !boolFlags["async-silent-ack"] {
		t.Fatal("expected boolFlags[\"async-silent-ack\"] to be true")
	}
	norm := normalizeArgs([]string{"connect", "--async-silent-ack", "--async-ack-delay", "20s", "--herdr"})
	joined := strings.Join(norm, " ")
	if !strings.Contains(joined, "--async-silent-ack") || !strings.Contains(joined, "--async-ack-delay 20s") {
		t.Fatalf("async flags were mangled by normalization: %v", norm)
	}
}

func TestAsyncConnectFlagsParsingAndEnvFallbacks(t *testing.T) {
	t.Setenv("PEERS_ASYNC_RECEPTION", "1")
	t.Setenv("PEERS_ASYNC_ACK_DELAY", "18")
	t.Setenv("PEERS_ASYNC_SILENT_ACK", "on")
	t.Setenv("PEERS_AUTO_SPLIT_TASK", "1")

	// 1) Defaults + env fallbacks when flags are omitted.
	var af asyncConnectFlags
	fs := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	registerAsyncConnectFlags(fs, &af)
	if err := fs.Parse(normalizeArgsForFlagSet([]string{}, fs)); err != nil {
		t.Fatal(err)
	}
	explicit := map[string]bool{}
	fs.Visit(func(f *flag.Flag) { explicit[f.Name] = true })
	applyAsyncFlagEnvFallbacks(explicit, &af)

	if !af.asyncReception || !af.autoSplitTask {
		t.Fatalf("env fallbacks not applied: %+v", af)
	}
	if af.asyncAckDelay != "18" {
		t.Fatalf("ack delay env fallback = %q, want 18", af.asyncAckDelay)
	}
	if !af.asyncSilentAck {
		t.Fatalf("silent-ack env fallback not applied: %+v", af)
	}
	cfg := connect.AsyncReceptionConfig{
		Enabled:       af.asyncReception,
		AckDelay:      connect.ParseAsyncAckDelay(af.asyncAckDelay),
		SilentAck:     af.asyncSilentAck,
		AutoSplitTask: af.autoSplitTask,
	}
	if cfg.AckDelay != 18*time.Second || !cfg.SilentAck {
		t.Fatalf("resolved async config = %+v", cfg)
	}

	// 2) Explicit flags override env vars.
	var af2 asyncConnectFlags
	fs2 := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs2.SetOutput(io.Discard)
	registerAsyncConnectFlags(fs2, &af2)
	args := []string{
		"--async-reception=false",
		"--auto-split-task=false",
		"--async-ack-delay", "1500ms",
		"--async-silent-ack=false",
	}
	if err := fs2.Parse(normalizeArgsForFlagSet(args, fs2)); err != nil {
		t.Fatal(err)
	}
	explicit2 := map[string]bool{}
	fs2.Visit(func(f *flag.Flag) { explicit2[f.Name] = true })
	applyAsyncFlagEnvFallbacks(explicit2, &af2)

	if af2.asyncReception || af2.autoSplitTask || af2.asyncSilentAck {
		t.Fatalf("explicit false flags must override env: %+v", af2)
	}
	if af2.asyncAckDelay != "1500ms" {
		t.Fatalf("explicit ack delay = %q, want 1500ms", af2.asyncAckDelay)
	}
	if got := connect.ParseAsyncAckDelay(af2.asyncAckDelay); got != 1500*time.Millisecond {
		t.Fatalf("parsed explicit ack delay = %v, want 1500ms", got)
	}
}

func TestAsyncAckDelayDefaultsWhenUnset(t *testing.T) {
	t.Setenv("PEERS_ASYNC_ACK_DELAY", "")
	var af asyncConnectFlags
	fs := flag.NewFlagSet("connect", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	registerAsyncConnectFlags(fs, &af)
	if err := fs.Parse(normalizeArgsForFlagSet([]string{}, fs)); err != nil {
		t.Fatal(err)
	}
	applyAsyncFlagEnvFallbacks(map[string]bool{}, &af)
	if af.asyncAckDelay != "" {
		t.Fatalf("ack delay should stay empty when unset, got %q", af.asyncAckDelay)
	}
	// Zero delay resolves to the package default (15s).
	dispDefault := connect.ParseAsyncAckDelay("")
	if dispDefault != 0 {
		t.Fatalf("empty delay parse = %v, want 0 (dispatcher default)", dispDefault)
	}
	if connect.DefaultAsyncAckDelay != 15*time.Second {
		t.Fatalf("DefaultAsyncAckDelay = %v, want 15s", connect.DefaultAsyncAckDelay)
	}
}
