package version

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
)

var Version = "0.8.16"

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

func ExecutableSHA256() string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	return FileSHA256(exe)
}
