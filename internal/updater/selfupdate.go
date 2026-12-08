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
	"runtime"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
	"github.com/insightflo/peers-bridge/internal/version"
)

type Result struct {
	Updated                        bool
	Version, Asset, SHA256, Detail string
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
				u = "/api/bundle/" + asset
			}
			return f.SHA256, u, nil
		}
	}
	if m != nil && m.Binaries != nil && m.Binaries.Platforms != nil {
		if osMap, ok := m.Binaries.Platforms[runtime.GOOS]; ok {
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

func CheckUpdate(ctx context.Context, hc *hub.Client) (Result, error) {
	exe, err := os.Executable()
	if err != nil {
		return Result{}, err
	}
	m, err := hc.FetchBundleManifest(ctx)
	if err != nil {
		return Result{}, err
	}
	sha, _, err := checksumFromManifest(m)
	if err != nil {
		return Result{}, err
	}
	cur, _ := sha256File(exe)
	return Result{Updated: false, Version: version.Version, Asset: BinaryName(), SHA256: sha, Detail: map[bool]string{true: "update available", false: "already up to date"}[!strings.EqualFold(cur, sha)]}, nil
}

func SelfUpdate(ctx context.Context, hc *hub.Client, force bool) (Result, error) {
	exe, err := os.Executable()
	if err != nil {
		return Result{}, err
	}
	return selfUpdateTo(ctx, hc, exe, force)
}

func selfUpdateTo(ctx context.Context, hc *hub.Client, exe string, force bool) (Result, error) {
	asset := BinaryName()
	m, err := hc.FetchBundleManifest(ctx)
	if err != nil {
		return Result{}, err
	}
	sha, url, err := checksumFromManifest(m)
	if err != nil {
		checksumsURL := ""
		baseURL := ""
		if m != nil && m.Binaries != nil {
			checksumsURL = m.Binaries.ChecksumsURL
			baseURL = m.Binaries.ReleaseBaseURL
		}
		if checksumsURL == "" {
			checksumsURL = "https://github.com/insightflo/peers-bridge/releases/latest/download/peers-checksums.txt"
			baseURL = "https://github.com/insightflo/peers-bridge/releases/latest/download"
		}
		if checksumsURL != "" {
			b, e := fetchURL(ctx, hc, checksumsURL)
			if e != nil {
				return Result{}, err
			}
			sha = parseChecksums(string(b), asset)
			if sha != "" {
				url = strings.TrimRight(baseURL, "/") + "/" + asset
			} else {
				return Result{}, errors.New("checksum missing for " + asset)
			}
		} else {
			return Result{}, err
		}
	}
	cur, _ := sha256File(exe)
	if strings.EqualFold(cur, sha) && !force {
		return Result{Updated: false, Version: version.Version, Asset: asset, SHA256: sha, Detail: "already up to date"}, nil
	}
	b, err := fetchURL(ctx, hc, url)
	if err != nil {
		return Result{}, err
	}
	got := fmt.Sprintf("%x", sha256.Sum256(b))
	if !strings.EqualFold(got, sha) {
		return Result{}, fmt.Errorf("sha256 mismatch: expected verified checksum, got different content")
	}
	tmp := exe + ".new"
	if err := os.WriteFile(tmp, b, 0755); err != nil {
		return Result{}, err
	}
	if err := os.Chmod(tmp, 0755); err != nil {
		_ = os.Remove(tmp)
		return Result{}, err
	}
	if err := verifyExecutable(tmp); err != nil {
		_ = os.Remove(tmp)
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
	return Result{Updated: true, Version: version.Version, Asset: asset, SHA256: sha, Detail: "updated"}, nil
}

func fetchURL(ctx context.Context, hc *hub.Client, url string) ([]byte, error) {
	if strings.HasPrefix(url, "/") {
		return hc.FetchBundleFile(ctx, strings.TrimPrefix(url, "/api/bundle/"))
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
