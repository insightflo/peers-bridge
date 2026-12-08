package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"sort"
	"strings"
	"syscall"
	"time"

	"github.com/insightflo/peers-bridge/internal/cdp"
	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/connect"
	"github.com/insightflo/peers-bridge/internal/hub"
	"github.com/insightflo/peers-bridge/internal/proc"
	"github.com/insightflo/peers-bridge/internal/setup"
	"github.com/insightflo/peers-bridge/internal/updater"
	"github.com/insightflo/peers-bridge/internal/version"
)

var boolFlags = map[string]bool{
	"version": true, "help": true, "h": true, "json": true, "peek": true, "no-download": true, "no-coalesce": true,
	"self-update": true, "setup-mcp": true, "auto-approve": true, "serve": true, "openclaw": true, "once": true,
	"force": true, "sync-skill": true, "openbot": true, "herdr": true, "grokbot": true, "service": true, "setup-mcp-only": true, "check": true, "dangerously-skip-permissions": true, "yolo": true,
}

func normalizeArgs(args []string) []string {
	flags, pos := []string{}, []string{}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			pos = append(pos, args[i+1:]...)
			break
		}
		if strings.HasPrefix(a, "-") && a != "-" {
			flags = append(flags, a)
			if !strings.Contains(a, "=") {
				name := strings.TrimLeft(strings.SplitN(a, "=", 2)[0], "-")
				if !boolFlags[name] && i+1 < len(args) && !strings.HasPrefix(args[i+1], "-") {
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

func extractGlobalArgs(args []string) ([]string, []string) {
	globals := map[string]bool{"env-file": true, "broker-url": true, "broker-auth": true, "name": true, "summary": true, "state-dir": true, "version": true, "help": true, "h": true}
	var gv, rest []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			rest = append(rest, args[i:]...)
			break
		}
		if strings.HasPrefix(a, "--") {
			nameval := strings.TrimPrefix(a, "--")
			name := strings.SplitN(nameval, "=", 2)[0]
			if globals[name] {
				gv = append(gv, a)
				if !strings.Contains(a, "=") && name != "version" && name != "help" && name != "h" && i+1 < len(args) {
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

func main() {
	proc.CleanupOldExecutable()
	globalArgs, rest := extractGlobalArgs(os.Args[1:])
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
	_ = fs.Bool("h", false, "help")
	if err := fs.Parse(globalArgs); err != nil {
		fatalf("%v", err)
	}
	if *ver {
		fmt.Printf("peers %s\n", version.Version)
		return
	}
	if *help || len(rest) == 0 {
		usage()
		return
	}
	if rest[0] == "version" {
		fmt.Printf("peers %s\n", version.Version)
		return
	}
	cfg, err := config.Resolve(config.Options{EnvFile: *envFile, BrokerURL: *brokerURL, BrokerAuth: *brokerAuth, Name: *name, Summary: *summary, StateDir: *stateDir})
	if err != nil {
		fatalf("config: %v", err)
	}
	if err := config.SecureDir(cfg.StateDir); err != nil {
		fatalf("state dir: %v", err)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	hc := hub.New(cfg)
	code := run(ctx, hc, cfg, rest)
	os.Exit(code)
}

func usage() {
	fmt.Println(`peers — unified peers-bridge client
usage: peers [global flags] <command> [args] [flags]
commands: version connect register heartbeat peers inbox|poll send notify reply interrupt activity listen task approval doctor setup-mcp self-update`)
}

func run(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	cmd := args[0]
	tail := args[1:]
	switch cmd {
	case "connect":
		return cmdConnect(ctx, hc, cfg, tail)
	case "register":
		id, err := hc.Register(ctx)
		if err != nil {
			fatalf("register: %v", err)
		}
		printJSON(map[string]any{"ok": true, "id": id})
		return 0
	case "heartbeat":
		out, err := hc.Heartbeat(ctx, "", "", "")
		if err != nil {
			fatalf("heartbeat: %v", err)
		}
		printJSON(out)
		return 0
	case "peers":
		out, err := hc.ListPeers(ctx)
		if err != nil {
			fatalf("peers: %v", err)
		}
		printJSON(out)
		return 0
	case "inbox", "poll":
		return cmdInbox(ctx, hc, tail)
	case "send":
		return cmdSend(ctx, hc, tail, false)
	case "notify":
		return cmdSend(ctx, hc, tail, true)
	case "reply":
		return cmdReply(ctx, hc, tail)
	case "interrupt":
		return cmdInterrupt(ctx, hc, tail)
	case "activity":
		return cmdActivity(ctx, hc, tail)
	case "listen":
		return cmdListen(ctx, hc, cfg, tail)
	case "task":
		return cmdTask(ctx, hc, tail)
	case "approval", "approval-request":
		return cmdApproval(ctx, hc, cmd, tail)
	case "doctor":
		return cmdDoctor(ctx, cfg, tail)
	case "setup-mcp":
		return cmdSetupMCP(ctx, hc, cfg, tail)
	case "self-update":
		return cmdSelfUpdate(ctx, hc, tail)
	}
	fatalf("unknown command %q", cmd)
	return 2
}

func parseFlags(name string, args []string, defs func(*flag.FlagSet)) (*flag.FlagSet, []string) {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	defs(fs)
	if err := fs.Parse(normalizeArgs(args)); err != nil {
		fatalf("%v", err)
	}
	return fs, fs.Args()
}

func cmdInbox(ctx context.Context, hc *hub.Client, args []string) int {
	var peek, nodl, nocoal, js *bool
	_, pos := parseFlags("inbox", args, func(f *flag.FlagSet) {
		peek = f.Bool("peek", false, "peek")
		nodl = f.Bool("no-download", false, "no download")
		nocoal = f.Bool("no-coalesce", false, "no coalesce")
		js = f.Bool("json", false, "json")
	})
	_ = pos
	res, err := hc.PollInbox(ctx, *peek, *nodl, !*nocoal)
	if err != nil {
		fatalf("inbox: %v", err)
	}
	if *js {
		printJSON(res)
		return 0
	}
	if len(res.Messages) == 0 {
		fmt.Println("NO_MESSAGES")
		return 0
	}
	for _, m := range res.Messages {
		if hub.IsInterruptText(m.Text) {
			fmt.Printf("INTERRUPT from=%s room=%s\n", m.FromID, m.RoomID)
			continue
		}
		fmt.Printf("[id=%d] from=%s room=%s\n%s\n", m.ID, m.FromID, m.RoomID, m.Text)
		if len(m.LocalFiles) > 0 {
			fmt.Printf("files: %s\n", strings.Join(m.LocalFiles, ", "))
		}
	}
	return 0
}

func cmdSend(ctx context.Context, hc *hub.Client, args []string, notify bool) int {
	var room, files *string
	var roomLong *string
	_, pos := parseFlags("send", args, func(f *flag.FlagSet) {
		room = f.String("room", "", "room")
		roomLong = f.String("room-id", "", "room")
		files = f.String("file", "", "attachments")
	})
	need := 2
	if notify {
		need = 1
	}
	if len(pos) < need {
		fatalf("send usage error")
	}
	text := stdinOr(pos[need-1])
	to := ""
	if notify {
		text = stdinOr(pos[0])
	} else {
		to = pos[0]
	}
	var out map[string]any
	var err error
	if notify {
		out, err = hc.NotifyHuman(ctx, to, text, firstv(*room, *roomLong), splitCSV(*files))
	} else {
		out, err = hc.SendMessage(ctx, to, text, firstv(*room, *roomLong), 0, false, splitCSV(*files))
	}
	if err != nil {
		fatalf("send: %v", err)
	}
	printJSON(out)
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

func cmdReply(ctx context.Context, hc *hub.Client, args []string) int {
	var files *string
	_, pos := parseFlags("reply", args, func(f *flag.FlagSet) { files = f.String("file", "", "attachments") })
	if len(pos) < 2 {
		fatalf("usage: peers reply <id> <text>")
	}
	var id int64
	if _, err := fmt.Sscan(pos[0], &id); err != nil {
		fatalf("invalid message id")
	}
	out, err := hc.ReplyTo(ctx, id, stdinOr(pos[1]), splitCSV(*files))
	if err != nil {
		fatalf("reply: %v", err)
	}
	printJSON(out)
	return 0
}

func cmdInterrupt(ctx context.Context, hc *hub.Client, args []string) int {
	var room, reason *string
	_, pos := parseFlags("interrupt", args, func(f *flag.FlagSet) { room = f.String("room", "", "room"); reason = f.String("reason", "", "reason") })
	if len(pos) < 1 {
		fatalf("usage: peers interrupt <target>")
	}
	out, err := hc.InterruptPeer(ctx, pos[0], *room, *reason)
	if err != nil {
		fatalf("interrupt: %v", err)
	}
	printJSON(out)
	return 0
}

func cmdActivity(ctx context.Context, hc *hub.Client, args []string) int {
	var state, detail *string
	_, pos := parseFlags("activity", args, func(f *flag.FlagSet) {
		state = f.String("state", "", "state")
		detail = f.String("detail", "", "detail")
	})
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
		fatalf("activity: %v", err)
	}
	printJSON(out)
	return 0
}

func cmdTask(ctx context.Context, hc *hub.Client, args []string) int {
	if len(args) == 0 {
		fatalf("usage: peers task list|create|update")
	}
	sub := args[0]
	switch sub {
	case "list":
		var status, assignee *string
		var limit *int
		_, pos := parseFlags("task list", args[1:], func(f *flag.FlagSet) {
			status = f.String("status", "", "status")
			assignee = f.String("assignee", "", "assignee")
			limit = f.Int("limit", 100, "limit")
		})
		_ = pos
		out, err := hc.ListTasks(ctx, *status, *assignee, *limit)
		if err != nil {
			fatalf("task list: %v", err)
		}
		printJSON(out)
		return 0
	case "create":
		var desc, assignees, status, priority, room, latest *string
		_, pos := parseFlags("task create", args[1:], func(f *flag.FlagSet) {
			desc = f.String("description", "", "description")
			assignees = f.String("assignees", "", "assignees")
			status = f.String("status", "in_progress", "status")
			priority = f.String("priority", "normal", "priority")
			room = f.String("room", "", "room")
			latest = f.String("latest-update", "", "latest")
		})
		if len(pos) < 1 {
			fatalf("usage: peers task create <title>")
		}
		out, err := hc.CreateTask(ctx, pos[0], *desc, splitCSV(*assignees), *status, *priority, *room, *latest)
		if err != nil {
			fatalf("task create: %v", err)
		}
		printJSON(out)
		return 0
	case "update":
		var status, priority, latest, title, desc *string
		_, pos := parseFlags("task update", args[1:], func(f *flag.FlagSet) {
			status = f.String("status", "", "status")
			priority = f.String("priority", "", "priority")
			latest = f.String("latest-update", "", "latest")
			title = f.String("title", "", "title")
			desc = f.String("description", "", "description")
		})
		if len(pos) < 1 {
			fatalf("usage: peers task update <id>")
		}
		var id int64
		if _, err := fmt.Sscan(pos[0], &id); err != nil {
			fatalf("invalid task id")
		}
		out, err := hc.UpdateTask(ctx, id, map[string]string{"status": *status, "priority": *priority, "latest_update": *latest, "title": *title, "description": *desc})
		if err != nil {
			fatalf("task update: %v", err)
		}
		printJSON(out)
		return 0
	}
	fatalf("usage: peers task list|create|update")
	return 2
}

func cmdApproval(ctx context.Context, hc *hub.Client, cmd string, args []string) int {
	if cmd == "approval" {
		if len(args) == 0 || args[0] != "request" {
			fatalf("usage: peers approval request <title>")
		}
		args = args[1:]
	}
	var summary, room, requester, titleFlag, fromFlag *string
	_, pos := parseFlags("approval request", args, func(f *flag.FlagSet) {
		summary = f.String("summary", "", "summary")
		room = f.String("room", "", "room")
		requester = f.String("requester", "", "requester")
		titleFlag = f.String("title", "", "title")
		fromFlag = f.String("from", "", "requester")
	})
	title := *titleFlag
	if title == "" {
		if len(pos) < 1 {
			fatalf("usage: peers approval request <title>")
		}
		title = pos[0]
	}
	if *fromFlag != "" {
		*requester = *fromFlag
	}
	out, err := hc.RequestApproval(ctx, title, *summary, *room, *requester)
	if err != nil {
		fatalf("approval: %v", err)
	}
	printJSON(out)
	return 0
}

func cmdDoctor(ctx context.Context, cfg config.Config, args []string) int {
	var js *bool
	var cdpEndpoint *string
	_, pos := parseFlags("doctor", args, func(f *flag.FlagSet) {
		js = f.Bool("json", false, "json")
		cdpEndpoint = f.String("cdp", "", "cdp endpoint")
	})
	_ = pos
	out, ok := setup.Doctor(ctx, cfg.BrokerURL, cfg.BrokerAuth, *cdpEndpoint, *js)
	fmt.Println(out)
	if !ok {
		return 1
	}
	return 0
}

func cmdSetupMCP(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	var target *string
	_, pos := parseFlags("setup-mcp", args, func(f *flag.FlagSet) { target = f.String("target", "auto", "target") })
	_ = pos
	if *target == "" {
		*target = "auto"
	}
	id, _ := hc.EnsureOnline(ctx)
	out, err := setup.SetupMCP(ctx, *target, cfg.BrokerURL, cfg.BrokerAuth, id, cfg.Name)
	if err != nil {
		fatalf("setup-mcp: %v", err)
	}
	printJSON(out)
	return 0
}

func cmdSelfUpdate(ctx context.Context, hc *hub.Client, args []string) int {
	var force, check *bool
	_, pos := parseFlags("self-update", args, func(f *flag.FlagSet) {
		force = f.Bool("force", false, "force")
		check = f.Bool("check", false, "check only")
	})
	_ = pos
	if *check {
		res, err := updater.CheckUpdate(ctx, hc)
		if err != nil {
			fatalf("self-update check: %v", err)
		}
		printJSON(res)
		return 0
	}
	res, err := updater.SelfUpdate(ctx, hc, *force)
	if err != nil {
		fatalf("self-update: %v", err)
	}
	printJSON(res)
	return 0
}

func cmdListen(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	var execCmd, room *string
	var interval *int
	_, pos := parseFlags("listen", args, func(f *flag.FlagSet) {
		execCmd = f.String("exec", "", "exec")
		room = f.String("room", "", "room")
		interval = f.Int("interval", 5, "interval")
	})
	_ = pos
	for {
		res, err := hc.PollInbox(ctx, false, false, true)
		if err == nil {
			for _, m := range res.Messages {
				if *room != "" && m.RoomID != *room {
					continue
				}
				fmt.Printf("[id=%d] from=%s room=%s\n%s\n", m.ID, m.FromID, m.RoomID, m.Text)
				if *execCmd != "" {
					runListenHook(*execCmd, m)
				}
			}
		}
		select {
		case <-ctx.Done():
			return 0
		case <-time.After(time.Duration(*interval) * time.Second):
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

func wireDaemon(ctx context.Context, hc *hub.Client, d *connect.Daemon) {
	d.UpdateRequest = func() {
		_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "updating", "self-update requested")
		res, err := updater.SelfUpdate(context.Background(), hc, false)
		if err != nil {
			_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "failed", err.Error())
			return
		}
		if res.Updated {
			_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "updated", "self-update complete")
			updater.Restart()
		} else {
			_, _ = hc.Heartbeat(context.Background(), hc.PeerID(), "updated", res.Detail)
		}
	}
}

func maybeSetupConnectMCP(ctx context.Context, hc *hub.Client, cfg config.Config, target string, doSetup, only bool) bool {
	if !doSetup && !only {
		return false
	}
	id, err := hc.EnsureOnline(ctx)
	if err != nil {
		fatalf("register before setup-mcp: %v", err)
	}
	out, err := setup.SetupMCP(ctx, target, cfg.BrokerURL, cfg.BrokerAuth, id, cfg.Name)
	if err != nil {
		fatalf("setup-mcp: %v", err)
	}
	printJSON(out)
	if only {
		os.Exit(0)
	}
	return true
}

func cmdConnect(ctx context.Context, hc *hub.Client, cfg config.Config, args []string) int {
	var cli, mode, agent, terminal, cdpEndpoint, endpoint, apiKey, model, systemPrompt, persona, cwd, configPath *string
	var autoApprove, once, openbotMode, herdrMode, grokbotMode, serviceMode, setupMCP, setupMCPOnly *bool
	var timeout, poll, hb *int
	_, pos := parseFlags("connect", args, func(f *flag.FlagSet) {
		cli = f.String("cli", "claude", "cli")
		mode = f.String("mode", "cli", "mode")
		agent = f.String("agent", "", "agent")
		terminal = f.String("terminal", "", "terminal")
		cdpEndpoint = f.String("cdp", "http://127.0.0.1:9222", "cdp")
		endpoint = f.String("endpoint", "", "service endpoint")
		apiKey = f.String("api-key", "", "api key")
		model = f.String("model", "", "model")
		systemPrompt = f.String("system-prompt", "", "system")
		persona = f.String("persona", "", "persona")
		cwd = f.String("cwd", "", "cwd")
		configPath = f.String("config", "", "host config")
		autoApprove = f.Bool("auto-approve", false, "auto approve")
		once = f.Bool("once", false, "once")
		openbotMode = f.Bool("openbot", false, "openbot mode")
		herdrMode = f.Bool("herdr", false, "herdr mode")
		grokbotMode = f.Bool("grokbot", false, "grokbot mode")
		serviceMode = f.Bool("service", false, "service mode")
		setupMCP = f.Bool("setup-mcp", false, "configure MCP")
		setupMCPOnly = f.Bool("setup-mcp-only", false, "configure MCP and exit")
		timeout = f.Int("cli-timeout", 900, "timeout seconds")
		poll = f.Int("poll-interval", 5, "poll seconds")
		hb = f.Int("heartbeat-interval", 30, "heartbeat seconds")
	})
	_ = pos
	if *openbotMode {
		*mode = "openbot"
	}
	if *herdrMode {
		*mode = "herdr"
	}
	if *grokbotMode {
		*mode = "grokbot"
	}
	if *serviceMode {
		*mode = "service"
	}
	_ = maybeSetupConnectMCP(ctx, hc, cfg, *cli, *setupMCP, *setupMCPOnly)
	if *configPath != "" {
		if err := connect.RunCLIHost(ctx, hc, *configPath, *cwd, *autoApprove, time.Duration(*timeout)*time.Second, time.Duration(*poll)*time.Second, time.Duration(*hb)*time.Second); err != nil {
			fatalf("connect multi: %v", err)
		}
		return 0
	}
	if *mode == "service" {
		svc := connect.NewOpenAIService(connect.ServiceBridgeConfig{Endpoint: *endpoint, APIKey: *apiKey, Model: *model, Name: cfg.Name})
		ag := &connect.ServiceAgent{Hub: hc, Service: svc, SystemPrompt: *systemPrompt}
		d := connect.NewDaemon(hc, ag)
		wireDaemon(ctx, hc, d)
		d.PollInterval = time.Duration(*poll) * time.Second
		d.HeartbeatInterval = time.Duration(*hb) * time.Second
		if err := d.Run(ctx); err != nil {
			fatalf("connect service: %v", err)
		}
		return 0
	}
	if *mode == "openbot" {
		ob := connect.NewOpenBotClient("", "", "", "")
		ag := &connect.OpenBotAgent{Hub: hc, Client: ob, AgentRef: *agent, Alias: cfg.Name}
		d := connect.NewDaemon(hc, ag)
		wireDaemon(ctx, hc, d)
		d.PollInterval = time.Duration(*poll) * time.Second
		d.HeartbeatInterval = time.Duration(*hb) * time.Second
		if err := d.Run(ctx); err != nil {
			fatalf("connect openbot: %v", err)
		}
		return 0
	}
	if *mode == "herdr" {
		ag := &connect.HerdrAgent{Hub: hc, Runner: connect.NewHcRunner(""), Terminal: *terminal, Alias: cfg.Name}
		d := connect.NewDaemon(hc, ag)
		wireDaemon(ctx, hc, d)
		d.PollInterval = time.Duration(*poll) * time.Second
		d.HeartbeatInterval = time.Duration(*hb) * time.Second
		if err := d.Run(ctx); err != nil {
			fatalf("connect herdr: %v", err)
		}
		return 0
	}
	if *mode == "grokbot" {
		cc, err := cdp.Connect(ctx, *cdpEndpoint)
		if err != nil {
			fatalf("CDP connect: %v", err)
		}
		ag := connect.NewGrokBotAgent(hc, cc, cfg.Name)
		d := connect.NewDaemon(hc, ag)
		wireDaemon(ctx, hc, d)
		d.PollInterval = time.Duration(*poll) * time.Second
		d.HeartbeatInterval = time.Duration(*hb) * time.Second
		if err := d.Run(ctx); err != nil {
			fatalf("connect grokbot: %v", err)
		}
		return 0
	}
	if *cwd == "" {
		*cwd, _ = os.Getwd()
	}
	ag := &connect.CLIAgent{Hub: hc, CLI: *cli, Alias: cfg.Name, Cwd: *cwd, Model: *model, Persona: *persona, AutoApprove: *autoApprove, Timeout: time.Duration(*timeout) * time.Second, State: connect.NewStateStore(cfg.StateDir)}
	d := connect.NewDaemon(hc, ag)
	ag.Daemon = d
	d.PollInterval = time.Duration(*poll) * time.Second
	d.HeartbeatInterval = time.Duration(*hb) * time.Second
	if *once {
		if err := d.PollOncePublic(ctx); err != nil {
			fatalf("connect once: %v", err)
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
