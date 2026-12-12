package connect

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/config"
	"github.com/insightflo/peers-bridge/internal/hub"
)

const (
	DefaultHermesAPIURL               = "http://127.0.0.1:8642"
	DefaultHermesTurnTimeout          = 10 * time.Minute
	DefaultHermesProfileRescanSeconds = 30 * time.Second
	DefaultHermesRoutinePollInterval  = 30 * time.Second
	maxHermesInputImageBytes          = 10 << 20
	maxHermesOutputMediaBytes         = 20 << 20
	maxHermesOutputMediaFiles         = 5
)

var hermesProfileNameRE = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$`)

type HermesProfile struct {
	Name        string `json:"name"`
	Dir         string `json:"dir"`
	Handle      string `json:"handle"`
	BotTitle    string `json:"bot_title,omitempty"`
	DisplayName string `json:"display_name"`
	Description string `json:"description,omitempty"`
	Model       string `json:"model,omitempty"`
	Provider    string `json:"provider,omitempty"`
	APIHost     string `json:"api_host,omitempty"`
	APIPort     int    `json:"api_port,omitempty"`
	APIKey      string `json:"-"`
	Exists      bool   `json:"exists"`
}

func validHermesProfileName(name string) bool {
	return hermesProfileNameRE.MatchString(strings.TrimSpace(name))
}

func ResolveHermesHome(flagHome string) string {
	if trimmed := strings.TrimSpace(flagHome); trimmed != "" {
		return config.ExpandPath(trimmed)
	}
	if envHome := strings.TrimSpace(os.Getenv("HERMES_HOME")); envHome != "" {
		return config.ExpandPath(envHome)
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".hermes")
	}
	return config.ExpandPath("~/.hermes")
}

func ResolveHermesAPIKey(flagKey string) string {
	if trimmed := strings.TrimSpace(flagKey); trimmed != "" {
		return trimmed
	}
	return strings.TrimSpace(os.Getenv("HERMES_API_KEY"))
}

func normalizeHermesAPIBase(host string, port int) string {
	host = strings.TrimSpace(host)
	if port <= 0 {
		port = 8642
	}
	if host == "" {
		host = "127.0.0.1"
	}
	if strings.HasPrefix(host, "http://") || strings.HasPrefix(host, "https://") {
		u, err := url.Parse(host)
		if err == nil && u.Host != "" {
			if u.Port() == "" && port > 0 && port != 8642 {
				u.Host = u.Host + ":" + strconv.Itoa(port)
			}
			return strings.TrimRight(u.String(), "/")
		}
	}
	if strings.Contains(host, ":") {
		return "http://" + host
	}
	return fmt.Sprintf("http://%s:%d", host, port)
}

// ResolveHermesAPIURL applies the documented precedence: explicit flag,
// HERMES_API_URL, the root Hermes .env/config API server values, then the
// local default.
func ResolveHermesAPIURL(hermesHome, flagURL string) string {
	if trimmed := strings.TrimSpace(flagURL); trimmed != "" {
		return strings.TrimRight(trimmed, "/")
	}
	if envURL := strings.TrimSpace(os.Getenv("HERMES_API_URL")); envURL != "" {
		return strings.TrimRight(envURL, "/")
	}
	home := ResolveHermesHome(hermesHome)
	env := parseHermesEnvFile(filepath.Join(home, ".env"))
	cfg := parseHermesYAMLFile(filepath.Join(home, "config.yaml"))
	host := firstNonEmptyString(env["API_SERVER_HOST"], cfg["platforms.api_server.host"])
	port := parseHermesPositiveInt(firstNonEmptyString(env["API_SERVER_PORT"], cfg["platforms.api_server.port"]), 8642)
	return normalizeHermesAPIBase(host, port)
}

func parseHermesPositiveInt(raw string, fallback int) int {
	v, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || v <= 0 {
		return fallback
	}
	return v
}

func stripEnvInlineComment(value string) string {
	var quote rune
	for i, r := range value {
		if quote != 0 {
			if r == quote {
				quote = 0
			}
			continue
		}
		if r == '\'' || r == '"' {
			quote = r
			continue
		}
		if r == '#' && (i == 0 || value[i-1] == ' ' || value[i-1] == '\t') {
			return strings.TrimSpace(value[:i])
		}
	}
	return strings.TrimSpace(value)
}

func unquoteHermesValue(value string) string {
	value = stripEnvInlineComment(strings.TrimSpace(value))
	if len(value) >= 2 && value[0] == '\'' && value[len(value)-1] == '\'' {
		return strings.ReplaceAll(value[1:len(value)-1], `''`, `'`)
	}
	if len(value) >= 2 && value[0] == '"' && value[len(value)-1] == '"' {
		if unquoted, err := strconv.Unquote(value); err == nil {
			return unquoted
		}
		return value[1 : len(value)-1]
	}
	return value
}

func parseHermesEnvFile(path string) map[string]string {
	out := map[string]string{}
	b, err := os.ReadFile(path)
	if err != nil {
		return out
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		line = strings.TrimSpace(strings.TrimPrefix(line, "export "))
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		key = strings.TrimSpace(key)
		if key == "" {
			continue
		}
		out[key] = unquoteHermesValue(value)
	}
	return out
}

type hermesYAMLFrame struct {
	indent int
	key    string
}

func splitHermesYAMLKeyValue(content string) (string, string, bool) {
	var quote rune
	for i, r := range content {
		if quote != 0 {
			if r == quote {
				quote = 0
			}
			continue
		}
		if r == '\'' || r == '"' {
			quote = r
			continue
		}
		if r == ':' {
			return strings.TrimSpace(content[:i]), strings.TrimSpace(content[i+1:]), true
		}
	}
	return "", "", false
}

func unquoteHermesYAMLKey(key string) string {
	key = strings.TrimSpace(key)
	if len(key) >= 2 && ((key[0] == '\'' && key[len(key)-1] == '\'') || (key[0] == '"' && key[len(key)-1] == '"')) {
		return unquoteHermesValue(key)
	}
	return key
}

// parseHermesYAMLFile extracts simple nested scalar values without adding a
// YAML dependency. It intentionally supports the configuration subset Hermes
// uses for profile metadata and API server settings.
func parseHermesYAMLFile(path string) map[string]string {
	out := map[string]string{}
	b, err := os.ReadFile(path)
	if err != nil {
		return out
	}
	frames := []hermesYAMLFrame{}
	for _, rawLine := range strings.Split(string(b), "\n") {
		line := strings.TrimRight(rawLine, " \t\r")
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || trimmed == "---" || trimmed == "..." {
			continue
		}
		indent := 0
		for indent < len(line) && line[indent] == ' ' {
			indent++
		}
		content := strings.TrimSpace(line[indent:])
		if strings.HasPrefix(content, "- ") {
			continue
		}
		key, value, ok := splitHermesYAMLKeyValue(content)
		if !ok || key == "" {
			continue
		}
		key = unquoteHermesYAMLKey(key)
		for len(frames) > 0 && indent <= frames[len(frames)-1].indent {
			frames = frames[:len(frames)-1]
		}
		parts := make([]string, 0, len(frames)+1)
		for _, frame := range frames {
			parts = append(parts, frame.key)
		}
		parts = append(parts, key)
		pathKey := strings.Join(parts, ".")
		if value == "" {
			frames = append(frames, hermesYAMLFrame{indent: indent, key: key})
			continue
		}
		out[pathKey] = unquoteHermesValue(value)
	}
	return out
}

func parseHermesProfilesCSVValues(values []string) []string {
	out := []string{}
	seen := map[string]bool{}
	for _, value := range values {
		for _, item := range strings.Split(value, ",") {
			item = strings.TrimSpace(item)
			if item != "" && !seen[item] {
				seen[item] = true
				out = append(out, item)
			}
		}
	}
	return out
}

func scanHermesNamedProfiles(hermesHome string) []string {
	profilesDir := filepath.Join(hermesHome, "profiles")
	entries, err := os.ReadDir(profilesDir)
	if err != nil {
		return nil
	}
	out := []string{}
	for _, entry := range entries {
		if !entry.IsDir() || !validHermesProfileName(entry.Name()) || entry.Name() == "default" {
			continue
		}
		dir := filepath.Join(profilesDir, entry.Name())
		if hermesFileExists(filepath.Join(dir, ".deleted")) || hermesFileExists(filepath.Join(dir, ".deleting")) || hermesFileExists(filepath.Join(dir, "gateway.parked")) {
			continue
		}
		cfg := parseHermesYAMLFile(filepath.Join(dir, "config.yaml"))
		if strings.EqualFold(strings.TrimSpace(cfg["gateway.standalone"]), "true") {
			continue
		}
		out = append(out, entry.Name())
	}
	sort.Strings(out)
	return out
}

func hermesFileExists(path string) bool {
	st, err := os.Stat(path)
	return err == nil && !st.IsDir()
}

func firstYAMLValue(values map[string]string, keys ...string) string {
	for _, key := range keys {
		if value := strings.TrimSpace(values[key]); value != "" {
			return value
		}
	}
	return ""
}

func buildHermesProfile(hermesHome, name, fallbackKey string) HermesProfile {
	dir := hermesHome
	if name != "default" {
		dir = filepath.Join(hermesHome, "profiles", name)
	}
	profileYAML := parseHermesYAMLFile(filepath.Join(dir, "profile.yaml"))
	configYAML := parseHermesYAMLFile(filepath.Join(dir, "config.yaml"))
	env := parseHermesEnvFile(filepath.Join(dir, ".env"))

	handle := name
	if name == "default" {
		if st, err := os.Stat(filepath.Join(hermesHome, "profiles", "hermes")); err == nil && st.IsDir() {
			handle = "default"
		} else {
			handle = "hermes"
		}
	}
	botTitle := firstYAMLValue(profileYAML, "ui_meta.hermes-bots.title", "ui_meta.hermes_bots.title", "hermes-bots.title")
	configuredDisplayName := firstYAMLValue(profileYAML, "display_name", "ui_meta.hermes-bots.display_name", "ui_meta.hermes_bots.display_name")
	displayName := botTitle
	if displayName == "" {
		displayName = configuredDisplayName
	}
	if displayName == "" {
		if name == "default" {
			displayName = "Hermes"
		} else {
			displayName = "@" + handle
		}
	}
	apiKey := firstNonEmptyString(env["API_SERVER_KEY"], configYAML["platforms.api_server.key"], fallbackKey)
	exists := false
	if st, err := os.Stat(dir); err == nil && st.IsDir() {
		exists = true
	}
	return HermesProfile{
		Name:        name,
		Dir:         dir,
		Handle:      handle,
		BotTitle:    botTitle,
		DisplayName: displayName,
		Description: firstYAMLValue(profileYAML, "description", "ui_meta.hermes-bots.description", "ui_meta.hermes_bots.description"),
		Model:       firstYAMLValue(configYAML, "model.default", "model.name"),
		Provider:    firstYAMLValue(configYAML, "model.provider"),
		APIHost:     firstNonEmptyString(env["API_SERVER_HOST"], configYAML["platforms.api_server.host"]),
		APIPort:     parseHermesPositiveInt(firstNonEmptyString(env["API_SERVER_PORT"], configYAML["platforms.api_server.port"]), 0),
		APIKey:      apiKey,
		Exists:      exists,
	}
}

