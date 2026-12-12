package version

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"strings"
)

var Version = "0.8.23"

// bootExecutableSHA256 is the SHA-256 of the executable image this process
// started from. It is captured once at boot so that a later replacement of the
// shared binary on disk (another daemon's self-update, or an operator install)
// never disguises the version actually running in memory.
var bootExecutableSHA256 string

func init() {
	bootExecutableSHA256 = FileSHA256(executablePath())
}

// CleanExecutablePath strips the Linux-specific " (deleted)" suffix that
// /proc/self/exe reports after the on-disk binary has been replaced.
func CleanExecutablePath(path string) string {
	return strings.TrimSuffix(path, " (deleted)")
}

func ClientAdapter() string { return "peers" }

func FileSHA256(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return ""
	}
	return hex.EncodeToString(h.Sum(nil))
}

func executablePath() string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	return CleanExecutablePath(exe)
}

// ExecutableSHA256 reports the SHA-256 of the executable this process booted
// from, not the file currently sitting at that path.
func ExecutableSHA256() string {
	if bootExecutableSHA256 != "" {
		return bootExecutableSHA256
	}
	path := executablePath()
	if path == "" {
		return ""
	}
	return FileSHA256(path)
}
