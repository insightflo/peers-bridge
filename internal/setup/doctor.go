package setup

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/version"
)

var CLINames = []string{"claude", "codex", "agy", "pi", "gemini", "opencode", "openbot", "openclaw", "hc"}

type Check struct {
	Name   string
	Status string
	Detail string
	Next   string `json:"Next,omitempty"`
}

type EnvFileCheck struct {
	Path         string   `json:"path"`
	Exists       bool     `json:"exists"`
	Mode         string   `json:"mode,omitempty"`
	PermOK       bool     `json:"perm_ok"`
	ShadowedKeys []string `json:"shadowed_keys,omitempty"`
}

type Report struct {
	OK         bool          `json:"ok"`
	BrokerURL  string        `json:"broker_url"`
	HubAuth    string        `json:"hub_auth"`
	Executable string        `json:"executable"`
	Version    string        `json:"version"`
	SHA256     string        `json:"sha256"`
	OS         string        `json:"os"`
	Arch       string        `json:"arch"`
	EnvFile    *EnvFileCheck `json:"env_file,omitempty"`
	Checks     []Check       `json:"checks"`
}

type DoctorOptions struct {
	BrokerURL     string
	BrokerAuth    string
	CDPEndpoint   string
	EnvFile       string
	AttachmentDir string
	JSON          bool
	HTTPClient    *http.Client
	Now           func() time.Time
}