func sortHermesProfiles(profiles []HermesProfile) {
	sort.SliceStable(profiles, func(i, j int) bool {
		if profiles[i].Name == "default" {
			return profiles[j].Name != "default"
		}
		if profiles[j].Name == "default" {
			return false
		}
		return profiles[i].Name < profiles[j].Name
	})
}

// DiscoverHermesProfiles discovers the default and named Hermes bot profiles.
// Empty inputs resolve through HERMES_HOME/HERMES_API_URL/HERMES_API_KEY and
// HERMES_PROFILES. Explicit profile names are honored even when their local
// profile directories do not exist, which supports remote Hermes API servers.
func DiscoverHermesProfiles(hermesHome, apiURL, apiKey string, explicitProfiles []string) ([]HermesProfile, error) {
	home := ResolveHermesHome(hermesHome)
	_ = ResolveHermesAPIURL(hermesHome, apiURL) // validate/resolution parity for callers that rely on discovery side effects
	fallbackKey := ResolveHermesAPIKey(apiKey)
	names := parseHermesProfilesCSVValues(explicitProfiles)
	if len(names) == 0 {
		names = parseHermesProfilesCSVValues([]string{os.Getenv("HERMES_PROFILES")})
	}
	if len(names) == 0 {
		names = append(names, "default")
		names = append(names, scanHermesNamedProfiles(home)...)
	}
	seen := map[string]bool{}
	validNames := []string{}
	for _, name := range names {
		name = strings.TrimSpace(name)
		if name == "" || seen[name] {
			continue
		}
		if !validHermesProfileName(name) {
			return nil, fmt.Errorf("invalid Hermes profile name %q", name)
		}
		seen[name] = true
		validNames = append(validNames, name)
	}
	if !seen["default"] {
		validNames = append([]string{"default"}, validNames...)
	}
	profiles := make([]HermesProfile, 0, len(validNames))
	for _, name := range validNames {
		profiles = append(profiles, buildHermesProfile(home, name, fallbackKey))
	}
	sortHermesProfiles(profiles)
	return profiles, nil
}

type HermesHealth struct {
	Status  string         `json:"status"`
	OK      bool           `json:"ok"`
	Version string         `json:"version"`
	Raw     map[string]any `json:"-"`
}

type HermesTurnRequest struct {
	Profile        string
	Input          string
	Text           string
	FilePaths      []string
	Attachments    []string
	MessageID      int64
	IdempotencyKey string
	SessionID      string
	RoomID         string
	Timeout        time.Duration
}

type HermesTurnResult struct {
	RunID      string
	Status     string
	Text       string
	Output     string
	MediaPaths []string
}

type HermesAPIError struct {
	StatusCode int
	Status     string
	Method     string
	Path       string
	Body       string
}

func (e *HermesAPIError) Error() string {
	return fmt.Sprintf("hermes API %s %s: HTTP %d %s: %s", e.Method, e.Path, e.StatusCode, e.Status, e.Body)
}

func IsHermesHTTPStatus(err error, code int) bool {
	var apiErr *HermesAPIError
	return errors.As(err, &apiErr) && apiErr.StatusCode == code
}

type HermesClient struct {
	APIURL     string
	APIKey     string
	StateDir   string
	HTTP       *http.Client
	StreamHTTP *http.Client

	mu                sync.RWMutex
	profiles          map[string]HermesProfile
	sessions          map[string]string
	sessionsLoadedDir string
	activeRuns        map[string]string
	sessionKeyLocks   sync.Map
	sessionStoreMu    sync.Mutex
	activeRunMu       sync.Mutex
}

func NewHermesClient(apiURL, apiKey string, profiles ...HermesProfile) *HermesClient {
	apiURL = strings.TrimSpace(apiURL)
	if apiURL == "" {
		apiURL = DefaultHermesAPIURL
	}
	c := &HermesClient{
		APIURL:     strings.TrimRight(apiURL, "/"),
		APIKey:     strings.TrimSpace(apiKey),
		HTTP:       &http.Client{},
		StreamHTTP: &http.Client{},
		profiles:   map[string]HermesProfile{},
		sessions:   map[string]string{},
		activeRuns: map[string]string{},
	}
	c.SetProfiles(profiles)
	return c
}

func (c *HermesClient) SetProfiles(profiles []HermesProfile) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.profiles = map[string]HermesProfile{}
	for _, profile := range profiles {
		name := strings.TrimSpace(profile.Name)
		if name != "" {
			c.profiles[name] = profile
		}
	}
}

func (c *HermesClient) Profiles() []HermesProfile {
	c.mu.RLock()
	defer c.mu.RUnlock()
	out := make([]HermesProfile, 0, len(c.profiles))
	for _, profile := range c.profiles {
		out = append(out, profile)
	}
	sortHermesProfiles(out)
	return out
}

func (c *HermesClient) SetStateDir(dir string) {
	dir = strings.TrimSpace(dir)
	c.mu.Lock()
	if c.StateDir != dir {
		c.StateDir = dir
		c.sessionsLoadedDir = ""
	}
	c.mu.Unlock()
}

func (c *HermesClient) ensureStateDir(dir string) {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return
	}
	c.mu.Lock()
	if strings.TrimSpace(c.StateDir) == "" {
		c.StateDir = dir
		c.sessionsLoadedDir = ""
	}
	c.mu.Unlock()
}

func canonicalHermesProfileName(profile string) string {
	profile = strings.TrimSpace(profile)
	if profile == "" {
		return "default"
	}
	return profile
}

func (c *HermesClient) profileBaseURL(profile string) string {
	profile = canonicalHermesProfileName(profile)
	base := strings.TrimRight(c.APIURL, "/")
	if profile == "default" {
		return base
	}
	return base + "/p/" + url.PathEscape(profile)
}

func (c *HermesClient) ProfileBaseURL(profile string) string { return c.profileBaseURL(profile) }

func (c *HermesClient) profileKey(profile string) string {
	profile = canonicalHermesProfileName(profile)
	c.mu.RLock()
	profileCfg, ok := c.profiles[profile]
	c.mu.RUnlock()
	if ok && strings.TrimSpace(profileCfg.APIKey) != "" {
		return strings.TrimSpace(profileCfg.APIKey)
	}
	return strings.TrimSpace(c.APIKey)
}

func (c *HermesClient) httpClient() *http.Client {
	if c.HTTP != nil {
		return c.HTTP
	}
	return http.DefaultClient
}

func (c *HermesClient) streamHTTPClient() *http.Client {
	if c.StreamHTTP != nil {
		return c.StreamHTTP
	}
	return &http.Client{}
}

func (c *HermesClient) sanitizeSecret(text string) string {
	if text == "" {
		return ""
	}
	keys := []string{c.APIKey}
	c.mu.RLock()
	for _, profile := range c.profiles {
		keys = append(keys, profile.APIKey)
	}
	c.mu.RUnlock()
	for _, key := range keys {
		if key != "" {
			text = strings.ReplaceAll(text, key, "[redacted]")
		}
	}
	return text
}

func (c *HermesClient) do(ctx context.Context, profile, method, path string, body any, extraHeaders map[string]string) ([]byte, error) {
	var rdr io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		rdr = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.profileBaseURL(profile)+path, rdr)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "peers-hermes-go")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if key := c.profileKey(profile); key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}
	resp, err := c.httpClient().Do(req)
	if err != nil {
		return nil, err
	}
	b, readErr := io.ReadAll(resp.Body)
	resp.Body.Close()
	if readErr != nil {
		return nil, readErr
	}
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		return b, nil
	}
	return nil, &HermesAPIError{
		StatusCode: resp.StatusCode,
		Status:     resp.Status,
		Method:     method,
		Path:       path,
		Body:       c.sanitizeSecret(strings.TrimSpace(string(b))),
	}
}

func decodeHermesJSON(b []byte, out any) error {
	if out == nil || len(bytes.TrimSpace(b)) == 0 {
		return nil
	}
	return json.Unmarshal(b, out)
}

func (c *HermesClient) json(ctx context.Context, profile, method, path string, body any, out any, extraHeaders map[string]string) error {
	b, err := c.do(ctx, profile, method, path, body, extraHeaders)
	if err != nil {
		return err
	}
	return decodeHermesJSON(b, out)
}

func (c *HermesClient) Health(ctx context.Context, profile string) (*HermesHealth, error) {
	var raw map[string]any
	if err := c.json(ctx, profile, "GET", "/health", nil, &raw, nil); err != nil {
		return nil, err
	}
	health := &HermesHealth{Raw: raw}
	health.Status, _ = raw["status"].(string)
	health.OK, _ = raw["ok"].(bool)
	health.Version, _ = raw["version"].(string)
	return health, nil
}

