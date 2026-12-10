package setup

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/insightflo/peers-bridge/internal/version"
)

func findCheck(checks []Check, name string) *Check {
	for i := range checks {
		if checks[i].Name == name {
			return &checks[i]
		}
	}
	return nil
}

func TestDoctorEnvFilePermissionsAndShadowingNoSecretLeak(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix permission bits test")
	}
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			fmt.Fprint(w, "ok")
			return
		}
		if r.URL.Path == "/api/version" {
			fmt.Fprintf(w, `{"server_version":%q}`, version.Version)
			return
		}
		w.WriteHeader(404)
	}))
	defer ts.Close()

	dir := t.TempDir()
	envPath := filepath.Join(dir, "hub.env")
	fileSecret := "file-super-secret-value-999"
	shellSecret := "shell-super-secret-value-888"
	content := fmt.Sprintf("CLAUDE_PEERS_BROKER_URL=%s\nCLAUDE_PEERS_BROKER_AUTH=%s\n", ts.URL, fileSecret)
	if err := os.WriteFile(envPath, []byte(content), 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(envPath, 0644); err != nil {
		t.Fatal(err)
	}

	// Ensure no shell shadowing first: 0644 should warn with chmod 600 guidance.
	t.Setenv("CLAUDE_PEERS_BROKER_URL", "")
	t.Setenv("CLAUDE_PEERS_BROKER_AUTH", "")
	out, ok := DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     ts.URL,
		BrokerAuth:    "Bearer " + fileSecret,
		CDPEndpoint:   "off",
		EnvFile:       envPath,
		AttachmentDir: filepath.Join(dir, "att"),
		JSON:          true,
	})
	if !ok {
		t.Fatalf("expected healthy hub with env warning to stay ok=true; out=%s", out)
	}
	if strings.Contains(out, fileSecret) {
		t.Fatalf("doctor JSON leaked file secret: %s", out)
	}
	var rep Report
	if err := json.Unmarshal([]byte(out), &rep); err != nil {
		t.Fatal(err)
	}
	if rep.EnvFile == nil || !rep.EnvFile.Exists || rep.EnvFile.PermOK || rep.EnvFile.Mode != "0644" {
		t.Fatalf("unexpected EnvFile for 0644: %+v", rep.EnvFile)
	}
	ec := findCheck(rep.Checks, "env_file")
	if ec == nil || ec.Status != "warn" || !strings.Contains(ec.Next, "chmod 600") {
		t.Fatalf("expected 0644 warn with chmod 600 next, got %+v", ec)
	}

	// Tighten permissions to 0600 -> should be ok with no shadowed keys.
	if err := os.Chmod(envPath, 0600); err != nil {
		t.Fatal(err)
	}
	out, _ = DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     ts.URL,
		BrokerAuth:    "Bearer " + fileSecret,
		CDPEndpoint:   "off",
		EnvFile:       envPath,
		AttachmentDir: filepath.Join(dir, "att"),
		JSON:          true,
	})
	var repOK Report
	if err := json.Unmarshal([]byte(out), &repOK); err != nil {
		t.Fatal(err)
	}
	if repOK.EnvFile == nil || !repOK.EnvFile.PermOK || repOK.EnvFile.Mode != "0600" || len(repOK.EnvFile.ShadowedKeys) != 0 {
		t.Fatalf("unexpected EnvFile for 0600: %+v", repOK.EnvFile)
	}
	ec = findCheck(repOK.Checks, "env_file")
	if ec == nil || ec.Status != "ok" {
		t.Fatalf("expected 0600 env_file ok, got %+v", ec)
	}

	// Shadow CLAUDE_PEERS_BROKER_URL and CLAUDE_PEERS_BROKER_AUTH via shell env.
	t.Setenv("CLAUDE_PEERS_BROKER_URL", "http://shadowed.example")
	t.Setenv("CLAUDE_PEERS_BROKER_AUTH", shellSecret)
	outJSON, _ := DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     ts.URL,
		BrokerAuth:    "Bearer " + shellSecret,
		CDPEndpoint:   "off",
		EnvFile:       envPath,
		AttachmentDir: filepath.Join(dir, "att"),
		JSON:          true,
	})
	if strings.Contains(outJSON, fileSecret) || strings.Contains(outJSON, shellSecret) {
		t.Fatalf("shadowed env_file JSON leaked secret: %s", outJSON)
	}
	var repShadow Report
	if err := json.Unmarshal([]byte(outJSON), &repShadow); err != nil {
		t.Fatal(err)
	}
	if repShadow.EnvFile == nil || len(repShadow.EnvFile.ShadowedKeys) != 2 {
		t.Fatalf("expected 2 shadowed keys, got %+v", repShadow.EnvFile)
	}
	ec = findCheck(repShadow.Checks, "env_file")
	if ec == nil || ec.Status != "warn" || !strings.Contains(ec.Detail, "CLAUDE_PEERS_BROKER_AUTH") || !strings.Contains(ec.Next, "unset ") {
		t.Fatalf("expected shadowing warning, got %+v", ec)
	}

	// Human output must render next: column and must NOT leak secrets.
	outHuman, _ := DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     ts.URL,
		BrokerAuth:    "Bearer " + shellSecret,
		CDPEndpoint:   "off",
		EnvFile:       envPath,
		AttachmentDir: filepath.Join(dir, "att"),
		JSON:          false,
	})
	if strings.Contains(outHuman, fileSecret) || strings.Contains(outHuman, shellSecret) {
		t.Fatalf("human output leaked secret:\n%s", outHuman)
	}
	if !strings.Contains(outHuman, "next: unset ") {
		t.Fatalf("expected next: column in human output:\n%s", outHuman)
	}
}

