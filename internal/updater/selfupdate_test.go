package updater

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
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

func TestCheckUpdateRealBrokerPlatformsArrayHostedBinary(t *testing.T) {
	asset := BinaryName()
	expected := strings.Repeat("cd", 32)
	payload := fmt.Sprintf(`{
		"version":"0.5.14",
		"files":{%q:{"sha256":%q,"size":123,"url":"/api/bundle/%s"}},
		"binaries":{
			"version":"0.5.14",
			"release_base_url":"https://github.com/insightflo/peers-bridge/releases/download/v0.5.14",
			"checksums_url":"https://github.com/insightflo/peers-bridge/releases/download/v0.5.14/peers-checksums.txt",
			"platforms":["peers-darwin-arm64","peers-linux-arm64","peers-linux-amd64","peers-windows-amd64.exe"]
		}
	}`, asset, expected, asset)
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/bundle/manifest" {
			fmt.Fprint(w, payload)
			return
		}
		w.WriteHeader(404)
	}))
	defer ts.Close()
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: t.TempDir()})
	res, err := CheckUpdate(context.Background(), hc)
	if err != nil {
		t.Fatalf("real broker manifest check failed: %v", err)
	}
	if res.SHA256 != expected || res.Asset != asset {
		t.Fatalf("check result=%+v", res)
	}
}

func TestCheckUpdateRealBrokerPlatformsArrayChecksumFallback(t *testing.T) {
	asset := BinaryName()
	expected := strings.Repeat("ef", 32)
	var ts *httptest.Server
	ts = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/bundle/manifest":
			fmt.Fprintf(w, `{
				"version":"0.5.14",
				"files":{},
				"binaries":{
					"version":"0.5.14",
					"release_base_url":%q,
					"checksums_url":%q,
					"platforms":["peers-darwin-arm64","peers-linux-arm64","peers-linux-amd64","peers-windows-amd64.exe"]
				}
			}`, ts.URL+"/release", ts.URL+"/release/peers-checksums.txt")
		case "/release/peers-checksums.txt":
			fmt.Fprintf(w, "%s  %s\n", expected, asset)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: t.TempDir()})
	res, err := CheckUpdate(context.Background(), hc)
	if err != nil {
		t.Fatalf("real broker checksum fallback failed: %v", err)
	}
	if res.SHA256 != expected {
		t.Fatalf("fallback sha=%q want %q", res.SHA256, expected)
	}
}

func TestChecksumFromLegacyNestedPlatformsObject(t *testing.T) {
	sum := strings.Repeat("ab", 32)
	manifestJSON := fmt.Sprintf(`{
		"version":"1",
		"files":{},
		"binaries":{
			"version":"1",
			"release_base_url":"http://release",
			"checksums_url":"http://release/peers-checksums.txt",
			"platforms":{%q:{%q:{"sha256":%q,"size":1}}}
		}
	}`, runtime.GOOS, runtime.GOARCH, sum)
	var m hub.BundleManifest
	if err := json.Unmarshal([]byte(manifestJSON), &m); err != nil {
		t.Fatal(err)
	}
	sha, u, err := checksumFromManifest(&m)
	if err != nil {
		t.Fatal(err)
	}
	if sha != sum || u != "http://release/"+BinaryName() {
		t.Fatalf("legacy nested checksum sha=%q url=%q", sha, u)
	}
}

func TestChecksumFromManifestDefaultsToDirectBundleURL(t *testing.T) {
	asset := BinaryName()
	sum := strings.Repeat("ab", 32)
	m := &hub.BundleManifest{Files: map[string]hub.BundleFile{
		asset: {SHA256: sum, Size: 1},
	}}
	sha, u, err := checksumFromManifest(m)
	if err != nil {
		t.Fatal(err)
	}
	if sha != sum || u != "/bundle/"+asset {
		t.Fatalf("sha=%q url=%q", sha, u)
	}
}

func TestFetchURLHandlesDirectAndAPIBundlePrefixes(t *testing.T) {
	asset := BinaryName()
	payload := []byte("bundle-bytes")
	for _, input := range []string{"/bundle/" + asset, "/api/bundle/" + asset} {
		t.Run(input, func(t *testing.T) {
			var sawAPIFallback bool
			ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/api/bundle/"+asset {
					sawAPIFallback = true
					w.Write(payload)
					return
				}
				w.WriteHeader(404)
			}))
			defer ts.Close()
			hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: t.TempDir()})
			got, err := fetchURL(context.Background(), hc, input)
			if err != nil || string(got) != string(payload) {
				t.Fatalf("got=%q err=%v", got, err)
			}
			if !sawAPIFallback {
				t.Fatal("legacy /api/bundle fallback was not used")
			}
		})
	}
}

