package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestR2NormalizePreservesSeparatorAndDashValues(t *testing.T) {
	got := normalizeArgs([]string{"--", "-hello"})
	if strings.Join(got, " ") != "-- -hello" {
		t.Fatalf("separator not preserved: %v", got)
	}
	got = normalizeArgs([]string{"pos", "--", "--json", "-x"})
	if strings.Join(got, " ") != "pos -- --json -x" {
		t.Fatalf("flags after separator were normalized: %v", got)
	}

	fs := flag.NewFlagSet("task", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	title := fs.String("title", "", "title")
	urgent := fs.Bool("urgent", false, "bool")
	if err := fs.Parse(normalizeArgsForFlagSet([]string{"--title", "-urgent"}, fs)); err != nil {
		t.Fatal(err)
	}
	if *title != "-urgent" || *urgent {
		t.Fatalf("dash-prefixed value misparsed title=%q urgent=%v", *title, *urgent)
	}
}

func TestR2ExtractGlobalSingleDashHelpAndVersion(t *testing.T) {
	gv, rest := extractGlobalArgs([]string{"-h"})
	if len(gv) != 1 || gv[0] != "-h" || len(rest) != 0 {
		t.Fatalf("-h gv=%v rest=%v", gv, rest)
	}
	gv, rest = extractGlobalArgs([]string{"-version"})
	if len(gv) != 1 || gv[0] != "-version" || len(rest) != 0 {
		t.Fatalf("-version gv=%v rest=%v", gv, rest)
	}
}

func r2CommandClient(t *testing.T, capture func(map[string]any)) (*hub.Client, func()) {
	t.Helper()
	var attachments int
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"me"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		case "/attachments":
			attachments++
			fmt.Fprintf(w, `{"id":"att%d"}`, attachments)
		case "/send-message", "/create-task", "/update-task":
			b, _ := io.ReadAll(r.Body)
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			capture(m)
			fmt.Fprint(w, `{"ok":true,"id":9}`)
		default:
			w.WriteHeader(404)
		}
	}))
	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "cli-test", StateDir: t.TempDir()})
	return hc, ts.Close
}

