package config

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

const DefaultBrokerURL = "http://127.0.0.1:7899"

type Config struct {
	BrokerURL  string
	BrokerAuth string
	Name       string
	Summary    string
	StateDir   string
	EnvFile    string
}

func NormalizeAuth(value string) string {
	v := strings.TrimSpace(value)
	if v == "" {
		return ""
	}
	if strings.HasPrefix(strings.ToLower(v), "bearer ") {
		tok := strings.TrimSpace(v[7:])
		if tok == "" {
			return ""
		}
		return "Bearer " + tok
	}
	return "Bearer " + v
}

func ParseEnvText(text string) map[string]string {
	out := map[string]string{}
	s := bufio.NewScanner(strings.NewReader(text))
	for s.Scan() {
		line := strings.TrimSpace(s.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		line = strings.TrimPrefix(line, "export ")
		i := strings.IndexByte(line, '=')
		if i <= 0 {
			continue
		}
		k := strings.TrimSpace(line[:i])
		v := strings.TrimSpace(line[i+1:])
		if len(v) >= 2 && ((v[0] == '"' && v[len(v)-1] == '"') || (v[0] == '\'' && v[len(v)-1] == '\'')) {
			v = v[1 : len(v)-1]
		}
		if k != "" {
			out[k] = v
		}
	}
	return out
}

func LoadEnvFile(path string) (map[string]string, error) {
	if strings.TrimSpace(path) == "" {
		return map[string]string{}, nil
	}
	b, err := os.ReadFile(expand(path))
	if err != nil {
		if os.IsNotExist(err) {
			return map[string]string{}, nil
		}
		return nil, err
	}
	return ParseEnvText(string(b)), nil
}

func homeDir(home string) string {
	if home != "" {
		return home
	}
	h, _ := os.UserHomeDir()
	return h
}

func DiscoverEnvFile(explicit string, environ map[string]string, home string) string {
	if strings.TrimSpace(explicit) != "" {
		return expand(explicit)
	}
	for _, key := range []string{"PEERS_ENV_FILE", "PEERS_BRIDGE_ENV_FILE"} {
		if v := strings.TrimSpace(environ[key]); v != "" {
			return expand(v)
		}
	}
	h := homeDir(home)
	for _, p := range []string{
		filepath.Join(h, ".peers-bridge", "hub.env"),
		filepath.Join(h, ".config", "peers-bridge", "hub.env"),
		filepath.Join(h, ".peers-bridge", "client.env"),
		".env",
	} {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p
		}
	}
	return ""
}

func ExpandPath(p string) string {
	if strings.HasPrefix(p, "~/") || p == "~" {
		h, _ := os.UserHomeDir()
		if p == "~" {
			return h
		}
		return filepath.Join(h, p[2:])
	}
	return os.ExpandEnv(p)
}

func expand(p string) string { return ExpandPath(p) }

func ParseBoolEnv(name string, defaultValue bool) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(name))) {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	default:
		return defaultValue
	}
}

type Options struct {
	EnvFile, BrokerURL, BrokerAuth, Name, Summary, StateDir string
}