// overrideRunningProcess pins the package hooks used by the stale-process check
// and restores them when the test finishes.
func overrideRunningProcess(t *testing.T, bootSHA, ver string) {
	t.Helper()
	origSHA, origVer := runningExeSHA, runningVersion
	t.Cleanup(func() {
		runningExeSHA = origSHA
		runningVersion = origVer
	})
	runningExeSHA = func() string { return bootSHA }
	runningVersion = func() string { return ver }
}

// sharedBinaryServer serves a manifest whose target checksum is the payload
// already written to the shared binary path, and counts download attempts.
func sharedBinaryServer(t *testing.T, payload []byte) (*httptest.Server, *int32) {
	t.Helper()
	asset := BinaryName()
	sum := fmt.Sprintf("%x", sha256.Sum256(payload))
	var downloads int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/bundle/manifest":
			fmt.Fprintf(w, `{"version":"1","files":{%q:{"sha256":%q,"size":%d,"url":"/api/bundle/%s"}}}`, asset, sum, len(payload), asset)
		case "/api/bundle/" + asset:
			atomic.AddInt32(&downloads, 1)
			_, _ = w.Write(payload)
		default:
			w.WriteHeader(404)
		}
	}))
	return ts, &downloads
}

func TestSelfUpdateRestartsStaleDaemonOnUpdatedDiskBinary(t *testing.T) {
	payload := []byte("#!/bin/sh\necho peers-disk-already-updated\n")
	ts, downloads := sharedBinaryServer(t, payload)
	defer ts.Close()

	dir := t.TempDir()
	exe := filepath.Join(dir, "peers")
	if err := os.WriteFile(exe, payload, 0755); err != nil {
		t.Fatal(err)
	}
	// Running process is the old binary: in-memory version and boot SHA both
	// differ from what the shared path now contains.
	overrideRunningProcess(t, strings.Repeat("11", 32), "0.0.1")

	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: dir})
	res, err := selfUpdateTo(context.Background(), hc, exe, false)
	if err != nil {
		t.Fatal(err)
	}
	if res.Updated || !res.NeedsRestart {
		t.Fatalf("res=%+v want Updated=false NeedsRestart=true", res)
	}
	if res.Detail != "binary on disk already updated; restarting" {
		t.Fatalf("detail=%q", res.Detail)
	}
	if got := atomic.LoadInt32(downloads); got != 0 {
		t.Fatalf("downloaded target asset %d times, want 0", got)
	}
	b, err := os.ReadFile(exe)
	if err != nil {
		t.Fatal(err)
	}
	if string(b) != string(payload) {
		t.Fatal("shared binary was modified by a no-op update path")
	}
}

func TestSelfUpdateNoRestartWhenDiskAndProcessBothCurrent(t *testing.T) {
	payload := []byte("#!/bin/sh\necho peers-current\n")
	sum := fmt.Sprintf("%x", sha256.Sum256(payload))
	ts, downloads := sharedBinaryServer(t, payload)
	defer ts.Close()

	dir := t.TempDir()
	exe := filepath.Join(dir, "peers")
	if err := os.WriteFile(exe, payload, 0755); err != nil {
		t.Fatal(err)
	}
	overrideRunningProcess(t, sum, "1")

	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: dir})
	res, err := selfUpdateTo(context.Background(), hc, exe, false)
	if err != nil {
		t.Fatal(err)
	}
	if res.Updated || res.NeedsRestart {
		t.Fatalf("res=%+v want Updated=false NeedsRestart=false", res)
	}
	if res.Detail != "already up to date" {
		t.Fatalf("detail=%q", res.Detail)
	}
	if got := atomic.LoadInt32(downloads); got != 0 {
		t.Fatalf("downloaded target asset %d times, want 0", got)
	}
}

func TestSelfUpdateResolvesDeletedExecutablePath(t *testing.T) {
	payload := []byte("#!/bin/sh\necho peers-deleted-path\n")
	ts, downloads := sharedBinaryServer(t, payload)
	defer ts.Close()

	dir := t.TempDir()
	exe := filepath.Join(dir, "peers")
	if err := os.WriteFile(exe, payload, 0755); err != nil {
		t.Fatal(err)
	}
	overrideRunningProcess(t, strings.Repeat("22", 32), "1")

	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: dir})
	res, err := selfUpdateTo(context.Background(), hc, exe+" (deleted)", false)
	if err != nil {
		t.Fatal(err)
	}
	if res.Updated || !res.NeedsRestart {
		t.Fatalf("res=%+v want Updated=false NeedsRestart=true", res)
	}
	if got := atomic.LoadInt32(downloads); got != 0 {
		t.Fatalf("downloaded target asset %d times, want 0", got)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if entry.Name() != "peers" {
			t.Fatalf("unexpected file created for deleted path: %q", entry.Name())
		}
	}
}
