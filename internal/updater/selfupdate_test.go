package updater

import (
	"context"
	"crypto/sha256"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestBinaryName(t *testing.T) {
	n := BinaryName()
	if !strings.HasPrefix(n, "peers-") || !strings.Contains(n, runtime.GOOS) {
		t.Fatalf("name=%q", n)
	}
}

func TestSelfUpdateVerifiedAndMismatch(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell-script executable verification is unix-specific")
	}
	payload := []byte("#!/bin/sh\necho peers-test-version\n")
	sum := fmt.Sprintf("%x", sha256.Sum256(payload))
	asset := BinaryName()
	var ts *httptest.Server
	ts = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/bundle/manifest":
			fmt.Fprintf(w, `{"version":"1","files":{%q:{"sha256":%q,"size":%d,"url":"/api/bundle/%s"}}}`, asset, sum, len(payload), asset)
		case "/api/bundle/" + asset:
			w.Write(payload)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	dir := t.TempDir()
	exe := filepath.Join(dir, "peers")
	os.WriteFile(exe, []byte("old"), 0755)
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: dir})
	res, err := selfUpdateTo(context.Background(), hc, exe, false)
	if err != nil || !res.Updated {
		t.Fatalf("res=%+v err=%v", res, err)
	}
	b, _ := os.ReadFile(exe)
	if string(b) != string(payload) {
		t.Fatalf("not replaced: %q", b)
	}
	if _, err := os.Stat(exe + ".new"); !os.IsNotExist(err) {
		t.Fatal("temp remained")
	}

	bad := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/bundle/manifest" {
			fmt.Fprintf(w, `{"version":"1","files":{%q:{"sha256":"0000000000000000000000000000000000000000000000000000000000000000","size":1,"url":"/api/bundle/%s"}}}`, asset, asset)
			return
		}
		if r.URL.Path == "/api/bundle/"+asset {
			w.Write([]byte("x"))
			return
		}
		w.WriteHeader(404)
	}))
	defer bad.Close()
	exe2 := filepath.Join(dir, "peers2")
	os.WriteFile(exe2, []byte("old"), 0755)
	hc2 := hub.New(config.Config{BrokerURL: bad.URL, Name: "t", StateDir: dir})
	if _, err := selfUpdateTo(context.Background(), hc2, exe2, true); err == nil || !strings.Contains(err.Error(), "sha256 mismatch") {
		t.Fatalf("expected mismatch, got %v", err)
	}
	b, _ = os.ReadFile(exe2)
	if string(b) != "old" {
		t.Fatal("mismatch replaced binary")
	}
}