func TestDoctorVersionSkewFetchesAPIVersionAfterHealth(t *testing.T) {
	var versionHits atomic.Int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			fmt.Fprint(w, "ok")
		case "/api/version":
			versionHits.Add(1)
			fmt.Fprint(w, `{"server_version":"9.9.9"}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer ts.Close()

	out, ok := DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     ts.URL,
		CDPEndpoint:   "off",
		AttachmentDir: t.TempDir(),
		JSON:          true,
	})
	if !ok {
		t.Fatalf("expected ok=true, out=%s", out)
	}
	if versionHits.Load() == 0 {
		t.Fatal("doctor stopped after /health and did not fetch /api/version")
	}
	var rep Report
	if err := json.Unmarshal([]byte(out), &rep); err != nil {
		t.Fatal(err)
	}
	vc := findCheck(rep.Checks, "version_skew")
	if vc == nil || vc.Status != "warn" || vc.Next != "peers self-update" {
		t.Fatalf("expected version_skew warn with peers self-update hint, got %+v", vc)
	}
	if !strings.Contains(vc.Detail, version.Version) || !strings.Contains(vc.Detail, "9.9.9") {
		t.Fatalf("version_skew detail missing versions: %q", vc.Detail)
	}
}

func newSelfSignedTLSServer(t *testing.T, notAfter time.Time) *httptest.Server {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "127.0.0.1"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     notAfter,
		KeyUsage:     x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		DNSNames:     []string{"localhost"},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatal(err)
	}
	cert := tls.Certificate{
		Certificate: [][]byte{der},
		PrivateKey:  priv,
	}
	ts := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			fmt.Fprint(w, "ok")
		case "/api/version":
			fmt.Fprintf(w, `{"server_version":%q}`, version.Version)
		default:
			w.WriteHeader(404)
		}
	}))
	ts.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	ts.StartTLS()
	return ts
}

func TestDoctorTLSCertExpiryWarningAndOK(t *testing.T) {
	now := time.Now()

	// Expiring within 5 days -> warn.
	tsSoon := newSelfSignedTLSServer(t, now.Add(5*24*time.Hour))
	defer tsSoon.Close()

	outSoon, ok := DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     tsSoon.URL,
		CDPEndpoint:   "off",
		AttachmentDir: t.TempDir(),
		HTTPClient:    tsSoon.Client(),
		Now:           func() time.Time { return now },
		JSON:          true,
	})
	if !ok {
		t.Fatalf("expected ok=true for reachable TLS server, out=%s", outSoon)
	}
	var repSoon Report
	if err := json.Unmarshal([]byte(outSoon), &repSoon); err != nil {
		t.Fatal(err)
	}
	tc := findCheck(repSoon.Checks, "tls_cert")
	if tc == nil || tc.Status != "warn" || !strings.Contains(tc.Detail, "expires in") || tc.Next == "" {
		t.Fatalf("expected tls_cert expiry warning, got %+v", tc)
	}

	// Valid for 90 days -> ok.
	tsValid := newSelfSignedTLSServer(t, now.Add(90*24*time.Hour))
	defer tsValid.Close()

	outValid, _ := DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     tsValid.URL,
		CDPEndpoint:   "off",
		AttachmentDir: t.TempDir(),
		HTTPClient:    tsValid.Client(),
		Now:           func() time.Time { return now },
		JSON:          true,
	})
	var repValid Report
	if err := json.Unmarshal([]byte(outValid), &repValid); err != nil {
		t.Fatal(err)
	}
	tcValid := findCheck(repValid.Checks, "tls_cert")
	if tcValid == nil || tcValid.Status != "ok" {
		t.Fatalf("expected tls_cert ok for 90d cert, got %+v", tcValid)
	}
}

func TestDoctorAttachmentDirWritabilityAndNoJunkFiles(t *testing.T) {
	attDir := t.TempDir()
	c := checkAttachmentDir(attDir)
	if c.Name != "attachments" || c.Status != "ok" {
		t.Fatalf("expected writable attachment dir ok, got %+v", c)
	}
	entries, err := os.ReadDir(attDir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Fatalf("attachment writability check left junk files behind: %v", entries)
	}

	// Non-existent child under writable parent should report ok without creating it.
	nested := filepath.Join(attDir, "nested", "attachments")
	cNested := checkAttachmentDir(nested)
	if cNested.Status != "ok" {
		t.Fatalf("expected creatable nested attachment dir ok, got %+v", cNested)
	}
	if _, err := os.Stat(nested); !os.IsNotExist(err) {
		t.Fatalf("checkAttachmentDir unexpectedly created %s", nested)
	}

	// File path instead of directory should warn with remediation.
	filePath := filepath.Join(attDir, "not-a-dir")
	if err := os.WriteFile(filePath, []byte("x"), 0600); err != nil {
		t.Fatal(err)
	}
	cFile := checkAttachmentDir(filePath)
	if cFile.Status != "warn" || !strings.Contains(cFile.Next, "PEERS_BRIDGE_ATTACHMENT_DIR") {
		t.Fatalf("expected warn for non-directory attachment path, got %+v", cFile)
	}
}

func TestDoctorHubFailureIncludesTailscaleAndCDPOffHints(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(503)
	}))
	defer ts.Close()

	outHuman, ok := DoctorWithOptions(context.Background(), DoctorOptions{
		BrokerURL:     ts.URL,
		CDPEndpoint:   "off",
		AttachmentDir: t.TempDir(),
		JSON:          false,
	})
	if ok {
		t.Fatal("expected ok=false when hub returns 503")
	}
	for _, want := range []string{
		"next:",
		"tailscale status",
		"curl -fsS " + ts.URL + "/health",
		"peers connect --grokbot --cdp off",
	} {
		if !strings.Contains(outHuman, want) {
			t.Fatalf("hub failure human output missing %q:\n%s", want, outHuman)
		}
	}
}