func hermesObjectID(obj map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := obj[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	for _, key := range []string{"session", "data", "item"} {
		if nested, ok := obj[key].(map[string]any); ok {
			if id := hermesObjectID(nested, keys...); id != "" {
				return id
			}
		}
	}
	return ""
}

func hermesSessionList(raw json.RawMessage) []map[string]any {
	var arr []map[string]any
	if json.Unmarshal(raw, &arr) == nil {
		return arr
	}
	var obj map[string]any
	if json.Unmarshal(raw, &obj) != nil {
		return nil
	}
	for _, key := range []string{"sessions", "items", "data", "results", "value"} {
		if nested, ok := obj[key].([]any); ok {
			out := []map[string]any{}
			for _, item := range nested {
				if m, ok := item.(map[string]any); ok {
					out = append(out, m)
				}
			}
			return out
		}
	}
	return nil
}

func canonicalHermesRoomKey(roomID string) string {
	roomID = strings.TrimSpace(roomID)
	if roomID == "" || strings.HasPrefix(roomID, "direct:") {
		return ""
	}
	return roomID
}

func hermesSessionTitle(roomID string) string {
	rk := canonicalHermesRoomKey(roomID)
	if rk == "" {
		return "Bot Chat"
	}
	return "Bot Chat [" + rk + "]"
}

func hermesSessionCacheKey(profile, roomID string) string {
	p := canonicalHermesProfileName(profile)
	rk := canonicalHermesRoomKey(roomID)
	if rk == "" {
		return p
	}
	return p + "\x00" + rk
}

type hermesSessionStore struct {
	Sessions  map[string]map[string]string `json:"sessions"`
	UpdatedAt string                       `json:"updated_at,omitempty"`
}

func hermesSessionStorePath(stateDir string) string {
	return filepath.Join(strings.TrimSpace(stateDir), "hermes-sessions.json")
}

func loadHermesSessionStore(path string) hermesSessionStore {
	out := hermesSessionStore{Sessions: map[string]map[string]string{}}
	b, err := os.ReadFile(path)
	if err != nil || len(bytes.TrimSpace(b)) == 0 {
		return out
	}
	var wrapped hermesSessionStore
	if json.Unmarshal(b, &wrapped) == nil && wrapped.Sessions != nil {
		out.Sessions = wrapped.Sessions
		out.UpdatedAt = wrapped.UpdatedAt
		return out
	}
	var flat map[string]map[string]string
	if json.Unmarshal(b, &flat) == nil && flat != nil {
		out.Sessions = flat
	}
	return out
}

func saveHermesSessionStore(path string, st hermesSessionStore) error {
	if st.Sessions == nil {
		st.Sessions = map[string]map[string]string{}
	}
	st.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	return config.WriteJSONAtomic(path, st, 0600)
}

func (c *HermesClient) sessionKeyMu(cacheKey string) *sync.Mutex {
	if v, ok := c.sessionKeyLocks.Load(cacheKey); ok {
		return v.(*sync.Mutex)
	}
	mu := &sync.Mutex{}
	actual, _ := c.sessionKeyLocks.LoadOrStore(cacheKey, mu)
	return actual.(*sync.Mutex)
}

func (c *HermesClient) getCachedSession(cacheKey string) string {
	c.mu.RLock()
	cached := c.sessions[cacheKey]
	c.mu.RUnlock()
	return cached
}

func (c *HermesClient) loadSessionsLockedIfNeeded() {
	c.mu.RLock()
	stateDir := strings.TrimSpace(c.StateDir)
	loadedDir := c.sessionsLoadedDir
	c.mu.RUnlock()
	if stateDir == "" || loadedDir == stateDir {
		return
	}
	store := loadHermesSessionStore(hermesSessionStorePath(stateDir))
	c.mu.Lock()
	defer c.mu.Unlock()
	if strings.TrimSpace(c.StateDir) != stateDir {
		return
	}
	if c.sessions == nil {
		c.sessions = map[string]string{}
	}
	for profile, rooms := range store.Sessions {
		p := canonicalHermesProfileName(profile)
		for roomKey, sessionID := range rooms {
			sessionID = strings.TrimSpace(sessionID)
			if sessionID == "" {
				continue
			}
			key := hermesSessionCacheKey(p, roomKey)
			if _, exists := c.sessions[key]; !exists {
				c.sessions[key] = sessionID
			}
		}
	}
	c.sessionsLoadedDir = stateDir
}

func (c *HermesClient) loadSessionsIfNeeded() {
	c.mu.RLock()
	stateDir := strings.TrimSpace(c.StateDir)
	loadedDir := c.sessionsLoadedDir
	c.mu.RUnlock()
	if stateDir == "" || loadedDir == stateDir {
		return
	}
	c.sessionStoreMu.Lock()
	defer c.sessionStoreMu.Unlock()
	c.loadSessionsLockedIfNeeded()
}

func (c *HermesClient) snapshotSessionStoreLocked() hermesSessionStore {
	sessions := map[string]map[string]string{}
	for cacheKey, sessionID := range c.sessions {
		sessionID = strings.TrimSpace(sessionID)
		if sessionID == "" {
			continue
		}
		profile, roomKey, hasSep := strings.Cut(cacheKey, "\x00")
		if !hasSep {
			roomKey = ""
		}
		profile = canonicalHermesProfileName(profile)
		roomKey = canonicalHermesRoomKey(roomKey)
		if sessions[profile] == nil {
			sessions[profile] = map[string]string{}
		}
		sessions[profile][roomKey] = sessionID
	}
	return hermesSessionStore{Sessions: sessions}
}

func (c *HermesClient) setCachedSession(profile, roomKey, sessionID string) {
	cacheKey := hermesSessionCacheKey(profile, roomKey)
	c.sessionStoreMu.Lock()
	defer c.sessionStoreMu.Unlock()

	c.loadSessionsLockedIfNeeded()

	c.mu.Lock()
	if c.sessions == nil {
		c.sessions = map[string]string{}
	}
	c.sessions[cacheKey] = sessionID
	stateDir := strings.TrimSpace(c.StateDir)
	var snapshot hermesSessionStore
	if stateDir != "" {
		snapshot = c.snapshotSessionStoreLocked()
	}
	c.mu.Unlock()

	if stateDir != "" {
		_ = saveHermesSessionStore(hermesSessionStorePath(stateDir), snapshot)
	}
}

func (c *HermesClient) ensureBotChat(ctx context.Context, profile, roomID string, force bool) (string, error) {
	profile = canonicalHermesProfileName(profile)
	roomKey := canonicalHermesRoomKey(roomID)
	expectedTitle := hermesSessionTitle(roomKey)
	cacheKey := hermesSessionCacheKey(profile, roomKey)

	keyMu := c.sessionKeyMu(cacheKey)
	keyMu.Lock()
	defer keyMu.Unlock()

	if !force {
		if cached := c.getCachedSession(cacheKey); cached != "" {
			return cached, nil
		}
		c.loadSessionsIfNeeded()
		if cached := c.getCachedSession(cacheKey); cached != "" {
			return cached, nil
		}
	}
	query := url.Values{}
	query.Set("limit", "200")
	query.Set("title", expectedTitle)
	query.Set("include_hidden", "1")
	b, err := c.do(ctx, profile, "GET", "/api/sessions?"+query.Encode(), nil, nil)
	if err != nil {
		return "", err
	}
	for _, session := range hermesSessionList(b) {
		title, _ := session["title"].(string)
		if strings.TrimSpace(title) != expectedTitle {
			continue
		}
		if id := hermesObjectID(session, "id", "session_id", "sessionId"); id != "" {
			c.setCachedSession(profile, roomKey, id)
			return id, nil
		}
	}
	var created map[string]any
	if err := c.json(ctx, profile, "POST", "/api/sessions", map[string]any{"title": expectedTitle, "source": "bot_peer_dm"}, &created, nil); err != nil {
		return "", err
	}
	id := hermesObjectID(created, "id", "session_id", "sessionId")
	if id == "" {
		return "", fmt.Errorf("Hermes create %s response did not include a session id", expectedTitle)
	}
	c.setCachedSession(profile, roomKey, id)
	return id, nil
}

func (c *HermesClient) EnsureBotChat(ctx context.Context, profile string) (string, error) {
	return c.ensureBotChat(ctx, profile, "", false)
}

func (c *HermesClient) EnsureBotChatForRoom(ctx context.Context, profile, roomID string) (string, error) {
	return c.ensureBotChat(ctx, profile, roomID, false)
}

func (c *HermesClient) invalidateBotChat(profile, roomID string) {
	profile = canonicalHermesProfileName(profile)
	roomKey := canonicalHermesRoomKey(roomID)
	cacheKey := hermesSessionCacheKey(profile, roomKey)

	keyMu := c.sessionKeyMu(cacheKey)
	keyMu.Lock()
	defer keyMu.Unlock()

	c.sessionStoreMu.Lock()
	defer c.sessionStoreMu.Unlock()

	c.loadSessionsLockedIfNeeded()

	c.mu.Lock()
	_, existed := c.sessions[cacheKey]
	delete(c.sessions, cacheKey)
	stateDir := strings.TrimSpace(c.StateDir)
	var snapshot hermesSessionStore
	if stateDir != "" && existed {
		snapshot = c.snapshotSessionStoreLocked()
	}
	c.mu.Unlock()

	if stateDir != "" && existed {
		_ = saveHermesSessionStore(hermesSessionStorePath(stateDir), snapshot)
	}
}

func hermesImageMIME(path string) string {
	switch strings.ToLower(filepath.Ext(path)) {
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	default:
		return ""
	}
}

func appendHermesLocalFileHints(text string, paths []string) string {
	if len(paths) == 0 {
		return strings.TrimSpace(text)
	}
	var b strings.Builder
	b.WriteString(strings.TrimSpace(text))
	if b.Len() > 0 {
		b.WriteString("\n\n")
	}
	b.WriteString("[Local files]\n")
	for _, path := range paths {
		if strings.TrimSpace(path) != "" {
			b.WriteString("- ")
			b.WriteString(path)
			b.WriteString("\n")
		}
	}
	return strings.TrimSpace(b.String())
}

func buildHermesInput(text string, paths []string) (any, string, error) {
	text = strings.TrimSpace(text)
	images := []map[string]any{}
	nonImages := []string{}
	for _, path := range paths {
		path = strings.TrimSpace(path)
		if path == "" {
			continue
		}
		mimeType := hermesImageMIME(path)
		if mimeType == "" {
			nonImages = append(nonImages, path)
			continue
		}
		st, err := os.Stat(path)
		if err != nil || st.IsDir() || st.Size() > maxHermesInputImageBytes {
			nonImages = append(nonImages, path)
			continue
		}
		data, err := os.ReadFile(path)
		if err != nil {
			nonImages = append(nonImages, path)
			continue
		}
		images = append(images, map[string]any{
			"type":      "image_url",
			"image_url": map[string]any{"url": "data:" + mimeType + ";base64," + base64.StdEncoding.EncodeToString(data)},
		})
	}
	plain := appendHermesLocalFileHints(text, nonImages)
	if plain == "" {
		plain = "(empty)"
	}
	if len(images) == 0 {
		return plain, plain, nil
	}
	parts := []any{map[string]any{"type": "text", "text": plain}}
	for _, image := range images {
		parts = append(parts, image)
	}
	return parts, plain, nil
}

func hermesStringAtPath(obj map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := obj[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	for _, containerKey := range []string{"run", "data", "result", "response"} {
		if nested, ok := obj[containerKey].(map[string]any); ok {
			if value := hermesStringAtPath(nested, keys...); value != "" {
				return value
			}
		}
	}
	return ""
}

func hermesExtractText(value any) string {
	switch v := value.(type) {
	case string:
		return strings.TrimSpace(v)
	case []any:
		parts := []string{}
		for _, item := range v {
			if text := hermesExtractText(item); text != "" {
				parts = append(parts, text)
			}
		}
		return strings.TrimSpace(strings.Join(parts, "\n"))
	case map[string]any:
		for _, key := range []string{"output_text", "text", "answer", "response", "content", "message", "output"} {
			if raw, ok := v[key]; ok {
				if text := hermesExtractText(raw); text != "" {
					return text
				}
			}
		}
		for _, key := range []string{"result", "run", "data"} {
			if nested, ok := v[key].(map[string]any); ok {
				if text := hermesExtractText(nested); text != "" {
					return text
				}
			}
		}
		if messages, ok := v["messages"].([]any); ok {
			for i := len(messages) - 1; i >= 0; i-- {
				if text := hermesExtractText(messages[i]); text != "" {
					return text
				}
			}
		}
	}
	return ""
}

func hermesTerminalStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "completed", "failed", "cancelled", "canceled", "interrupted":
		return true
	default:
		return false
	}
}

func (c *HermesClient) postRun(ctx context.Context, profile, sessionID string, input any, idempotencyKey string) (map[string]any, error) {
	body := map[string]any{"input": input, "session_id": sessionID}
	headers := map[string]string{}
	if strings.TrimSpace(idempotencyKey) != "" {
		headers["Idempotency-Key"] = strings.TrimSpace(idempotencyKey)
	}
	var out map[string]any
	if err := c.json(ctx, profile, "POST", "/v1/runs", body, &out, headers); err != nil {
		return nil, err
	}
	return out, nil
}

