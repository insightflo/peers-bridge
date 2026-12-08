//go:build windows

package proc

import (
	"os"
	"os/exec"
)

func PrepareCommand(cmd *exec.Cmd) {}

func KillGroup(pid int) error {
	if pid <= 0 {
		return nil
	}
	p, err := os.FindProcess(pid)
	if err != nil {
		return err
	}
	return p.Kill()
}

func TerminateGroup(pid int) error { return KillGroup(pid) }

func RestartSelf() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	cmd := exec.Command(exe, os.Args[1:]...)
	cmd.Stdout, cmd.Stderr, cmd.Stdin = os.Stdout, os.Stderr, os.Stdin
	if err := cmd.Start(); err != nil {
		return err
	}
	os.Exit(0)
	return nil
}

func CleanupOldExecutable() {
	exe, err := os.Executable()
	if err == nil {
		_ = os.Remove(exe + ".old")
	}
}
