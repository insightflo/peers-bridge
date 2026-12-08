package proc

import "testing"

func TestHelpersDoNotPanic(t *testing.T) {
	PrepareCommand(nil)
	if err := KillGroup(0); err != nil {
		t.Fatal(err)
	}
	if err := TerminateGroup(0); err != nil {
		t.Fatal(err)
	}
	CleanupOldExecutable()
}