func TestR2SendRepeatableFilesReplyToProactive(t *testing.T) {
	var mu sync.Mutex
	var payload map[string]any
	hc, closeServer := r2CommandClient(t, func(m map[string]any) {
		mu.Lock()
		payload = m
		mu.Unlock()
	})
	defer closeServer()
	dir := t.TempDir()
	f1 := filepath.Join(dir, "one.txt")
	f2 := filepath.Join(dir, "two.txt")
	if err := os.WriteFile(f1, []byte("1"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f2, []byte("2"), 0600); err != nil {
		t.Fatal(err)
	}
	code := cmdSend(context.Background(), hc, []string{"target", "hello", "--file", f1, "--file", f2, "--reply-to", "42", "--proactive"}, false)
	if code != 0 {
		t.Fatalf("cmdSend code=%d", code)
	}
	mu.Lock()
	defer mu.Unlock()
	if payload["reply_to_id"].(float64) != 42 || payload["proactive"] != true {
		t.Fatalf("reply/proactive payload=%v", payload)
	}
	atts, ok := payload["attachments"].([]any)
	if !ok || len(atts) != 2 || atts[0] != "att1" || atts[1] != "att2" {
		t.Fatalf("repeatable files payload=%v", payload)
	}
}

func TestR2NotifyToAndDashPrefixedText(t *testing.T) {
	var mu sync.Mutex
	var payload map[string]any
	hc, closeServer := r2CommandClient(t, func(m map[string]any) {
		mu.Lock()
		payload = m
		mu.Unlock()
	})
	defer closeServer()
	code := cmdSend(context.Background(), hc, []string{"--to", "operator", "--", "-hello"}, true)
	if code != 0 {
		t.Fatalf("cmdSend notify code=%d", code)
	}
	mu.Lock()
	defer mu.Unlock()
	if payload["to_id"] != "operator" || payload["text"] != "-hello" || payload["proactive"] != true {
		t.Fatalf("notify payload=%v", payload)
	}
}

func TestR2TaskCreateUpdateAliases(t *testing.T) {
	var mu sync.Mutex
	payloads := []map[string]any{}
	hc, closeServer := r2CommandClient(t, func(m map[string]any) {
		mu.Lock()
		payloads = append(payloads, m)
		mu.Unlock()
	})
	defer closeServer()
	if code := cmdTask(context.Background(), hc, []string{"create", "--title", "-urgent", "--assignee", "alice", "--assignee", "bob", "--update", "first note"}); code != 0 {
		t.Fatalf("create code=%d", code)
	}
	if code := cmdTask(context.Background(), hc, []string{"update", "7", "--status", "done", "--assignee", "carol", "--title", "renamed", "--update", "done note"}); code != 0 {
		t.Fatalf("update code=%d", code)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(payloads) != 2 {
		t.Fatalf("payloads=%v", payloads)
	}
	create := payloads[0]
	if create["title"] != "-urgent" || create["latest_update"] != "first note" {
		t.Fatalf("create payload=%v", create)
	}
	arr, ok := create["assignees"].([]any)
	if !ok || len(arr) != 2 || arr[0] != "alice" || arr[1] != "bob" {
		t.Fatalf("create assignees=%v", create)
	}
	update := payloads[1]
	if update["status"] != "done" || update["title"] != "renamed" || update["latest_update"] != "done note" {
		t.Fatalf("update payload=%v", update)
	}
	arr, ok = update["assignees"].([]any)
	if !ok || len(arr) != 1 || arr[0] != "carol" {
		t.Fatalf("update assignees=%v", update)
	}
}

func TestR2FlagAndModeRegistrationsExist(t *testing.T) {
	b, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatal(err)
	}
	src := string(b)
	for _, snippet := range []string{
		`f.String("cli", "", "target CLI")`,
		`f.String("release-url", "", "release base or checksums URL")`,
		`f.String("cdp-url", "", "cdp URL alias")`,
		`f.String("session", "", "herdr terminal/session alias")`,
		`f.String("openbot-url", "", "OpenBot API URL")`,
		`f.String("agents", "", "comma-separated OpenBot agents")`,
		`connect.RunHerdrHost(`,
		`connect.RunOpenBotHost(`,
		`wireDaemon(ctx, hc, d)`,
	} {
		if !strings.Contains(src, snippet) {
			t.Fatalf("main.go missing regression snippet %q", snippet)
		}
	}
}

func TestR2ConnectOpenBotClientURLPrecedence(t *testing.T) {
	t.Setenv("OPENBOT_API_URL", "")
	if ob := newConnectOpenBotClient(""); ob.APIURL != "" {
		t.Fatalf("empty flag/env should leave APIURL empty, got %q", ob.APIURL)
	}
	t.Setenv("OPENBOT_API_URL", "http://env-openbot.test")
	if ob := newConnectOpenBotClient(""); ob.APIURL != "http://env-openbot.test" {
		t.Fatalf("env APIURL=%q", ob.APIURL)
	}
	if ob := newConnectOpenBotClient("http://flag-openbot.test"); ob.APIURL != "http://flag-openbot.test" {
		t.Fatalf("flag APIURL=%q", ob.APIURL)
	}
}

func TestR2MaybeSetupConnectMCPAutoResolutionWarnsWithoutFatal(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/register":
			fmt.Fprint(w, `{"id":"me"}`)
		case "/heartbeat":
			fmt.Fprint(w, `{"ok":true}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	binDir := t.TempDir()
	claudePath := filepath.Join(binDir, "claude")
	if err := os.WriteFile(claudePath, []byte("#!/bin/sh\nexit 7\n"), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", binDir)
	hc := hub.New(config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "cli-test", StateDir: t.TempDir()})
	cfg := config.Config{BrokerURL: ts.URL, BrokerAuth: "tok", Name: "cli-test", StateDir: t.TempDir()}

	oldStderr := os.Stderr
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stderr = w
	ok := maybeSetupConnectMCP(context.Background(), hc, cfg, "auto", true, false)
	_ = w.Close()
	os.Stderr = oldStderr
	warning, _ := io.ReadAll(r)
	_ = r.Close()

	if ok {
		t.Fatal("failed best-effort MCP setup unexpectedly returned ok")
	}
	text := string(warning)
	if !strings.Contains(text, "warning:") || !strings.Contains(text, "continuing without MCP setup") || !strings.Contains(text, "claude failed") {
		t.Fatalf("missing non-fatal auto setup warning: %q", text)
	}
}
