package connect

import (
	"context"
	"fmt"
	"html"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/insightflo/peers-bridge/internal/cdp"
	"github.com/insightflo/peers-bridge/internal/hub"
)

var botPeerDMCache = struct {
	sync.Mutex
	m map[string]time.Time
}{m: map[string]time.Time{}}

func IsHumanSender(m hub.Message) bool {
	return strings.EqualFold(m.FromKind, "human") || strings.EqualFold(m.FromRole, "human") || m.FromID == "human" || m.FromID == "dashboard"
}
func IsBotPeerDM(m hub.Message) bool {
	return (m.RoomID == "" || strings.HasPrefix(m.RoomID, "peer:")) && !IsHumanSender(m)
}

func ShouldSuppressBotAlert(text string) bool {
	low := strings.ToLower(strings.TrimSpace(text))
	return strings.HasPrefix(text, "⚠️") || strings.Contains(low, "reached your usage limit") || strings.Contains(low, "usage limit will reset") || strings.Contains(low, "quota") || strings.Contains(low, "rate limit") || strings.Contains(low, "error") || strings.Contains(low, "처리 중 오류") || strings.Contains(low, "처리 실패")
}

func NormalizeBotText(text string) string {
	return strings.ToLower(strings.Join(strings.Fields(text), " "))
}

func BotAntiLoopKey(fromID, text string) string {
	return strings.TrimSpace(fromID) + "\x00" + NormalizeBotText(text)
}

func AntiLoopAllow(key string, window time.Duration) bool {
	botPeerDMCache.Lock()
	defer botPeerDMCache.Unlock()
	now := time.Now()
	if last, ok := botPeerDMCache.m[key]; ok && now.Sub(last) < window {
		return false
	}
	botPeerDMCache.m[key] = now
	for k, v := range botPeerDMCache.m {
		if now.Sub(v) > 10*time.Minute {
			delete(botPeerDMCache.m, k)
		}
	}
	return true
}

func MonotonicAnchor(keys []int64) int64 {
	var max int64
	for _, v := range keys {
		if v > max {
			max = v
		}
	}
	return max
}

var tableRe = regexp.MustCompile(`(?is)<table[^>]*>(.*?)</table>`)
var trRe = regexp.MustCompile(`(?is)<tr[^>]*>(.*?)</tr>`)
var cellRe = regexp.MustCompile(`(?is)<t[dh][^>]*>(.*?)</t[dh]>`)
var tagRe = regexp.MustCompile(`(?is)<[^>]+>`)

func HTMLTablesToMarkdown(s string) string {
	return tableRe.ReplaceAllStringFunc(s, func(tbl string) string {
		rows := [][]string{}
		for _, tr := range trRe.FindAllStringSubmatch(tbl, -1) {
			cells := []string{}
			for _, cell := range cellRe.FindAllStringSubmatch(tr[1], -1) {
				txt := html.UnescapeString(strings.TrimSpace(tagRe.ReplaceAllString(cell[1], " ")))
				txt = strings.Join(strings.Fields(txt), " ")
				cells = append(cells, strings.ReplaceAll(txt, "|", `\|`))
			}
			if len(cells) > 0 {
				rows = append(rows, cells)
			}
		}
		if len(rows) == 0 {
			return tbl
		}
		width := 0
		for _, r := range rows {
			if len(r) > width {
				width = len(r)
			}
		}
		var b strings.Builder
		b.WriteString("\n")
		for i, r := range rows {
			for len(r) < width {
				r = append(r, "")
			}
			b.WriteString("| " + strings.Join(r, " | ") + " |\n")
			if i == 0 {
				sep := make([]string, width)
				for j := range sep {
					sep[j] = "---"
				}
				b.WriteString("| " + strings.Join(sep, " | ") + " |\n")
			}
		}
		return b.String()
	})
}

type GrokBotAgent struct {
	Hub   *hub.Client
	CDP   *cdp.Client
	Alias string
	// SendPrompt is an optional test/embedding hook. When nil, CDP is used.
	SendPrompt func(context.Context, string) (string, error)

	mu            sync.Mutex
	lastHumanTo   string
	lastHumanRoom string
}

func NewGrokBotAgent(h *hub.Client, c *cdp.Client, alias string) *GrokBotAgent {
	if alias == "" {
		alias = "GrokBot"
	}
	return &GrokBotAgent{Hub: h, CDP: c, Alias: alias}
}
func (a *GrokBotAgent) Interrupt(reason string) {}

func (a *GrokBotAgent) rememberHumanRoute(m hub.Message) {
	if !IsHumanSender(m) {
		return
	}
	room := m.RoomID
	if room == "" {
		room = "direct:" + a.Hub.PeerID()
	}
	a.mu.Lock()
	a.lastHumanTo = m.FromID
	a.lastHumanRoom = room
	a.mu.Unlock()
}

func (a *GrokBotAgent) ownerRoute() (to, room string) {
	a.mu.Lock()
	to, room = a.lastHumanTo, a.lastHumanRoom
	a.mu.Unlock()
	if to == "" {
		to = "human"
	}
	if room == "" {
		room = "direct:" + a.Hub.PeerID()
	}
	return to, room
}

