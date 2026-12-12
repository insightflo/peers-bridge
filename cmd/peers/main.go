package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/connect"
	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
	"github.com/insightflo/peers-bridge/internal/setup"
	"github.com/insightflo/peers-bridge/internal/updater"
	"github.com/insightflo/peers-bridge/internal/version"
)

var errHelpShown = errors.New("help shown")

// remoteSelfUpdateInFlight keeps duplicate self-update requests (e.g. a
// heartbeat-triggered one racing a daemon-initiated one) from overlapping.
var remoteSelfUpdateInFlight atomic.Bool

var boolFlags = map[string]bool{
	"version": true, "help": true, "h": true, "json": true, "peek": true, "no-download": true, "no-coalesce": true,
	"self-update": true, "setup-mcp": true, "auto-approve": true, "serve": true, "openclaw": true, "once": true,
	"force": true, "sync-skill": true, "openbot": true, "herdr": true, "grokbot": true, "hermes": true, "acp": true, "no-auto-register": true, "service": true, "setup-mcp-only": true, "check": true, "dangerously-skip-permissions": true, "yolo": true, "queue-ack": true, "dry-run": true, "async-reception": true, "auto-split-task": true, "async-silent-ack": true,
}

type stringSliceFlag []string

func (s *stringSliceFlag) String() string { return strings.Join(*s, ",") }
func (s *stringSliceFlag) Set(v string) error {
	*s = append(*s, v)
	return nil
}

type boolFlagValue interface{ IsBoolFlag() bool }

func isBoolFlag(f *flag.Flag) bool {
	bf, ok := f.Value.(boolFlagValue)
	return ok && bf.IsBoolFlag()
}

func normalizeArgsForFlagSet(args []string, fs *flag.FlagSet) []string {
	bools := map[string]bool{}
	for k, v := range boolFlags {
		bools[k] = v
	}
	if fs != nil {
		fs.VisitAll(func(f *flag.Flag) {
			if isBoolFlag(f) {
				bools[f.Name] = true
			} else {
				delete(bools, f.Name)
			}
		})
	}
	return normalizeArgsWithBoolSet(args, bools)
}

func normalizeArgsWithBoolSet(args []string, bools map[string]bool) []string {
	flags, pos := []string{}, []string{}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			pos = append(pos, "--")
			pos = append(pos, args[i+1:]...)
			break
		}
		if strings.HasPrefix(a, "-") && a != "-" {
			flags = append(flags, a)
			if !strings.Contains(a, "=") {
				name := strings.TrimLeft(strings.SplitN(a, "=", 2)[0], "-")
				if !bools[name] && i+1 < len(args) && args[i+1] != "--" {
					// Value flags may legitimately have dash-prefixed values
					// (for example --title "-urgent"); consume the next token
					// based on flag metadata rather than its leading dash.
					i++
					flags = append(flags, args[i])
				}
			}
		} else {
			pos = append(pos, a)
		}
	}
	return append(flags, pos...)
}

func normalizeArgs(args []string) []string { return normalizeArgsWithBoolSet(args, boolFlags) }

func extractGlobalArgs(args []string) ([]string, []string) {
	globals := map[string]bool{"env-file": true, "broker-url": true, "broker-auth": true, "name": true, "as": true, "summary": true, "state-dir": true, "version": true, "help": true, "h": true}
	boolGlobals := map[string]bool{"version": true, "help": true, "h": true}
	var gv, rest []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			rest = append(rest, args[i:]...)
			break
		}
		if strings.HasPrefix(a, "-") && a != "-" {
			nameval := strings.TrimLeft(a, "-")
			name := strings.SplitN(nameval, "=", 2)[0]
			// Accept the conventional double-dash spelling and the common
			// single-dash aliases -h and -version.
			if globals[name] && (strings.HasPrefix(a, "--") || name == "h" || name == "version") {
				if name == "as" {
					if strings.Contains(nameval, "=") {
						a = "--name=" + strings.SplitN(nameval, "=", 2)[1]
					} else {
						a = "--name"
					}
				}
				gv = append(gv, a)
				if !strings.Contains(a, "=") && !boolGlobals[name] && i+1 < len(args) && args[i+1] != "--" {
					i++
					gv = append(gv, args[i])
				}
				continue
			}
		}
		rest = append(rest, a)
	}
	return gv, rest
}

// protectRoomCreateNameFlag rewrites `--name`/`--name=...` occurrences that
// belong to `peers room create` into `--room-name` so the global `--name`
// (peer alias) extractor does not swallow the room name.
func protectRoomCreateNameFlag(args []string) []string {
	roomCreateAt := -1
	for i := 0; i+1 < len(args); i++ {
		if args[i] == "room" && args[i+1] == "create" {
			roomCreateAt = i
			break
		}
	}
	if roomCreateAt < 0 {
		return args
	}
	out := make([]string, 0, len(args))
	for i, a := range args {
		if i > roomCreateAt+1 {
			if a == "--name" {
				out = append(out, "--room-name")
				continue
			}
			if strings.HasPrefix(a, "--name=") {
				out = append(out, "--room-name="+strings.TrimPrefix(a, "--name="))
				continue
			}
		}
		out = append(out, a)
	}
	return out
}

func validateGlobalArgs(gv []string) error {
	valueGlobals := map[string]bool{"env-file": true, "broker-url": true, "broker-auth": true, "name": true, "summary": true, "state-dir": true}
	for i := 0; i < len(gv); i++ {
		a := gv[i]
		if !strings.HasPrefix(a, "--") {
			continue
		}
		nameval := strings.TrimPrefix(a, "--")
		name := strings.SplitN(nameval, "=", 2)[0]
		hasEquals := strings.Contains(nameval, "=")
		if name == "name" && hasEquals && strings.TrimSpace(strings.SplitN(nameval, "=", 2)[1]) == "" {
			return fmt.Errorf("--name requires a non-empty alias")
		}
		if valueGlobals[name] && !hasEquals {
			if i+1 >= len(gv) {
				if name == "name" {
					return fmt.Errorf("--name requires a non-empty alias")
				}
				continue
			}
			if name == "name" && strings.TrimSpace(gv[i+1]) == "" {
				return fmt.Errorf("--name requires a non-empty alias")
			}
			i++
		}
	}
	return nil
}

func printJSON(v any)                   { b, _ := json.MarshalIndent(v, "", "  "); fmt.Println(string(b)) }
func fatalf(format string, args ...any) { fmt.Fprintf(os.Stderr, format+"\n", args...); os.Exit(1) }
func stdinOr(s string) string {
	if s == "-" {
		b, _ := io.ReadAll(os.Stdin)
		return string(b)
	}
	return s
}
func splitCSV(s string) []string {
	out := []string{}
	for _, x := range strings.Split(s, ",") {
		x = strings.TrimSpace(x)
		if x != "" {
			out = append(out, x)
		}
	}
	return out
}

func hasHelpToken(args []string) bool {
	for _, a := range args {
		if a == "--" {
			break
		}
		if a == "-h" || a == "--help" || a == "-help" {
			return true
		}
	}
	return false
}

func stripHelpTokens(args []string) []string {
	out := make([]string, 0, len(args))
	for i, a := range args {
		if a == "--" {
			out = append(out, args[i:]...)
			break
		}
		if a == "-h" || a == "--help" || a == "-help" {
			continue
		}
		out = append(out, a)
	}
	return out
}

func hasFlagToken(args []string, flagName string) bool {
	for _, a := range args {
		if a == "--" {
			break
		}
		if a == flagName || a == flagName+"=true" || a == flagName+"=1" {
			return true
		}
	}
	return false
}

func main() {
	proc.CleanupOldExecutable()
	os.Exit(runCLI(os.Args[1:], os.Stdout, os.Stderr))
}