func (r Report) String() string {
	var b strings.Builder
	fmt.Fprintf(&b, "peers doctor\n")
	fmt.Fprintf(&b, "  broker: %s\n  auth: %s\n  executable: %s\n  version: %s\n  sha256: %s\n", r.BrokerURL, r.HubAuth, r.Executable, r.Version, r.SHA256)
	if r.EnvFile != nil {
		fmt.Fprintf(&b, "  env_file: %s\n", r.EnvFile.Path)
	}
	for _, c := range r.Checks {
		if strings.TrimSpace(c.Next) != "" {
			fmt.Fprintf(&b, "  %-18s %-8s %-34s next: %s\n", c.Name, c.Status, c.Detail, c.Next)
		} else {
			fmt.Fprintf(&b, "  %-18s %-8s %s\n", c.Name, c.Status, c.Detail)
		}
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
	return DoctorWithOptions(ctx, DoctorOptions{
		BrokerURL:   brokerURL,
		BrokerAuth:  auth,
		CDPEndpoint: cdpEndpoint,
		JSON:        jsonOut,
	})
}

func DoctorWithOptions(ctx context.Context, opts DoctorOptions) (string, bool) {
	brokerURL := strings.TrimRight(opts.BrokerURL, "/")
	auth := opts.BrokerAuth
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

	hc := opts.HTTPClient
	if hc == nil {
		hc = &http.Client{Timeout: 5 * time.Second}
	}
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	ok := false
	var tlsState *tls.ConnectionState
	var versionBody []byte
	versionFetched := false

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
			if resp.TLS != nil && tlsState == nil {
				st := *resp.TLS
				tlsState = &st
			}
			if path == "/api/version" {
				versionFetched = true
				if resp.StatusCode >= 200 && resp.StatusCode < 300 {
					versionBody, _ = io.ReadAll(io.LimitReader(resp.Body, 64*1024))
				} else {
					_, _ = io.Copy(io.Discard, resp.Body)
				}
			} else {
				_, _ = io.Copy(io.Discard, resp.Body)
			}
			resp.Body.Close()
			if resp.StatusCode < 500 {
				ok = resp.StatusCode < 400
				break
			}
		}
	}

	hubCheck := Check{Name: "hub", Status: "ok", Detail: "broker reachable"}
	if !ok {
		hubCheck.Status = "error"
		hubCheck.Detail = "broker unreachable or unhealthy"
		hubCheck.Next = Redact(fmt.Sprintf("tailscale status; curl -fsS %s/health; or peers connect --grokbot --cdp off", brokerURL), auth)
		rep.OK = false
	}
	rep.Checks = append(rep.Checks, hubCheck)

	// Explicitly fetch /api/version when the hub is reachable (do not stop after /health).
	if ok && !versionFetched {
		if req, err := http.NewRequestWithContext(ctx, "GET", brokerURL+"/api/version", nil); err == nil {
			if auth != "" {
				req.Header.Set("Authorization", auth)
			}
			if resp, err := hc.Do(req); err == nil {
				if resp.TLS != nil && tlsState == nil {
					st := *resp.TLS
					tlsState = &st
				}
				if resp.StatusCode >= 200 && resp.StatusCode < 300 {
					versionBody, _ = io.ReadAll(io.LimitReader(resp.Body, 64*1024))
				} else {
					_, _ = io.Copy(io.Discard, resp.Body)
				}
				resp.Body.Close()
			}
		}
	}

	if hubVer := parseHubVersion(versionBody); hubVer != "" {
		if c, okSkew := checkVersionSkew(version.Version, hubVer); okSkew {
			rep.Checks = append(rep.Checks, c)
		}
	}

	if strings.HasPrefix(strings.ToLower(brokerURL), "https://") && tlsState != nil && len(tlsState.PeerCertificates) > 0 {
		rep.Checks = append(rep.Checks, checkTLSCertExpiry(tlsState.PeerCertificates[0].NotAfter, nowFn()))
	}

	if strings.TrimSpace(opts.EnvFile) != "" {
		ef, envCheck := checkEnvFile(config.ExpandPath(strings.TrimSpace(opts.EnvFile)), auth)
		rep.EnvFile = ef
		rep.Checks = append(rep.Checks, envCheck)
	}

	rep.Checks = append(rep.Checks, checkAttachmentDir(opts.AttachmentDir))

	for _, name := range CLINames {
		path, err := exec.LookPath(name)
		if err != nil {
			rep.Checks = append(rep.Checks, Check{Name: name, Status: "missing", Detail: ""})
		} else {
			rep.Checks = append(rep.Checks, Check{Name: name, Status: "ok", Detail: path})
		}
	}

	cdpProbe := strings.TrimSpace(opts.CDPEndpoint)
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
		c := Check{Name: "cdp", Status: "ok", Detail: "reachable"}
		if err != nil {
			c.Status = "missing"
			c.Detail = "invalid endpoint"
			c.Next = "pass a valid --cdp URL or --cdp off"
		} else if resp, err := hc.Do(req); err != nil {
			c.Status = "missing"
			c.Detail = "unreachable"
			c.Next = "start Chrome with --remote-debugging-port=9222 or pass --cdp off"
		} else {
			_, _ = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
		}
		rep.Checks = append(rep.Checks, c)
	}

	if opts.JSON {
		b, _ := json.MarshalIndent(rep, "", "  ")
		return string(b), rep.OK
	}
	return rep.String(), rep.OK
}

