package updater

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
	"github.com/insightflo/peers-bridge/internal/version"
)

type Result struct {
	Updated                        bool
	NeedsRestart                   bool
	Version, Asset, SHA256, Detail string
}

var selfUpdateMu sync.Mutex

// Package hooks keep the stale-process comparison deterministic for unit tests.
var (
	runningExeSHA  = version.ExecutableSHA256
	runningVersion = func() string { return version.Version }
)

// targetManifestVersion is the version the manifest advertises for the binary
// payload, normalized to a plain "1.2.3" string.
func targetManifestVersion(m *hub.BundleManifest) string {
	if m == nil {
		return ""
	}
	v := m.Version
	if m.Binaries != nil && strings.TrimSpace(m.Binaries.Version) != "" {
		v = m.Binaries.Version
	}
	v = strings.TrimSpace(v)
	v = strings.TrimPrefix(v, "v")
	return strings.TrimSpace(v)
}

func targetOrRunningVersion(m *hub.BundleManifest) string {
	if v := targetManifestVersion(m); v != "" {
		return v
	}
	return version.Version
}

// isRunningProcessStale reports whether the process in memory differs from the
// binary the manifest points at, even when the file on disk already matches.
func isRunningProcessStale(m *hub.BundleManifest, targetSHA string) bool {
	targetVer := targetManifestVersion(m)
	runningVer := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(runningVersion()), "v"))
	if targetVer != "" && runningVer != "" && targetVer != runningVer {
		return true
	}
	bootSHA := strings.TrimSpace(runningExeSHA())
	if bootSHA != "" && targetSHA != "" && !strings.EqualFold(bootSHA, targetSHA) {
		return true
	}
	return false
}

func BinaryName() string {
	name := "peers-" + runtime.GOOS + "-" + runtime.GOARCH
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	return name
}

func sha256File(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func checksumFromManifest(m *hub.BundleManifest) (string, string, error) {
	asset := BinaryName()
	if m != nil && m.Files != nil {
		if f, ok := m.Files[asset]; ok && f.SHA256 != "" {
			u := f.URL
			if u == "" {
				u = "/bundle/" + asset
			}
			return f.SHA256, u, nil
		}
	}
	if m != nil && m.Binaries != nil && m.Binaries.Platforms.Map != nil {
		if osMap, ok := m.Binaries.Platforms.Map[runtime.GOOS]; ok {
			if f, ok2 := osMap[runtime.GOARCH]; ok2 && f.SHA256 != "" {
				u := f.URL
				if u == "" {
					u = strings.TrimRight(m.Binaries.ReleaseBaseURL, "/") + "/" + asset
				}
				return f.SHA256, u, nil
			}
		}
	}
	return "", "", errors.New("checksum missing for " + asset)
}

func parseChecksums(text, asset string) string {
	for _, line := range strings.Split(text, "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && strings.TrimLeft(fields[len(fields)-1], "*") == asset {
			return strings.ToLower(fields[0])
		}
	}
	return ""
}

type checksumSource struct {
	checksumsURL string
	baseURL      string
}

func firstReleaseURL(values []string) string {
	if len(values) == 0 {
		return ""
	}
	return strings.TrimSpace(values[0])
}

func checksumURLBase(u string) string {
	u = strings.TrimRight(u, "/")
	if i := strings.LastIndex(u, "/"); i >= 0 {
		return u[:i]
	}
	return u
}

func fallbackChecksumSources(m *hub.BundleManifest, releaseURL string) []checksumSource {
	seen := map[string]bool{}
	var out []checksumSource
	add := func(checksums, base string) {
		checksums = strings.TrimSpace(checksums)
		if checksums == "" || seen[checksums] {
			return
		}
		seen[checksums] = true
		out = append(out, checksumSource{checksumsURL: checksums, baseURL: strings.TrimRight(base, "/")})
	}
	if m != nil && m.Binaries != nil {
		base := strings.TrimRight(m.Binaries.ReleaseBaseURL, "/")
		checksums := strings.TrimSpace(m.Binaries.ChecksumsURL)
		if base == "" {
			base = checksumURLBase(checksums)
		}
		if checksums == "" && base != "" {
			checksums = base + "/peers-checksums.txt"
		}
		add(checksums, base)
	}
	if releaseURL != "" {
		r := strings.TrimRight(releaseURL, "/")
		if strings.HasSuffix(r, ".txt") || strings.Contains(strings.ToLower(r), "checksum") {
			add(r, checksumURLBase(r))
		} else {
			add(r+"/peers-checksums.txt", r)
		}
	}
	const githubBase = "https://github.com/insightflo/peers-bridge/releases/latest/download"
	add(githubBase+"/peers-checksums.txt", githubBase)
	return out
}

func resolveChecksum(ctx context.Context, hc *hub.Client, m *hub.BundleManifest, releaseURL string) (sha, downloadURL string, err error) {
	sha, downloadURL, err = checksumFromManifest(m)
	if err == nil {
		return sha, downloadURL, nil
	}
	asset := BinaryName()
	var fetchErr error
	for _, src := range fallbackChecksumSources(m, releaseURL) {
		b, e := fetchURL(ctx, hc, src.checksumsURL)
		if e != nil {
			fetchErr = e
			continue
		}
		if parsed := parseChecksums(string(b), asset); parsed != "" {
			base := src.baseURL
			if base == "" {
				base = checksumURLBase(src.checksumsURL)
			}
			return parsed, strings.TrimRight(base, "/") + "/" + asset, nil
		}
	}
	if fetchErr != nil {
		return "", "", fmt.Errorf("checksum missing for %s; fallback fetch failed: %w", asset, fetchErr)
	}
	return "", "", errors.New("checksum missing for " + asset)
}