func hermesDetailFromEventData(data string) string {
	var obj map[string]any
	if json.Unmarshal([]byte(data), &obj) != nil {
		return strings.TrimSpace(data)
	}
	for _, key := range []string{"tool_name", "tool", "name", "detail", "message", "status", "error"} {
		if value, ok := obj[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	if tool, ok := obj["tool"].(map[string]any); ok {
		if value := hermesMapString(tool, "name", "tool_name", "id"); value != "" {
			return value
		}
	}
	if text := hermesExtractText(obj); text != "" {
		return text
	}
	return ""
}

func hermesTerminalRunStatus(name string) string {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "run.completed":
		return "completed"
	case "run.failed":
		return "failed"
	case "run.cancelled", "run.canceled":
		return "cancelled"
	case "run.interrupted":
		return "interrupted"
	default:
		return ""
	}
}

func (c *HermesClient) streamRunEvents(ctx context.Context, profile, runID string, onProgress func(stage, detail string)) (string, string, error) {
	path := "/v1/runs/" + url.PathEscape(runID) + "/events"
	req, err := http.NewRequestWithContext(ctx, "GET", c.profileBaseURL(profile)+path, nil)
	if err != nil {
		return "", "", err
	}
	req.Header.Set("Accept", "text/event-stream")
	req.Header.Set("User-Agent", "peers-hermes-go")
	if key := c.profileKey(profile); key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	resp, err := c.streamHTTPClient().Do(req)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		b, _ := io.ReadAll(resp.Body)
		return "", "", &HermesAPIError{StatusCode: resp.StatusCode, Status: resp.Status, Method: "GET", Path: path, Body: c.sanitizeSecret(strings.TrimSpace(string(b)))}
	}
	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 64*1024), 10*1024*1024)
	eventName := "message"
	dataLines := []string{}
	finalText := ""
	terminalStatus := ""
	dispatch := func() {
		if len(dataLines) == 0 {
			eventName = "message"
			return
		}
		data := strings.Join(dataLines, "\n")
		dataLines = nil
		name := eventName
		eventName = "message"
		var obj map[string]any
		objOK := json.Unmarshal([]byte(data), &obj) == nil
		if objOK && name == "message" {
			if eventType := hermesMapString(obj, "type", "event", "name"); eventType != "" {
				name = eventType
			}
		}
		if onProgress != nil {
			onProgress(name, hermesDetailFromEventData(data))
		}
		if objOK {
			if text := hermesExtractText(obj); text != "" {
				finalText = text
			}
		}
		if status := hermesTerminalRunStatus(name); status != "" {
			terminalStatus = status
		}
	}
	for scanner.Scan() {
		line := strings.TrimRight(scanner.Text(), "\r")
		if line == "" {
			dispatch()
			if terminalStatus != "" {
				return finalText, terminalStatus, nil
			}
			continue
		}
		if strings.HasPrefix(line, ":") {
			continue
		}
		if strings.HasPrefix(line, "event:") {
			eventName = strings.TrimSpace(strings.TrimPrefix(line, "event:"))
			continue
		}
		if strings.HasPrefix(line, "data:") {
			dataLines = append(dataLines, strings.TrimSpace(strings.TrimPrefix(line, "data:")))
		}
	}
	if err := scanner.Err(); err != nil {
		return finalText, terminalStatus, err
	}
	dispatch()
	return finalText, terminalStatus, nil
}

func (c *HermesClient) pollRun(ctx context.Context, profile, runID string) (map[string]any, error) {
	path := "/v1/runs/" + url.PathEscape(runID)
	for {
		var out map[string]any
		if err := c.json(ctx, profile, "GET", path, nil, &out, nil); err != nil {
			return nil, err
		}
		status := strings.ToLower(hermesStringAtPath(out, "status", "state"))
		if hermesTerminalStatus(status) {
			return out, nil
		}
		timer := time.NewTimer(350 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctx.Err()
		case <-timer.C:
		}
	}
}

func (c *HermesClient) setActiveRun(profile, runID string) {
	c.activeRunMu.Lock()
	c.activeRuns[canonicalHermesProfileName(profile)] = runID
	c.activeRunMu.Unlock()
}

func (c *HermesClient) clearActiveRun(profile, runID string) {
	c.activeRunMu.Lock()
	profile = canonicalHermesProfileName(profile)
	if c.activeRuns[profile] == runID {
		delete(c.activeRuns, profile)
	}
	c.activeRunMu.Unlock()
}

func (c *HermesClient) ActiveRunID(profile string) string {
	c.activeRunMu.Lock()
	defer c.activeRunMu.Unlock()
	return c.activeRuns[canonicalHermesProfileName(profile)]
}

func (c *HermesClient) StopRun(ctx context.Context, profile, runID string) error {
	runID = strings.TrimSpace(runID)
	if runID == "" {
		return errors.New("Hermes run id is required")
	}
	return c.json(ctx, profile, "POST", "/v1/runs/"+url.PathEscape(runID)+"/stop", map[string]any{}, nil, nil)
}

func (c *HermesClient) StopActiveRun(ctx context.Context, profile string) error {
	runID := c.ActiveRunID(profile)
	if runID == "" {
		return nil
	}
	return c.StopRun(ctx, profile, runID)
}

var hermesDataImageRE = regexp.MustCompile(`!\[([^\]]*)\]\(data:image/(png|jpeg|jpg|gif|webp);base64,([A-Za-z0-9+/=\r\n]+)\)`)

func hermesCompactBase64(raw string) string {
	return strings.Map(func(r rune) rune {
		switch r {
		case ' ', '\t', '\r', '\n':
			return -1
		default:
			return r
		}
	}, raw)
}

func extractHermesOutputMedia(text string) (string, []string) {
	matches := hermesDataImageRE.FindAllStringSubmatchIndex(text, -1)
	if len(matches) == 0 {
		return strings.TrimSpace(text), nil
	}
	paths := []string{}
	replacements := []struct{ old, new string }{}
	for _, match := range matches {
		full := text[match[0]:match[1]]
		alt := strings.TrimSpace(text[match[2]:match[3]])
		if len(paths) >= maxHermesOutputMediaFiles {
			replacements = append(replacements, struct{ old, new string }{full, alt})
			continue
		}
		ext := strings.ToLower(text[match[4]:match[5]])
		if ext == "jpeg" {
			ext = "jpg"
		}
		encoded := hermesCompactBase64(text[match[6]:match[7]])
		if len(encoded)/4*3 > maxHermesOutputMediaBytes {
			replacements = append(replacements, struct{ old, new string }{full, alt})
			continue
		}
		data, err := base64.StdEncoding.DecodeString(encoded)
		if err != nil || len(data) == 0 || len(data) > maxHermesOutputMediaBytes {
			replacements = append(replacements, struct{ old, new string }{full, alt})
			continue
		}
		file, err := os.CreateTemp("", "hermes-media-*."+ext)
		if err != nil {
			replacements = append(replacements, struct{ old, new string }{full, alt})
			continue
		}
		tmpPath := file.Name()
		_, writeErr := file.Write(data)
		closeErr := file.Close()
		if writeErr != nil || closeErr != nil {
			_ = os.Remove(tmpPath)
			replacements = append(replacements, struct{ old, new string }{full, alt})
			continue
		}
		paths = append(paths, tmpPath)
		replacements = append(replacements, struct{ old, new string }{full, alt})
	}
	cleaned := text
	for _, replacement := range replacements {
		cleaned = strings.Replace(cleaned, replacement.old, replacement.new, 1)
	}
	for strings.Contains(cleaned, "\n\n\n") {
		cleaned = strings.ReplaceAll(cleaned, "\n\n\n", "\n\n")
	}
	return strings.TrimSpace(cleaned), paths
}

func removeHermesTempFiles(paths []string) {
	for _, path := range paths {
		if strings.TrimSpace(path) != "" {
			_ = os.Remove(path)
		}
	}
}

func (c *HermesClient) runChatFallback(ctx context.Context, profile, sessionID, message string) (*HermesTurnResult, error) {
	var out map[string]any
	path := "/api/sessions/" + url.PathEscape(sessionID) + "/chat"
	if err := c.json(ctx, profile, "POST", path, map[string]any{"message": message}, &out, nil); err != nil {
		return nil, err
	}
	text := hermesExtractText(out)
	cleanText, mediaPaths := extractHermesOutputMedia(text)
	status := strings.ToLower(firstNonEmptyString(hermesStringAtPath(out, "status", "state"), "completed"))
	return &HermesTurnResult{
		RunID:  hermesStringAtPath(out, "run_id", "runId", "id"),
		Status: status, Text: cleanText, Output: cleanText, MediaPaths: mediaPaths,
	}, nil
}

func (c *HermesClient) RunTurn(ctx context.Context, req HermesTurnRequest, onProgress func(stage, detail string)) (*HermesTurnResult, error) {
	profile := canonicalHermesProfileName(req.Profile)
	timeout := req.Timeout
	if timeout <= 0 {
		timeout = DefaultHermesTurnTimeout
	}
	turnCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	textInput := firstNonEmptyString(req.Input, req.Text)
	filePaths := append([]string(nil), req.FilePaths...)
	filePaths = append(filePaths, req.Attachments...)
	input, plainInput, err := buildHermesInput(textInput, filePaths)
	if err != nil {
		return nil, err
	}
	sessionID := strings.TrimSpace(req.SessionID)
	explicitSession := sessionID != ""
	if !explicitSession {
		sessionID, err = c.EnsureBotChatForRoom(turnCtx, profile, req.RoomID)
		if err != nil {
			return nil, err
		}
	}
	idempotencyKey := strings.TrimSpace(req.IdempotencyKey)
	if idempotencyKey == "" {
		if req.MessageID != 0 {
			idempotencyKey = fmt.Sprintf("peers-msg-%d", req.MessageID)
		} else {
			idempotencyKey = fmt.Sprintf("peers-run-%d", time.Now().UnixNano())
		}
	}
	started, runErr := c.postRun(turnCtx, profile, sessionID, input, idempotencyKey)
	if runErr != nil && IsHermesHTTPStatus(runErr, 404) && !explicitSession {
		c.invalidateBotChat(profile, req.RoomID)
		if freshSession, refreshErr := c.ensureBotChat(turnCtx, profile, req.RoomID, true); refreshErr == nil && freshSession != sessionID {
			sessionID = freshSession
			started, runErr = c.postRun(turnCtx, profile, sessionID, input, idempotencyKey)
		}
	}
	if runErr != nil && (IsHermesHTTPStatus(runErr, 404) || IsHermesHTTPStatus(runErr, 501)) {
		return c.runChatFallback(turnCtx, profile, sessionID, plainInput)
	}
	if runErr != nil {
		return nil, runErr
	}
	runID := hermesStringAtPath(started, "run_id", "runId", "id")
	status := strings.ToLower(hermesStringAtPath(started, "status", "state"))
	text := hermesExtractText(started)
	if runID == "" && !hermesTerminalStatus(status) && text == "" {
		return nil, errors.New("Hermes run response did not include a run id")
	}
	var finalRaw map[string]any
	if runID != "" && !hermesTerminalStatus(status) {
		c.setActiveRun(profile, runID)
		defer c.clearActiveRun(profile, runID)
		streamText, streamStatus, streamErr := c.streamRunEvents(turnCtx, profile, runID, onProgress)
		if streamText != "" {
			text = streamText
		}
		if streamStatus != "" {
			status = streamStatus
			var pollErr error
			finalRaw, pollErr = c.pollRun(turnCtx, profile, runID)
			if pollErr == nil {
				status = strings.ToLower(hermesStringAtPath(finalRaw, "status", "state"))
				if extracted := hermesExtractText(finalRaw); extracted != "" {
					text = extracted
				}
			}
		} else {
			_ = streamErr // SSE interruption is non-fatal; polling is the authoritative fallback.
			var pollErr error
			finalRaw, pollErr = c.pollRun(turnCtx, profile, runID)
			if pollErr != nil {
				return nil, pollErr
			}
			status = strings.ToLower(hermesStringAtPath(finalRaw, "status", "state"))
			if extracted := hermesExtractText(finalRaw); extracted != "" {
				text = extracted
			}
		}
	}
	if status == "" {
		status = "completed"
	}
	cleanText, mediaPaths := extractHermesOutputMedia(text)
	result := &HermesTurnResult{RunID: runID, Status: status, Text: cleanText, Output: cleanText, MediaPaths: mediaPaths}
	switch status {
	case "failed":
		if result.Text == "" {
			result.Text = "Hermes run failed"
			result.Output = result.Text
		}
		return result, errors.New("Hermes run failed")
	case "cancelled", "canceled", "interrupted":
		return result, context.Canceled
	default:
		return result, nil
	}
}

