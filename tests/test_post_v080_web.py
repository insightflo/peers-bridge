"""Post-v0.8.0 Web Track Verification Suite:
1. Muse 4-element custom.peers-bridge surrogate 30s polling watcher + 15s hook prompt (dynamic CEO peer_id) & AppBot mandatory /poll-messages + pre-completion gate
2. Hippo AI 'Get started' 3-part onboarding (#getStartedDialog) + live pure helpers
3. CLI Persistent Daemon Management UI (#hostPopover + #hostCliManagerDialog) + pure helpers
4. Zero-regression security, script syntax, a11y, transition, and WCAG AA contrast contracts.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_js_block(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    end = html.index(end_marker, start)
    return html[start:end]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for JS verification tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class _ButtonCollector(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.buttons_by_id: dict[str, dict[str, str]] = {}

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag.lower() != "button":
            return
        attr_map = {k.lower(): (v or "") for k, v in attrs}
        btn_id = attr_map.get("id", "")
        if btn_id:
            self.buttons_by_id[btn_id] = attr_map


def _parse_hex(color_str: str) -> tuple[int, int, int]:
    m = re.fullmatch(r"#([0-9a-f]{6})", color_str.strip().lower())
    if not m:
        raise AssertionError(f"Expected 6-digit #rrggbb color, got: {color_str!r}")
    h = m.group(1)
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))


def _contrast(fg: tuple[int, int, int], bg: tuple[int, int, int]) -> float:
    def _lum(rgb: tuple[int, int, int]) -> float:
        def _c(v: int) -> float:
            s = v / 255.0
            return s / 12.92 if s <= 0.03928 else ((s + 0.055) / 1.055) ** 2.4

        return 0.2126 * _c(rgb[0]) + 0.7152 * _c(rgb[1]) + 0.0722 * _c(rgb[2])

    l1, l2 = _lum(fg), _lum(bg)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)


def _extract_css_decl(html: str, selector: str, prop: str) -> str:
    m = re.search(rf"{re.escape(selector)}\{{([^}}]+)\}}", html)
    if m is None:
        raise AssertionError(f"Missing CSS rule for selector: {selector!r}")
    pm = re.search(rf"(?:^|;)\s*{re.escape(prop)}\s*:\s*([^;}}]+)", m.group(1))
    if pm is None:
        raise AssertionError(f"Missing CSS property {prop!r} in {selector!r}")
    return pm.group(1).strip()


class PostV080PromptContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_js_block(cls.html, "function cleanSnippetLine", "function buildCloudAgentPrompt")
        cls.cloud_fn = _extract_js_block(cls.html, "function buildCloudAgentPrompt", "let svcGuidePeerId")
        cls.appbot_fn = _extract_js_block(cls.html, "function buildAppBotVaultPrompt", "function mcpFormatCategory")

    def _render_prompts(self, lang_code: str, live_ceo_id: str | None = None) -> dict:
        peers_stub = (
            f"function peers() {{ return [{{ id: {json.dumps(live_ceo_id)}, alias: 'CEO', role: 'human' }}]; }}"
            if live_ceo_id
            else "function peers() { return []; }"
        )
        js = f"""