func verifyExecutable(path string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "--version")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("downloaded binary did not execute: %w", err)
	}
	if !strings.Contains(strings.ToLower(string(out)), "peers") && !strings.Contains(string(out), version.Version) {
		return errors.New("downloaded binary returned unexpected version output")
	}
	return nil
}

func CheckUpdate(ctx context.Context, hc *hub.Client, releaseURLOpt ...string) (Result, error) {
	exe, err := os.Executable()
	if err != nil {
		return Result{}, err
	}
	exe = version.CleanExecutablePath(exe)
	m, err := hc.FetchBundleManifest(ctx)
	if err != nil {
		return Result{}, err
	}
	sha, _, err := resolveChecksum(ctx, hc, m, firstReleaseURL(releaseURLOpt))
	if err != nil {
		return Result{}, err
	}
	cur, _ := sha256File(exe)
	if strings.EqualFold(cur, sha) && isRunningProcessStale(m, sha) {
		return Result{Updated: false, NeedsRestart: true, Version: version.Version, Asset: BinaryName(), SHA256: sha, Detail: "restart required (binary on disk already updated)"}, nil
	}
	return Result{Updated: false, Version: version.Version, Asset: BinaryName(), SHA256: sha, Detail: map[bool]string{true: "update available", false: "already up to date"}[!strings.EqualFold(cur, sha)]}, nil
}

func SelfUpdate(ctx context.Context, hc *hub.Client, force bool, releaseURLOpt ...string) (Result, error) {
	exe, err := os.Executable()
	if err != nil {
		return Result{}, err
	}
	return selfUpdateTo(ctx, hc, version.CleanExecutablePath(exe), force, releaseURLOpt...)
}

func selfUpdateTo(ctx context.Context, hc *hub.Client, exe string, force bool, releaseURLOpt ...string) (Result, error) {
	selfUpdateMu.Lock()
	defer selfUpdateMu.Unlock()

	exe = version.CleanExecutablePath(exe)
	asset := BinaryName()
	m, err := hc.FetchBundleManifest(ctx)
	if err != nil {
		return Result{}, err
	}
	sha, url, err := resolveChecksum(ctx, hc, m, firstReleaseURL(releaseURLOpt))
	if err != nil {
		return Result{}, err
	}
	cur, _ := sha256File(exe)
	if strings.EqualFold(cur, sha) && !force {
		if isRunningProcessStale(m, sha) {
			return Result{Updated: false, NeedsRestart: true, Version: targetOrRunningVersion(m), Asset: asset, SHA256: sha, Detail: "binary on disk already updated; restarting"}, nil
		}
		return Result{Updated: false, NeedsRestart: false, Version: version.Version, Asset: asset, SHA256: sha, Detail: "already up to date"}, nil
	}
	b, err := fetchURL(ctx, hc, url)
	if err != nil {
		return Result{}, err
	}
	got := fmt.Sprintf("%x", sha256.Sum256(b))
	if !strings.EqualFold(got, sha) {
		return Result{}, fmt.Errorf("sha256 mismatch: expected verified checksum, got different content")
	}
	tmpFile, err := os.CreateTemp(filepath.Dir(exe), ".peers-update-*")
	if err != nil {
		return Result{}, err
	}
	tmp := tmpFile.Name()
	defer func() { _ = os.Remove(tmp) }()
	if _, err := tmpFile.Write(b); err != nil {
		_ = tmpFile.Close()
		return Result{}, err
	}
	if err := tmpFile.Close(); err != nil {
		return Result{}, err
	}
	if err := os.Chmod(tmp, 0755); err != nil {
		return Result{}, err
	}
	if err := verifyExecutable(tmp); err != nil {
		return Result{}, err
	}
	if runtime.GOOS == "windows" {
		old := exe + ".old"
		_ = os.Remove(old)
		if err := os.Rename(exe, old); err != nil {
			_ = os.Remove(tmp)
			return Result{}, err
		}
		if err := os.Rename(tmp, exe); err != nil {
			_ = os.Rename(old, exe)
			return Result{}, err
		}
	} else {
		if err := os.Rename(tmp, exe); err != nil {
			_ = os.Remove(tmp)
			return Result{}, err
		}
	}
	return Result{Updated: true, NeedsRestart: true, Version: version.Version, Asset: asset, SHA256: sha, Detail: "updated"}, nil
}

func fetchURL(ctx context.Context, hc *hub.Client, url string) ([]byte, error) {
	if strings.HasPrefix(url, "/") {
		asset := strings.TrimPrefix(url, "/bundle/")
		asset = strings.TrimPrefix(asset, "/api/bundle/")
		return hc.FetchBundleFile(ctx, asset)
	}
	req, err := http.NewRequestWithContext(ctx, "GET", url, nil)
	if err != nil {
		return nil, err
	}
	client := &http.Client{Timeout: 5 * time.Minute}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("download HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 256<<20))
}

func Restart() { proc.CleanupOldExecutable(); _ = proc.RestartSelf() }
