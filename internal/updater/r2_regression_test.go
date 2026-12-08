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
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

func TestR2CheckUpdateReleaseURLFallback(t *testing.T) {
	asset := BinaryName()
	expected := strings.Repeat("ab", 32)
	var checksumHits, githubBaseHits int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/bundle/manifest":
			// Neither files nor binaries.platforms contains this platform, so
			// the updater must use release fallback rather than fail hard.
			fmt.Fprint(w, `{"version":"1","files":{},"binaries":{"platforms":{}}}`)
		case "/release/peers-checksums.txt":
			atomic.AddInt32(&checksumHits, 1)
			fmt.Fprintf(w, "%s  %s\n", expected, asset)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: t.TempDir()})
	res, err := CheckUpdate(context.Background(), hc, ts.URL+"/release")
	if err != nil {
		t.Fatal(err)
	}
	if res.SHA256 != expected || atomic.LoadInt32(&checksumHits) == 0 || atomic.LoadInt32(&githubBaseHits) != 0 {
		t.Fatalf("fallback result=%+v checksumHits=%d", res, checksumHits)
	}
}

func TestR2SelfUpdateUsesReleaseURLFallback(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell executable verification is unix-specific")
	}
	asset := BinaryName()
	payload := []byte("#!/bin/sh\necho peers-r2-fallback\n")
	sum := fmt.Sprintf("%x", sha256.Sum256(payload))
	var assetHits int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/bundle/manifest":
			fmt.Fprint(w, `{"version":"1","files":{},"binaries":{"platforms":{}}}`)
		case "/release/peers-checksums.txt":
			fmt.Fprintf(w, "%s  %s\n", sum, asset)
		case "/release/" + asset:
			atomic.AddInt32(&assetHits, 1)
			_, _ = w.Write(payload)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()
	dir := t.TempDir()
	exe := filepath.Join(dir, "peers")
	if err := os.WriteFile(exe, []byte("old"), 0755); err != nil {
		t.Fatal(err)
	}
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: dir})
	res, err := selfUpdateTo(context.Background(), hc, exe, false, ts.URL+"/release")
	if err != nil || !res.Updated {
		t.Fatalf("self update res=%+v err=%v", res, err)
	}
	if atomic.LoadInt32(&assetHits) != 1 {
		t.Fatalf("release asset hits=%d", assetHits)
	}
	b, _ := os.ReadFile(exe)
	if string(b) != string(payload) {
		t.Fatalf("binary not replaced from release fallback")
	}
}

func TestR2SelfUpdateSingleFlightConcurrent(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell executable verification is unix-specific")
	}
	asset := BinaryName()
	payload := []byte("#!/bin/sh\necho peers-r2-single-flight\n")
	sum := fmt.Sprintf("%x", sha256.Sum256(payload))
	var assetHits, inFlight, maxInFlight int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/bundle/manifest":
			fmt.Fprintf(w, `{"version":"1","files":{%q:{"sha256":%q,"size":%d,"url":"/api/bundle/%s"}}}`, asset, sum, len(payload), asset)
		case "/api/bundle/" + asset:
			atomic.AddInt32(&assetHits, 1)
			current := atomic.AddInt32(&inFlight, 1)
			for {
				max := atomic.LoadInt32(&maxInFlight)
				if current <= max || atomic.CompareAndSwapInt32(&maxInFlight, max, current) {
					break
				}
			}
			time.Sleep(25 * time.Millisecond)
			_, _ = w.Write(payload)
			atomic.AddInt32(&inFlight, -1)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	dir := t.TempDir()
	exe := filepath.Join(dir, "peers")
	if err := os.WriteFile(exe, []byte("old"), 0755); err != nil {
		t.Fatal(err)
	}
	hc := hub.New(config.Config{BrokerURL: ts.URL, Name: "t", StateDir: dir})

	const workers = 4
	start := make(chan struct{})
	errCh := make(chan error, workers)
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			_, err := selfUpdateTo(context.Background(), hc, exe, false)
			errCh <- err
		}()
	}
	close(start)
	wg.Wait()
	close(errCh)
	for err := range errCh {
		if err != nil {
			t.Error(err)
		}
	}
	if t.Failed() {
		return
	}
	if got := atomic.LoadInt32(&assetHits); got != 1 {
		t.Fatalf("concurrent updates downloaded asset %d times, want 1", got)
	}
	if got := atomic.LoadInt32(&maxInFlight); got != 1 {
		t.Fatalf("asset downloads overlapped %d deep, want single-flight", got)
	}
	b, err := os.ReadFile(exe)
	if err != nil {
		t.Fatal(err)
	}
	if string(b) != string(payload) {
		t.Fatal("final binary does not match verified update payload")
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), ".peers-update-") {
			t.Fatalf("temporary update file remained: %s", entry.Name())
		}
	}
}