func FormatHermesPrompt(m hub.Message, localFiles []string, downloadErr string) string {
	return FormatGrokPrompt(m, localFiles, downloadErr)
}

type HermesAgent struct {
	Hub      *hub.Client
	Client   *HermesClient
	Profile  string
	Alias    string
	Timeout  time.Duration
	Activity *ActivityStreamer
	Logger   func(string)

	mu     sync.Mutex
	cancel context.CancelFunc
}

func (a *HermesAgent) log(msg string) {
	if a != nil && a.Logger != nil {
		a.Logger(msg)
	}
}

func (a *HermesAgent) Interrupt(reason string) {
	a.mu.Lock()
	cancel := a.cancel
	a.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if a.Client != nil {
		ctx, cancelStop := context.WithTimeout(context.Background(), 3*time.Second)
		_ = a.Client.StopActiveRun(ctx, a.Profile)
		cancelStop()
	}
}

func (a *HermesAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	var firstErr error
	for _, m := range msgs {
		if a.Hub == nil || a.Client == nil {
			return errors.New("Hermes agent requires hub and Hermes clients")
		}
		if a.Hub.StateDir != "" {
			a.Client.ensureStateDir(a.Hub.StateDir)
		}
		profile := canonicalHermesProfileName(a.Profile)
		// A turn auto-split into task:#N must answer in that room, not the source room.
		replyRoom := AsyncReplyRoom(ctx, m.RoomID)
		localFiles := append([]string(nil), m.LocalFiles...)
		downloadErr := ""
		if len(m.Attachments) > 0 && len(localFiles) == 0 {
			files, err := a.Hub.DownloadAttachments(ctx, m)
			localFiles = files
			if err != nil {
				downloadErr = err.Error()
			}
		}
		peerID := strings.TrimSpace(a.Hub.PeerID())
		var lease *ActivityLease
		if a.Activity != nil && peerID != "" {
			lease = a.Activity.Begin(ctx, peerID, "Thinking...")
		} else {
			_, _ = a.Hub.SetActivity(ctx, "working", "Thinking...")
		}
		turnCtx, cancel := context.WithCancel(ctx)
		a.mu.Lock()
		a.cancel = cancel
		a.mu.Unlock()
		prompt := FormatHermesPrompt(m, localFiles, downloadErr)
		result, err := a.Client.RunTurn(turnCtx, HermesTurnRequest{
			Profile: profile, Input: prompt, FilePaths: localFiles, MessageID: m.ID,
			RoomID: m.RoomID, Timeout: a.Timeout,
		}, func(stage, detail string) {
			if detail != "" {
				if lease != nil {
					a.Activity.Update(peerID, detail)
				} else {
					_, _ = a.Hub.SetActivity(ctx, "working", detail)
				}
			}
		})
		cancel()
		a.mu.Lock()
		a.cancel = nil
		a.mu.Unlock()
		var mediaPaths []string
		if result != nil {
			mediaPaths = append([]string(nil), result.MediaPaths...)
		}
		if err != nil {
			removeHermesTempFiles(mediaPaths)
			if firstErr == nil {
				firstErr = err
			}
			_, _ = a.Hub.SendMessage(ctx, m.FromID, "⚠️ [Hermes] 처리 중 오류: "+err.Error(), replyRoom, m.ID, false, nil)
			if lease != nil {
				a.Activity.End(context.Background(), lease)
			} else {
				_, _ = a.Hub.SetActivity(context.Background(), "idle", "")
			}
			continue
		}
		text := ""
		if result != nil {
			text = result.Text
		}
		_, sendErr := a.Hub.SendMessage(ctx, m.FromID, text, replyRoom, m.ID, false, mediaPaths)
		removeHermesTempFiles(mediaPaths)
		if sendErr != nil && firstErr == nil {
			firstErr = sendErr
		}
		if lease != nil {
			a.Activity.End(context.Background(), lease)
		} else {
			_, _ = a.Hub.SetActivity(context.Background(), "idle", "")
		}
	}
	return firstErr
}

type hermesQueuedMessage struct {
	message   hub.Message
	profile   string
	responder string
}

type hermesProfileQueue struct {
	mu      sync.Mutex
	items   []hermesQueuedMessage
	running bool
}

type DynamicHermesHost struct {
	Hub      *hub.Client
	Client   *HermesClient
	Alias    string
	Logger   func(string)
	Activity *ActivityStreamer
	Async    AsyncReceptionConfig

	DiscoverProfiles      func(context.Context) ([]HermesProfile, error)
	AutoRegister          bool
	TurnTimeout           time.Duration
	ProfileRescanInterval time.Duration
	RoutinePollInterval   time.Duration
	ReportRoutines        bool
	SkipUnregisterOnExit  bool

	UpdateRequest           func()
	UpdateRequestWithClient func(*hub.Client)
	WakeCheckInterval       time.Duration
	WakeJumpThreshold       time.Duration
	OnWake                  func(jump time.Duration)

	mu                sync.RWMutex
	profiles          []HermesProfile
	served            map[string]hub.ServedPeer
	children          map[string]string
	interruptSeqs     map[string]int64
	lastProfileRescan time.Time

	activeMu      sync.Mutex
	activeCancels map[string]context.CancelFunc

	inflightMu sync.Mutex
	inflight   map[int64]bool

	queuesMu   sync.Mutex
	queues     map[string]*hermesProfileQueue
	dispatcher *AsyncDispatcher
	turnsWG    sync.WaitGroup
	routineMu  sync.Mutex

	wakeCh         chan struct{}
	streamEventsFn func(context.Context, string, func(hub.Event)) error
	sseMinBackoff  time.Duration
	sseMaxBackoff  time.Duration
}

func NewDynamicHermesHost(hc *hub.Client, client *HermesClient, alias string, profiles ...HermesProfile) *DynamicHermesHost {
	alias = strings.TrimSpace(alias)
	if alias == "" && hc != nil {
		alias = strings.TrimSpace(hc.Name)
	}
	if alias == "" {
		alias = "Hermes"
	}
	h := &DynamicHermesHost{
		Hub: hc, Client: client, Alias: alias, Logger: func(string) {},
		AutoRegister: true, TurnTimeout: DefaultHermesTurnTimeout,
		ProfileRescanInterval: DefaultHermesProfileRescanSeconds,
		RoutinePollInterval:   DefaultHermesRoutinePollInterval,
		ReportRoutines:        config.ParseBoolEnv("HERMES_REPORT_ROUTINES", true),
		served:                map[string]hub.ServedPeer{}, children: map[string]string{},
		interruptSeqs: map[string]int64{}, activeCancels: map[string]context.CancelFunc{},
		inflight: map[int64]bool{}, queues: map[string]*hermesProfileQueue{},
		wakeCh: make(chan struct{}, 1),
	}
	h.SetProfiles(profiles)
	if client != nil && hc != nil && hc.StateDir != "" {
		client.ensureStateDir(hc.StateDir)
	}
	return h
}

func (h *DynamicHermesHost) log(msg string) {
	if h != nil && h.Logger != nil {
		h.Logger(msg)
	}
}

func (h *DynamicHermesHost) SetProfiles(profiles []HermesProfile) {
	seen := map[string]bool{}
	clean := make([]HermesProfile, 0, len(profiles))
	for _, profile := range profiles {
		profile.Name = canonicalHermesProfileName(profile.Name)
		if seen[profile.Name] {
			continue
		}
		seen[profile.Name] = true
		clean = append(clean, profile)
	}
	sortHermesProfiles(clean)
	h.mu.Lock()
	h.profiles = clean
	h.mu.Unlock()
	if h.Hub != nil {
		h.Hub.SetAgents(hermesAgentSpecs(clean))
	}
	if h.Client != nil {
		h.Client.SetProfiles(clean)
	}
}

func (h *DynamicHermesHost) ProfilesSnapshot() []HermesProfile {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return append([]HermesProfile(nil), h.profiles...)
}

func hermesAgentSpecs(profiles []HermesProfile) []hub.AgentSpec {
	out := make([]hub.AgentSpec, 0, len(profiles))
	for _, profile := range profiles {
		name := strings.TrimSpace(profile.DisplayName)
		if name == "" {
			name = "@" + profile.Handle
		}
		out = append(out, hub.AgentSpec{ID: "hermes:" + profile.Name, Name: name})
	}
	return out
}

func (h *DynamicHermesHost) AgentsSnapshot() []hub.AgentSpec {
	return hermesAgentSpecs(h.ProfilesSnapshot())
}

func (h *DynamicHermesHost) ServedSnapshot() map[string]hub.ServedPeer {
	h.mu.RLock()
	defer h.mu.RUnlock()
	out := make(map[string]hub.ServedPeer, len(h.served))
	for k, v := range h.served {
		out[k] = v
	}
	return out
}

func (h *DynamicHermesHost) PeerID() string {
	if h == nil || h.Hub == nil {
		return ""
	}
	return h.Hub.PeerID()
}

func (h *DynamicHermesHost) updateServed(peers []hub.ServedPeer) {
	next := map[string]hub.ServedPeer{}
	children := map[string][]string{}
	for _, peer := range peers {
		peer.ID = strings.TrimSpace(peer.ID)
		peer.AgentID = strings.TrimSpace(peer.AgentID)
		peer.Alias = strings.TrimSpace(peer.Alias)
		if peer.ID == "" || peer.AgentID == "" {
			continue
		}
		next[peer.ID] = peer
		if strings.HasPrefix(peer.AgentID, "hermes:") {
			profile := strings.TrimPrefix(peer.AgentID, "hermes:")
			children[profile] = append(children[profile], peer.ID)
		}
	}
	h.mu.Lock()
	h.served = next
	for profile, ids := range children {
		sort.Strings(ids)
		current := strings.TrimSpace(h.children[profile])
		keep := false
		for _, id := range ids {
			if id == current {
				keep = true
				break
			}
		}
		if !keep {
			h.children[profile] = ids[0]
		}
	}
	h.mu.Unlock()
}

func (h *DynamicHermesHost) heartbeatWithID(ctx context.Context, id string) (*hub.HeartbeatResponse, error) {
	agents := h.AgentsSnapshot()
	body := map[string]any{"id": id, "bridge_mode": "cloud", "agents": agents}
	mergeStringMap(body, grokClientMeta())
	var out hub.HeartbeatResponse
	if err := h.Hub.JSON(ctx, "POST", "/heartbeat", body, &out); err != nil {
		return nil, err
	}
	h.updateServed(out.ServedPeers)
	return &out, nil
}