func runCLI(args []string, stdout, stderr io.Writer) int {
	if stdout == nil {
		stdout = os.Stdout
	}
	if stderr == nil {
		stderr = os.Stderr
	}
	globalArgs, rest := extractGlobalArgs(protectRoomCreateNameFlag(args))
	fs := flag.NewFlagSet("peers", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	envFile := fs.String("env-file", "", "env file")
	brokerURL := fs.String("broker-url", "", "broker URL")
	brokerAuth := fs.String("broker-auth", "", "broker auth")
	name := fs.String("name", "", "peer name")
	summary := fs.String("summary", "", "summary")
	stateDir := fs.String("state-dir", "", "state dir")
	ver := fs.Bool("version", false, "print version")
	help := fs.Bool("help", false, "help")
	h := fs.Bool("h", false, "help")

	// Handle explicit `peers help [subcommand]` before validating global args,
	// resolving env files, or creating any local state directories.
	if len(rest) > 0 && rest[0] == "help" {
		return cmdHelp(stripHelpTokens(rest[1:]), stdout, stderr)
	}

	helpRequested := hasHelpToken(globalArgs) || hasHelpToken(rest)
	if !helpRequested {
		if err := validateGlobalArgs(globalArgs); err != nil {
			fmt.Fprintf(stderr, "usage error: %v\n", err)
			return 2
		}
	}
	if err := fs.Parse(globalArgs); err != nil && !helpRequested {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	if *ver && !helpRequested {
		fmt.Fprintf(stdout, "peers %s\n", version.Version)
		return 0
	}
	if helpRequested || *help || *h {
		cleaned := stripHelpTokens(rest)
		if len(cleaned) == 0 {
			usageTo(stdout)
			return 0
		}
		if cleaned[0] == "help" {
			return cmdHelp(cleaned[1:], stdout, stderr)
		}
		return cmdHelp(cleaned, stdout, stderr)
	}
	if len(rest) == 0 {
		usageTo(stdout)
		return 0
	}
	if rest[0] == "version" {
		fmt.Fprintf(stdout, "peers %s\n", version.Version)
		return 0
	}
	cfg, err := config.Resolve(config.Options{EnvFile: *envFile, BrokerURL: *brokerURL, BrokerAuth: *brokerAuth, Name: *name, Summary: *summary, StateDir: *stateDir})
	if err != nil {
		fmt.Fprintf(stderr, "config: %v\n", err)
		return 1
	}
	skipStateDir := rest[0] == "doctor" || (rest[0] == "setup-mcp" && hasFlagToken(rest[1:], "--dry-run"))
	if !skipStateDir {
		if err := config.SecureDir(cfg.StateDir); err != nil {
			fmt.Fprintf(stderr, "state dir: %v\n", err)
			return 1
		}
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	hc := hub.New(cfg)
	return runWithIO(ctx, hc, cfg, rest, stdout, stderr)
}

func usageText() string {
	return `peers — unified peers-bridge client

Usage:
  peers [global flags] <command> [args] [flags]
  peers help [command]

Connect & Bridges:
  connect           Bridge a local CLI, OpenBot, Herdr, GrokBot, Hermes, or OpenAI service
                    (modes: --headless <cli> | --herdr | --acp)
  register          Register this peer identity with the hub
  heartbeat         Send a presence heartbeat and inspect peer status
  peers             List currently connected peers on the hub

Messaging & Rooms:
  send              Send a message (and optional attachments) to a peer or room
  notify            Send a proactive notification to a human operator or peer
  reply             Reply to a specific message ID
  inbox, poll       Fetch incoming messages from your inbox
  listen            Stream live wake events and optionally run a hook command
  interrupt         Send an interrupt signal to a running peer
  activity          Update this peer's activity state and status detail

Tasks & Approvals:
  task              List, create, or update shared hub tasks (list|create|update)
  room              List or create hub chat rooms (list|create)
  approval          Request human approval for an action (approval request)

Setup & Diagnostics:
  doctor            Run hub, env-file, TLS, version-skew, CLI, and attachment checks
  setup-mcp         Register peers-bridge MCP across installed CLIs (supports --dry-run)
  self-update       Check for or install the latest peers CLI release
  version           Print the peers CLI version
  help              Show root usage or detailed flags for a subcommand

Global Flags:
  --env-file PATH   Path to hub.env (default: ~/.peers-bridge/hub.env)
  --broker-url URL  Hub base URL (overrides CLAUDE_PEERS_BROKER_URL)
  --broker-auth TOK Hub auth token (overrides CLAUDE_PEERS_BROKER_AUTH)
  --name, --as NAME Peer display alias (overrides CLAUDE_PEERS_NAME)
  --summary TEXT    Short peer description
  --state-dir PATH  Local state directory
  --version         Print version and exit
  -h, --help        Show help for peers or a specific subcommand

Quickstart Examples:
  peers doctor --env-file ~/.peers-bridge/hub.env
  peers connect --cli auto --env-file ~/.peers-bridge/hub.env
  peers connect --headless grok --env-file ~/.peers-bridge/hub.env
  peers setup-mcp --dry-run
`
}

func usageTo(w io.Writer) { fmt.Fprint(w, usageText()) }
func usage()              { usageTo(os.Stdout) }

func cmdHelp(args []string, stdout, stderr io.Writer) int {
	if stdout == nil {
		stdout = os.Stdout
	}
	if stderr == nil {
		stderr = os.Stderr
	}
	if len(args) == 0 {
		usageTo(stdout)
		return 0
	}
	sub := args[0]
	switch sub {
	case "help":
		fmt.Fprintln(stdout, "Usage: peers help [command]\n\nShow root usage or detailed flags for a specific subcommand.")
		return 0
	case "version":
		fmt.Fprintln(stdout, "Usage: peers version\n\nPrint the peers CLI version and exit.")
		return 0
	case "register":
		fmt.Fprintln(stdout, "Usage: peers [global flags] register\n\nRegister this peer identity with the hub and print the peer ID as JSON.")
		return 0
	case "heartbeat":
		fmt.Fprintln(stdout, "Usage: peers [global flags] heartbeat\n\nSend a presence heartbeat to the hub and print status JSON.")
		return 0
	case "peers":
		fmt.Fprintln(stdout, "Usage: peers [global flags] peers\n\nList currently connected peers on the hub as JSON.")
		return 0
	case "connect":
		return cmdConnectWithIO(context.Background(), nil, config.Config{}, []string{"--help"}, stdout, stderr)
	case "inbox", "poll":
		return cmdInboxWithIO(context.Background(), nil, []string{"--help"}, stdout, stderr)
	case "send":
		return cmdSendWithIO(context.Background(), nil, []string{"--help"}, false, stdout, stderr)
	case "notify":
		return cmdSendWithIO(context.Background(), nil, []string{"--help"}, true, stdout, stderr)
	case "reply":
		return cmdReplyWithIO(context.Background(), nil, []string{"--help"}, stdout, stderr)
	case "interrupt":
		return cmdInterruptWithIO(context.Background(), nil, []string{"--help"}, stdout, stderr)
	case "activity":
		return cmdActivityWithIO(context.Background(), nil, []string{"--help"}, stdout, stderr)
	case "listen":
		return cmdListenWithIO(context.Background(), nil, config.Config{}, []string{"--help"}, stdout, stderr)
	case "task":
		if len(args) > 1 {
			switch args[1] {
			case "list", "create", "update":
				return cmdTaskWithIO(context.Background(), nil, []string{args[1], "--help"}, stdout, stderr)
			default:
				fmt.Fprintf(stderr, "unknown task subcommand %q — expected list, create, or update\n", args[1])
				return 2
			}
		}
		fmt.Fprintln(stdout, "Usage: peers task <list|create|update> [flags]\n\nSubcommands:\n  list     List hub tasks (filter by --status, --assignee, --limit)\n  create   Create a new hub task\n  update   Update an existing task by ID\n\nRun 'peers help task <subcommand>' for detailed flags.")
		return 0
	case "room":
		if len(args) > 1 {
			switch args[1] {
			case "list", "create":
				return cmdRoomWithIO(context.Background(), nil, []string{args[1], "--help"}, stdout, stderr)
			default:
				fmt.Fprintf(stderr, "unknown room subcommand %q — expected list or create\n", args[1])
				return 2
			}
		}
		fmt.Fprintln(stdout, "Usage: peers room <list|create> [flags]\n\nSubcommands:\n  list     List hub chat rooms (filter by --kind grp|task|all, --q substring)\n  create   Create or upsert a hub chat room (--room-name/--name, --members, [--id grp:slug], [--bot-relay])\n\nRun 'peers help room <subcommand>' for detailed flags.")
		return 0
	case "approval", "approval-request":
		return cmdApprovalWithIO(context.Background(), nil, "approval-request", []string{"--help"}, stdout, stderr)
	case "doctor":
		return cmdDoctorWithIO(context.Background(), config.Config{}, []string{"--help"}, stdout, stderr)
	case "setup-mcp":
		return cmdSetupMCPWithIO(context.Background(), nil, config.Config{}, []string{"--help"}, stdout, stderr)
	case "self-update":
		return cmdSelfUpdateWithIO(context.Background(), nil, []string{"--help"}, stdout, stderr)
	default:
		fmt.Fprintf(stderr, "unknown command %q — run 'peers help' to see available commands\n", sub)
		return 2
	}
}

func run(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	return runWithIO(ctx, hc, cfg, args, os.Stdout, os.Stderr)
}

func runWithIO(ctx context.Context, hc *hub.Client, cfg config.Config, args []string, stdout, stderr io.Writer) int {
	cmd := args[0]
	tail := args[1:]
	switch cmd {
	case "help":
		return cmdHelp(tail, stdout, stderr)
	case "connect":
		return cmdConnectWithIO(ctx, hc, cfg, tail, stdout, stderr)
	case "register":
		id, err := hc.Register(ctx)
		if err != nil {
			fmt.Fprintf(stderr, "register: %v\n", err)
			return 1
		}
		printJSONTo(stdout, map[string]any{"ok": true, "id": id})
		return 0
	case "heartbeat":
		out, err := hc.Heartbeat(ctx, "", "", "")
		if err != nil {
			fmt.Fprintf(stderr, "heartbeat: %v\n", err)
			return 1
		}
		printJSONTo(stdout, out)
		return 0
	case "peers":
		out, err := hc.ListPeers(ctx)
		if err != nil {
			fmt.Fprintf(stderr, "peers: %v\n", err)
			return 1
		}
		printJSONTo(stdout, out)
		return 0
	case "inbox", "poll":
		return cmdInboxWithIO(ctx, hc, tail, stdout, stderr)
	case "send":
		return cmdSendWithIO(ctx, hc, tail, false, stdout, stderr)
	case "notify":
		return cmdSendWithIO(ctx, hc, tail, true, stdout, stderr)
	case "reply":
		return cmdReplyWithIO(ctx, hc, tail, stdout, stderr)
	case "interrupt":
		return cmdInterruptWithIO(ctx, hc, tail, stdout, stderr)
	case "activity":
		return cmdActivityWithIO(ctx, hc, tail, stdout, stderr)
	case "listen":
		return cmdListenWithIO(ctx, hc, cfg, tail, stdout, stderr)
	case "task":
		return cmdTaskWithIO(ctx, hc, tail, stdout, stderr)
	case "room":
		return cmdRoomWithIO(ctx, hc, tail, stdout, stderr)
	case "approval", "approval-request":
		return cmdApprovalWithIO(ctx, hc, cmd, tail, stdout, stderr)
	case "doctor":
		return cmdDoctorWithIO(ctx, cfg, tail, stdout, stderr)
	case "setup-mcp":
		return cmdSetupMCPWithIO(ctx, hc, cfg, tail, stdout, stderr)
	case "self-update":
		return cmdSelfUpdateWithIO(ctx, hc, tail, stdout, stderr)
	}
	fmt.Fprintf(stderr, "unknown command %q — run 'peers help' to see available commands\n", cmd)
	return 2
}

func printJSONTo(w io.Writer, v any) {
	b, _ := json.MarshalIndent(v, "", "  ")
	fmt.Fprintln(w, string(b))
}

func parseFlagsTo(name string, args []string, stdout io.Writer, defs func(*flag.FlagSet)) (*flag.FlagSet, []string, error) {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	defs(fs)
	fs.Usage = func() {
		out := fs.Output()
		fmt.Fprintf(out, "Usage: peers %s [flags]\n", name)
		hasFlags := false
		fs.VisitAll(func(*flag.Flag) { hasFlags = true })
		if hasFlags {
			fmt.Fprintln(out, "\nFlags:")
			fs.PrintDefaults()
		}
	}
	if err := fs.Parse(normalizeArgsForFlagSet(args, fs)); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			if stdout == nil {
				stdout = os.Stdout
			}
			fs.SetOutput(stdout)
			fs.Usage()
			return fs, nil, errHelpShown
		}
		return fs, nil, err
	}
	return fs, fs.Args(), nil
}

func parseFlags(name string, args []string, defs func(*flag.FlagSet)) (*flag.FlagSet, []string, error) {
	return parseFlagsTo(name, args, os.Stdout, defs)
}

func cmdInbox(ctx context.Context, hc *hub.Client, args []string) int {
	return cmdInboxWithIO(ctx, hc, args, os.Stdout, os.Stderr)
}

func cmdInboxWithIO(ctx context.Context, hc *hub.Client, args []string, stdout, stderr io.Writer) int {
	var peek, nodl, nocoal, coal, js *bool
	_, pos, err := parseFlagsTo("inbox", args, stdout, func(f *flag.FlagSet) {
		peek = f.Bool("peek", false, "peek")
		nodl = f.Bool("no-download", false, "no download")
		coal = f.Bool("coalesce", false, "coalesce")
		nocoal = f.Bool("no-coalesce", false, "no coalesce")
		js = f.Bool("json", false, "json")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	_ = pos
	coalesce := *coal && !*nocoal
	res, err := hc.PollInbox(ctx, *peek, *nodl, coalesce)
	if err != nil {
		fmt.Fprintf(stderr, "inbox: %v\n", err)
		return 1
	}
	if *js {
		printJSONTo(stdout, res)
		return 0
	}
	if len(res.Messages) == 0 {
		fmt.Fprintln(stdout, "NO_MESSAGES")
		return 0
	}
	for _, m := range res.Messages {
		if hub.IsInterruptText(m.Text) {
			fmt.Fprintf(stdout, "INTERRUPT from=%s room=%s\n", m.FromID, m.RoomID)
			continue
		}
		fmt.Fprintf(stdout, "[id=%d] from=%s room=%s\n%s\n", m.ID, m.FromID, m.RoomID, m.Text)
		if len(m.LocalFiles) > 0 {
			fmt.Fprintf(stdout, "files: %s\n", strings.Join(m.LocalFiles, ", "))
		}
	}
	return 0
}

func cmdSend(ctx context.Context, hc *hub.Client, args []string, notify bool) int {
	return cmdSendWithIO(ctx, hc, args, notify, os.Stdout, os.Stderr)
}

func cmdSendWithIO(ctx context.Context, hc *hub.Client, args []string, notify bool, stdout, stderr io.Writer) int {
	var room, roomLong, toFlag, fromFlag *string
	var files stringSliceFlag
	var replyTo *int64
	var proactive *bool
	cmdName := "send"
	if notify {
		cmdName = "notify"
	}
	_, pos, err := parseFlagsTo(cmdName, args, stdout, func(f *flag.FlagSet) {
		room = f.String("room", "", "room")
		roomLong = f.String("room-id", "", "room")
		toFlag = f.String("to", "", "recipient")
		fromFlag = f.String("from", "", "sender peer ID or alias (does not modify state.json)")
		f.Var(&files, "file", "attachment (repeatable)")
		f.Var(&files, "f", "attachment (repeatable)")
		replyTo = f.Int64("reply-to", 0, "reply to message id")
		proactive = f.Bool("proactive", false, "proactive")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	var to, text string
	if notify {
		if len(pos) < 1 {
			fmt.Fprintf(stderr, "send usage error\n")
			return 1
		}
		text = stdinOr(pos[0])
		to = strings.TrimSpace(*toFlag)
	} else if strings.TrimSpace(*toFlag) != "" && len(pos) == 1 {
		to = strings.TrimSpace(*toFlag)
		text = stdinOr(pos[0])
	} else {
		if len(pos) < 2 {
			fmt.Fprintf(stderr, "send usage error\n")
			return 1
		}
		to = pos[0]
		text = stdinOr(pos[1])
	}
	roomVal := firstv(*room, *roomLong)
	fromVal := strings.TrimSpace(*fromFlag)
	var out map[string]any
	if fromVal != "" {
		fromID := hc.ResolvePeerID(ctx, fromVal)
		if notify {
			if to == "" {
				to = "human"
			}
			out, err = hc.SendMessageAsReply(ctx, fromID, to, roomVal, 0, text, true, files)
		} else {
			out, err = hc.SendMessageAsReply(ctx, fromID, to, roomVal, *replyTo, text, *proactive, files)
		}
	} else if notify {
		out, err = hc.NotifyHuman(ctx, to, text, roomVal, files)
	} else {
		out, err = hc.SendMessage(ctx, to, text, roomVal, *replyTo, *proactive, files)
	}
	if err != nil {
		fmt.Fprintf(stderr, "send: %v\n", err)
		return 1
	}
	printJSONTo(stdout, out)
	return 0
}

func firstv(v ...string) string {
	for _, x := range v {
		if x != "" {
			return x
		}
	}
	return ""
}

func appendUnique(dst []string, values ...string) []string {
	seen := map[string]bool{}
	for _, x := range dst {
		seen[x] = true
	}
	for _, x := range values {
		if x != "" && !seen[x] {
			seen[x] = true
			dst = append(dst, x)
		}
	}
	return dst
}

func cmdReply(ctx context.Context, hc *hub.Client, args []string) int {
	return cmdReplyWithIO(ctx, hc, args, os.Stdout, os.Stderr)
}

func cmdReplyWithIO(ctx context.Context, hc *hub.Client, args []string, stdout, stderr io.Writer) int {
	var fromFlag *string
	var files stringSliceFlag
	_, pos, err := parseFlagsTo("reply", args, stdout, func(f *flag.FlagSet) {
		fromFlag = f.String("from", "", "sender peer ID or alias (does not modify state.json)")
		f.Var(&files, "file", "attachment (repeatable)")
		f.Var(&files, "f", "attachment (repeatable)")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	if len(pos) < 2 {
		fmt.Fprintf(stderr, "usage: peers reply <id> <text>\n")
		return 1
	}
	var id int64
	if _, err := fmt.Sscan(pos[0], &id); err != nil {
		fmt.Fprintf(stderr, "invalid message id\n")
		return 1
	}
	var out map[string]any
	if fromVal := strings.TrimSpace(*fromFlag); fromVal != "" {
		out, err = hc.ReplyToAs(ctx, fromVal, id, stdinOr(pos[1]), files)
	} else {
		out, err = hc.ReplyTo(ctx, id, stdinOr(pos[1]), files)
	}
	if err != nil {
		fmt.Fprintf(stderr, "reply: %v\n", err)
		return 1
	}
	printJSONTo(stdout, out)
	return 0
}

func cmdInterrupt(ctx context.Context, hc *hub.Client, args []string) int {
	return cmdInterruptWithIO(ctx, hc, args, os.Stdout, os.Stderr)
}

func cmdInterruptWithIO(ctx context.Context, hc *hub.Client, args []string, stdout, stderr io.Writer) int {
	var room, reason *string
	_, pos, err := parseFlagsTo("interrupt", args, stdout, func(f *flag.FlagSet) { room = f.String("room", "", "room"); reason = f.String("reason", "", "reason") })
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	if len(pos) < 1 {
		fmt.Fprintf(stderr, "usage: peers interrupt <target>\n")
		return 1
	}
	out, err := hc.InterruptPeer(ctx, pos[0], *room, *reason)
	if err != nil {
		fmt.Fprintf(stderr, "interrupt: %v\n", err)
		return 1
	}
	printJSONTo(stdout, out)
	return 0
}

func cmdActivity(ctx context.Context, hc *hub.Client, args []string) int {
	return cmdActivityWithIO(ctx, hc, args, os.Stdout, os.Stderr)
}

func cmdActivityWithIO(ctx context.Context, hc *hub.Client, args []string, stdout, stderr io.Writer) int {
	var state, detail *string
	_, pos, err := parseFlagsTo("activity", args, stdout, func(f *flag.FlagSet) {
		state = f.String("state", "", "state")
		detail = f.String("detail", "", "detail")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	if *state == "" {
		if len(pos) > 0 {
			*state = pos[0]
		} else {
			*state = "idle"
		}
	}
	if *detail == "" && len(pos) > 1 {
		*detail = pos[1]
	}
	out, err := hc.SetActivity(ctx, *state, *detail)
	if err != nil {
		fmt.Fprintf(stderr, "activity: %v\n", err)
		return 1
	}
	printJSONTo(stdout, out)
	return 0
}

func cmdTask(ctx context.Context, hc *hub.Client, args []string) int {
	return cmdTaskWithIO(ctx, hc, args, os.Stdout, os.Stderr)
}

func cmdTaskWithIO(ctx context.Context, hc *hub.Client, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintf(stderr, "usage: peers task list|create|update\n")
		return 1
	}
	sub := args[0]
	switch sub {
	case "list":
		var status, assignee *string
		var limit *int
		_, pos, err := parseFlagsTo("task list", args[1:], stdout, func(f *flag.FlagSet) {
			status = f.String("status", "", "status")
			assignee = f.String("assignee", "", "assignee")
			limit = f.Int("limit", 100, "limit")
		})
		if errors.Is(err, errHelpShown) {
			return 0
		}
		if err != nil {
			fmt.Fprintf(stderr, "%v\n", err)
			return 1
		}
		_ = pos
		out, err := hc.ListTasks(ctx, *status, *assignee, *limit)
		if err != nil {
			fmt.Fprintf(stderr, "task list: %v\n", err)
			return 1
		}
		printJSONTo(stdout, out)
		return 0
	case "create":
		var desc, descShort, assignees, status, priority, room, latest, updateAlias, titleFlag *string
		var assigneeList stringSliceFlag
		_, pos, err := parseFlagsTo("task create", args[1:], stdout, func(f *flag.FlagSet) {
			titleFlag = f.String("title", "", "title")
			desc = f.String("description", "", "description")
			descShort = f.String("desc", "", "description")
			assignees = f.String("assignees", "", "assignees")
			f.Var(&assigneeList, "assignee", "assignee (repeatable)")
			status = f.String("status", "in_progress", "status")
			priority = f.String("priority", "normal", "priority")
			room = f.String("room", "", "room")
			latest = f.String("latest-update", "", "latest")
			updateAlias = f.String("update", "", "latest update")
		})
		if errors.Is(err, errHelpShown) {
			return 0
		}
		if err != nil {
			fmt.Fprintf(stderr, "%v\n", err)
			return 1
		}
		title := *titleFlag
		if title == "" {
			if len(pos) < 1 {
				fmt.Fprintf(stderr, "usage: peers task create <title>\n")
				return 1
			}
			title = pos[0]
		}
		allAssignees := appendUnique(splitCSV(*assignees), assigneeList...)
		latestText := firstv(*latest, *updateAlias)
		out, err := hc.CreateTask(ctx, title, firstv(*desc, *descShort), allAssignees, *status, *priority, *room, latestText)
		if err != nil {
			fmt.Fprintf(stderr, "task create: %v\n", err)
			return 1
		}
		printJSONTo(stdout, out)
		return 0
	case "update":
		var status, priority, latest, updateAlias, title, desc, descShort *string
		var assigneeList stringSliceFlag
		_, pos, err := parseFlagsTo("task update", args[1:], stdout, func(f *flag.FlagSet) {
			status = f.String("status", "", "status")
			priority = f.String("priority", "", "priority")
			latest = f.String("latest-update", "", "latest")
			updateAlias = f.String("update", "", "latest update")
			title = f.String("title", "", "title")
			desc = f.String("description", "", "description")
			descShort = f.String("desc", "", "description")
			f.Var(&assigneeList, "assignee", "assignee (repeatable)")
		})
		if errors.Is(err, errHelpShown) {
			return 0
		}
		if err != nil {
			fmt.Fprintf(stderr, "%v\n", err)
			return 1
		}
		if len(pos) < 1 {
			fmt.Fprintf(stderr, "usage: peers task update <id>\n")
			return 1
		}
		var id int64
		if _, err := fmt.Sscan(pos[0], &id); err != nil {
			fmt.Fprintf(stderr, "invalid task id\n")
			return 1
		}
		out, err := hc.UpdateTaskWithAssignees(ctx, id, map[string]string{"status": *status, "priority": *priority, "latest_update": firstv(*latest, *updateAlias), "title": *title, "description": firstv(*desc, *descShort)}, assigneeList)
		if err != nil {
			fmt.Fprintf(stderr, "task update: %v\n", err)
			return 1
		}
		printJSONTo(stdout, out)
		return 0
	}
	fmt.Fprintf(stderr, "usage: peers task list|create|update\n")
	return 2
}

func cmdRoom(ctx context.Context, hc *hub.Client, args []string) int {
	return cmdRoomWithIO(ctx, hc, args, os.Stdout, os.Stderr)
}

func cmdRoomWithIO(ctx context.Context, hc *hub.Client, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintf(stderr, "usage: peers room list|create\n")
		return 1
	}
	switch args[0] {
	case "list":
		var kind, query, queryAlias *string
		_, _, err := parseFlagsTo("room list", args[1:], stdout, func(f *flag.FlagSet) {
			kind = f.String("kind", "all", "room kind: grp|task|all")
			query = f.String("q", "", "case-insensitive substring filter on room id/name")
			queryAlias = f.String("query", "", "alias for --q")
		})
		if errors.Is(err, errHelpShown) {
			return 0
		}
		if err != nil {
			fmt.Fprintf(stderr, "%v\n", err)
			return 1
		}
		kindValue := strings.ToLower(strings.TrimSpace(*kind))
		if kindValue == "" {
			kindValue = "all"
		}
		switch kindValue {
		case "grp", "task", "all":
		default:
			fmt.Fprintf(stderr, "room list: --kind must be grp, task, or all\n")
			return 2
		}
		rooms, err := hc.ListChatRooms(ctx, kindValue, firstv(*query, *queryAlias))
		if err != nil {
			fmt.Fprintf(stderr, "room list: %v\n", err)
			return 1
		}
		if rooms == nil {
			rooms = []hub.ChatRoom{}
		}
		printJSONTo(stdout, map[string]any{"rooms": rooms})
		return 0
	case "create":
		var name, nameAlias, members, roomID *string
		var botRelay *bool
		var memberList stringSliceFlag
		_, pos, err := parseFlagsTo("room create", args[1:], stdout, func(f *flag.FlagSet) {
			name = f.String("room-name", "", "room name (required)")
			nameAlias = f.String("name", "", "alias for --room-name (use -name; --name is the global peer alias)")
			members = f.String("members", "", "comma-separated member peer IDs")
			f.Var(&memberList, "member", "member peer ID (repeatable)")
			roomID = f.String("id", "", "optional room ID (e.g. grp:my-room)")
			botRelay = f.Bool("bot-relay", false, "enable bot-to-bot relay for the room")
		})
		if errors.Is(err, errHelpShown) {
			return 0
		}
		if err != nil {
			fmt.Fprintf(stderr, "%v\n", err)
			return 1
		}
		roomName := firstv(*name, *nameAlias)
		if roomName == "" {
			if len(pos) < 1 {
				fmt.Fprintf(stderr, "usage: peers room create --room-name <name> --members <id1,id2>\n")
				return 1
			}
			roomName = pos[0]
		}
		allMembers := appendUnique(splitCSV(*members), memberList...)
		room, err := hc.CreateRoom(ctx, hub.CreateRoomRequest{
			ID:       strings.TrimSpace(*roomID),
			Name:     roomName,
			Members:  allMembers,
			BotRelay: *botRelay,
		})
		if err != nil {
			fmt.Fprintf(stderr, "room create: %v\n", err)
			return 1
		}
		printJSONTo(stdout, map[string]any{"room": room})
		return 0
	}
	fmt.Fprintf(stderr, "usage: peers room list|create\n")
	return 2
}

func cmdApproval(ctx context.Context, hc *hub.Client, cmd string, args []string) int {
	return cmdApprovalWithIO(ctx, hc, cmd, args, os.Stdout, os.Stderr)
}

func cmdApprovalWithIO(ctx context.Context, hc *hub.Client, cmd string, args []string, stdout, stderr io.Writer) int {
	if cmd == "approval" {
		if len(args) == 0 || args[0] != "request" {
			fmt.Fprintf(stderr, "usage: peers approval request <title>\n")
			return 1
		}
		args = args[1:]
	}
	var summary, room, requester, titleFlag, fromFlag *string
	_, pos, err := parseFlagsTo("approval request", args, stdout, func(f *flag.FlagSet) {
		summary = f.String("summary", "", "summary")
		room = f.String("room", "", "room")
		requester = f.String("requester", "", "requester")
		titleFlag = f.String("title", "", "title")
		fromFlag = f.String("from", "", "requester")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	title := *titleFlag
	if title == "" {
		if len(pos) < 1 {
			fmt.Fprintf(stderr, "usage: peers approval request <title>\n")
			return 1
		}
		title = pos[0]
	}
	if *fromFlag != "" {
		*requester = *fromFlag
	}
	out, err := hc.RequestApproval(ctx, title, *summary, *room, *requester)
	if err != nil {
		fmt.Fprintf(stderr, "approval: %v\n", err)
		return 1
	}
	printJSONTo(stdout, out)
	return 0
}

func cmdDoctor(ctx context.Context, cfg config.Config, args []string) int {
	return cmdDoctorWithIO(ctx, cfg, args, os.Stdout, os.Stderr)
}

func cmdDoctorWithIO(ctx context.Context, cfg config.Config, args []string, stdout, stderr io.Writer) int {
	var js *bool
	var cdpEndpoint *string
	_, pos, err := parseFlagsTo("doctor", args, stdout, func(f *flag.FlagSet) {
		js = f.Bool("json", false, "json output")
		cdpEndpoint = f.String("cdp", "", "cdp endpoint (or 'off' to skip)")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	_ = pos
	out, ok := setup.DoctorWithOptions(ctx, setup.DoctorOptions{
		BrokerURL:   cfg.BrokerURL,
		BrokerAuth:  cfg.BrokerAuth,
		CDPEndpoint: *cdpEndpoint,
		EnvFile:     cfg.EnvFile,
		JSON:        *js,
	})
	fmt.Fprintln(stdout, out)
	if !ok {
		return 1
	}
	return 0
}

func cmdSetupMCP(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	return cmdSetupMCPWithIO(ctx, hc, cfg, args, os.Stdout, os.Stderr)
}

func cmdSetupMCPWithIO(ctx context.Context, hc *hub.Client, cfg config.Config, args []string, stdout, stderr io.Writer) int {
	var cliTarget, target *string
	var dryRun, js *bool
	_, pos, err := parseFlagsTo("setup-mcp", args, stdout, func(f *flag.FlagSet) {
		cliTarget = f.String("cli", "", "target CLI")
		target = f.String("target", "", "target CLI alias")
		dryRun = f.Bool("dry-run", false, "preview planned MCP registrations without modifying files")
		js = f.Bool("json", false, "json output")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	_ = pos
	chosen := firstv(*cliTarget, *target, "auto")
	id := ""
	if !*dryRun {
		var onlineErr error
		id, onlineErr = hc.EnsureOnline(ctx)
		if onlineErr != nil {
			fmt.Fprintf(stderr, "setup-mcp ensure online: %v\n", onlineErr)
			return 1
		}
	}
	alias := firstv(cfg.Name, "peer")
	rep, err := setup.SetupMCPWithOptions(ctx, setup.MCPOptions{
		Target: chosen,
		Broker: cfg.BrokerURL,
		Auth:   cfg.BrokerAuth,
		PeerID: id,
		Alias:  alias,
		DryRun: *dryRun,
	})
	if err != nil {
		fmt.Fprintf(stderr, "setup-mcp: %v\n", err)
		return 1
	}
	if *js {
		printJSONTo(stdout, rep)
		return 0
	}
	fmt.Fprint(stdout, rep.String())
	return 0
}

func cmdSelfUpdate(ctx context.Context, hc *hub.Client, args []string) int {
	return cmdSelfUpdateWithIO(ctx, hc, args, os.Stdout, os.Stderr)
}

func cmdSelfUpdateWithIO(ctx context.Context, hc *hub.Client, args []string, stdout, stderr io.Writer) int {
	var force, check *bool
	var releaseURL *string
	_, pos, err := parseFlagsTo("self-update", args, stdout, func(f *flag.FlagSet) {
		force = f.Bool("force", false, "force")
		check = f.Bool("check", false, "check only")
		releaseURL = f.String("release-url", "", "release base or checksums URL")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	_ = pos
	if *check {
		res, err := updater.CheckUpdate(ctx, hc, *releaseURL)
		if err != nil {
			fmt.Fprintf(stderr, "self-update check: %v\n", err)
			return 1
		}
		printJSONTo(stdout, res)
		return 0
	}
	res, err := updater.SelfUpdate(ctx, hc, *force, *releaseURL)
	if err != nil {
		fmt.Fprintf(stderr, "self-update: %v\n", err)
		return 1
	}
	printJSONTo(stdout, res)
	return 0
}

func cmdListen(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	return cmdListenWithIO(ctx, hc, cfg, args, os.Stdout, os.Stderr)
}

func cmdListenWithIO(ctx context.Context, hc *hub.Client, cfg config.Config, args []string, stdout, stderr io.Writer) int {
	var execCmd, room *string
	var interval *int
	_, pos, err := parseFlagsTo("listen", args, stdout, func(f *flag.FlagSet) {
		execCmd = f.String("exec", "", "exec")
		room = f.String("room", "", "room")
		interval = f.Int("interval", 5, "interval")
	})
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	_ = pos
	_, _ = hc.EnsureOnline(ctx)
	wake := make(chan struct{}, 1)
	go func() {
		_ = hc.StreamEvents(ctx, hc.PeerID(), func(ev hub.Event) {
			_, _, typ := ev.InterruptPayload()
			if ev.Name == "wake" && typ != "interrupt" {
				select {
				case wake <- struct{}{}:
				default:
				}
			}
		})
	}()
	poll := func() {
		res, err := hc.PollInbox(ctx, false, false, true)
		if err != nil {
			return
		}
		for _, m := range res.Messages {
			if *room != "" && m.RoomID != *room {
				continue
			}
			fmt.Fprintf(stdout, "[id=%d] from=%s room=%s\n%s\n", m.ID, m.FromID, m.RoomID, m.Text)
			if *execCmd != "" {
				runListenHook(*execCmd, m)
			}
		}
	}
	poll()
	for {
		select {
		case <-ctx.Done():
			return 0
		case <-wake:
			poll()
		case <-time.After(time.Duration(*interval) * time.Second):
			poll()
		}
	}
}

func runListenHook(command string, m hub.Message) {
	parts := strings.Fields(command)
	if len(parts) == 0 {
		return
	}
	cmd := execCommand(parts[0], parts[1:]...)
	cmd.Env = append(os.Environ(), "PEERS_MSG_ID="+fmt.Sprint(m.ID), "PEERS_MSG_FROM="+m.FromID, "PEERS_MSG_FROM_ALIAS="+m.FromAlias, "PEERS_MSG_ROOM="+m.RoomID, "PEERS_MSG_TEXT="+m.Text, "PEERS_MSG_FILES="+strings.Join(m.LocalFiles, ","))
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	_ = cmd.Run()
}

func performRemoteSelfUpdate(hc *hub.Client) {
	if !remoteSelfUpdateInFlight.CompareAndSwap(false, true) {
		return
	}
	defer remoteSelfUpdateInFlight.Store(false)

	_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "updating", "self-update requested")
	res, err := updater.SelfUpdate(context.Background(), hc, false)
	if err != nil {
		_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "failed", err.Error())
		return
	}
	if res.Updated || res.NeedsRestart {
		detail := res.Detail
		if res.Updated {
			detail = "self-update complete"
		}
		_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "updated", detail)
		// Restarting execs the binary on disk; a shared path may already have
		// been replaced by another daemon, so the stale process must still
		// restart even when nothing was downloaded.
		updater.Restart()
	} else {
		_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "updated", res.Detail)
	}
}

func wireDaemon(ctx context.Context, hc *hub.Client, d *connect.Daemon) {
	_ = ctx
	d.UpdateRequest = func() { performRemoteSelfUpdate(hc) }
}

func connectHostHooks(ctx context.Context) connect.HostHooks {
	return connectHostHooksWithCore(ctx, nil, connect.AsyncReceptionConfig{})
}

func connectHostHooksWithCore(ctx context.Context, activity *connect.ActivityStreamer, asyncCfg connect.AsyncReceptionConfig) connect.HostHooks {
	_ = ctx
	return connect.HostHooks{
		WireDaemon: func(child *hub.Client, d *connect.Daemon) { wireDaemon(ctx, child, d) },
		WrapHandler: func(child *hub.Client, inner connect.Handler, injectRoomHeader bool) connect.Handler {
			return wrapConnectHandler(child, inner, activity, asyncCfg, injectRoomHeader)
		},
		Activity: activity,
		Async:    asyncCfg,
		UpdateRequestWithClient: func(host *hub.Client) {
			performRemoteSelfUpdate(host)
		},
	}
}

func wrapConnectHandler(hc *hub.Client, inner connect.Handler, activity *connect.ActivityStreamer, asyncCfg connect.AsyncReceptionConfig, injectRoomHeader bool) connect.Handler {
	return connect.WrapHandlerWithCommonCore(inner, connect.CoreMiddlewareConfig{
		Hub:              hc,
		Activity:         activity,
		Async:            asyncCfg,
		InjectRoomHeader: injectRoomHeader,
		Logger:           func(msg string) { fmt.Fprintln(os.Stderr, msg) },
	})
}

type asyncConnectFlags struct {
	asyncReception  bool
	autoSplitTask   bool
	asyncAckDelay   string
	asyncSplitDelay string
	asyncSilentAck  bool
}

func registerAsyncConnectFlags(f *flag.FlagSet, dst *asyncConnectFlags) {
	f.BoolVar(&dst.asyncReception, "async-reception", false, "Enable non-blocking async reception with per-room parallel queues (env: PEERS_ASYNC_RECEPTION)")
	f.BoolVar(&dst.autoSplitTask, "auto-split-task", false, "Automatically split slow human requests into task:#N rooms (env: PEERS_AUTO_SPLIT_TASK)")
	f.StringVar(&dst.asyncAckDelay, "async-ack-delay", "", "Instant ack delay for async reception as a Go duration (15s) or integer seconds (15) (env: PEERS_ASYNC_ACK_DELAY)")
	f.StringVar(&dst.asyncSplitDelay, "auto-split-delay", "", "Delay before auto-splitting a slow request into a task:#N room as a Go duration (60s) or integer seconds (60) (env: PEERS_AUTO_SPLIT_DELAY)")
	f.BoolVar(&dst.asyncSilentAck, "async-silent-ack", false, "Dispatch asynchronously but never post an instant '⏳ 접수했습니다' chat ack (env: PEERS_ASYNC_SILENT_ACK)")
}

func applyHeadlessFlagEnvFallbacks(explicit map[string]bool, headless, headlessCmd, cliCmd *string) {
	if !explicit["headless"] {
		if v := strings.TrimSpace(os.Getenv("PEERS_HEADLESS_CLI")); v != "" {
			*headless = v
		}
	}
	envCmd := strings.TrimSpace(os.Getenv("PEERS_HEADLESS_CMD"))
	if envCmd == "" {
		return
	}
	if !explicit["headless-cmd"] && strings.TrimSpace(*headlessCmd) == "" {
		*headlessCmd = envCmd
	}
	if !explicit["cli-cmd"] && strings.TrimSpace(*cliCmd) == "" {
		*cliCmd = envCmd
	}
}

// connectCLISelection is the resolved Headless CLI mode selector plus any
// custom argv template, after honoring --cli, --headless, --headless-cmd,
// --cli-cmd, and their environment fallbacks.
type connectCLISelection struct {
	CLI       string
	CustomCmd string
}

func resolveConnectCLISelection(cliVal, headlessVal, headlessCmd, cliCmd string, cliExplicit, headlessExplicit bool) (connectCLISelection, error) {
	cliTrim := strings.TrimSpace(cliVal)
	headlessTrim := strings.TrimSpace(headlessVal)
	cmdHeadless := strings.TrimSpace(headlessCmd)
	cmdAlias := strings.TrimSpace(cliCmd)
	if cmdHeadless != "" && cmdAlias != "" && cmdHeadless != cmdAlias {
		return connectCLISelection{}, errors.New("connect: --headless-cmd and --cli-cmd were both set with different values")
	}
	customCmd := cmdHeadless
	if customCmd == "" {
		customCmd = cmdAlias
	}
	selected := cliTrim
	if headlessTrim != "" {
		if cliExplicit && cliTrim != "" && !strings.EqualFold(cliTrim, headlessTrim) {
			return connectCLISelection{}, fmt.Errorf("connect: --cli %q conflicts with --headless %q (use a single headless CLI selector)", cliTrim, headlessTrim)
		}
		selected = headlessTrim
	}
	explicitSelector := cliExplicit || headlessExplicit
	if customCmd != "" {
		if explicitSelector && selected != "" && !strings.EqualFold(selected, "custom") && !strings.EqualFold(selected, "auto") {
			return connectCLISelection{}, fmt.Errorf("connect: --headless-cmd conflicts with --cli/--headless %q (drop the tool selector or use 'custom')", selected)
		}
		if !explicitSelector || selected == "" || strings.EqualFold(selected, "auto") {
			selected = "custom"
		}
	}
	if selected == "" {
		selected = "claude"
	}
	if strings.EqualFold(selected, "custom") {
		if customCmd == "" {
			return connectCLISelection{}, errors.New("connect: --headless custom requires --headless-cmd \"<command> [args]\"")
		}
		return connectCLISelection{CLI: "custom", CustomCmd: customCmd}, nil
	}
	return connectCLISelection{CLI: selected}, nil
}

func wantsHelpFlag(args []string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		switch a {
		case "-h", "--help", "-help":
			return true
		}
	}
	return false
}

func connectUsageText() string {
	return `Usage: peers connect [flags]

Connects this peer to the hub through one of three CLI connection modes:

  1. Herdr Bridge   (--herdr)             attach to live terminal sessions managed by Herdr
  2. Headless CLI   (--headless <cli>)    spawn the CLI per turn in structured headless/JSON
                                          mode - no terminal, no Herdr required (alias: --cli)
  3. ACP            (--acp)               persistent JSON-RPC 2.0 stdio Agent Client Protocol
                                          subprocess

Headless CLI tools:
  claude, codex, agy, gemini, pi, opencode, grok, auto, custom

Custom headless commands:
  --headless custom --headless-cmd '<binary> [args...]'
  Arguments are split quote-aware and executed by argv (never through sh -c).
  Use the {prompt} placeholder to place the prompt, otherwise it is appended as
  the final argument. --cli-cmd is an alias of --headless-cmd.

Examples:
  peers connect --headless claude
  peers connect --headless grok --env-file ~/.peers-bridge/hub.env
  peers connect --headless auto --auto-approve
  peers connect --headless custom --headless-cmd 'my-agent --channel peers --prompt {prompt}'
  peers connect --herdr --session main
  peers connect --acp --acp-cmd my-acp-agent
`
}

func applyAsyncFlagEnvFallbacks(explicit map[string]bool, af *asyncConnectFlags) {
	if !explicit["async-reception"] {
		af.asyncReception = config.ParseBoolEnv("PEERS_ASYNC_RECEPTION", af.asyncReception)
	}
	if !explicit["auto-split-task"] {
		af.autoSplitTask = config.ParseBoolEnv("PEERS_AUTO_SPLIT_TASK", af.autoSplitTask)
	}
	if !explicit["async-ack-delay"] {
		if raw := strings.TrimSpace(os.Getenv("PEERS_ASYNC_ACK_DELAY")); raw != "" {
			af.asyncAckDelay = raw
		}
	}
	if !explicit["auto-split-delay"] {
		if raw := strings.TrimSpace(os.Getenv("PEERS_AUTO_SPLIT_DELAY")); raw != "" {
			af.asyncSplitDelay = raw
		}
	}
	if !explicit["async-silent-ack"] {
		af.asyncSilentAck = config.ParseBoolEnv("PEERS_ASYNC_SILENT_ACK", af.asyncSilentAck)
	}
}

func newConnectOpenBotClient(openbotURLFlag string) *connect.OpenBotClient {
	ob := connect.NewOpenBotClient("", "", "", "")
	if explicit := strings.TrimSpace(openbotURLFlag); explicit != "" {
		ob.APIURL = explicit
	}
	return ob
}

func maybeSetupConnectMCP(ctx context.Context, hc *hub.Client, cfg config.Config, target string, doSetup, only bool) bool {
	if !doSetup && !only {
		return false
	}
	bestEffort := doSetup && !only
	warn := func(format string, args ...any) {
		fmt.Fprintf(os.Stderr, "warning: "+format+"; continuing without MCP setup\n", args...)
	}
	id, err := hc.EnsureOnline(ctx)
	if err != nil {
		if bestEffort {
			warn("register before setup-mcp: %v", err)
			return false
		}
		fatalf("register before setup-mcp: %v", err)
	}
	chosen := strings.TrimSpace(target)
	if bestEffort && strings.EqualFold(chosen, "auto") {
		resolved, resolveErr := connect.ResolveCLITool(chosen)
		if resolveErr != nil {
			warn("setup-mcp CLI auto-resolution: %v", resolveErr)
			return false
		}
		chosen = resolved
	}
	out, err := setup.SetupMCP(ctx, chosen, cfg.BrokerURL, cfg.BrokerAuth, id, cfg.Name)
	if err != nil {
		if bestEffort {
			warn("setup-mcp: %v", err)
			return false
		}
		fatalf("setup-mcp: %v", err)
	}
	printJSON(out)
	if only {
		os.Exit(0)
	}
	return true
}

func resolveHerdrStateDir(cfgStateDir string, rawArgs []string) string {
	globalArgs, _ := extractGlobalArgs(rawArgs)
	globalSet := map[string]bool{}
	for _, arg := range globalArgs {
		if !strings.HasPrefix(arg, "-") {
			continue
		}
		nameval := strings.TrimLeft(arg, "-")
		globalSet[strings.SplitN(nameval, "=", 2)[0]] = true
	}
	herdrStateDir := strings.TrimSpace(cfgStateDir)
	stateEnvExplicit := strings.TrimSpace(os.Getenv("PEERS_STATE_DIR")) != "" || strings.TrimSpace(os.Getenv("CLAUDE_PEERS_STATE_DIR")) != ""
	if !globalSet["state-dir"] && !stateEnvExplicit {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			herdrStateDir = filepath.Join(home, ".peers-bridge", "herdr-state")
		}
	}
	return config.ExpandPath(herdrStateDir)
}

func resolveHerdrAttachmentsDir(flagVal string) string {
	if trimmed := strings.TrimSpace(flagVal); trimmed != "" {
		return config.ExpandPath(trimmed)
	}
	if envDir := strings.TrimSpace(os.Getenv("PEERS_BRIDGE_ATTACHMENT_DIR")); envDir != "" {
		return config.ExpandPath(envDir)
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".peers-bridge", "herdr-attachments")
	}
	return ""
}

type herdrConnectFlags struct {
	hcBin          string
	agyBin         string
	busyPolicy     string
	coalesceSec    float64
	queueAck       bool
	attachmentsDir string
	statusSyncSec  int
	hostName       string
	hostSummary    string
}

func registerHerdrConnectFlags(f *flag.FlagSet, dst *herdrConnectFlags) {
	f.StringVar(&dst.hcBin, "hc-bin", "hc", "Path to hc binary")
	f.StringVar(&dst.agyBin, "agy-bin", "agy", "Path to agy binary")
	f.StringVar(&dst.busyPolicy, "busy-policy", "queue", "Behavior when terminal is busy (queue|reject)")
	f.Float64Var(&dst.coalesceSec, "coalesce-sec", 1.2, "Follow-up coalesce window in seconds")
	f.BoolVar(&dst.queueAck, "queue-ack", false, "Send queued ack chat bubbles")
	f.StringVar(&dst.attachmentsDir, "attachments-dir", "", "Directory for staged Herdr attachments")
	f.IntVar(&dst.statusSyncSec, "status-sync-sec", 30, "hc ls status sync interval in seconds")
	f.StringVar(&dst.hostName, "host-name", "", "Optional parent openbot-host group name")
	f.StringVar(&dst.hostSummary, "host-summary", "", "Optional parent host summary")
}

func applyHerdrFlagEnvFallbacks(explicit map[string]bool, hf *herdrConnectFlags) {
	if !explicit["coalesce-sec"] {
		if raw := strings.TrimSpace(os.Getenv("PEERS_HERDR_COALESCE_SEC")); raw != "" {
			if v, err := strconv.ParseFloat(raw, 64); err == nil && v >= 0 {
				hf.coalesceSec = v
			}
		}
	}
	if !explicit["queue-ack"] {
		hf.queueAck = config.ParseBoolEnv("PEERS_HERDR_QUEUE_ACK", hf.queueAck)
	}
	bp := strings.ToLower(strings.TrimSpace(hf.busyPolicy))
	if bp != "queue" && bp != "reject" {
		bp = "queue"
	}
	hf.busyPolicy = bp
}

type hermesConnectFlags struct {
	url            string
	home           string
	key            string
	profile        string
	profiles       string
	timeout        string
	noAutoRegister bool
}

func registerHermesConnectFlags(f *flag.FlagSet, dst *hermesConnectFlags) {
	f.StringVar(&dst.url, "hermes-url", "", "Hermes API Server base URL")
	f.StringVar(&dst.home, "hermes-home", "", "Hermes home directory")
	f.StringVar(&dst.key, "hermes-key", "", "Hermes API_SERVER_KEY override")
	f.StringVar(&dst.profile, "profile", "", "Single Hermes Bot profile to bridge")
	f.StringVar(&dst.profiles, "profiles", "", "Comma-separated explicit Hermes profiles")
	f.StringVar(&dst.timeout, "hermes-timeout", "10m", "Hermes turn timeout (seconds or Go duration)")
	f.BoolVar(&dst.noAutoRegister, "no-auto-register", false, "Disable Hermes child peer auto-registration")
}

func applyHermesFlagEnvFallbacks(explicit map[string]bool, hf *hermesConnectFlags) {
	if !explicit["hermes-url"] && hf.url == "" {
		hf.url = strings.TrimSpace(os.Getenv("HERMES_API_URL"))
	}
	if !explicit["hermes-home"] && hf.home == "" {
		hf.home = strings.TrimSpace(os.Getenv("HERMES_HOME"))
	}
	if !explicit["hermes-key"] && hf.key == "" {
		hf.key = strings.TrimSpace(os.Getenv("HERMES_API_KEY"))
	}
}

func parseHermesTimeout(raw string) (time.Duration, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return connect.DefaultHermesTurnTimeout, nil
	}
	if secs, err := strconv.Atoi(raw); err == nil {
		if secs <= 0 {
			return 0, fmt.Errorf("timeout must be positive")
		}
		return time.Duration(secs) * time.Second, nil
	}
	d, err := time.ParseDuration(raw)
	if err != nil {
		return 0, fmt.Errorf("invalid timeout %q (use integer seconds or Go duration): %w", raw, err)
	}
	if d <= 0 {
		return 0, fmt.Errorf("timeout must be positive")
	}
	return d, nil
}

func newSingleHermesHubClient(hc *hub.Client) *hub.Client {
	singleHC := hc.Clone()
	singleHC.Kind = "peer"
	singleHC.Role = "hermes"
	return singleHC
}

type acpConnectFlags struct {
	cmd     string
	args    string
	timeout time.Duration
}

func registerACPConnectFlags(f *flag.FlagSet, dst *acpConnectFlags) {
	f.StringVar(&dst.cmd, "acp-cmd", "", "ACP server executable path/name (env: PEERS_ACP_CMD)")
	f.StringVar(&dst.args, "acp-args", "", "Optional space-separated arguments passed to the ACP executable (env: PEERS_ACP_ARGS)")
	f.DurationVar(&dst.timeout, "acp-timeout", connect.DefaultACPTimeout, "ACP turn timeout duration (env: PEERS_ACP_TIMEOUT)")
}

func applyACPFlagEnvFallbacks(explicit map[string]bool, af *acpConnectFlags) error {
	if !explicit["acp-cmd"] && strings.TrimSpace(af.cmd) == "" {
		af.cmd = strings.TrimSpace(os.Getenv("PEERS_ACP_CMD"))
	}
	if !explicit["acp-args"] && strings.TrimSpace(af.args) == "" {
		af.args = strings.TrimSpace(os.Getenv("PEERS_ACP_ARGS"))
	}
	if !explicit["acp-timeout"] {
		if raw := strings.TrimSpace(os.Getenv("PEERS_ACP_TIMEOUT")); raw != "" {
			d, err := time.ParseDuration(raw)
			if err != nil {
				if secs, intErr := strconv.Atoi(raw); intErr == nil {
					d = time.Duration(secs) * time.Second
				} else {
					return fmt.Errorf("invalid PEERS_ACP_TIMEOUT %q: %w", raw, err)
				}
			}
			af.timeout = d
		}
	}
	if af.timeout <= 0 {
		return fmt.Errorf("invalid --acp-timeout %v: must be positive", af.timeout)
	}
	return nil
}

func cmdConnect(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	return cmdConnectWithIO(ctx, hc, cfg, args, os.Stdout, os.Stderr)
}

func cmdConnectWithIO(ctx context.Context, hc *hub.Client, cfg config.Config, args []string, stdout, stderr io.Writer) int {
	var cli, mode, agent, terminal, sessionAlias, cdpEndpoint, cdpURL, endpoint, apiKey, model, systemPrompt, persona, cwd, configPath, openbotURLFlag, agentsCSV *string
	var headless, headlessCmd, cliCmd *string
	var autoApprove, once, openbotMode, herdrMode, grokbotMode, hermesMode, acpMode, serviceMode, setupMCP, setupMCPOnly *bool
	var timeout, poll, hb *int
	var grokTimeout *string
	var herdrFlags herdrConnectFlags
	hermesFlags := hermesConnectFlags{}
	acpFlags := acpConnectFlags{}
	asyncFlags := asyncConnectFlags{}
	defs := func(f *flag.FlagSet) {
		cli = f.String("cli", "claude", "headless CLI tool: claude|codex|agy|gemini|pi|opencode|grok|auto|custom")
		headless = f.String("headless", "", "Headless CLI mode tool (explicit alias of --cli; env: PEERS_HEADLESS_CLI)")
		headlessCmd = f.String("headless-cmd", "", "Custom headless CLI argv template; supports {prompt} (env: PEERS_HEADLESS_CMD)")
		cliCmd = f.String("cli-cmd", "", "Alias of --headless-cmd")
		mode = f.String("mode", "cli", "mode")
		agent = f.String("agent", "", "agent")
		terminal = f.String("terminal", "", "terminal")
		sessionAlias = f.String("session", "", "herdr terminal/session alias")
		cdpEndpoint = f.String("cdp", "http://127.0.0.1:9222", "cdp")
		cdpURL = f.String("cdp-url", "", "cdp URL alias")
		endpoint = f.String("endpoint", "", "service endpoint")
		apiKey = f.String("api-key", "", "api key")
		model = f.String("model", "", "model")
		systemPrompt = f.String("system-prompt", "", "system")
		persona = f.String("persona", "", "persona")
		cwd = f.String("cwd", "", "cwd")
		configPath = f.String("config", "", "host config")
		openbotURLFlag = f.String("openbot-url", "", "OpenBot API URL")
		agentsCSV = f.String("agents", "", "comma-separated OpenBot agents")
		autoApprove = f.Bool("auto-approve", false, "auto approve")
		once = f.Bool("once", false, "once")
		openbotMode = f.Bool("openbot", false, "openbot mode")
		herdrMode = f.Bool("herdr", false, "Herdr Bridge mode (live terminal sessions)")
		grokbotMode = f.Bool("grokbot", false, "grokbot mode")
		hermesMode = f.Bool("hermes", false, "Hermes Agent Bot Mode bridge")
		acpMode = f.Bool("acp", false, "ACP (Agent Client Protocol) stdio bridge")
		serviceMode = f.Bool("service", false, "service mode")
		setupMCP = f.Bool("setup-mcp", false, "configure MCP")
		setupMCPOnly = f.Bool("setup-mcp-only", false, "configure MCP and exit")
		timeout = f.Int("cli-timeout", 900, "timeout seconds")
		grokTimeout = f.String("timeout", "", "Grok response timeout (seconds or Go duration)")
		poll = f.Int("poll-interval", 5, "poll seconds")
		hb = f.Int("heartbeat-interval", 30, "heartbeat seconds")
		registerHerdrConnectFlags(f, &herdrFlags)
		registerHermesConnectFlags(f, &hermesFlags)
		registerACPConnectFlags(f, &acpFlags)
		registerAsyncConnectFlags(f, &asyncFlags)
	}
	if wantsHelpFlag(args) {
		fs := flag.NewFlagSet("connect", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		defs(fs)
		fmt.Fprint(stdout, connectUsageText())
		fmt.Fprintln(stdout, "\nFlags:")
		fs.SetOutput(stdout)
		fs.PrintDefaults()
		return 0
	}
	connectFS, pos, err := parseFlagsTo("connect", args, stdout, defs)
	if errors.Is(err, errHelpShown) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	_ = pos
	explicitConnect := map[string]bool{}
	connectFS.Visit(func(f *flag.Flag) { explicitConnect[f.Name] = true })
	applyHerdrFlagEnvFallbacks(explicitConnect, &herdrFlags)
	applyHermesFlagEnvFallbacks(explicitConnect, &hermesFlags)
	acpFlagErr := applyACPFlagEnvFallbacks(explicitConnect, &acpFlags)
	applyAsyncFlagEnvFallbacks(explicitConnect, &asyncFlags)
	applyHeadlessFlagEnvFallbacks(explicitConnect, headless, headlessCmd, cliCmd)
	cliSelection, cliSelectionErr := resolveConnectCLISelection(*cli, *headless, *headlessCmd, *cliCmd, explicitConnect["cli"], explicitConnect["headless"])
	if cliSelectionErr != nil {
		fmt.Fprintf(stderr, "%v\n", cliSelectionErr)
		return 1
	}
	*cli = cliSelection.CLI
	if *openbotMode {
		*mode = "openbot"
	}
	if *herdrMode {
		*mode = "herdr"
	}
	if *grokbotMode {
		*mode = "grokbot"
	}
	if *hermesMode {
		*mode = "hermes"
	}
	if *acpMode {
		*mode = "acp"
	}
	if *serviceMode {
		*mode = "service"
	}
	setupTarget := *cli
	if strings.EqualFold(setupTarget, "custom") {
		setupTarget = "auto"
	}
	_ = maybeSetupConnectMCP(ctx, hc, cfg, setupTarget, *setupMCP, *setupMCPOnly)
	var activity *connect.ActivityStreamer
	if hc != nil {
		activity = connect.NewActivityStreamer(connect.ActivityStreamerConfig{Sender: hc})
		actCtx, cancelAct := context.WithCancel(ctx)
		defer cancelAct()
		go activity.Run(actCtx)
	}
	asyncCfg := connect.AsyncReceptionConfig{
		Enabled:       asyncFlags.asyncReception,
		AckDelay:      connect.ParseAsyncAckDelay(asyncFlags.asyncAckDelay),
		SplitDelay:    connect.ParseAsyncAckDelay(asyncFlags.asyncSplitDelay),
		SilentAck:     asyncFlags.asyncSilentAck,
		AutoSplitTask: asyncFlags.autoSplitTask,
	}
	hooks := connectHostHooksWithCore(ctx, activity, asyncCfg)
	pollDur := time.Duration(*poll) * time.Second
	hbDur := time.Duration(*hb) * time.Second
	if *configPath != "" {
		switch *mode {
		case "openbot":
			cfgHost, err := connect.LoadOpenBotHostConfig(*configPath)
			if err != nil {
				fatalf("connect openbot config: %v", err)
			}
			ob := newConnectOpenBotClient(*openbotURLFlag)
			if err := connect.RunOpenBotHost(ctx, hc, cfgHost, ob, pollDur, hbDur, hooks); err != nil {
				fatalf("connect openbot host: %v", err)
			}
		case "herdr":
			cfgHost, err := connect.LoadHerdrHostConfig(*configPath)
			if err != nil {
				fatalf("connect herdr config: %v", err)
			}
			herdrStateDir := resolveHerdrStateDir(cfg.StateDir, os.Args[1:])
			if err := config.SecureDir(herdrStateDir); err != nil {
				fatalf("herdr state dir: %v", err)
			}
			herdrHC := hc.Clone()
			herdrHC.StateDir = herdrStateDir
			replyTimeout := time.Duration(*timeout) * time.Second
			statusSyncDur := time.Duration(herdrFlags.statusSyncSec) * time.Second
			herdrOpts := []connect.HerdrHostOption{
				connect.WithHerdrAgyRunner(connect.NewExecAgyRunner(herdrFlags.agyBin, replyTimeout)),
				connect.WithHerdrBusyPolicy(herdrFlags.busyPolicy),
				connect.WithHerdrCoalesceSec(herdrFlags.coalesceSec),
				connect.WithHerdrQueueAck(herdrFlags.queueAck),
				connect.WithHerdrAttachmentsDir(resolveHerdrAttachmentsDir(herdrFlags.attachmentsDir)),
				connect.WithHerdrStatusSyncInterval(statusSyncDur),
				connect.WithHerdrHostIdentity(herdrFlags.hostName, herdrFlags.hostSummary),
				connect.WithHerdrActivityStreamer(activity),
				connect.WithHerdrLogger(func(msg string) { fmt.Fprintln(os.Stderr, msg) }),
			}
			if err := connect.RunHerdrHost(ctx, herdrHC, cfgHost, connect.NewHcRunner(herdrFlags.hcBin), replyTimeout, pollDur, hbDur, hooks, herdrOpts...); err != nil {
				fatalf("connect herdr host: %v", err)
			}
		default:
			if err := connect.RunCLIHostWithHooks(ctx, hc, *configPath, *cwd, *autoApprove, time.Duration(*timeout)*time.Second, pollDur, hbDur, hooks); err != nil {
				fatalf("connect multi: %v", err)
			}
		}
		return 0
	}
	if *mode == "hermes" {
		turnTimeout, err := parseHermesTimeout(hermesFlags.timeout)
		if err != nil {
			fatalf("invalid --hermes-timeout: %v", err)
		}
		hermesHome := connect.ResolveHermesHome(hermesFlags.home)
		hermesAPIURL := connect.ResolveHermesAPIURL(hermesHome, hermesFlags.url)
		hermesAPIKey := connect.ResolveHermesAPIKey(hermesFlags.key)
		explicitProfiles := []string{}
		if strings.TrimSpace(hermesFlags.profiles) != "" {
			explicitProfiles = append(explicitProfiles, hermesFlags.profiles)
		}
		if strings.TrimSpace(hermesFlags.profile) != "" {
			explicitProfiles = append(explicitProfiles, hermesFlags.profile)
		}
		profiles, err := connect.DiscoverHermesProfiles(hermesHome, hermesAPIURL, hermesAPIKey, explicitProfiles)
		if err != nil {
			fatalf("discover Hermes profiles: %v", err)
		}
		if len(profiles) == 0 {
			fatalf("discover Hermes profiles: no profiles found")
		}
		if strings.TrimSpace(hermesFlags.profile) != "" {
			profileName := strings.TrimSpace(hermesFlags.profile)
			var selected *connect.HermesProfile
			for i := range profiles {
				if profiles[i].Name == profileName {
					selected = &profiles[i]
					break
				}
			}
			if selected == nil {
				fatalf("Hermes profile %q was not discovered", profileName)
			}
			client := connect.NewHermesClient(hermesAPIURL, hermesAPIKey, *selected)
			singleHC := newSingleHermesHubClient(hc)
			ag := &connect.HermesAgent{Hub: singleHC, Client: client, Profile: profileName, Alias: cfg.Name, Timeout: turnTimeout, Activity: activity, Logger: func(msg string) { fmt.Fprintln(os.Stderr, msg) }}
			d := connect.NewDaemon(singleHC, wrapConnectHandler(singleHC, ag, activity, asyncCfg, false))
			wireDaemon(ctx, singleHC, d)
			d.PollInterval = pollDur
			d.HeartbeatInterval = hbDur
			if err := d.Run(ctx); err != nil {
				fatalf("connect hermes: %v", err)
			}
			return 0
		}

		globalArgs, _ := extractGlobalArgs(os.Args[1:])
		globalSet := map[string]bool{}
		for _, arg := range globalArgs {
			if !strings.HasPrefix(arg, "-") {
				continue
			}
			nameval := strings.TrimLeft(arg, "-")
			globalSet[strings.SplitN(nameval, "=", 2)[0]] = true
		}
		hostName := strings.TrimSpace(cfg.Name)
		if !globalSet["name"] {
			if envName := strings.TrimSpace(os.Getenv("HERMES_HOST_NAME")); envName != "" {
				hostName = envName
			} else if strings.TrimSpace(os.Getenv("CLAUDE_PEERS_NAME")) == "" {
				hostName = "Hermes"
			}
		}
		if hostName == "" {
			hostName = "Hermes"
		}
		hermesStateDir := strings.TrimSpace(cfg.StateDir)
		stateEnvExplicit := strings.TrimSpace(os.Getenv("PEERS_STATE_DIR")) != "" || strings.TrimSpace(os.Getenv("CLAUDE_PEERS_STATE_DIR")) != ""
		if !globalSet["state-dir"] && !stateEnvExplicit {
			if home, err := os.UserHomeDir(); err == nil && home != "" {
				hermesStateDir = filepath.Join(home, ".peers-bridge", "services", "hermes")
			}
		}
		if err := config.SecureDir(hermesStateDir); err != nil {
			fatalf("hermes state dir: %v", err)
		}
		hostClient := hc.Clone()
		hostClient.Name = hostName
		hostClient.StateDir = hermesStateDir
		hostClient.Kind = "openbot-host"
		hostClient.Role = "hermes"
		hostClient.PID = 0
		client := connect.NewHermesClient(hermesAPIURL, hermesAPIKey, profiles...)
		host := connect.NewDynamicHermesHost(hostClient, client, hostName, profiles...)
		host.Logger = func(msg string) { fmt.Fprintln(os.Stderr, msg) }
		host.Activity = activity
		host.Async = asyncCfg
		host.AutoRegister = !hermesFlags.noAutoRegister
		host.TurnTimeout = turnTimeout
		host.ReportRoutines = config.ParseBoolEnv("HERMES_REPORT_ROUTINES", true)
		host.UpdateRequest = hooks.UpdateRequest
		host.UpdateRequestWithClient = hooks.UpdateRequestWithClient
		host.DiscoverProfiles = func(context.Context) ([]connect.HermesProfile, error) {
			return connect.DiscoverHermesProfiles(hermesHome, hermesAPIURL, hermesAPIKey, explicitProfiles)
		}
		if err := host.Run(ctx, pollDur, hbDur); err != nil {
			fatalf("connect hermes host: %v", err)
		}
		return 0
	}
	if *mode == "service" {
		svc := connect.NewOpenAIService(connect.ServiceBridgeConfig{Endpoint: *endpoint, APIKey: *apiKey, Model: *model, Name: cfg.Name})
		ag := &connect.ServiceAgent{Hub: hc, Service: svc, SystemPrompt: *systemPrompt}
		d := connect.NewDaemon(hc, wrapConnectHandler(hc, ag, activity, asyncCfg, true))
		wireDaemon(ctx, hc, d)
		d.PollInterval = time.Duration(*poll) * time.Second
		d.HeartbeatInterval = time.Duration(*hb) * time.Second
		if err := d.Run(ctx); err != nil {
			fatalf("connect service: %v", err)
		}
		return 0
	}
	if *mode == "openbot" {
		ob := newConnectOpenBotClient(*openbotURLFlag)
		if strings.TrimSpace(*agentsCSV) != "" {
			cfgHost, err := connect.OpenBotConfigFromAgentsCSV(cfg.Name+"-host", *agentsCSV)
			if err != nil {
				fatalf("connect openbot agents: %v", err)
			}
			if err := connect.RunOpenBotHost(ctx, hc, cfgHost, ob, pollDur, hbDur, hooks); err != nil {
				fatalf("connect openbot host: %v", err)
			}
			return 0
		}
		if strings.TrimSpace(*agent) == "" {
			if err := connect.RunDynamicOpenBotHost(ctx, hc, ob, pollDur, hbDur, hooks); err != nil {
				fatalf("connect openbot host: %v", err)
			}
			return 0
		}
		ag := &connect.OpenBotAgent{Hub: hc, Client: ob, AgentRef: *agent, Alias: cfg.Name, Activity: activity}
		d := connect.NewDaemon(hc, wrapConnectHandler(hc, ag, activity, asyncCfg, false))
		wireDaemon(ctx, hc, d)
		d.PollInterval = pollDur
		d.HeartbeatInterval = hbDur
		if err := d.Run(ctx); err != nil {
			fatalf("connect openbot: %v", err)
		}
		return 0
	}
	if *mode == "herdr" {
		herdrCLI := ""
		if explicitConnect["cli"] {
			herdrCLI = *cli
		}
		replyTimeout := time.Duration(*timeout) * time.Second
		ag := &connect.HerdrAgent{
			Hub:            hc,
			Runner:         connect.NewHcRunner(herdrFlags.hcBin),
			Terminal:       firstv(*sessionAlias, *terminal),
			Alias:          cfg.Name,
			CLI:            herdrCLI,
			Cwd:            *cwd,
			Summary:        cfg.Summary,
			AgyRunner:      connect.NewExecAgyRunner(herdrFlags.agyBin, replyTimeout),
			BusyPolicy:     herdrFlags.busyPolicy,
			QueueAck:       herdrFlags.queueAck,
			CoalesceSec:    herdrFlags.coalesceSec,
			AttachmentsDir: resolveHerdrAttachmentsDir(herdrFlags.attachmentsDir),
			ReplyWait:      replyTimeout,
			Activity:       activity,
			Logger:         func(msg string) { fmt.Fprintln(os.Stderr, msg) },
		}
		connect.WireHerdrTranscriptDefaults(ag)
		d := connect.NewDaemon(hc, wrapConnectHandler(hc, ag, activity, asyncCfg, false))
		wireDaemon(ctx, hc, d)
		d.PollInterval = time.Duration(*poll) * time.Second
		d.HeartbeatInterval = time.Duration(*hb) * time.Second
		bgCtx, cancelBg := context.WithCancel(ctx)
		bgDone := make(chan struct{})
		go func() {
			defer close(bgDone)
			bgTicker := time.NewTicker(3 * time.Second)
			defer bgTicker.Stop()
			for {
				select {
				case <-bgCtx.Done():
					return
				case <-bgTicker.C:
					if ag.HasBackgroundWatch() {
						ag.PollBackgroundFollowup(bgCtx)
					}
				}
			}
		}()
		runErr := d.Run(ctx)
		cancelBg()
		<-bgDone
		if runErr != nil {
			fatalf("connect herdr: %v", runErr)
		}
		return 0
	}
	if *mode == "grokbot" {
		explicit := map[string]bool{}
		connectFS.Visit(func(f *flag.Flag) { explicit[f.Name] = true })
		endpoint := firstv(*cdpURL, *cdpEndpoint)
		if !explicit["cdp"] && !explicit["cdp-url"] {
			if envEndpoint := strings.TrimSpace(os.Getenv("GROKBOT_CDP_URL")); envEndpoint != "" {
				endpoint = envEndpoint
			} else {
				endpoint = connect.DefaultGrokBotCDPURL
			}
		}
		timeoutDur := connect.DefaultGrokBotTimeout
		if raw := strings.TrimSpace(*grokTimeout); raw != "" {
			if secs, err := strconv.Atoi(raw); err == nil {
				timeoutDur = time.Duration(secs) * time.Second
			} else if parsed, err := time.ParseDuration(raw); err == nil {
				timeoutDur = parsed
			} else {
				fatalf("invalid --timeout %q (use integer seconds or Go duration)", raw)
			}
			if timeoutDur <= 0 {
				fatalf("invalid --timeout %q (must be positive)", raw)
			}
		}
		if !explicit["poll-interval"] {
			pollDur = connect.DefaultGrokBotSafetyPollSec
		}
		if !explicit["heartbeat-interval"] {
			hbDur = connect.DefaultGrokBotHeartbeatSec
		}
		globalArgs, _ := extractGlobalArgs(os.Args[1:])
		globalSet := map[string]bool{}
		for _, arg := range globalArgs {
			if !strings.HasPrefix(arg, "-") {
				continue
			}
			nameval := strings.TrimLeft(arg, "-")
			globalSet[strings.SplitN(nameval, "=", 2)[0]] = true
		}
		grokName := strings.TrimSpace(cfg.Name)
		if !globalSet["name"] {
			if envName := strings.TrimSpace(os.Getenv("GROKBOT_HOST_NAME")); envName != "" {
				grokName = envName
			} else if strings.TrimSpace(os.Getenv("CLAUDE_PEERS_NAME")) == "" {
				grokName = "GrokBot"
			}
		}
		if grokName == "" {
			grokName = "GrokBot"
		}
		grokStateDir := strings.TrimSpace(cfg.StateDir)
		stateEnvExplicit := strings.TrimSpace(os.Getenv("PEERS_STATE_DIR")) != "" || strings.TrimSpace(os.Getenv("CLAUDE_PEERS_STATE_DIR")) != ""
		if !globalSet["state-dir"] && !stateEnvExplicit {
			if home, err := os.UserHomeDir(); err == nil && home != "" {
				grokStateDir = filepath.Join(home, ".peers-bridge", "services", "grokbot")
			}
		}
		if err := config.SecureDir(grokStateDir); err != nil {
			fatalf("grokbot state dir: %v", err)
		}
		hostClient := hc.Clone()
		hostClient.Name = grokName
		hostClient.StateDir = grokStateDir
		hostClient.Kind = "openbot-host"
		hostClient.Role = "grokbot"
		hostClient.PID = 0
		grokDriver := connect.NewGrokBotCDPClient(endpoint, timeoutDur)
		grokDriver.Logger = func(msg string) { fmt.Fprintln(os.Stderr, msg) }
		grokHost := connect.NewDynamicGrokBotHost(hostClient, grokDriver, hostClient.Name)
		grokHost.Logger = func(msg string) { fmt.Fprintln(os.Stderr, msg) }
		grokHost.Activity = activity
		grokHost.Async = asyncCfg
		grokHost.UpdateRequest = hooks.UpdateRequest
		grokHost.UpdateRequestWithClient = hooks.UpdateRequestWithClient
		if err := grokHost.Run(ctx, pollDur, hbDur); err != nil {
			fatalf("connect grokbot: %v", err)
		}
		return 0
	}
	if *mode == "acp" {
		if acpFlagErr != nil {
			fmt.Fprintf(stderr, "connect acp: %v\n", acpFlagErr)
			return 1
		}
		if strings.TrimSpace(acpFlags.cmd) == "" {
			fmt.Fprintln(stderr, "connect acp: --acp-cmd (or PEERS_ACP_CMD) is required")
			return 1
		}
		if *cwd == "" {
			*cwd, _ = os.Getwd()
		}
		ag := &connect.ACPAgent{
			Hub:         hc,
			Command:     strings.TrimSpace(acpFlags.cmd),
			Args:        strings.Fields(acpFlags.args),
			Cwd:         *cwd,
			Alias:       cfg.Name,
			AutoApprove: *autoApprove,
			Timeout:     acpFlags.timeout,
			State:       connect.NewStateStore(cfg.StateDir),
			Activity:    activity,
			Logger:      func(msg string) { fmt.Fprintln(stderr, msg) },
		}
		defer ag.Close()
		wrapped := wrapConnectHandler(hc, ag, activity, asyncCfg, true)
		d := connect.NewDaemon(hc, wrapped)
		wireDaemon(ctx, hc, d)
		d.PollInterval = pollDur
		d.HeartbeatInterval = hbDur
		if *once {
			if err := d.PollOncePublic(ctx); err != nil {
				fmt.Fprintf(stderr, "connect acp once: %v\n", err)
				return 1
			}
			if mw, ok := wrapped.(*connect.CoreMiddleware); ok {
				mw.Wait()
			}
			return 0
		}
		if err := d.Run(ctx); err != nil {
			fmt.Fprintf(stderr, "connect acp: %v\n", err)
			return 1
		}
		return 0
	}
	if *cwd == "" {
		*cwd, _ = os.Getwd()
	}
	ag := &connect.CLIAgent{Hub: hc, CLI: *cli, CustomCmd: cliSelection.CustomCmd, Alias: cfg.Name, Cwd: *cwd, Model: *model, Persona: *persona, AutoApprove: *autoApprove, Timeout: time.Duration(*timeout) * time.Second, State: connect.NewStateStore(cfg.StateDir), Activity: activity}
	if hc != nil {
		if verr := connect.VerifyCLIBackend(*cli, cliSelection.CustomCmd); verr != nil {
			hc.SetBackendHealth("degraded", verr.Error())
			fmt.Fprintf(stderr, "connect headless: %v\n", verr)
		} else {
			hc.SetBackendHealth("ok", "")
		}
	}
	wrapped := wrapConnectHandler(hc, ag, activity, asyncCfg, true)
	d := connect.NewDaemon(hc, wrapped)
	ag.Daemon = d
	wireDaemon(ctx, hc, d)
	d.PollInterval = pollDur
	d.HeartbeatInterval = hbDur
	if *once {
		if err := d.PollOncePublic(ctx); err != nil {
			fatalf("connect once: %v", err)
		}
		if mw, ok := wrapped.(*connect.CoreMiddleware); ok {
			mw.Wait()
		}
		return 0
	}
	if err := d.Run(ctx); err != nil {
		fatalf("connect cli: %v", err)
	}
	return 0
}

func execCommand(bin string, args ...string) *exec.Cmd { return exec.Command(bin, args...) }

func sortedKeys(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
