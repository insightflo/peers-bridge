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