func parseHubVersion(body []byte) string {
	if len(body) == 0 {
		return ""
	}
	var payload struct {
		ServerVersion string `json:"server_version"`
		HubVersion    string `json:"hub_version"`
		Version       string `json:"version"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return ""
	}
	for _, candidate := range []string{payload.ServerVersion, payload.HubVersion, payload.Version} {
		if trimmed := strings.TrimSpace(candidate); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

func parseSemverParts(raw string) ([3]int, bool) {
	var parts [3]int
	cleaned := strings.TrimSpace(raw)
	cleaned = strings.TrimPrefix(cleaned, "v")
	cleaned = strings.TrimPrefix(cleaned, "V")
	if idx := strings.IndexAny(cleaned, "+-"); idx >= 0 {
		cleaned = cleaned[:idx]
	}
	if cleaned == "" {
		return parts, false
	}
	segs := strings.Split(cleaned, ".")
	if len(segs) < 2 || len(segs) > 3 {
		return parts, false
	}
	for i := 0; i < len(segs); i++ {
		n, err := strconv.Atoi(segs[i])
		if err != nil || n < 0 {
			return parts, false
		}
		parts[i] = n
	}
	return parts, true
}

func compareSemver(a, b string) (int, bool) {
	pa, oka := parseSemverParts(a)
	pb, okb := parseSemverParts(b)
	if !oka || !okb {
		return 0, false
	}
	for i := 0; i < 3; i++ {
		if pa[i] < pb[i] {
			return -1, true
		}
		if pa[i] > pb[i] {
			return 1, true
		}
	}
	return 0, true
}

func checkVersionSkew(cliVersion, hubVersion string) (Check, bool) {
	cmp, ok := compareSemver(cliVersion, hubVersion)
	if !ok {
		return Check{}, false
	}
	if cmp < 0 {
		return Check{
			Name:   "version_skew",
			Status: "warn",
			Detail: fmt.Sprintf("cli %s is behind hub %s", cliVersion, hubVersion),
			Next:   "peers self-update",
		}, true
	}
	if cmp > 0 {
		return Check{
			Name:   "version_skew",
			Status: "ok",
			Detail: fmt.Sprintf("cli %s is ahead of hub %s", cliVersion, hubVersion),
		}, true
	}
	return Check{
		Name:   "version_skew",
		Status: "ok",
		Detail: fmt.Sprintf("cli %s matches hub %s", cliVersion, hubVersion),
	}, true
}

func checkTLSCertExpiry(notAfter, now time.Time) Check {
	const warnWindow = 14 * 24 * time.Hour
	remaining := notAfter.Sub(now)
	dateStr := notAfter.UTC().Format("2006-01-02")
	if remaining <= 0 {
		return Check{
			Name:   "tls_cert",
			Status: "warn",
			Detail: fmt.Sprintf("TLS certificate expired (%s)", dateStr),
			Next:   "renew hub TLS certificate",
		}
	}
	if remaining <= warnWindow {
		days := int(remaining.Hours() / 24)
		return Check{
			Name:   "tls_cert",
			Status: "warn",
			Detail: fmt.Sprintf("TLS certificate expires in %d day(s) (%s)", days, dateStr),
			Next:   "renew hub TLS certificate before expiry",
		}
	}
	return Check{
		Name:   "tls_cert",
		Status: "ok",
		Detail: fmt.Sprintf("TLS certificate valid until %s", dateStr),
	}
}

func checkEnvFile(envPath, auth string) (*EnvFileCheck, Check) {
	st, err := os.Stat(envPath)
	if err != nil {
		ef := &EnvFileCheck{Path: envPath, Exists: false, PermOK: false}
		return ef, Check{
			Name:   "env_file",
			Status: "warn",
			Detail: Redact(fmt.Sprintf("%s not found", envPath), auth),
			Next:   fmt.Sprintf("create %s and run chmod 600 %s", envPath, envPath),
		}
	}
	if st.IsDir() {
		ef := &EnvFileCheck{Path: envPath, Exists: true, PermOK: false}
		return ef, Check{
			Name:   "env_file",
			Status: "warn",
			Detail: fmt.Sprintf("%s is a directory", envPath),
			Next:   "pass a hub.env file path via --env-file",
		}
	}
	perm := st.Mode().Perm()
	modeStr := fmt.Sprintf("%04o", perm)
	permOK := runtime.GOOS == "windows" || (perm&0077 == 0)

	var shadowed []string
	if fileVals, loadErr := config.LoadEnvFile(envPath); loadErr == nil {
		for k := range fileVals {
			if strings.TrimSpace(k) == "" {
				continue
			}
			if shellVal, exists := os.LookupEnv(k); exists && strings.TrimSpace(shellVal) != "" {
				shadowed = append(shadowed, k)
			}
		}
		sort.Strings(shadowed)
	}

	ef := &EnvFileCheck{
		Path:         envPath,
		Exists:       true,
		Mode:         modeStr,
		PermOK:       permOK,
		ShadowedKeys: shadowed,
	}

	switch {
	case !permOK && len(shadowed) > 0:
		return ef, Check{
			Name:   "env_file",
			Status: "warn",
			Detail: Redact(fmt.Sprintf("%s has broad permissions (%s); shadowed by shell env: %s", envPath, modeStr, strings.Join(shadowed, ", ")), auth),
			Next:   fmt.Sprintf("chmod 600 %s && unset %s", envPath, strings.Join(shadowed, " ")),
		}
	case !permOK:
		return ef, Check{
			Name:   "env_file",
			Status: "warn",
			Detail: Redact(fmt.Sprintf("%s has broad permissions (%s, want 0600)", envPath, modeStr), auth),
			Next:   fmt.Sprintf("chmod 600 %s", envPath),
		}
	case len(shadowed) > 0:
		return ef, Check{
			Name:   "env_file",
			Status: "warn",
			Detail: Redact(fmt.Sprintf("%s (%s); shadowed by shell env: %s", envPath, modeStr, strings.Join(shadowed, ", ")), auth),
			Next:   fmt.Sprintf("unset %s", strings.Join(shadowed, " ")),
		}
	default:
		return ef, Check{
			Name:   "env_file",
			Status: "ok",
			Detail: Redact(fmt.Sprintf("%s (%s)", envPath, modeStr), auth),
		}
	}
}

func resolveAttachmentDir(explicit string) string {
	if trimmed := strings.TrimSpace(explicit); trimmed != "" {
		return config.ExpandPath(trimmed)
	}
	if envDir := strings.TrimSpace(os.Getenv("PEERS_BRIDGE_ATTACHMENT_DIR")); envDir != "" {
		return config.ExpandPath(envDir)
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".peers-bridge", "attachments")
	}
	return filepath.Join(os.TempDir(), "peers-bridge-attachments")
}

func probeDirWritable(dir string) error {
	f, err := os.CreateTemp(dir, ".peers-doctor-write-*")
	if err != nil {
		return err
	}
	name := f.Name()
	_ = f.Close()
	_ = os.Remove(name)
	return nil
}

func checkAttachmentDir(explicit string) Check {
	dir := resolveAttachmentDir(explicit)
	st, err := os.Stat(dir)
	if err == nil {
		if !st.IsDir() {
			return Check{
				Name:   "attachments",
				Status: "warn",
				Detail: fmt.Sprintf("%s exists but is not a directory", dir),
				Next:   "set PEERS_BRIDGE_ATTACHMENT_DIR to a writable directory",
			}
		}
		if werr := probeDirWritable(dir); werr != nil {
			return Check{
				Name:   "attachments",
				Status: "warn",
				Detail: fmt.Sprintf("not writable (%s)", dir),
				Next:   fmt.Sprintf("chmod u+w %s or set PEERS_BRIDGE_ATTACHMENT_DIR", dir),
			}
		}
		return Check{
			Name:   "attachments",
			Status: "ok",
			Detail: fmt.Sprintf("writable (%s)", dir),
		}
	}
	if os.IsNotExist(err) {
		cur := filepath.Dir(dir)
		for {
			pst, perr := os.Stat(cur)
			if perr == nil {
				if pst.IsDir() && probeDirWritable(cur) == nil {
					return Check{
						Name:   "attachments",
						Status: "ok",
						Detail: fmt.Sprintf("parent writable (%s)", dir),
					}
				}
				return Check{
					Name:   "attachments",
					Status: "warn",
					Detail: fmt.Sprintf("parent %s not writable for %s", cur, dir),
					Next:   "set PEERS_BRIDGE_ATTACHMENT_DIR to a writable directory",
				}
			}
			next := filepath.Dir(cur)
			if next == cur {
				break
			}
			cur = next
		}
	}
	return Check{
		Name:   "attachments",
		Status: "warn",
		Detail: fmt.Sprintf("inaccessible (%s)", dir),
		Next:   "set PEERS_BRIDGE_ATTACHMENT_DIR to a writable directory",
	}
}