func Resolve(opts Options) (Config, error) {
	env := map[string]string{}
	for _, e := range os.Environ() {
		if i := strings.IndexByte(e, '='); i >= 0 {
			env[e[:i]] = e[i+1:]
		}
	}
	envPath := DiscoverEnvFile(opts.EnvFile, env, "")
	vals, err := LoadEnvFile(envPath)
	if err != nil {
		return Config{}, err
	}
	for k, v := range vals {
		if k == "" || v == "" {
			continue
		}
		if _, exists := os.LookupEnv(k); !exists {
			_ = os.Setenv(k, v)
		}
	}
	get := func(flag, key string) string {
		if strings.TrimSpace(flag) != "" {
			return strings.TrimSpace(flag)
		}
		if v := strings.TrimSpace(env[key]); v != "" {
			return v
		}
		return strings.TrimSpace(vals[key])
	}
	auth := get(opts.BrokerAuth, "CLAUDE_PEERS_BROKER_AUTH")
	if auth == "" {
		auth = get("", "CLAUDE_PEERS_HUB_TOKEN")
	}
	stateDir := strings.TrimSpace(opts.StateDir)
	if stateDir == "" {
		stateDir = strings.TrimSpace(env["PEERS_STATE_DIR"])
	}
	if stateDir == "" {
		stateDir = strings.TrimSpace(env["CLAUDE_PEERS_STATE_DIR"])
	}
	if stateDir == "" {
		stateDir = strings.TrimSpace(vals["PEERS_STATE_DIR"])
	}
	if stateDir == "" {
		stateDir = strings.TrimSpace(vals["CLAUDE_PEERS_STATE_DIR"])
	}
	name := get(opts.Name, "CLAUDE_PEERS_NAME")
	home := homeDir("")
	explicitName := strings.TrimSpace(opts.Name)
	if stateDir == "" {
		if herdrDir, herdrAlias := resolveHerdrTerminalState(env, home); herdrDir != "" {
			if explicitName == "" || herdrAlias == "" || strings.EqualFold(explicitName, herdrAlias) {
				stateDir = herdrDir
				if explicitName == "" && strings.TrimSpace(env["CLAUDE_PEERS_NAME"]) == "" && herdrAlias != "" {
					name = herdrAlias
				}
			}
		}
	}
	if stateDir == "" && explicitName == "" {
		agentID := strings.TrimSpace(env["OPENBOT_AGENT_ID"])
		if agentID == "" {
			agentID = strings.TrimSpace(env["PEERS_BRIDGE_AGENT_ID"])
		}
		if agentID != "" {
			stateDir = filepath.Join(home, ".peers-bridge", "agents", slugify(agentID))
		}
	}
	if stateDir == "" && name != "" {
		stateDir = filepath.Join(home, ".peers-bridge", "client", slugify(name))
	}
	if stateDir == "" {
		stateDir = filepath.Join(home, ".peers-bridge", "client")
	}
	cfg := Config{
		BrokerURL:  strings.TrimRight(get(opts.BrokerURL, "CLAUDE_PEERS_BROKER_URL"), "/"),
		BrokerAuth: NormalizeAuth(auth),
		Name:       name,
		Summary:    strings.TrimSpace(opts.Summary),
		StateDir:   expand(stateDir),
		EnvFile:    envPath,
	}
	if cfg.BrokerURL == "" {
		cfg.BrokerURL = DefaultBrokerURL
	}
	return cfg, nil
}

func isSafeTerminalID(id string) bool {
	if id == "" || id == "." || id == ".." {
		return false
	}
	for _, r := range id {
		ok := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-'
		if !ok {
			return false
		}
	}
	return true
}

func resolveHerdrTerminalState(env map[string]string, home string) (string, string) {
	if strings.TrimSpace(home) == "" {
		return "", ""
	}
	for _, key := range []string{"HC_TERMINAL_ID", "HERDR_TERMINAL_ID"} {
		tid := strings.TrimSpace(env[key])
		if !isSafeTerminalID(tid) {
			continue
		}
		dir := filepath.Join(home, ".peers-bridge", "herdr-state", "children", tid)
		statePath := filepath.Join(dir, "state.json")
		st, err := os.Stat(statePath)
		if err != nil || st.IsDir() {
			continue
		}
		alias := ""
		if b, err := os.ReadFile(statePath); err == nil {
			var parsed struct {
				Alias string `json:"alias"`
			}
			if json.Unmarshal(b, &parsed) == nil {
				alias = strings.TrimSpace(parsed.Alias)
			}
		}
		return dir, alias
	}
	return "", ""
}

func slugify(s string) string {
	normalized := strings.ToLower(strings.TrimSpace(s))
	hasNonASCII := false
	for _, r := range normalized {
		if r > 127 {
			hasNonASCII = true
			break
		}
	}
	var b strings.Builder
	lastDash := false
	for _, r := range normalized {
		ok := (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-'
		if ok {
			b.WriteRune(r)
			lastDash = false
		} else if !lastDash {
			b.WriteByte('-')
			lastDash = true
		}
	}
	out := strings.Trim(b.String(), "-")
	if out == "" {
		out = "agent"
	}
	if hasNonASCII {
		sum := sha256.Sum256([]byte(normalized))
		out += "-" + hex.EncodeToString(sum[:4])
	}
	return out
}

func SecureDir(path string) error {
	if err := os.MkdirAll(path, 0700); err != nil {
		return err
	}
	return os.Chmod(path, 0700)
}

func WriteJSONAtomic(path string, value any, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := SecureDir(dir); err != nil {
		return err
	}
	b, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, filepath.Base(path)+".tmp.*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	defer func() { _ = os.Remove(tmpPath) }()
	if err := tmp.Chmod(0600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(append(b, '\n')); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if perm != 0600 {
		if err := os.Chmod(tmpPath, perm); err != nil {
			return err
		}
	}
	return os.Rename(tmpPath, path)
}