func (h *DynamicHermesHost) adoptHost(ctx context.Context, id string) error {
	hb, err := h.heartbeatWithID(ctx, id)
	if err != nil {
		return err
	}
	if !hb.OK || hb.Reregister {
		return errors.New("heartbeat did not adopt existing Hermes host")
	}
	if err := h.Hub.SavePeerID(id); err != nil {
		return err
	}
	return nil
}

func (h *DynamicHermesHost) findExistingHostByAlias(ctx context.Context) string {
	peers, err := h.Hub.ListPeers(ctx)
	if err != nil {
		return ""
	}
	want := strings.ToLower(strings.TrimSpace(h.Alias))
	for _, peer := range peers {
		alias := strings.ToLower(strings.TrimSpace(firstNonEmptyString(peer.Alias, peer.LogicalName, peer.DisplayName, peer.AgentName)))
		if alias == want && peer.Kind == "openbot-host" && strings.TrimSpace(peer.ID) != "" {
			return peer.ID
		}
	}
	return ""
}

func (h *DynamicHermesHost) Register(ctx context.Context) error {
	if h.Hub == nil {
		return errors.New("hub client is required")
	}
	if h.Client == nil {
		return errors.New("Hermes client is required")
	}
	if err := config.SecureDir(h.Hub.StateDir); err != nil {
		return err
	}
	agents := h.AgentsSnapshot()
	h.Hub.SetAgents(agents)
	savedID := h.Hub.PeerID()
	summary := strings.TrimSpace(h.Hub.Summary)
	if summary == "" || !strings.HasPrefix(summary, "Hermes Agent Bot Host") {
		summary = fmt.Sprintf("Hermes Agent Bot Host (%d bots)", len(agents))
	}
	payload := map[string]any{
		"logical_name": h.Alias,
		"kind":         "openbot-host",
		"role":         "hermes",
		"bridge_mode":  "cloud",
		"agents":       agents,
		"pid":          0,
		"cwd":          h.Hub.StateDir,
		"summary":      summary,
	}
	if savedID != "" {
		payload["peer_id"] = savedID
	}
	mergeStringMap(payload, grokClientMeta())
	var res struct {
		ID          string           `json:"id"`
		ServedPeers []hub.ServedPeer `json:"served_peers"`
	}
	err := h.Hub.JSON(ctx, "POST", "/register", payload, &res)
	if err != nil && hub.IsHTTPStatus(err, 409) {
		existingID := ""
		if savedID != "" {
			if adoptErr := h.adoptHost(ctx, savedID); adoptErr == nil {
				existingID = savedID
			}
		}
		if existingID == "" {
			existingID = h.findExistingHostByAlias(ctx)
		}
		if existingID == "" {
			return fmt.Errorf("register Hermes host: %w (refusing unsafe unregister-on-409 path)", err)
		}
		if adoptErr := h.adoptHost(ctx, existingID); adoptErr != nil {
			return fmt.Errorf("adopt existing Hermes host %q after 409: %w", existingID, adoptErr)
		}
	} else if err != nil {
		return fmt.Errorf("register Hermes host: %w", err)
	} else {
		res.ID = strings.TrimSpace(res.ID)
		if res.ID == "" {
			return errors.New("register Hermes host returned no peer id")
		}
		if err := h.Hub.SavePeerID(res.ID); err != nil {
			return err
		}
		if len(res.ServedPeers) > 0 {
			h.updateServed(res.ServedPeers)
		} else if _, err := h.heartbeatWithID(ctx, res.ID); err != nil {
			h.log("Hermes initial heartbeat warning: " + err.Error())
		}
	}
	if err := h.reconcileChildren(ctx); err != nil {
		h.log("Hermes child registration warning: " + err.Error())
	}
	return nil
}

func hermesProfileDisplayUnique(profiles []HermesProfile, profile HermesProfile) bool {
	name := strings.ToLower(strings.TrimSpace(profile.DisplayName))
	if name == "" {
		return false
	}
	count := 0
	for _, item := range profiles {
		if strings.ToLower(strings.TrimSpace(item.DisplayName)) == name {
			count++
		}
	}
	return count == 1
}

func hermesChildAlias(hostAlias string, profiles []HermesProfile, profile HermesProfile) (string, string) {
	profileSlug := slug(profile.Name, "default")
	fallback := slug(hostAlias+"-"+profileSlug, "hermes-"+profileSlug)
	preferred := fallback
	if len(profiles) == 1 && profile.Name == "default" {
		preferred = fallback
	} else if hermesProfileDisplayUnique(profiles, profile) {
		display := strings.TrimPrefix(strings.TrimSpace(profile.DisplayName), "@")
		if candidate := slug(display, ""); candidate != "" {
			preferred = candidate
		}
	}
	return preferred, fallback
}

func peerMatchesHermesChild(peer hub.Peer, hostID, agentID string) bool {
	return peer.Kind == "openbot" && peer.HostID == hostID && peer.AgentID == agentID
}

type hermesChildCandidate struct {
	ID     string
	Alias  string
	Online bool
}

func readHermesChildState(stateDir, profile string) (string, string) {
	b, err := os.ReadFile(filepath.Join(stateDir, "children", profile, "state.json"))
	if err != nil {
		return "", ""
	}
	var state struct {
		PeerID string `json:"peer_id"`
		Alias  string `json:"alias"`
	}
	if err := json.Unmarshal(b, &state); err != nil {
		return "", ""
	}
	return strings.TrimSpace(state.PeerID), strings.TrimSpace(state.Alias)
}

func addHermesChildCandidate(candidates map[string]map[string]hermesChildCandidate, agentID string, candidate hermesChildCandidate) {
	agentID = strings.TrimSpace(agentID)
	candidate.ID = strings.TrimSpace(candidate.ID)
	candidate.Alias = strings.TrimSpace(candidate.Alias)
	if agentID == "" || candidate.ID == "" {
		return
	}
	byID, ok := candidates[agentID]
	if !ok {
		byID = map[string]hermesChildCandidate{}
		candidates[agentID] = byID
	}
	if existing, ok := byID[candidate.ID]; ok {
		if existing.Alias == "" {
			existing.Alias = candidate.Alias
		}
		existing.Online = existing.Online || candidate.Online
		byID[candidate.ID] = existing
		return
	}
	byID[candidate.ID] = candidate
}

func betterHermesChildCandidate(candidate, current hermesChildCandidate, savedID string) bool {
	candidateSaved := savedID != "" && candidate.ID == savedID
	currentSaved := savedID != "" && current.ID == savedID
	if candidateSaved != currentSaved {
		return candidateSaved
	}
	if candidate.Online != current.Online {
		return candidate.Online
	}
	return candidate.ID < current.ID
}

func selectHermesChildCandidate(candidates map[string]hermesChildCandidate, savedID string) (hermesChildCandidate, bool) {
	var winner hermesChildCandidate
	found := false
	for _, candidate := range candidates {
		if !found || betterHermesChildCandidate(candidate, winner, savedID) {
			winner = candidate
			found = true
		}
	}
	return winner, found
}

// registerHermesChildPeer registers a managed child without using the generic
// unregister-on-409 recovery path: a child alias conflict must fall back to
// the host-qualified alias, never unregister an unrelated existing peer.
func registerHermesChildPeer(ctx context.Context, child *hub.Client, alias string) (string, error) {
	saved := child.PeerID()
	payload := map[string]any{
		"logical_name": alias,
		"kind":         "openbot",
		"role":         "hermes",
		"host_id":      child.HostID,
		"agent_id":     child.AgentID,
		"pid":          0,
		"cwd":          child.StateDir,
		"summary":      child.Summary,
		"bridge_mode":  "cloud",
	}
	if saved != "" {
		payload["peer_id"] = saved
	}
	mergeStringMap(payload, grokClientMeta())
	var res struct {
		ID string `json:"id"`
	}
	if err := child.JSON(ctx, "POST", "/register", payload, &res); err != nil {
		return "", err
	}
	res.ID = strings.TrimSpace(res.ID)
	if res.ID == "" {
		return "", errors.New("register returned no peer id")
	}
	if err := child.SavePeerID(res.ID); err != nil {
		return "", err
	}
	return res.ID, nil
}

func (h *DynamicHermesHost) reconcileChildren(ctx context.Context) error {
	if !h.AutoRegister {
		return nil
	}
	hostID := h.PeerID()
	if hostID == "" {
		return errors.New("Hermes host is not registered")
	}
	profiles := h.ProfilesSnapshot()
	if len(profiles) == 0 {
		return nil
	}
	served := h.ServedSnapshot()
	candidates := map[string]map[string]hermesChildCandidate{}
	for _, peer := range served {
		agentID := strings.TrimSpace(peer.AgentID)
		if agentID == "" {
			continue
		}
		addHermesChildCandidate(candidates, agentID, hermesChildCandidate{ID: peer.ID, Alias: peer.Alias})
	}
	peers, listErr := h.Hub.ListPeers(ctx)
	usedAliases := map[string]bool{}
	if listErr == nil {
		for _, peer := range peers {
			peer.ID = strings.TrimSpace(peer.ID)
			peer.AgentID = strings.TrimSpace(peer.AgentID)
			if peer.ID == "" || peer.AgentID == "" {
				continue
			}
			alias := strings.TrimSpace(firstNonEmptyString(peer.Alias, peer.LogicalName, peer.DisplayName, peer.AgentName))
			if peerMatchesHermesChild(peer, hostID, peer.AgentID) {
				addHermesChildCandidate(candidates, peer.AgentID, hermesChildCandidate{
					ID:     peer.ID,
					Alias:  peer.Alias,
					Online: strings.EqualFold(strings.TrimSpace(peer.Status), "online"),
				})
			} else if alias != "" {
				usedAliases[strings.ToLower(alias)] = true
			}
		}
	}
	var firstErr error
	for _, profile := range profiles {
		agentID := "hermes:" + profile.Name
		preferred, fallback := hermesChildAlias(h.Alias, profiles, profile)
		savedPeerID, savedAlias := readHermesChildState(h.Hub.StateDir, profile.Name)
		if winner, ok := selectHermesChildCandidate(candidates[agentID], savedPeerID); ok {
			h.mu.Lock()
			h.children[profile.Name] = winner.ID
			h.mu.Unlock()
			alias := strings.TrimSpace(winner.Alias)
			if alias == "" {
				alias = preferred
			}
			if savedPeerID != winner.ID || savedAlias != alias {
				childStateDir := filepath.Join(h.Hub.StateDir, "children", profile.Name)
				if err := config.SecureDir(childStateDir); err != nil {
					if firstErr == nil {
						firstErr = fmt.Errorf("persist Hermes child %q state: %w", profile.Name, err)
					}
				} else {
					child := h.Hub.Clone()
					child.Name = alias
					child.Kind = "openbot"
					child.Role = "hermes"
					child.HostID = hostID
					child.AgentID = agentID
					child.StateDir = childStateDir
					if err := child.SavePeerID(winner.ID); err != nil && firstErr == nil {
						firstErr = fmt.Errorf("persist Hermes child %q state: %w", profile.Name, err)
					}
				}
			}
			continue
		}
		if listErr != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("list peers before registering Hermes child %q: %w", profile.Name, listErr)
			}
			continue
		}
		alias := preferred
		if usedAliases[strings.ToLower(alias)] {
			alias = fallback
		}
		childStateDir := filepath.Join(h.Hub.StateDir, "children", profile.Name)
		if err := config.SecureDir(childStateDir); err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		registerChild := func(name string) (string, error) {
			child := h.Hub.Clone()
			child.Name = name
			child.Kind = "openbot"
			child.Role = "hermes"
			child.HostID = hostID
			child.AgentID = agentID
			child.PID = 0
			child.Agents = nil
			child.StateDir = childStateDir
			child.Summary = strings.TrimSpace(profile.DisplayName + " Hermes bot")
			return registerHermesChildPeer(ctx, child, name)
		}
		childID, err := registerChild(alias)
		if err != nil && hub.IsHTTPStatus(err, 409) && alias != fallback {
			childID, err = registerChild(fallback)
		}
		if err != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("register Hermes child %q: %w", profile.Name, err)
			}
			continue
		}
		h.mu.Lock()
		h.children[profile.Name] = childID
		h.mu.Unlock()
		usedAliases[strings.ToLower(alias)] = true
	}
	if hb, err := h.heartbeatWithID(ctx, hostID); err == nil {
		h.updateServed(hb.ServedPeers)
	}
	return firstErr
}

