package main

import (
	"reflect"
	"strings"
	"testing"
)

func TestExtractGlobalArgsAcceptsAsAliasBeforeAndAfterSend(t *testing.T) {
	tests := []struct {
		name string
		args []string
		gv   []string
	}{
		{name: "name before send", args: []string{"--name", "alpha", "send", "CEO", "hello"}, gv: []string{"--name", "alpha"}},
		{name: "name after send", args: []string{"send", "CEO", "hello", "--name", "alpha"}, gv: []string{"--name", "alpha"}},
		{name: "as before send", args: []string{"--as", "alpha", "send", "CEO", "hello"}, gv: []string{"--name", "alpha"}},
		{name: "as after send", args: []string{"send", "CEO", "hello", "--as", "alpha"}, gv: []string{"--name", "alpha"}},
		{name: "name equals after send", args: []string{"send", "CEO", "hello", "--name=alpha"}, gv: []string{"--name=alpha"}},
		{name: "as equals after send", args: []string{"send", "CEO", "hello", "--as=alpha"}, gv: []string{"--name=alpha"}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			gv, rest := extractGlobalArgs(tc.args)
			if !reflect.DeepEqual(gv, tc.gv) {
				t.Fatalf("gv=%v want %v", gv, tc.gv)
			}
			if len(rest) == 0 || rest[0] != "send" {
				t.Fatalf("rest=%v", rest)
			}
			for _, arg := range rest {
				if arg == "--as" || arg == "--name" || strings.HasPrefix(arg, "--as=") || strings.HasPrefix(arg, "--name=") {
					t.Fatalf("global alias flag leaked into rest=%v", rest)
				}
			}
		})
	}
}

func TestExtractGlobalArgsDashDashStopsGlobalScanning(t *testing.T) {
	args := []string{"send", "CEO", "hello", "--", "--as", "literal", "--name", "x"}
	gv, rest := extractGlobalArgs(args)
	if len(gv) != 0 {
		t.Fatalf("gv=%v", gv)
	}
	if !reflect.DeepEqual(rest, args) {
		t.Fatalf("rest=%v want %v", rest, args)
	}
}

func TestExtractGlobalArgsNeverConsumesDashDashAsValue(t *testing.T) {
	for _, flagName := range []string{"--name", "--as"} {
		t.Run(flagName, func(t *testing.T) {
			gv, rest := extractGlobalArgs([]string{"send", "CEO", "hello", flagName, "--", "literal"})
			wantGV := []string{"--name"}
			if !reflect.DeepEqual(gv, wantGV) {
				t.Fatalf("gv=%v want %v", gv, wantGV)
			}
			joined := strings.Join(rest, " ")
			if !strings.Contains(joined, "-- literal") {
				t.Fatalf("terminator was consumed as value: rest=%v", rest)
			}
		})
	}
}

func TestValidateGlobalArgsRejectsEmptyExplicitAliases(t *testing.T) {
	tests := [][]string{
		{"--name="},
		{"--name", ""},
		{"--as="},
		{"--as", ""},
		{"send", "CEO", "hello", "--name", "--", "literal"},
		{"send", "CEO", "hello", "--as", "--", "literal"},
	}
	for _, args := range tests {
		t.Run(strings.Join(args, " "), func(t *testing.T) {
			gv, _ := extractGlobalArgs(args)
			if err := validateGlobalArgs(gv); err == nil {
				t.Fatalf("expected usage error for args=%v gv=%v", args, gv)
			} else if !strings.Contains(err.Error(), "--name") {
				t.Fatalf("usage error does not identify --name: %v", err)
			}
		})
	}
}

func TestValidateGlobalArgsAcceptsExplicitAliases(t *testing.T) {
	for _, args := range [][]string{
		{"--name", "alpha", "send", "CEO", "hello"},
		{"--as=alpha", "send", "CEO", "hello"},
	} {
		gv, _ := extractGlobalArgs(args)
		if err := validateGlobalArgs(gv); err != nil {
			t.Fatalf("unexpected usage error for args=%v: %v", args, err)
		}
	}
}
