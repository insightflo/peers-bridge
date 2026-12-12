package version

import (
	"os"
	"path/filepath"
	"testing"
)

func TestIdentityAndSHA256(t *testing.T) {
	if Version == "" || ClientAdapter() != "peers" {
		t.Fatalf("bad identity: %q %q", Version, ClientAdapter())
	}
	p := filepath.Join(t.TempDir(), "x")
	if err := os.WriteFile(p, []byte("abc"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := FileSHA256(p); got != "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" {
		t.Fatalf("sha=%s", got)
	}
}

func TestCleanExecutablePath(t *testing.T) {
	cases := []struct {
		in, want string
	}{
		{"/Users/kwak/.local/bin/peers", "/Users/kwak/.local/bin/peers"},
		{"/home/opc/.local/bin/peers", "/home/opc/.local/bin/peers"},
		{"/home/opc/.local/bin/peers (deleted)", "/home/opc/.local/bin/peers"},
		{"", ""},
	}
	for _, c := range cases {
		if got := CleanExecutablePath(c.in); got != c.want {
			t.Fatalf("CleanExecutablePath(%q)=%q want %q", c.in, got, c.want)
		}
	}
}

func TestExecutableSHA256IsBootTimeStable(t *testing.T) {
	orig := bootExecutableSHA256
	t.Cleanup(func() { bootExecutableSHA256 = orig })

	bootExecutableSHA256 = "boot-time-sha"
	for i := 0; i < 3; i++ {
		if got := ExecutableSHA256(); got != "boot-time-sha" {
			t.Fatalf("call %d ExecutableSHA256()=%q want boot-time-sha", i, got)
		}
	}
}

func TestExecutableSHA256FallsBackToLiveExecutable(t *testing.T) {
	orig := bootExecutableSHA256
	t.Cleanup(func() { bootExecutableSHA256 = orig })

	bootExecutableSHA256 = ""
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	want := FileSHA256(CleanExecutablePath(exe))
	if want == "" {
		t.Fatal("test executable hash is empty")
	}
	if got := ExecutableSHA256(); got != want {
		t.Fatalf("fallback ExecutableSHA256()=%q want %q", got, want)
	}
}