function text(v) {{ return String(v ?? ''); }}
function shQuote(v) {{ return "'" + text(v).replace(/'/g, "'\\\\''") + "'"; }}
const lang = {json.dumps(lang_code)};
function t(ko, en) {{ return lang === 'en' ? en : ko; }}
var location = {{ origin: 'https://peers.insightflo.si' }};
var effectiveMcpToken = () => 'super-secret-tok123';
{peers_stub}
{self.helpers}
{self.cloud_fn}
{self.appbot_fn}
console.log(JSON.stringify({{
  muse: buildCloudAgentPrompt('Muse', {{ provider: 'muse' }}, {{ peerId: 'muse-1', includeToken: true }}),
  appbotAuth: buildAppBotVaultPrompt('bui-1', '부이', 'https://peers.insightflo.si', true),
  appbotAuthEn: buildAppBotVaultPrompt('bui-1', 'Bui', 'https://peers.insightflo.si', true),
  appbotNoAuth: buildAppBotVaultPrompt('bui-1', 'Bui', 'https://peers.insightflo.si', false),
}}));
"""
        return _run_node_json(js)

    def test_muse_prompt_4_element_30s_polling_15s_hook_and_dynamic_ceo_id(self) -> None:
        # Never hardcode a personal CEO peer ID in dashboard.html source
        self.assertNotIn("c3ibh36n", self.html)
        self.assertNotIn("peers_watch.py", self.html)

        en = self._render_prompts("en")["muse"]
        ko = self._render_prompts("ko")["muse"]
        en_live = self._render_prompts("en", live_ceo_id="ceo-live-99")["muse"]
        ko_live = self._render_prompts("ko", live_ceo_id="ceo-live-99")["muse"]
        hangul = re.compile(r"[\uac00-\ud7a3\u3130-\u318f]")
        self.assertFalse(hangul.search(en), "English Muse prompt must contain zero Hangul")
        self.assertFalse(hangul.search(en_live), "English Muse prompt (live CEO) must contain zero Hangul")

        # Dynamic live CEO peer_id resolution (and fallback to 'human' when absent)
        self.assertIn("peers_api.py send ceo-live-99", en_live)
        self.assertIn("peer_id: ceo-live-99", en_live)
        self.assertIn("peers_api.py send ceo-live-99", ko_live)
        self.assertIn("peer_id: ceo-live-99", ko_live)
        self.assertIn("peers_api.py send human", en)
        self.assertIn("peers_api.py send human", ko)

        for label, prompt in (("en", en), ("ko", ko)):
            with self.subTest(lang=label):
                # Forbidden legacy recommendations, old watcher script, SSE endpoints, & token leaks
                for forbidden in (
                    "super-secret-tok123",
                    "scripts/install.sh",
                    "peers_client.py listen --exec",
                    "CLAUDE_PEERS_BROKER_AUTH=",
                    "~/.peers-bridge/client.env",
                    "peers_watch.py",
                    "/events?id=",
                    "text/event-stream",
                    "peers_api.py listen",
                    "20s safety poll",
                    "20초 safety poll",
                    "5요소",
                    "5-element",
                ):
                    self.assertNotIn(forbidden, prompt)

                # Canonical 4-element 30s polling watcher + 15s hook structure
                for required in (
                    "custom.peers-bridge",
                    "~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py",
                    "CONNECTOR.md",
                    "zero literal token files",
                    "~/.peers-bridge/state.json",
                    "ensure --peer-id=muse-1",
                    "404",
                    "410",
                    "peers_inbox_watch.py",
                    "inbox --peek",
                    "peers_api.py ack",
                    "~/hooks/state/peers-bridge/queue.jsonl",
                    "~/hooks/state/peers-bridge/seen.json",
                    "~/hooks/state/peers-bridge/watch.log",
                    "~/hooks/state/peers-bridge/watcher.pid",
                    "~/hooks/state/peers-bridge/watcher.heartbeat",
                    "peers_api.py heartbeat",
                    "start_new_session=True",
                    "nohup",
                    "sleep 2 && kill -0",
                    "detached",
                    "peers-bridge-inbox",
                    "peers-bridge-watcher",
                    "watchdog cron",
                    "[1/5]",
                    "[2/5]",
                    "[3/5]",
                    "[4/5]",
                    "[5/5]",
                    'to_id: "human"',
                ):
                    self.assertIn(required, prompt)

                # Step 0 secure vault before helper, 30s inbox poll, 30s heartbeat, 15s hook, NO 30m fallback cron
                if label == "en":
                    self.assertIn("0. Token (First — Secure Vault Setup)", prompt)
                    self.assertIn("1s, 2s, 4s", prompt)
                    self.assertIn("every 30s", prompt)
                    self.assertIn("30s heartbeat", prompt)
                    self.assertIn("Do NOT create a 30m fallback `peers-bridge-inbox` cron", prompt)
                    self.assertIn("4-element surrogate connector (30s polling watcher)", prompt)
                    self.assertIn(
                        "- [MANDATORY] Send every approval/confirmation request and completion report to the peers-bridge chat room — never leave it only in your own chat UI.",
                        prompt,
                    )
                else:
                    self.assertIn("0. 토큰 (가장 먼저 — 보안 저장소 설정)", prompt)
                    self.assertIn("1초, 2초, 4초", prompt)
                    self.assertIn("30초마다", prompt)
                    self.assertIn("30초 heartbeat", prompt)
                    self.assertIn("30분 폴백 inbox 크론(`peers-bridge-inbox` 크론)은 만들지 않는다", prompt)
                    self.assertIn("4요소(30초 폴링 워처)", prompt)
                    self.assertIn(
                        "- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.",
                        prompt,
                    )

                step1_line = next((line for line in prompt.splitlines() if "[1/5]" in line), "")
                self.assertIn("ensure --peer-id=muse-1", step1_line)
                step2_line = next((line for line in prompt.splitlines() if "[2/5]" in line), "")
                self.assertIn("peers_inbox_watch.py", step2_line)
                self.assertIn("every 30s" if label == "en" else "30초마다", step2_line)
                self.assertIn("seen.json", step2_line)
                self.assertIn("watch.log", step2_line)
                self.assertIn("watcher.heartbeat", step2_line)
                self.assertIn("30s heartbeat" if label == "en" else "30초 heartbeat", step2_line)
                step3_line = next((line for line in prompt.splitlines() if "[3/5]" in line), "")
                self.assertIn("watcher.heartbeat", step3_line)
                self.assertIn("peers_inbox_watch.py", step3_line)
                self.assertIn("15s" if label == "en" else "15초", step3_line)
                step4_line = next((line for line in prompt.splitlines() if "[4/5]" in line), "")
                self.assertIn("peers_inbox_watch.py", step4_line)
                self.assertIn("5-10m" if label == "en" else "5~10분", step4_line)
                self.assertIn("30m" if label == "en" else "30분", step4_line)

    def test_appbot_prompt_mandatory_routine_step_and_precompletion_gate(self) -> None:
        ko_prompts = self._render_prompts("ko")
        en_prompts = self._render_prompts("en")
        hangul = re.compile(r"[\uac00-\ud7a3\u3130-\u318f]")

        ko_p = ko_prompts["appbotAuth"]
        en_p = en_prompts["appbotAuthEn"]
        self.assertFalse(hangul.search(en_p), "English AppBot prompt must contain zero Hangul")

        # KO mandatory independent step & exact interval policy wording + pre-completion gate
        self.assertNotIn("super-secret-tok123", ko_p)
        self.assertIn("4) [필수] 자동 수신 정기 루틴(/poll-messages) 등록:", ko_p)
        self.assertIn(
            "기본 5분마다(플랫폼 정책상 최소 주기가 더 길면 허용되는 최단 주기 — 예: 부이 15분 — 으로 등록)",
            ko_p,
        )
        for token in ("deduplication", "quiet-on-empty", "coalesce", "room_id", "reply_to_id"):
            self.assertIn(token, ko_p)
        self.assertIn("6) [필수 완료 전 검증 게이트]", ko_p)
        self.assertIn("루틴 이름", ko_p)
        self.assertIn("5분", ko_p)
        self.assertIn("15분", ko_p)
        self.assertIn("활성", ko_p)
        self.assertIn('to_id: "human"', ko_p)
        self.assertIn(
            "- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.",
            ko_p,
        )

        # EN mandatory independent step + pre-completion gate
        self.assertNotIn("super-secret-tok123", en_p)
        self.assertIn("4) [MANDATORY] Register Recurring /poll-messages Routine:", en_p)
        self.assertIn("every 5 minutes by default", en_p)
        self.assertIn("Bui 15 minutes", en_p)
        for token in ("Deduplication", "Quiet-on-empty", "Multi-message coalesce", "room_id", "reply_to_id"):
            self.assertIn(token, en_p)
        self.assertIn("6) [MANDATORY Pre-Completion Verification Gate]", en_p)
        self.assertIn("routine name", en_p)
        self.assertIn("5m/15m", en_p)
        self.assertIn("active status", en_p)
        self.assertIn('to_id: "human"', en_p)
        self.assertIn(
            "- [MANDATORY] Send every approval/confirmation request and completion report to the peers-bridge chat room — never leave it only in your own chat UI.",
            en_p,
        )


class PostV080StaticAndA11yTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_scripts_markers_dialogs_and_endpoints(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        for marker in (
            "// --- R1 UX Pure Helpers ---",
            "// --- End R6-10 UX Pure Helpers ---",
            "// --- Post-v0.8.0 UX Pure Helpers ---",
            "// --- End Post-v0.8.0 UX Pure Helpers ---",
        ):
            self.assertIn(marker, self.html)

        # Anchor ordering preserved
        sv = self.html.index('id="boardSavedViewsBar"')
        ba = self.html.index('id="boardAnalyticsStrip"')
        bf = self.html.index('id="boardFilters"')
        self.assertLess(sv, ba)
        self.assertLess(ba, bf)

        # Exactly 2 script tags passing node --check
        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2)
        node = shutil.which("node")
        if node is not None:
            for idx, script in enumerate(scripts):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

        # Both new dialogs MUST be top-level siblings AFTER #messengerDialog and use .showModal()
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        m_block = self.html[m_start:m_end]
        self.assertNotIn("<dialog", m_block[len('<dialog id="messengerDialog"') :])

        gs_idx = self.html.index('<dialog id="getStartedDialog"')
        hcli_idx = self.html.index('<dialog id="hostCliManagerDialog"')
        self.assertGreater(gs_idx, m_end, "#getStartedDialog must be sibling AFTER #messengerDialog")
        self.assertGreater(hcli_idx, m_end, "#hostCliManagerDialog must be sibling AFTER #messengerDialog")

        gs_open_fn = _extract_js_block(self.html, "function openGetStartedDialog(", "function closeGetStartedDialog(")
        hcli_open_fn = _extract_js_block(
            self.html, "function openHostCliManagerDialog(", "function closeHostCliManagerDialog("
        )
        self.assertIn("dlg.showModal()", gs_open_fn)
        self.assertIn("dlg.showModal()", hcli_open_fn)

        # CLI daemon endpoint & popover button & onboarding skip key
        self.assertIn('id="getStartedBtn"', self.html)
        self.assertIn('id="hostPopoverCliBtn"', self.html)
        self.assertIn("'/api/hosts/' + encodeURIComponent(hostCliHostId) + '/cli-bots'", self.html)
        self.assertIn("peers_bridge.onboardingDismissed", self.html)
        self.assertIn("transform:scaleX(0)", self.html)
        self.assertIn("'scaleX(' + computed.progressRatio", self.html)

    def test_aria_labels_transitions_and_wcag_aa_contrast(self) -> None:
        new_button_ids = [
            "getStartedBtn",
            "gsSkipSetupBtn",
            "gsCloseBtn",
            "gsQuickCreateBtn",
            "gsTabAll",
            "gsTabCloud",
            "gsTabCli",
            "gsTabAppbot",
            "hostPopoverCliBtn",
            "hostPopoverInspect",
            "hostCliCloseBtn",
            "hostCliAddManualBtn",
            "hostCliCancelBtn",
            "hostCliSaveBtn",
        ]
        for bid in new_button_ids:
            with self.subTest(button_id=bid):
                self.assertIn(bid, self.buttons_by_id)
                self.assertTrue(self.buttons_by_id[bid].get("aria-label", "").strip(), f"Missing aria-label on #{bid}")

        # Compositor-only transitions <= 180ms after R2 UX Polish
        r2_start = self.html.index("/* --- R2 UX Polish:")
        style_end = self.html.index("</style>", r2_start)
        css_tail = self.html[r2_start:style_end]
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", css_tail):
            self.assertNotRegex(m.group(1), r"\b(width|height|left|right|top|bottom|margin|padding|all)\b")
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 180)

        # WCAG AA >= 4.5:1 on every new dark & light surface/badge/button
        contrast_pairs = [
            (".get-started-btn", "color", "background"),
            (':root[data-theme="light"] .get-started-btn', "color", "background"),
            ("dialog.gs-dialog", "color", "background"),
            (':root[data-theme="light"] dialog.gs-dialog', "color", "background"),
            (".gs-panel", "color", "background"),
            (':root[data-theme="light"] .gs-panel', "color", "background"),
            (".gs-progress-count", "color", "background"),
            (':root[data-theme="light"] .gs-progress-count', "color", "background"),
            (".gs-step", "color", "background"),
            (':root[data-theme="light"] .gs-step', "color", "background"),
            (".gs-step.is-active", "color", "background"),
            (':root[data-theme="light"] .gs-step.is-active', "color", "background"),
            (".gs-step.is-done", "color", "background"),
            (':root[data-theme="light"] .gs-step.is-done', "color", "background"),
            (".gs-step-act", "color", "background"),
            (':root[data-theme="light"] .gs-step-act', "color", "background"),
            (".gs-chip", "color", "background"),
            (':root[data-theme="light"] .gs-chip', "color", "background"),
            (".gs-chip.is-amber", "color", "background"),
            (':root[data-theme="light"] .gs-chip.is-amber', "color", "background"),
            (".gs-chip.is-online", "color", "background"),
            (':root[data-theme="light"] .gs-chip.is-online', "color", "background"),
            (".gs-primary-btn", "color", "background"),
            (':root[data-theme="light"] .gs-primary-btn', "color", "background"),
            (".gs-tpl-card", "color", "background"),
            (':root[data-theme="light"] .gs-tpl-card', "color", "background"),
            (".gs-tpl-use-btn", "color", "background"),
            (':root[data-theme="light"] .gs-tpl-use-btn', "color", "background"),
            (".hcli-launch-btn", "color", "background"),
            (':root[data-theme="light"] .hcli-launch-btn', "color", "background"),
            ("dialog.hcli-dialog", "color", "background"),
            (':root[data-theme="light"] dialog.hcli-dialog', "color", "background"),
            (".hcli-fallback", "color", "background"),
            (':root[data-theme="light"] .hcli-fallback', "color", "background"),
            (".hcli-cli-card", "color", "background"),
            (':root[data-theme="light"] .hcli-cli-card', "color", "background"),
            (".hcli-bot-row", "color", "background"),
            (':root[data-theme="light"] .hcli-bot-row', "color", "background"),
            (".hcli-status-pill", "color", "background"),
            (':root[data-theme="light"] .hcli-status-pill', "color", "background"),
            (".hcli-status-pill.is-online", "color", "background"),
            (':root[data-theme="light"] .hcli-status-pill.is-online', "color", "background"),
            (".hcli-status-pill.is-error", "color", "background"),
            (':root[data-theme="light"] .hcli-status-pill.is-error', "color", "background"),
        ]
        for sel, fg_p, bg_p in contrast_pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, fg_p))
                bg = _parse_hex(_extract_css_decl(self.html, sel, bg_p))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")


class PostV080PureHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers_js = _extract_js_block(
            html,
            "// --- Post-v0.8.0 UX Pure Helpers ---",
            "// --- End Post-v0.8.0 UX Pure Helpers ---",
        )

    def test_workspace_onboarding_steps_live_computation_and_single_active(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const s0 = computeWorkspaceOnboardingSteps({ connected: false, hubUrl: 'http://127.0.0.1:7899', onlineBotsCount: 0, messagesCount: 0 });
const s2 = computeWorkspaceOnboardingSteps({ connected: true, hubUrl: 'https://peers.insightflo.si', onlineBotsCount: 0, messagesCount: 0 });
const s5 = computeWorkspaceOnboardingSteps({ connected: true, hubUrl: 'https://peers.insightflo.si', onlineBotsCount: 3, messagesCount: 12, pushEnabled: true });
console.log(JSON.stringify({ s0, s2, s5 }));
"""
        )
        self.assertEqual(res["s0"]["completedCount"], 0)
        self.assertEqual(res["s0"]["activeStepId"], "hub_connected")
        self.assertEqual([s["id"] for s in res["s0"]["steps"] if s["active"]], ["hub_connected"])

        self.assertEqual(res["s2"]["completedCount"], 2)
        self.assertAlmostEqual(res["s2"]["progressRatio"], 0.4)
        self.assertEqual(res["s2"]["activeStepId"], "first_bot_online")
        self.assertEqual([s["id"] for s in res["s2"]["steps"] if s["active"]], ["first_bot_online"])
        self.assertIn("peers.insightflo.si live", res["s2"]["steps"][0]["subtitleEn"])

        self.assertEqual(res["s5"]["completedCount"], 5)
        self.assertTrue(res["s5"]["allDone"])
        self.assertIsNone(res["s5"]["activeStepId"])
        self.assertEqual([s["id"] for s in res["s5"]["steps"] if s["active"]], [])
        self.assertIn("3 bots online", res["s5"]["steps"][2]["subtitleEn"])

    def test_quick_bot_draft_parser_and_template_filtering_and_online_detection(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const dMuse = parseQuickBotDraft('매일 아침 뉴스 요약하는 뮤즈 봇, 배포 전 승인 필요');
const dBui = parseQuickBotDraft('부이 앱봇 15분마다 메시지 확인');
const dClaude = parseQuickBotDraft('Claude Code on Mac with auto-approve');
const dCodex = parseQuickBotDraft('Codex CLI worker "Repo-Worker"');
const cats = {
  all: filterOnboardingTemplates('all').map(x => x.id),
  cloud: filterOnboardingTemplates('cloud').map(x => x.id),
  cli: filterOnboardingTemplates('cli').map(x => x.id),
  appbot: filterOnboardingTemplates('appbot').map(x => x.id),
};
const live = detectOnlineTemplateIds([
  { id: 'p1', alias: 'Muse', role: 'muse', online: true },
  { id: 'p2', alias: '부이', role: 'pickle', status: 'online' },
  { id: 'p3', alias: 'Codex-Mac', role: 'codex', online: false },
  { id: 'p4', alias: 'Claude-Code', role: 'claude-code', online: true },
]);
console.log(JSON.stringify({ dMuse, dBui, dClaude, dCodex, cats, live }));
"""
        )
        self.assertEqual(res["dMuse"]["presetKey"], "muse")
        self.assertEqual(res["dMuse"]["approvalMode"], "required")
        self.assertEqual(res["dMuse"]["pollingLabel"], "30s inbox watcher + 15s hook")
        self.assertEqual(res["dMuse"]["pollingLabelKo"], "30초 폴링 워처 + 15초 훅")
        self.assertTrue(res["dMuse"]["approvalWarn"])

        self.assertEqual(res["dBui"]["presetKey"], "pickle")
        self.assertEqual(res["dBui"]["botType"], "appbot")
        self.assertIn("15m", res["dBui"]["pollingLabel"])

        self.assertEqual(res["dClaude"]["presetKey"], "claude")
        self.assertEqual(res["dClaude"]["approvalMode"], "auto")
        self.assertIn("SSE", res["dClaude"]["pollingLabel"])

        self.assertEqual(res["dCodex"]["presetKey"], "codex")
        self.assertEqual(res["dCodex"]["alias"], "Repo-Worker")

        self.assertEqual(res["cats"]["all"], ["openbot", "grokbot", "claude", "codex", "muse", "pickle", "hermes"])
        self.assertEqual(res["cats"]["cloud"], ["grokbot", "muse"])
        self.assertEqual(res["cats"]["cli"], ["openbot", "claude", "codex", "hermes"])
        self.assertEqual(res["cats"]["appbot"], ["pickle"])
        self.assertEqual(sorted(res["live"]), ["claude", "muse", "pickle"])

    def test_host_cli_daemon_state_normalization_fallback_and_payload(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const emptyHost = normalizeHostCliState({ id: 'h-empty', alias: 'OldMac' }, []);
const richHost = normalizeHostCliState({
  id: 'h-rich',
  alias: 'DevMac',
  host_capabilities: {
    installed_clis: [
      { cli: 'claude', installed: true, version: '1.0.24', path: '/usr/local/bin/claude', default_cwd: '/repo/app' },
      { cli: 'codex', installed: false, version: '' },
      { cli: 'gemini', available: false, version: '' },
    ],
  },
  managed_bots: [
    { agent_id: 'dev-claude', alias: 'dev-claude', cli: 'claude', cwd: '/repo/app', enabled: true, auto_approve: false, status: 'running' },
  ],
  desired_cli_bots: [
    { agent_id: 'dev-claude', alias: 'dev-claude', cli: 'claude', cwd: '/repo/app', enabled: true, auto_approve: true },
    { id: 'dev-codex', name: 'dev-codex', cli: 'codex', cwd: '/repo/web', enabled: false, auto_approve: false },
  ],
}, []);
const mapHost = normalizeHostCliState({
  id: 'h-map',
  host_capabilities: {
    installed_clis: {
      gemini: '0.5.0',
      agy: { installed: true, version: '2.1.0', bin: '/opt/agy' },
      opencode: { installed: false, version: '' },
    },
  },
}, []);
// Simulate renaming alias on an existing bot -> agent_id must be preserved
const edited = richHost.bots.map((b, i) => i === 0 ? Object.assign({}, b, { alias: 'Claude Renamed', name: 'Claude Renamed' }) : b);
const payload = buildHostCliBotsPayload([
  ...edited,
  { name: '', cli: '', enabled: true, cwd: '/ignored' },
]);
console.log(JSON.stringify({ emptyHost, richHost, mapHost, payload }));
"""
        )
        self.assertFalse(res["emptyHost"]["hasCapabilities"])
        self.assertEqual(res["emptyHost"]["installedClis"], [])
        self.assertEqual(res["emptyHost"]["bots"], [])

        self.assertTrue(res["richHost"]["hasCapabilities"])
        self.assertEqual([c["cli"] for c in res["richHost"]["installedClis"]], ["claude", "codex", "gemini"])
        # installed: false (without available key) MUST parse as installed=False, available=False
        by_cli = {c["cli"]: c for c in res["richHost"]["installedClis"]}
        self.assertTrue(by_cli["claude"]["installed"])
        self.assertTrue(by_cli["claude"]["available"])
        self.assertFalse(by_cli["codex"]["installed"])
        self.assertFalse(by_cli["codex"]["available"])
        self.assertFalse(by_cli["gemini"]["installed"])
        self.assertFalse(by_cli["gemini"]["available"])

        self.assertEqual(len(res["richHost"]["bots"]), 2)
        claude_bot = res["richHost"]["bots"][0]
        self.assertEqual(claude_bot["agent_id"], "dev-claude")
        self.assertEqual(claude_bot["alias"], "dev-claude")
        self.assertTrue(claude_bot["auto_approve"])
        self.assertEqual(claude_bot["status"], "running")

        map_by_cli = {c["cli"]: c for c in res["mapHost"]["installedClis"]}
        self.assertEqual(sorted(map_by_cli.keys()), ["agy", "gemini", "opencode"])
        self.assertTrue(map_by_cli["agy"]["available"])
        self.assertFalse(map_by_cli["opencode"]["installed"])
        self.assertFalse(map_by_cli["opencode"]["available"])

        # Wire schema: top-level { bots: [{ agent_id, alias, cli, cwd, auto_approve, enabled }] }
        self.assertIn("bots", res["payload"])
        self.assertNotIn("cli_bots", res["payload"])
        self.assertEqual(len(res["payload"]["bots"]), 2)
        self.assertEqual(
            res["payload"]["bots"][0],
            {
                "agent_id": "dev-claude",
                "alias": "Claude Renamed",
                "cli": "claude",
                "cwd": "/repo/app",
                "auto_approve": True,
                "enabled": True,
            },
        )
        self.assertEqual(
            res["payload"]["bots"][1],
            {
                "agent_id": "dev-codex",
                "alias": "dev-codex",
                "cli": "codex",
                "cwd": "/repo/web",
                "auto_approve": False,
                "enabled": False,
            },
        )


if __name__ == "__main__":
    unittest.main()
