//go:build !windows

package proc

import (
	"os"
	"os/exec"
	"strings"
	"syscall"
)

func PrepareCommand(cmd *exec.Cmd) {
	if cmd != nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	}
}

func KillGroup(pid int) error {
	if pid <= 0 {
		return nil
	}
	return syscall.Kill(-pid, syscall.SIGKILL)
}

func TerminateGroup(pid int) error {
	if pid <= 0 {
		return nil
	}
	return syscall.Kill(-pid, syscall.SIGTERM)
}

func RestartSelf() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	// /proc/self/exe reports "<path> (deleted)" once the shared binary on disk
	// has been atomically replaced; exec the real path instead.
	exe = strings.TrimSuffix(exe, " (deleted)")
	return syscall.Exec(exe, os.Args, os.Environ())
}

func CleanupOldExecutable() {}
