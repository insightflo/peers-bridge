package setup

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/version"
)

var CLINames = []string{"claude", "codex", "agy", "pi", "gemini", "opencode", "openbot", "openclaw", "hc"}

type Check struct{ Name, Status, Detail string }
type Report struct {
	OK         bool    `json:"ok"`
	BrokerURL  string  `json:"broker_url"`
	HubAuth    string  `json:"hub_auth"`
	Executable string  `json:"executable"`
	Version    string  `json:"version"`
	SHA256     string  `json:"sha256"`
	OS         string  `json:"os"`
	Arch       string  `json:"arch"`
	Checks     []Check `json:"checks"`
}

func (r Report) String() string {
	var b strings.Builder
	fmt.Fprintf(&b, "peers doctor\n")
	fmt.Fprintf(&b, "  broker: %s\n  auth: %s\n  executable: %s\n  version: %s\n  sha256: %s\n", r.BrokerURL, r.HubAuth, r.Executable, r.Version, r.SHA256)
	for _, c := range r.Checks {
		fmt.Fprintf(&b, "  %-18s %-8s %s\n", c.Name, c.Status, c.Detail)
	}
	if r.OK {
		b.WriteString("  overall: ok\n")
	} else {
		b.WriteString("  overall: attention required\n")
	}
	return b.String()
}

func Redact(s, auth string) string {
	auth = strings.TrimSpace(auth)
	if auth == "" {
		return s
	}
	out := strings.ReplaceAll(s, auth, "[REDACTED]")
	tok := strings.TrimSpace(auth)
	if strings.HasPrefix(strings.ToLower(tok), "bearer ") {
		tok = strings.TrimSpace(tok[len("Bearer "):])
	}
	if tok != "" {
		out = strings.ReplaceAll(out, tok, "[REDACTED]")
	}
	return out
}

func Doctor(ctx context.Context, brokerURL, auth, cdpEndpoint string, jsonOut bool) (string, bool) {
	brokerURL = strings.TrimRight(brokerURL, "/")
	exe, _ := os.Executable()
	sha := ""
	if f, err := os.Open(exe); err == nil {
		h := sha256.New()
		_, _ = io.Copy(h, f)
		f.Close()
		sha = hex.EncodeToString(h.Sum(nil))
	}
	rep := Report{OK: true, BrokerURL: brokerURL, Executable: exe, Version: version.Version, SHA256: sha, OS: runtime.GOOS, Arch: runtime.GOARCH}
	rep.HubAuth = "missing"
	if strings.TrimSpace(auth) != "" {
		rep.HubAuth = "configured"
	}
	ok := false
	hc := &http.Client{Timeout: 5 * time.Second}
	for _, path := range []string{"/health", "/api/version"} {
		req, err := http.NewRequestWithContext(ctx, "GET", brokerURL+path, nil)
		if err != nil {
			continue
		}
		if auth != "" {
			req.Header.Set("Authorization", auth)
		}
		resp, err := hc.Do(req)
		if err == nil {
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			if resp.StatusCode < 500 {
				ok = resp.StatusCode < 400
				break
			}
		}
	}
	status := "ok"
	hubDetail := "broker reachable"
	if !ok {
		status = "error"
		hubDetail = "broker unreachable or unhealthy"
		rep.OK = false
	}
	rep.Checks = append(rep.Checks, Check{"hub", status, hubDetail})
	for _, name := range CLINames {
		path, err := exec.LookPath(name)
		if err != nil {
			rep.Checks = append(rep.Checks, Check{name, "missing", ""})
		} else {
			rep.Checks = append(rep.Checks, Check{name, "ok", path})
		}
	}
	cdpProbe := strings.TrimSpace(cdpEndpoint)
	disabled := strings.EqualFold(cdpProbe, "off") || strings.EqualFold(cdpProbe, "none") || strings.EqualFold(cdpProbe, "false") || strings.EqualFold(cdpProbe, "disabled")
	if cdpProbe == "" {
		cdpProbe = "http://127.0.0.1:9222"
	}
	if !disabled {
		u := cdpProbe
		if !strings.HasPrefix(u, "http") {
			u = "http://" + u
		}
		req, err := http.NewRequestWithContext(ctx, "GET", strings.TrimRight(u, "/")+"/json/version", nil)
		st := "ok"
		detail := "reachable"
		if err != nil {
			st = "missing"
			detail = "invalid endpoint"
		} else if resp, err := hc.Do(req); err != nil {
			st = "missing"
			detail = "unreachable"
		} else {
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
		}
		rep.Checks = append(rep.Checks, Check{"cdp", st, detail})
	}
	if jsonOut {
		b, _ := json.MarshalIndent(rep, "", "  ")
		return string(b), rep.OK
	}
	return rep.String(), rep.OK
}
