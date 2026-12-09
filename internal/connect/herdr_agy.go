package connect

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/textutil"
)

// HerdrClosedSummarySuffix is appended to a Herdr session summary whenever the
// backing terminal is closed and headless `agy` resume is available.
const HerdrClosedSummarySuffix = "(대기 · 자동 재개 가능)"

var herdrANSIRe = regexp.MustCompile(`\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~]|[@-Z\\-_])`)

// StripANSI removes ANSI CSI/OSC escape sequences and normalizes line endings.
func StripANSI(s string) string {
	if s == "" {
		return ""
	}
	cleaned := herdrANSIRe.ReplaceAllString(s, "")
	cleaned = strings.ReplaceAll(cleaned, "\r\n", "\n")
	cleaned = strings.ReplaceAll(cleaned, "\r", "\n")
	return cleaned
}

// EffectiveHerdrSummary computes the hub peer summary for a Herdr session,
// toggling the closed-terminal auto-resume suffix cleanly without duplication.
func EffectiveHerdrSummary(baseSummary, terminal string, live bool) string {
	base := strings.TrimSpace(baseSummary)
	if base == "" {
		term := strings.TrimSpace(terminal)
		if term != "" {
			base = "Herdr " + term
		} else {
			base = "Herdr"
		}
	}
	if strings.HasSuffix(base, HerdrClosedSummarySuffix) {
		base = strings.TrimSpace(strings.TrimSuffix(base, HerdrClosedSummarySuffix))
	}
	if live {
		return base
	}
	return strings.TrimSpace(base + " " + HerdrClosedSummarySuffix)
}

// AgyRunner executes headless `agy` resume/continue fallback turns when a
// configured Herdr terminal is closed.
type AgyRunner interface {
	RunResume(ctx context.Context, cwd, conversationID, prompt string) (string, error)
}

// ExecAgyRunner invokes the `agy` binary directly via os/exec.
type ExecAgyRunner struct {
	Bin     string
	Timeout time.Duration
}

// NewExecAgyRunner constructs an ExecAgyRunner with sensible defaults.
func NewExecAgyRunner(bin string, timeout time.Duration) *ExecAgyRunner {
	b := strings.TrimSpace(bin)
	if b == "" {
		b = "agy"
	}
	if timeout <= 0 {
		timeout = 300 * time.Second
	}
	return &ExecAgyRunner{Bin: b, Timeout: timeout}
}

// BuildArgs constructs the `agy` argument vector matching herdr_bridge.py:
//   - when conversationID != "": ["--resume", cid, "-p", prompt, "--output-format", "text"]
//   - otherwise:                 ["--continue", "-p", prompt, "--output-format", "text"]
func (r *ExecAgyRunner) BuildArgs(conversationID, prompt string) []string {
	cid := strings.TrimSpace(conversationID)
	if cid != "" {
		return []string{"--resume", cid, "-p", prompt, "--output-format", "text"}
	}
	return []string{"--continue", "-p", prompt, "--output-format", "text"}
}

// RunResume runs headless `agy` in cwd (expanding `~`), strips ANSI escape
// sequences from stdout, and returns non-empty stdout even on non-zero exit
// (matching herdr_bridge.py:1533-1576).
func (r *ExecAgyRunner) RunResume(ctx context.Context, cwd, conversationID, prompt string) (string, error) {
	bin := strings.TrimSpace(r.Bin)
	if bin == "" {
		bin = "agy"
	}
	timeout := r.Timeout
	if timeout <= 0 {
		timeout = 300 * time.Second
	}
	runCwd := ""
	if trimmed := strings.TrimSpace(cwd); trimmed != "" {
		expanded := config.ExpandPath(trimmed)
		st, err := os.Stat(expanded)
		if err != nil || !st.IsDir() {
			return "", fmt.Errorf("working directory not found: %s", expanded)
		}
		runCwd = expanded
	}
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	args := r.BuildArgs(conversationID, prompt)
	cmd := exec.CommandContext(runCtx, bin, args...)
	if runCwd != "" {
		cmd.Dir = runCwd
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err := cmd.Run()
	if err != nil && errors.Is(runCtx.Err(), context.DeadlineExceeded) && ctx.Err() == nil {
		return "", fmt.Errorf("agy timed out after %ds", int(timeout.Seconds()))
	}

	output := strings.TrimSpace(StripANSI(stdout.String()))
	if err != nil {
		if output != "" {
			return output, nil
		}
		errDetail := strings.TrimSpace(StripANSI(stderr.String()))
		if errDetail == "" {
			errDetail = strings.TrimSpace(StripANSI(stdout.String()))
		}
		errDetail = textutil.TruncateRunes(errDetail, 300)
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			if errDetail == "" {
				errDetail = "unknown error"
			}
			return "", fmt.Errorf("agy exit %d: %s", exitErr.ExitCode(), errDetail)
		}
		if errDetail != "" {
			return "", fmt.Errorf("agy execution failed: %s", errDetail)
		}
		return "", fmt.Errorf("agy execution failed: %w", err)
	}
	return output, nil
}
