package main

import (
	"strings"
	"testing"
)

func TestNormalizeArgsInterspersed(t *testing.T) {
	got := normalizeArgs([]string{"send", "target", "hello", "--file", "a.txt", "--room", "r"})
	joined := strings.Join(got, " ")
	if !(strings.Index(joined, "--file") < strings.Index(joined, "send")) {
		t.Fatalf("not normalized: %v", got)
	}
	if got[len(got)-3:] == nil {
		t.Fatal("impossible")
	}
}

func TestNormalizeArgsDashDashAndBool(t *testing.T) {
	got := normalizeArgs([]string{"doctor", "--json", "pos", "--", "--literal"})
	if strings.Join(got, " ") != "--json doctor pos -- --literal" {
		t.Fatalf("got=%v", got)
	}
}

func TestStdinOrPassthrough(t *testing.T) {
	if stdinOr("hello") != "hello" {
		t.Fatal("passthrough")
	}
}

func TestExtractGlobalArgsAfterSubcommand(t *testing.T) {
	gv, rest := extractGlobalArgs([]string{"send", "target", "hello", "--file", "a", "--broker-url", "http://hub", "--name", "bot"})
	if len(rest) == 0 || rest[0] != "send" {
		t.Fatalf("rest=%v", rest)
	}
	joined := strings.Join(gv, " ")
	if !strings.Contains(joined, "--broker-url") || !strings.Contains(joined, "--name") {
		t.Fatalf("gv=%v", gv)
	}
	for _, x := range rest {
		if x == "--broker-url" || x == "--name" {
			t.Fatalf("global leaked into rest=%v", rest)
		}
	}
}