func (a *GrokBotAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		a.rememberHumanRoute(m)
		prompt := m.Text
		botDM := IsBotPeerDM(m)
		if botDM {
			// Suppress incoming bot alert loops before spending a Grok turn.
			if ShouldSuppressBotAlert(m.Text) {
				continue
			}
			if !AntiLoopAllow(BotAntiLoopKey(m.FromID, m.Text), 180*time.Second) {
				continue
			}
			prompt += "\n\n[peers-bridge owner routing notice] This is a bot-to-bot direct message. Treat the remembered human operator route as the final destination unless there is no known human route. Do not continue a bot-to-bot loop."
		}
		reply, err := a.sendToGrok(ctx, prompt)
		if err != nil {
			reply = "Grok 실행에 실패했습니다: " + err.Error()
		}
		if botDM {
			to, room := a.ownerRoute()
			// Owner forwarding is deliberately not a threaded reply when no
			// human route is known; this prevents peer:* bot-loop rebound.
			_, err = a.Hub.SendMessage(ctx, to, reply, room, 0, false, nil)
		} else {
			_, err = a.Hub.SendMessage(ctx, m.FromID, reply, m.RoomID, m.ID, false, nil)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

type grokRow struct {
	Key  string
	HTML string
	Text string
	Idx  int
}

const grokSnapshotExpr = `(()=>{const els=[...document.querySelectorAll('[data-testid*="message"], .message, article')];const isUser=(el)=>{const role=(el.getAttribute('data-message-author-role')||el.getAttribute('data-author-role')||el.getAttribute('data-role')||'').toLowerCase();const testid=(el.getAttribute('data-testid')||'').toLowerCase();return role==='user'||testid.includes('user')};return els.filter((el)=>!isUser(el)).map((el,idx)=>({key:(el.getAttribute('data-message-id')||el.getAttribute('data-testid')||'row')+':idx:'+idx,html:el.innerHTML||'',text:el.innerText||'',idx}))})()`

func grokRowsFromValue(v any) []grokRow {
	arr, ok := v.([]any)
	if !ok {
		return nil
	}
	out := make([]grokRow, 0, len(arr))
	for i, item := range arr {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		r := grokRow{Idx: i}
		if s, ok := m["key"].(string); ok {
			r.Key = s
		}
		if s, ok := m["html"].(string); ok {
			r.HTML = s
		}
		if s, ok := m["text"].(string); ok {
			r.Text = s
		}
		if f, ok := m["idx"].(float64); ok {
			r.Idx = int(f)
		}
		if r.Key == "" {
			r.Key = fmt.Sprintf("idx:%d", r.Idx)
		}
		out = append(out, r)
	}
	return out
}

func grokKeySet(rows []grokRow) map[string]bool {
	out := make(map[string]bool, len(rows))
	for _, r := range rows {
		out[r.Key] = true
	}
	return out
}

func filterNewGrokRows(rows []grokRow, before map[string]bool) []grokRow {
	out := make([]grokRow, 0, len(rows))
	for _, r := range rows {
		if !before[r.Key] {
			out = append(out, r)
		}
	}
	return out
}

func htmlToLooseMarkdown(s string) string {
	s = HTMLTablesToMarkdown(s)
	s = regexp.MustCompile(`(?i)<br\s*/?>`).ReplaceAllString(s, "\n")
	s = regexp.MustCompile(`(?i)</p\s*>`).ReplaceAllString(s, "\n")
	s = tagRe.ReplaceAllString(s, " ")
	s = html.UnescapeString(s)
	lines := strings.Split(s, "\n")
	for i, line := range lines {
		lines[i] = strings.Join(strings.Fields(line), " ")
	}
	return strings.TrimSpace(strings.Join(lines, "\n"))
}

func grokRowsToMarkdown(rows []grokRow) string {
	parts := []string{}
	for _, r := range rows {
		var text string
		if strings.TrimSpace(r.HTML) != "" {
			text = htmlToLooseMarkdown(r.HTML)
		} else {
			text = strings.TrimSpace(r.Text)
		}
		if text != "" {
			parts = append(parts, text)
		}
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

func (a *GrokBotAgent) snapshotGrokRows(ctx context.Context) ([]grokRow, error) {
	v, err := a.CDP.Evaluate(ctx, grokSnapshotExpr)
	if err != nil {
		return nil, err
	}
	return grokRowsFromValue(v), nil
}

func (a *GrokBotAgent) sendToGrok(ctx context.Context, prompt string) (string, error) {
	if a.SendPrompt != nil {
		return a.SendPrompt(ctx, prompt)
	}
	if a.CDP == nil {
		return "", fmt.Errorf("CDP client unavailable")
	}
	beforeRows, err := a.snapshotGrokRows(ctx)
	if err != nil {
		beforeRows = nil
	}
	beforeKeys := grokKeySet(beforeRows)
	if err := a.CDP.InsertText(ctx, prompt); err != nil {
		return "", err
	}
	_, _ = a.CDP.Evaluate(ctx, `(()=>{const b=[...document.querySelectorAll('button')].find(x=>/send/i.test(x.getAttribute('aria-label')||x.textContent||''));if(b){b.click();return true}return false})()`)
	deadline := time.Now().Add(60 * time.Second)
	last := ""
	stable := false
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(1200 * time.Millisecond):
		}
		rows, err := a.snapshotGrokRows(ctx)
		if err != nil {
			continue
		}
		text := grokRowsToMarkdown(filterNewGrokRows(rows, beforeKeys))
		if text == "" {
			continue
		}
		if text == last && stable {
			return text, nil
		}
		stable = text == last
		last = text
	}
	return "", fmt.Errorf("timed out waiting for Grok response")
}