func (h *DynamicHermesHost) RefreshProfiles(ctx context.Context) error {
	if h.DiscoverProfiles == nil {
		return h.reconcileChildren(ctx)
	}
	profiles, err := h.DiscoverProfiles(ctx)
	if err != nil {
		return err
	}
	h.SetProfiles(profiles)
	h.mu.Lock()
	h.lastProfileRescan = time.Now()
	h.mu.Unlock()
	if id := h.PeerID(); id != "" {
		if _, err := h.heartbeatWithID(ctx, id); err != nil {
			return err
		}
	}
	return h.reconcileChildren(ctx)
}

func (h *DynamicHermesHost) refreshProfilesDue(ctx context.Context) {
	interval := h.ProfileRescanInterval
	if interval <= 0 {
		interval = DefaultHermesProfileRescanSeconds
	}
	h.mu.RLock()
	last := h.lastProfileRescan
	h.mu.RUnlock()
	if !last.IsZero() && time.Since(last) < interval {
		return
	}
	if err := h.RefreshProfiles(ctx); err != nil {
		h.log("Hermes profile refresh failed: " + err.Error())
	}
}

func (h *DynamicHermesHost) defaultProfile() string {
	profiles := h.ProfilesSnapshot()
	if len(profiles) == 0 {
		return "default"
	}
	for _, profile := range profiles {
		if profile.Name == "default" {
			return "default"
		}
	}
	return profiles[0].Name
}

func (h *DynamicHermesHost) resolveTarget(toID string) (string, string) {
	toID = strings.TrimSpace(toID)
	hostID := h.PeerID()
	if toID != "" && toID != hostID {
		h.mu.RLock()
		if peer, ok := h.served[toID]; ok && strings.HasPrefix(peer.AgentID, "hermes:") {
			profile := strings.TrimPrefix(peer.AgentID, "hermes:")
			h.mu.RUnlock()
			return profile, toID
		}
		for profile, peerID := range h.children {
			if peerID == toID {
				h.mu.RUnlock()
				return profile, toID
			}
		}
		h.mu.RUnlock()
	}
	return h.defaultProfile(), hostID
}

func (h *DynamicHermesHost) profileForPeer(peerID string) string {
	peerID = strings.TrimSpace(peerID)
	if peerID == "" {
		return ""
	}
	if peerID == h.PeerID() {
		return h.defaultProfile()
	}
	h.mu.RLock()
	defer h.mu.RUnlock()
	for profile, childID := range h.children {
		if childID == peerID {
			return profile
		}
	}
	if peer, ok := h.served[peerID]; ok && strings.HasPrefix(peer.AgentID, "hermes:") {
		return strings.TrimPrefix(peer.AgentID, "hermes:")
	}
	return ""
}

func (h *DynamicHermesHost) claimMessage(m hub.Message) bool {
	ids := messageIDs(m)
	if len(ids) == 0 {
		return true
	}
	h.inflightMu.Lock()
	defer h.inflightMu.Unlock()
	for _, id := range ids {
		if h.inflight[id] {
			return false
		}
	}
	for _, id := range ids {
		h.inflight[id] = true
	}
	return true
}

func (h *DynamicHermesHost) releaseMessage(m hub.Message) {
	h.inflightMu.Lock()
	for _, id := range messageIDs(m) {
		delete(h.inflight, id)
	}
	h.inflightMu.Unlock()
}

func (h *DynamicHermesHost) enqueueMessage(ctx context.Context, m hub.Message) {
	if disp := h.ensureAsyncDispatcher(); disp != nil {
		_ = disp.HandleMessages(ctx, []hub.Message{m})
		return
	}
	profile, responder := h.resolveTarget(m.ToID)
	if profile == "" || responder == "" {
		h.releaseMessage(m)
		return
	}
	item := hermesQueuedMessage{message: m, profile: profile, responder: responder}
	h.queuesMu.Lock()
	q := h.queues[profile]
	if q == nil {
		q = &hermesProfileQueue{}
		h.queues[profile] = q
	}
	h.queuesMu.Unlock()
	q.mu.Lock()
	q.items = append(q.items, item)
	if !q.running {
		q.running = true
		h.turnsWG.Add(1)
		go h.drainProfileQueue(ctx, profile, q)
	}
	q.mu.Unlock()
}

func (h *DynamicHermesHost) drainProfileQueue(ctx context.Context, profile string, q *hermesProfileQueue) {
	defer h.turnsWG.Done()
	for {
		q.mu.Lock()
		if len(q.items) == 0 {
			q.running = false
			q.mu.Unlock()
			return
		}
		item := q.items[0]
		q.items = q.items[1:]
		q.mu.Unlock()
		h.processQueuedMessage(ctx, item)
	}
}

func hermesProgressActivityDetail(stage, detail string) string {
	detail = strings.TrimSpace(detail)
	if detail == "" {
		detail = strings.TrimSpace(stage)
	}
	if detail == "" {
		return "Thinking..."
	}
	if strings.HasPrefix(strings.ToLower(stage), "tool.") {
		return "Running " + detail + "..."
	}
	return detail
}

func hermesErrorReplyText(err error) string {
	if errors.Is(err, context.Canceled) {
		return "⏹ [Hermes] 현재 작업을 중단했습니다."
	}
	return "⚠️ [Hermes] 처리 중 오류: " + err.Error()
}

func (h *DynamicHermesHost) processQueuedMessage(ctx context.Context, item hermesQueuedMessage) {
	m := item.message
	defer h.releaseMessage(m)
	profile := canonicalHermesProfileName(item.profile)
	responder := strings.TrimSpace(item.responder)
	if responder == "" {
		responder = h.PeerID()
	}
	localFiles := append([]string(nil), m.LocalFiles...)
	downloadErr := ""
	if len(m.Attachments) > 0 && len(localFiles) == 0 {
		files, err := h.Hub.DownloadAttachments(ctx, m)
		localFiles = files
		if err != nil {
			downloadErr = err.Error()
			h.log("Hermes attachment download failed: " + err.Error())
		}
	}
	var activityLease *ActivityLease
	if h.Activity != nil && responder != "" {
		activityLease = h.Activity.Begin(ctx, responder, "Thinking...")
		defer h.Activity.End(context.Background(), activityLease)
	} else {
		_, _ = h.Hub.SetActivityAs(ctx, responder, "working", "Thinking...")
	}
	turnTimeout := h.TurnTimeout
	if turnTimeout <= 0 {
		turnTimeout = DefaultHermesTurnTimeout
	}
	turnCtx, cancel := context.WithTimeout(ctx, turnTimeout)
	h.activeMu.Lock()
	h.activeCancels[profile] = cancel
	h.activeMu.Unlock()
	defer func() {
		cancel()
		h.activeMu.Lock()
		delete(h.activeCancels, profile)
		h.activeMu.Unlock()
	}()
	prompt := FormatHermesPrompt(m, localFiles, downloadErr)
	if h.Client != nil && h.Hub != nil && h.Hub.StateDir != "" {
		h.Client.ensureStateDir(h.Hub.StateDir)
	}
	var lastActivity time.Time
	result, runErr := h.Client.RunTurn(turnCtx, HermesTurnRequest{
		Profile: profile, Input: prompt, FilePaths: localFiles, MessageID: m.ID, RoomID: m.RoomID, Timeout: turnTimeout,
	}, func(stage, detail string) {
		if activityLease != nil {
			h.Activity.Update(responder, hermesProgressActivityDetail(stage, detail))
			return
		}
		if time.Since(lastActivity) < 2*time.Second {
			return
		}
		lastActivity = time.Now()
		_, _ = h.Hub.SetActivityAs(ctx, responder, "working", hermesProgressActivityDetail(stage, detail))
	})
	var mediaPaths []string
	if result != nil {
		mediaPaths = append([]string(nil), result.MediaPaths...)
	}
	if len(mediaPaths) > 0 {
		defer removeHermesTempFiles(mediaPaths)
	}
	replyText := ""
	if result != nil {
		replyText = result.Text
	}
	if runErr != nil {
		replyText = hermesErrorReplyText(runErr)
		mediaPaths = nil
	}
	if _, err := h.Hub.SendMessageAsReply(ctx, responder, m.FromID, AsyncReplyRoom(ctx, m.RoomID), m.ID, replyText, false, mediaPaths); err != nil {
		h.log("Hermes reply delivery failed: " + err.Error())
	}
	if activityLease == nil {
		_, _ = h.Hub.SetActivityAs(context.Background(), responder, "idle", "")
	}
	for _, id := range messageIDs(m) {
		_ = h.Hub.MarkMessageDelivered(context.Background(), id)
	}
}

type hermesSyncMessageHandler struct {
	host *DynamicHermesHost
}

func (s *hermesSyncMessageHandler) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		profile, responder := s.host.resolveTarget(m.ToID)
		if profile == "" || responder == "" {
			s.host.releaseMessage(m)
			continue
		}
		s.host.processQueuedMessage(ctx, hermesQueuedMessage{message: m, profile: profile, responder: responder})
	}
	return nil
}

func (s *hermesSyncMessageHandler) Interrupt(reason string) {
	s.host.interruptActiveRuns()
}

func (h *DynamicHermesHost) ensureAsyncDispatcher() *AsyncDispatcher {
	if !h.Async.Enabled {
		return nil
	}
	h.queuesMu.Lock()
	defer h.queuesMu.Unlock()
	if h.dispatcher == nil {
		cfg := h.Async
		cfg.Enabled = true
		if cfg.Hub == nil {
			cfg.Hub = h.Hub
		}
		if cfg.Activity == nil {
			cfg.Activity = h.Activity
		}
		if cfg.Logger == nil {
			cfg.Logger = h.Logger
		}
		if cfg.ResponderID == nil {
			cfg.ResponderID = func(m hub.Message) string {
				_, responder := h.resolveTarget(m.ToID)
				return responder
			}
		}
		h.dispatcher = NewAsyncDispatcher(&hermesSyncMessageHandler{host: h}, cfg)
	}
	return h.dispatcher
}

