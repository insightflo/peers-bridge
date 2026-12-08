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
	low := strings.ToLower(text)
	return strings.Contains(low, "quota") || strings.Contains(low, "rate limit") || strings.Contains(low, "error")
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
	Hub            *hub.Client
	CDP            *cdp.Client
	Alias          string
	mu             sync.Mutex
	humanRoutes    map[string][2]string
	lastBeforeKeys int64
}

func NewGrokBotAgent(h *hub.Client, c *cdp.Client, alias string) *GrokBotAgent {
	if alias == "" {
		alias = "GrokBot"
	}
	return &GrokBotAgent{Hub: h, CDP: c, Alias: alias, humanRoutes: map[string][2]string{}}
}
func (a *GrokBotAgent) Interrupt(reason string) {}

func (a *GrokBotAgent) HandleMessages(ctx context.Context, msgs []hub.Message) error {
	for _, m := range msgs {
		if IsHumanSender(m) {
			a.mu.Lock()
			a.humanRoutes[m.FromID] = [2]string{m.FromID, m.RoomID}
			a.mu.Unlock()
		}
		prompt := m.Text
		botDM := IsBotPeerDM(m)
		if botDM {
			if !AntiLoopAllow(fmt.Sprintf("dm:%s:%d", m.FromID, m.ID), 180*time.Second) {
				continue
			}
			prompt += "\n\n[peers-bridge owner routing notice] This is a bot-to-bot direct message. Treat the remembered human operator route as the final destination unless there is no known human route. Do not continue a bot-to-bot loop."
		}
		reply, err := a.sendToGrok(ctx, prompt)
		if err != nil {
			reply = "Grok 실행에 실패했습니다: " + err.Error()
		}
		if botDM && ShouldSuppressBotAlert(reply) {
			continue
		}
		if botDM {
			a.mu.Lock()
			route, ok := a.humanRoutes[m.FromID]
			a.mu.Unlock()
			to, room := "human", "direct:"+m.FromID
			if ok {
				to, room = route[0], route[1]
			}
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

func (a *GrokBotAgent) sendToGrok(ctx context.Context, prompt string) (string, error) {
	if a.CDP == nil {
		return "", fmt.Errorf("CDP client unavailable")
	}
	if err := a.CDP.InsertText(ctx, prompt); err != nil {
		return "", err
	}
	_, _ = a.CDP.Evaluate(ctx, `(()=>{const b=[...document.querySelectorAll('button')].find(x=>/send/i.test(x.getAttribute('aria-label')||x.textContent||''));if(b){b.click();return true}return false})()`)
	deadline := time.Now().Add(60 * time.Second)
	beforeKeys := a.lastBeforeKeys
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(1500 * time.Millisecond):
		}
		v, err := a.CDP.Evaluate(ctx, `(()=>{const els=[...document.querySelectorAll('[data-testid*="message"], .message, article')];return els.slice(-20).map(x=>x.innerText).join('\n---\n')})()`)
		if err != nil {
			continue
		}
		text, _ := v.(string)
		if strings.TrimSpace(text) != "" {
			a.lastBeforeKeys = MonotonicAnchor([]int64{beforeKeys, time.Now().UnixNano()})
			return HTMLTablesToMarkdown(strings.TrimSpace(text)), nil
		}
	}
	return "", fmt.Errorf("timed out waiting for Grok response")
}