func (h *DynamicHermesHost) WaitForTurns() {
	h.turnsWG.Wait()
	h.queuesMu.Lock()
	disp := h.dispatcher
	h.queuesMu.Unlock()
	if disp != nil {
		disp.Wait()
	}
}

func (h *DynamicHermesHost) interruptProfile(profile string) {
	profile = canonicalHermesProfileName(profile)
	h.activeMu.Lock()
	cancel := h.activeCancels[profile]
	h.activeMu.Unlock()
	if cancel != nil {
		cancel()
	}
	if h.Client != nil {
		ctx, cancelStop := context.WithTimeout(context.Background(), 3*time.Second)
		if err := h.Client.StopActiveRun(ctx, profile); err != nil {
			h.log("Hermes stop run failed: " + err.Error())
		}
		cancelStop()
	}
}

func (h *DynamicHermesHost) interruptPeer(peerID string) {
	profile := h.profileForPeer(peerID)
	if profile == "" {
		profile = h.defaultProfile()
	}
	h.interruptProfile(profile)
}

func (h *DynamicHermesHost) interruptActiveRuns() {
	h.activeMu.Lock()
	cancels := make([]context.CancelFunc, 0, len(h.activeCancels))
	for _, cancel := range h.activeCancels {
		cancels = append(cancels, cancel)
	}
	h.activeMu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
	if h.Client != nil {
		for _, profile := range h.ProfilesSnapshot() {
			ctx, cancelStop := context.WithTimeout(context.Background(), 3*time.Second)
			_ = h.Client.StopActiveRun(ctx, profile.Name)
			cancelStop()
		}
	}
}

func (h *DynamicHermesHost) Interrupt(reason string) {
	h.queuesMu.Lock()
	disp := h.dispatcher
	h.queuesMu.Unlock()
	if disp != nil {
		disp.Interrupt(reason)
		return
	}
	h.interruptActiveRuns()
}

func (h *DynamicHermesHost) processInterruptSeq(peerID string, seq int64) bool {
	if seq <= 0 {
		return false
	}
	if peerID == "" {
		peerID = h.PeerID()
	}
	h.mu.Lock()
	if seq <= h.interruptSeqs[peerID] {
		h.mu.Unlock()
		return false
	}
	h.interruptSeqs[peerID] = seq
	h.mu.Unlock()
	h.interruptPeer(peerID)
	return true
}

func (h *DynamicHermesHost) handleHubInterrupts(resp *hub.PollResponse) {
	if resp == nil {
		return
	}
	if resp.InterruptSeq > 0 {
		h.processInterruptSeq(h.PeerID(), resp.InterruptSeq)
	}
	for peerID, seq := range resp.Interrupts {
		h.processInterruptSeq(peerID, seq)
	}
}

func (h *DynamicHermesHost) PollOnce(ctx context.Context) (int, error) {
	if h.PeerID() == "" {
		return 0, errors.New("Hermes host is not registered")
	}
	resp, err := h.Hub.PollInbox(ctx, true, false, true)
	if err != nil {
		return 0, err
	}
	if resp.Reregister {
		_ = h.Hub.ClearPeerID()
		if err := h.Register(ctx); err != nil {
			return 0, err
		}
		return 0, nil
	}
	h.handleHubInterrupts(resp)
	queued := 0
	for _, m := range resp.Messages {
		if len(m.CoalescedIDs) == 0 && m.ID != 0 {
			m.CoalescedIDs = []int64{m.ID}
		}
		if hub.IsInterruptText(m.Text) {
			h.interruptPeer(m.ToID)
			for _, id := range messageIDs(m) {
				_ = h.Hub.MarkMessageDelivered(ctx, id)
			}
			continue
		}
		if !h.claimMessage(m) {
			continue
		}
		h.enqueueMessage(ctx, m)
		queued++
	}
	return queued, nil
}

func (h *DynamicHermesHost) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		if len(m.CoalescedIDs) == 0 && m.ID != 0 {
			m.CoalescedIDs = []int64{m.ID}
		}
		if h.claimMessage(m) {
			h.enqueueMessage(ctx, m)
		}
	}
	return nil
}

func (h *DynamicHermesHost) handleEvent(ev hub.Event) bool {
	peerID, seq, typ := ev.InterruptPayload()
	if ev.Name == "wake" && typ != "interrupt" {
		select {
		case h.wakeCh <- struct{}{}:
		default:
		}
	}
	switch ev.Name {
	case "revoked":
		_ = h.Hub.ClearPeerID()
		return false
	case "peer_update_requested":
		if h.UpdateRequestWithClient != nil {
			go h.UpdateRequestWithClient(h.Hub)
		} else if h.UpdateRequest != nil {
			go h.UpdateRequest()
		}
		select {
		case h.wakeCh <- struct{}{}:
		default:
		}
	case "interrupt":
		if seq > 0 {
			h.processInterruptSeq(peerID, seq)
		} else {
			h.interruptPeer(peerID)
		}
		select {
		case h.wakeCh <- struct{}{}:
		default:
		}
	case "wake":
		if typ == "interrupt" {
			if seq > 0 {
				h.processInterruptSeq(peerID, seq)
			} else {
				h.interruptPeer(peerID)
			}
		}
	}
	return true
}

func (h *DynamicHermesHost) Heartbeat(ctx context.Context) error {
	id := h.PeerID()
	if id == "" {
		return errors.New("Hermes host is not registered")
	}
	resp, err := h.heartbeatWithID(ctx, id)
	if err != nil {
		return err
	}
	if resp.Reregister {
		_ = h.Hub.ClearPeerID()
		return h.Register(ctx)
	}
	if resp.UpdateRequested {
		if h.UpdateRequestWithClient != nil {
			h.UpdateRequestWithClient(h.Hub)
		} else if h.UpdateRequest != nil {
			h.UpdateRequest()
		}
	}
	return nil
}

func (h *DynamicHermesHost) Run(ctx context.Context, poll, hbInterval time.Duration) error {
	if poll <= 0 {
		poll = 5 * time.Second
	}
	if hbInterval <= 0 {
		hbInterval = 30 * time.Second
	}
	if err := h.Register(ctx); err != nil {
		return err
	}
	runCtx, cancel := context.WithCancel(ctx)
	streamFn := h.streamEventsFn
	if streamFn == nil {
		streamFn = h.Hub.StreamEvents
	}
	sse := newSSESupervisor(streamFn, h.sseMinBackoff, h.sseMaxBackoff)
	var bgWG sync.WaitGroup
	sseErr := make(chan error, 1)
	bgWG.Add(1)
	go func() {
		defer bgWG.Done()
		err := sse.Run(runCtx, h.PeerID, h.handleEvent, cancel)
		if err != nil && !errors.Is(err, context.Canceled) {
			select {
			case sseErr <- err:
			default:
			}
		}
	}()
	wakeInterval := h.WakeCheckInterval
	if wakeInterval <= 0 {
		wakeInterval = DefaultWakeCheckInterval
	}
	wakeThreshold := h.WakeJumpThreshold
	if wakeThreshold <= 0 {
		wakeThreshold = DefaultWakeJumpThreshold
	}
	ww := NewWakeWatch(wakeInterval, wakeThreshold, nil, nil)
	sysWakeCh := make(chan time.Duration, 1)
	bgWG.Add(1)
	go func() {
		defer bgWG.Done()
		ww.Run(runCtx, func(jump time.Duration) {
			h.log(formatWakeLog(jump))
			sse.ResetForWake()
			select {
			case sysWakeCh <- jump:
			default:
			}
			if h.OnWake != nil {
				h.OnWake(jump)
			}
		})
	}()
	defer func() {
		cancel()
		h.Interrupt("shutdown")
		h.WaitForTurns()
		bgWG.Wait()
		if !h.SkipUnregisterOnExit {
			_, _ = h.Hub.Unregister(context.Background(), h.PeerID())
		}
	}()
	pollTicker := time.NewTicker(poll)
	hbTicker := time.NewTicker(hbInterval)
	rescanInterval := h.ProfileRescanInterval
	if rescanInterval <= 0 {
		rescanInterval = DefaultHermesProfileRescanSeconds
	}
	routineInterval := h.RoutinePollInterval
	if routineInterval <= 0 {
		routineInterval = DefaultHermesRoutinePollInterval
	}
	rescanTicker := time.NewTicker(rescanInterval)
	routineTicker := time.NewTicker(routineInterval)
	defer pollTicker.Stop()
	defer hbTicker.Stop()
	defer rescanTicker.Stop()
	defer routineTicker.Stop()
	if err := h.Heartbeat(runCtx); err != nil && runCtx.Err() == nil {
		h.log("initial Hermes heartbeat error: " + err.Error())
	}
	if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
		h.log("initial Hermes poll error: " + err.Error())
	}
	if sent := h.PollRoutineResults(runCtx); sent > 0 {
		h.log(fmt.Sprintf("proactively reported %d Hermes routine result(s)", sent))
	}
	for {
		if runCtx.Err() != nil {
			return nil
		}
		select {
		case <-runCtx.Done():
			return nil
		case err := <-sseErr:
			if hub.IsHTTPStatus(err, 410) || strings.Contains(err.Error(), "410") {
				return err
			}
		case <-sysWakeCh:
			if err := h.Heartbeat(runCtx); err != nil && runCtx.Err() == nil {
				h.log("wake Hermes heartbeat error: " + err.Error())
			}
			if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
				h.log("wake Hermes poll error: " + err.Error())
			}
			pollTicker.Reset(poll)
			hbTicker.Reset(hbInterval)
		case <-h.wakeCh:
			if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
				h.log("wake Hermes poll error: " + err.Error())
			}
		case <-pollTicker.C:
			if _, err := h.PollOnce(runCtx); err != nil && runCtx.Err() == nil {
				h.log("Hermes poll error: " + err.Error())
			}
		case <-hbTicker.C:
			if err := h.Heartbeat(runCtx); err != nil && runCtx.Err() == nil {
				h.log("Hermes heartbeat error: " + err.Error())
			}
		case <-rescanTicker.C:
			h.refreshProfilesDue(runCtx)
		case <-routineTicker.C:
			if sent := h.PollRoutineResults(runCtx); sent > 0 {
				h.log(fmt.Sprintf("proactively reported %d Hermes routine result(s)", sent))
			}
		}
	}
}

func RunDynamicHermesHost(ctx context.Context, base *hub.Client, client *HermesClient, poll, hbInterval time.Duration, hooks HostHooks) error {
	if base == nil {
		return errors.New("hub client is required")
	}
	hostClient := base.Clone()
	hostClient.Kind = "openbot-host"
	hostClient.Role = "hermes"
	hostClient.PID = 0
	var profiles []HermesProfile
	if client != nil {
		profiles = client.Profiles()
	}
	host := NewDynamicHermesHost(hostClient, client, hostClient.Name, profiles...)
	host.Activity = hooks.Activity
	host.Async = hooks.Async
	host.UpdateRequest = hooks.UpdateRequest
	host.UpdateRequestWithClient = hooks.UpdateRequestWithClient
	return host.Run(ctx, poll, hbInterval)
}
