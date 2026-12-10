"""Regression tests for Web Dashboard degraded API warning UX & one-click reconnect/restart recovery."""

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


def _extract_style_css(html: str) -> str:
    m = re.search(r"<style>([\s\S]*?)</style>", html, re.IGNORECASE)
    assert m is not None, "Missing <style> block in dashboard.html"
    return m.group(1)


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _parse_hex(color_str: str) -> tuple[int, int, int]:
    m = re.fullmatch(r"#([0-9a-f]{6})", color_str.strip().lower())
    if not m:
        raise AssertionError(f"Expected 6-digit #rrggbb color, got {color_str!r}")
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


def _extract_css_decl(css: str, selector: str, prop: str) -> str:
    pattern = re.compile(r"(?:^|[}\n;])\s*" + re.escape(selector) + r"\s*\{([^}]+)\}")
    matches = list(pattern.finditer(css))
    if not matches:
        raise AssertionError(f"CSS rule not found for selector {selector!r}")
    for m in reversed(matches):
        decl = re.search(rf"(?:^|;)\s*{re.escape(prop)}\s*:\s*([^;}}]+)", m.group(1))
        if decl:
            return decl.group(1).strip()
    raise AssertionError(f"Property {prop!r} not found in selector {selector!r}")


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for JS behavioral tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class _ElementAuditParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.by_id: dict[str, dict] = {}
        self._stack: list[dict] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        amap = {k.lower(): ("" if v is None else v) for k, v in attrs}
        node = {
            "tag": t,
            "attrs": amap,
            "slots": [],
            "has_lbl": False,
        }
        if amap.get("id"):
            self.by_id[amap["id"]] = node
        if t == "span":
            cls = set(amap.get("class", "").split())
            for anc in self._stack:
                if "kub-ico-slot" in cls and amap.get("data-kub-ico"):
                    anc["slots"].append(amap["data-kub-ico"])
                if "kub-lbl" in cls:
                    anc["has_lbl"] = True
        if t not in {"input", "img", "br", "hr", "meta", "link"}:
            self._stack.append(node)

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        for i in range(len(self._stack) - 1, -1, -1):
            if self._stack[i]["tag"] == t:
                del self._stack[i:]
                break


class DashboardDegradedRecoveryStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)
        parser = _ElementAuditParser()
        parser.feed(cls.html)
        cls.by_id = parser.by_id

    def test_scripts_node_check_and_zero_unsafe_dom(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2, f"Expected exactly 2 <script> blocks, found {len(scripts)}")

        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for script syntax verification")
        for idx, script in enumerate(scripts):
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_wcag_aa_contrast_dark_and_light(self) -> None:
        pairs = [
            (".badge.degraded-pill", "color", "background"),
            (':root[data-theme="light"] .badge.degraded-pill', "color", "background"),
            (".peer-degraded-detail", "color", "background"),
            (':root[data-theme="light"] .peer-degraded-detail', "color", "background"),
            (".peer-reconnect-btn", "color", "background"),
            (':root[data-theme="light"] .peer-reconnect-btn', "color", "background"),
            (".peer-reconnect-btn.danger", "color", "background"),
            (':root[data-theme="light"] .peer-reconnect-btn.danger', "color", "background"),
            (".inspector-degraded-box", "color", "background"),
            (':root[data-theme="light"] .inspector-degraded-box', "color", "background"),
            (".ktm-degraded-badge", "color", "background"),
            (':root[data-theme="light"] .ktm-degraded-badge', "color", "background"),
            (".ktm-degraded-chip", "color", "background"),
            (':root[data-theme="light"] .ktm-degraded-chip', "color", "background"),
            (".ktm-degraded-banner", "color", "background"),
            (':root[data-theme="light"] .ktm-degraded-banner', "color", "background"),
            (".ktm-degraded-act", "color", "background"),
            (':root[data-theme="light"] .ktm-degraded-act', "color", "background"),
            (".ktm-degraded-act.danger", "color", "background"),
            (':root[data-theme="light"] .ktm-degraded-act.danger', "color", "background"),
        ]
        for sel, fg_prop, bg_prop in pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.css, sel, fg_prop))
                bg = _parse_hex(_extract_css_decl(self.css, sel, bg_prop))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

    def test_css_av_dot_warn_mobile_and_motion_guards(self) -> None:
        # Desktop .ktm-av-dot.warn is explicit amber
        self.assertEqual(_extract_css_decl(self.css, ".ktm-room-av .ktm-av-dot.warn", "background"), "var(--amber)")

        # Mobile @media(max-width:760px) messenger rule for .ktm-av-dot must NOT turn .warn back to green
        mob_match = re.search(r"@media\(max-width:760px\)\{\s*dialog\.kt-messenger\[open\]([\s\S]*?)\n\}", self.css)
        self.assertIsNotNone(mob_match)
        assert mob_match is not None
        mob_body = mob_match.group(1)
        dot_mob = re.search(r"\.ktm-room-av \.ktm-av-dot\{([^}]+)\}", mob_body)
        self.assertIsNotNone(dot_mob)
        assert dot_mob is not None
        self.assertNotIn("live-dot", dot_mob.group(1))
        self.assertNotIn("background", dot_mob.group(1))
        self.assertIn(".ktm-room-av .ktm-av-dot.warn{background:var(--amber);", mob_body)

        # Button sizing & non-wrapping layout contracts
        for sel in (".peer-reconnect-btn", ".ktm-degraded-act", ".inspector-reconnect-btn"):
            with self.subTest(selector=sel):
                self.assertEqual(_extract_css_decl(self.css, sel, "flex"), "0 0 auto")
                self.assertEqual(_extract_css_decl(self.css, sel, "white-space"), "nowrap")
                self.assertEqual(_extract_css_decl(self.css, sel, "min-height"), "28px")
                self.assertEqual(_extract_css_decl(self.css, sel, "min-width"), "24px")

        # GPU-only transitions <= 150ms and prefers-reduced-motion disablement
        deg_css_start = self.css.index("/* --- Degraded API Recovery UX --- */")
        deg_css_end = self.css.index("@media (prefers-reduced-motion: reduce)", deg_css_start)
        deg_css = self.css[deg_css_start:deg_css_end]
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", deg_css):
            tr = m.group(1).strip()
            self.assertNotRegex(tr, r"\b(width|height|left|right|top|bottom|margin|padding|all|background|color|border|filter)\b")
            for ms in re.finditer(r"(\d+)ms", tr):
                self.assertLessEqual(int(ms.group(1)), 150)

        rm_block = self.css[deg_css_end:]
        for cls_name in (".peer-reconnect-btn", ".inspector-reconnect-btn", ".ktm-degraded-banner", ".ktm-degraded-act"):
            self.assertIn(cls_name, rm_block)

    def test_markup_a11y_icons_and_no_slot_overwrite(self) -> None:
        # In-room degraded banner
        banner = self.by_id["ktmDegradedBanner"]
        self.assertIn("ktm-svc-banner", banner["attrs"].get("class", "").split())
        self.assertIn("ktm-degraded-banner", banner["attrs"].get("class", "").split())
        self.assertEqual(banner["attrs"].get("role"), "status")
        self.assertEqual(banner["attrs"].get("aria-live"), "polite")
        self.assertIn("hidden", banner["attrs"])
        self.assertIn("alert", banner["slots"])
        self.assertIn("ktmDegradedText", self.by_id)

        # Action buttons (in-room banner + Inspector)
        expected_buttons = {
            "ktmDegradedProbeBtn": "refresh",
            "ktmDegradedRestartBtn": "plug",
            "inspectorReconnectProbeBtn": "refresh",
            "inspectorReconnectRestartBtn": "plug",
        }
        for bid, expected_ico in expected_buttons.items():
            with self.subTest(button_id=bid):
                node = self.by_id[bid]
                self.assertEqual(node["tag"], "button")
                self.assertEqual(node["attrs"].get("type"), "button")
                self.assertTrue(node["attrs"].get("aria-label", "").strip(), f"#{bid} missing aria-label")
                self.assertEqual(node["slots"], [expected_ico])
                self.assertTrue(node["has_lbl"], f"#{bid} missing .kub-lbl child")

        insp_box = self.by_id["inspectorDegradedBanner"]
        self.assertIn("alert", insp_box["slots"])
        self.assertIn("inspectorDegradedBadge", self.by_id)
        self.assertIn("inspectorDegradedDetail", self.by_id)

        # Valid Kubai icon keys ONLY — never unknown keys ('power', 'wrench', 'warning')
        for bad_ico in ("power", "wrench", "warning"):
            self.assertNotIn(f"createKubaiIcon('{bad_ico}'", self.html)
            self.assertNotIn(f'data-kub-ico="{bad_ico}"', self.html)

        # NEVER overwrite .kub-ico-slot via root setTxt on icon-bearing elements
        for protected_id in (
            "ktmDegradedProbeBtn",
            "ktmDegradedRestartBtn",
            "inspectorReconnectProbeBtn",
            "inspectorReconnectRestartBtn",
            "inspectorDegradedTitle",
        ):
            self.assertNotRegex(
                self.html,
                rf"setTxt\(\s*['\"]#{protected_id}['\"]\s*,",
                f"Root setTxt on #{protected_id} would wipe .kub-ico-slot",
            )

    def test_render_surfaces_sidebar_sig_and_inflight_derivation(self) -> None:
        # sidebarSig includes backend_status & backend_error
        sb_start = self.html.index("const sidebarSig = [")
        sb_end = self.html.index("if (list.dataset.renderSig === sidebarSig) return;", sb_start)
        sb_block = self.html[sb_start:sb_end]
        self.assertIn("backend_status", sb_block)
        self.assertIn("backend_error", sb_block)

        # renderRoomRow renders .ktm-av-dot.warn & .ktm-degraded-badge
        rr_start = self.html.index("const renderRoomRow = entry => {")
        rr_end = self.html.index("top.append(nameWrap", rr_start)
        rr_block = self.html[rr_start:rr_end]
        self.assertIn("ktm-av-dot warn", rr_block)
        self.assertIn("ktm-degraded-badge", rr_block)

        # renderPeers renders dot warn, degraded-pill, detail, probe/restart buttons deriving from peerReconnectInFlight
        rp_start = self.html.index("function renderPeers()")
        rp_end = self.html.index("function renderDeletedPeers()", rp_start)
        rp_block = self.html[rp_start:rp_end]
        for token in (
            "peerDegraded(peer)",
            "dot warn",
            "badge degraded-pill",
            "createKubaiIcon('alert'",
            "peer-degraded-detail",
            "peerReconnectInFlight.has(peer.id)",
            "createKubaiIcon('refresh'",
            "createKubaiIcon('plug'",
            "event.stopPropagation()",
            "triggerPeerReconnect(peer.id, 'probe'",
            "triggerPeerReconnect(peer.id, 'restart'",
        ):
            with self.subTest(render_peers_token=token):
                self.assertIn(token, rp_block)

        # Inspector live refresh derives disabled & aria-busy from peerReconnectInFlight.has(peer.id)
        ed_start = self.html.index("function refreshEditorLiveStatus()")
        ed_end = self.html.index("function fillEditor()", ed_start)
        ed_block = self.html[ed_start:ed_end]
        self.assertIn("peerReconnectInFlight.has(peer.id)", ed_block)
        self.assertIn("inspProbeBtn.setAttribute('aria-busy'", ed_block)
        self.assertIn("inspRestartBtn.setAttribute('aria-busy'", ed_block)

        # Chat header chip + in-room degraded banner derivation
        mm_start = self.html.index("function renderMessengerMain(")
        mm_end = self.html.index("const msgSig = [", mm_start)
        mm_block = self.html[mm_start:mm_end]
        self.assertIn("ktm-degraded-chip", mm_block)
        self.assertIn("ktmDegradedBanner", mm_block)
        self.assertIn("peerReconnectInFlight.has(targetId)", mm_block)

        # Single DELIVERY_FAIL_PREFIXES constant + auto-clear on snapshot accept
        self.assertIn("const DELIVERY_FAIL_PREFIXES = [", self.html)
        acc_start = self.html.index("function accept(data)")
        acc_end = self.html.index("async function refresh(", acc_start)
        self.assertIn("clearRecoveredRoomDeliveryFailures(latest.peers)", self.html[acc_start:acc_end])


class DashboardDegradedRecoveryNodeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_node_degraded_helpers_reconnect_and_delivery_recovery(self) -> None:
        h_start = self.html.index("const online = peer => peer.status === 'online';")
        h_end = self.html.index("const managed = peer =>", h_start)
        helpers_src = self.html[h_start:h_end]

        res = _run_node_json(
            r"""
let lang = 'ko';
let selected = 'bot-1';
const t = (ko, en) => (lang === 'ko' ? ko : en);
const text = v => (v == null ? '' : String(v));
const apiCalls = [];
const toasts = [];
const statusCalls = [];
const syncCounts = { peers: 0, editor: 0, messenger: 0 };
const confirmPrompts = [];
let confirmNext = true;
let apiShouldFail = false;
let resolvePendingApi = null;
let scheduledRefreshDelay = null;
let refreshCalled = 0;

const window = {
 confirm(msg) { confirmPrompts.push(msg); return confirmNext; },
};
const document = {
 contains() { return true; },
};
function renderPeers() { syncCounts.peers += 1; }
function refreshEditorLiveStatus() { syncCounts.editor += 1; }
function renderMessengerIfOpen() { syncCounts.messenger += 1; }
function showToast(msg, kind) { toasts.push({ msg, kind }); }
function status(id, msg, kind) { statusCalls.push({ id, msg, kind }); }
function refresh() { refreshCalled += 1; return Promise.resolve(); }
function setTimeout(fn, ms) { scheduledRefreshDelay = ms; fn(); return 1; }
function api(path, opts) {
 apiCalls.push({ path, method: opts && opts.method, body: opts && opts.body ? JSON.parse(opts.body) : null });
 if (apiShouldFail) return Promise.reject(new Error('HTTP 502 · bridge unreachable'));
 if (resolvePendingApi === 'manual') {
  return new Promise(resolve => { resolvePendingApi = resolve; });
 }
 return Promise.resolve({ ok: true, delivered_via: 'sse' });
}
"""
            + "\n"
            + helpers_src
            + r"""
(async () => {
 const pDeg = { id: 'bot-1', status: 'online', kind: 'openbot', host_id: 'host-1', backend_status: 'degraded', backend_error: '  ECONNREFUSED 127.0.0.1:4100  ' };
 const pOk = { id: 'bot-1', status: 'online', kind: 'openbot', host_id: 'host-1', backend_status: 'ok', backend_error: '' };
 const pOffDeg = { id: 'bot-2', status: 'offline', kind: 'openbot', backend_status: 'degraded', backend_error: 'down' };
 const pNormal = { id: 'bot-3', status: 'online', kind: 'service', backend_status: 'ok' };

 // Delivery failure tracking & automatic recovery clearing
 recordRoomDeliveryFailure('direct:bot-1', 'OpenBot 전달에 실패했습니다: timeout', 'bot-1');
 const hadBeforeClear = roomDeliveryFailState.has('direct:bot-1');
 clearRecoveredRoomDeliveryFailures([pDeg]);
 const stillWhileDegraded = roomDeliveryFailState.has('direct:bot-1');
 clearRecoveredRoomDeliveryFailures([pOk]);
 const clearedAfterOk = !roomDeliveryFailState.has('direct:bot-1');

 // Probe in-flight deduplication & aria-busy tracking
 const makeBtn = () => ({
  disabled: false,
  attrs: {},
  setAttribute(k, v) { this.attrs[k] = String(v); },
 });
 const probeBtn = makeBtn();
 resolvePendingApi = 'manual';
 const p1 = triggerPeerReconnect('bot-1', 'probe', probeBtn);
 const inFlightDuring = peerReconnectInFlight.has('bot-1');
 const btnDisabledDuring = probeBtn.disabled;
 const btnBusyDuring = probeBtn.attrs['aria-busy'];
 // Duplicate click while in flight must be ignored
 await triggerPeerReconnect('bot-1', 'probe', probeBtn);
 const callsWhileInFlight = apiCalls.length;
 resolvePendingApi({ ok: true, delivered_via: 'sse' });
 await p1;
 const inFlightAfter = peerReconnectInFlight.has('bot-1');
 const btnDisabledAfter = probeBtn.disabled;
 const btnBusyAfter = probeBtn.attrs['aria-busy'];

 // Restart cancelled by window.confirm
 confirmNext = false;
 await triggerPeerReconnect('bot-1', 'restart', makeBtn());
 const callsAfterCancel = apiCalls.length;

 // Restart confirmed by window.confirm
 confirmNext = true;
 lang = 'en';
 await triggerPeerReconnect('bot-1', 'restart', makeBtn());
 const callsAfterConfirm = apiCalls.length;

 // API failure still cleans up in-flight
 apiShouldFail = true;
 await triggerPeerReconnect('bot-1', 'probe', makeBtn());
 const inFlightAfterError = peerReconnectInFlight.has('bot-1');

 console.log(JSON.stringify({
  peerDegraded: [peerDegraded(pDeg), peerDegraded(pOk), peerDegraded(pOffDeg), peerDegraded(pNormal)],
  backendError: peerBackendError(pDeg),
  supportsReconnect: [peerSupportsReconnect(pDeg), peerSupportsReconnect(pNormal), peerSupportsReconnect({ id: 'h1', kind: 'openbot-host' })],
  deliveryMatches: [
   isDeliveryFailureText('OpenBot 전달에 실패했습니다: ECONNREFUSED'),
   isDeliveryFailureText('OpenBot 대상 에이전트를 찾을 수 없습니다'),
   isDeliveryFailureText('Failed to deliver to OpenBot: timeout'),
   isDeliveryFailureText('OpenBot target agent not found'),
   isDeliveryFailureText('안녕하세요! 작업 완료했습니다.'),
  ],
  hadBeforeClear,
  stillWhileDegraded,
  clearedAfterOk,
  inFlightDuring,
  btnDisabledDuring,
  btnBusyDuring,
  callsWhileInFlight,
  inFlightAfter,
  btnDisabledAfter,
  btnBusyAfter,
  callsAfterCancel,
  callsAfterConfirm,
  inFlightAfterError,
  confirmPrompts,
  apiCalls,
  toasts,
  scheduledRefreshDelay,
  refreshCalled,
  syncCounts,
 }));
})();
"""
        )

        self.assertEqual(res["peerDegraded"], [True, False, False, False])
        self.assertEqual(res["backendError"], "ECONNREFUSED 127.0.0.1:4100")
        self.assertEqual(res["supportsReconnect"], [True, False, True])
        self.assertEqual(res["deliveryMatches"], [True, True, True, True, False])
        self.assertTrue(res["hadBeforeClear"])
        self.assertTrue(res["stillWhileDegraded"])
        self.assertTrue(res["clearedAfterOk"])

        # Probe in-flight + dedupe + cleanup
        self.assertTrue(res["inFlightDuring"])
        self.assertTrue(res["btnDisabledDuring"])
        self.assertEqual(res["btnBusyDuring"], "true")
        self.assertEqual(res["callsWhileInFlight"], 1)
        self.assertFalse(res["inFlightAfter"])
        self.assertFalse(res["btnDisabledAfter"])
        self.assertEqual(res["btnBusyAfter"], "false")

        # Restart confirm guard & API payload
        self.assertEqual(res["callsAfterCancel"], 1)
        self.assertEqual(res["callsAfterConfirm"], 2)
        self.assertFalse(res["inFlightAfterError"])
        self.assertEqual(len(res["confirmPrompts"]), 2)
        self.assertIn("브리지 프로세스를 재시작할까요?", res["confirmPrompts"][0])
        self.assertIn("Restart the bridge process?", res["confirmPrompts"][1])
        self.assertNotRegex(res["confirmPrompts"][1], r"[가-힣]")

        self.assertEqual(res["apiCalls"][0], {"path": "/api/peers/bot-1/reconnect", "method": "POST", "body": {"mode": "probe"}})
        self.assertEqual(res["apiCalls"][1], {"path": "/api/peers/bot-1/reconnect", "method": "POST", "body": {"mode": "restart"}})
        self.assertEqual(res["scheduledRefreshDelay"], 1500)
        self.assertGreaterEqual(res["refreshCalled"], 2)
        self.assertIn("연결 재점검을 요청했습니다", res["toasts"][0]["msg"])
        self.assertIn("sse", res["toasts"][0]["msg"])
        self.assertIn("Bridge restart requested", res["toasts"][1]["msg"])
        self.assertNotRegex(res["toasts"][1]["msg"], r"[가-힣]")
        self.assertEqual(res["toasts"][2]["kind"], "error")
        self.assertGreaterEqual(res["syncCounts"]["peers"], 4)
        self.assertGreaterEqual(res["syncCounts"]["editor"], 4)
        self.assertGreaterEqual(res["syncCounts"]["messenger"], 4)

    def test_node_ko_en_i18n_and_zero_hangul_in_en(self) -> None:
        factory_start = self.html.index("const KUB_SVG_NS = 'http://www.w3.org/2000/svg';")
        factory_end = self.html.index("function status(", factory_start)
        factory_src = self.html[factory_start:factory_end]

        lang_start = self.html.index("function applyStaticLang()")
        lang_end = self.html.index("function applyTheme(", lang_start)
        lang_src = self.html[lang_start:lang_end]

        res = _run_node_json(
            r"""
const SVG_NS = 'http://www.w3.org/2000/svg';
function makeNode(tag, ns = null) {
 const attrs = {};
 const children = [];
 let _text = '';
 const node = {
  tagName: tag,
  namespaceURI: ns,
  attrs,
  children,
  dataset: {},
  style: {},
  hidden: false,
  classList: { _s: new Set(), contains(c) { return this._s.has(c); }, toggle(c, f) { const n = f === undefined ? !this._s.has(c) : Boolean(f); if (n) this._s.add(c); else this._s.delete(c); } },
  setAttribute(k, v) { attrs[k] = String(v); },
  getAttribute(k) { return k in attrs ? attrs[k] : null; },
  appendChild(c) { children.push(c); return c; },
  append(...cs) { children.push(...cs); },
  replaceChildren(...cs) { children.length = 0; children.push(...cs); },
  querySelector(sel) {
   for (const c of children) {
    if (sel.startsWith('.') && (c.attrs.class || '').split(/\s+/).includes(sel.slice(1))) return c;
    const hit = c.querySelector ? c.querySelector(sel) : null;
    if (hit) return hit;
   }
   return null;
  },
  querySelectorAll(sel) {
   const out = [];
   for (const c of children) {
    if (sel === '[data-kub-ico]' && c.getAttribute('data-kub-ico')) out.push(c);
    if (c.querySelectorAll) out.push(...c.querySelectorAll(sel));
   }
   return out;
  },
  get textContent() { return _text; },
  set textContent(v) { _text = String(v); if (children.length) children.length = 0; },
 };
 return node;
}
const byId = {};
const bySel = {};
function makeIconControl(id, iconName, lblText) {
 const btn = makeNode('button');
 btn.setAttribute('id', id);
 const slot = makeNode('span');
 slot.setAttribute('class', 'kub-ico-slot');
 slot.setAttribute('data-kub-ico', iconName);
 const lbl = makeNode('span');
 lbl.setAttribute('class', 'kub-lbl');
 lbl.textContent = lblText;
 btn.append(slot, lbl);
 byId[id] = btn;
 bySel['#' + id] = btn;
 bySel['#' + id + ' .kub-lbl'] = lbl;
 return btn;
}
function makePlain(id, txt) {
 const el = makeNode('span');
 el.setAttribute('id', id);
 el.textContent = txt;
 byId[id] = el;
 bySel['#' + id] = el;
 return el;
}
const document = {
 documentElement: { lang: 'ko' },
 createElementNS(ns, tag) { return makeNode(tag, ns); },
 createElement(tag) { return makeNode(tag, null); },
 getElementById(id) { return byId[id] || null; },
 querySelector(sel) { return bySel[sel] || null; },
 querySelectorAll(sel) {
  if (sel === '[data-kub-ico]') {
   const out = [];
   for (const b of Object.values(byId)) out.push(...b.querySelectorAll('[data-kub-ico]'));
   return out;
  }
  return [];
 },
};
const $ = id => document.getElementById(id);
let lang = 'ko', paused = false, boardOpen = false, inspectorCollapsed = true, selected = '', registerKind = 'service', ktmReplyTo = null;
const I18N = {};
const t = (ko, en) => (lang === 'ko' ? ko : en);
const resolveLangToggleMeta = l => ({ label: l === 'ko' ? 'EN' : '한', ariaLabel: 'Switch language' });
const noop = () => {};
const setRegisterKind = noop, syncGithubStarUi = noop, renderMcpFormatTabLabels = noop, syncMcpCopyButton = noop, renderTokenDialogMeta = noop, syncAutoReadBtnUi = noop, renderTelephonyPeerOptions = noop, renderTelephonyIfOpen = noop, renderLinkSafetyIfOpen = noop, syncThemeButton = noop, renderInstallWizard = noop, renderServiceGuideIfOpen = noop, renderOnboardingIfOpen = noop, renderMcpDialogIfOpen = noop, renderPeerUpdateIfOpen = noop, setKtmBtnLabel = noop;
byId.viewFilters = makeNode('nav');
"""
            + "\n"
            + factory_src
            + "\n"
            + lang_src
            + r"""
const iconIds = [
 ['inspectorReconnectProbeBtn', 'refresh', '연결 재점검'],
 ['inspectorReconnectRestartBtn', 'plug', '브리지 재시작'],
 ['inspectorDegradedTitle', 'alert', '로컬 봇 API 연결 끊김'],
 ['ktmDegradedProbeBtn', 'refresh', '연결 재점검'],
 ['ktmDegradedRestartBtn', 'plug', '브리지 재시작'],
];
for (const [id, ico, lbl] of iconIds) makeIconControl(id, ico, lbl);
makePlain('inspectorDegradedBadge', 'API 끊김');
makePlain('ktmDegradedText', '로컬 봇 API 연결이 끊겨 메시지를 전달할 수 없습니다');

hydrateKubaiIconSlots(document);

function snapshot() {
 const out = { plain: {}, icons: {} };
 out.plain.inspectorDegradedBadge = byId.inspectorDegradedBadge.textContent;
 out.plain.ktmDegradedText = byId.ktmDegradedText.textContent;
 for (const [id] of iconIds) {
  const n = byId[id];
  const slot = n.querySelector('.kub-ico-slot');
  const lbl = n.querySelector('.kub-lbl');
  out.icons[id] = {
   svgPreserved: Boolean(slot && slot.children.length === 1 && slot.children[0].tagName === 'svg' && slot.children[0].namespaceURI === SVG_NS),
   label: lbl ? lbl.textContent : '',
   aria: n.getAttribute('aria-label') || '',
   title: n.title || '',
  };
 }
 return out;
}

lang = 'en';
applyStaticLang();
const enSnap = snapshot();

lang = 'ko';
applyStaticLang();
const koSnap = snapshot();

console.log(JSON.stringify({ enSnap, koSnap }));
"""
        )

        # Verify EN zero Hangul & SVG icons preserved
        for k, val in res["enSnap"]["plain"].items():
            self.assertTrue(val.strip())
            self.assertNotRegex(val, r"[가-힣]", f"EN plain text {k!r} contains Hangul: {val!r}")
        for bid, info in res["enSnap"]["icons"].items():
            with self.subTest(en_button=bid):
                self.assertTrue(info["svgPreserved"], f"EN applyStaticLang() wiped .kub-ico-slot SVG on #{bid}")
                self.assertTrue(info["label"].strip())
                self.assertNotRegex(info["label"], r"[가-힣]", f"EN label on #{bid} contains Hangul: {info['label']!r}")
                self.assertNotRegex(info["aria"], r"[가-힣]", f"EN aria-label on #{bid} contains Hangul: {info['aria']!r}")
                self.assertNotRegex(info["title"], r"[가-힣]", f"EN title on #{bid} contains Hangul: {info['title']!r}")

        # Verify KO strings & SVG icons preserved
        self.assertEqual(res["koSnap"]["plain"]["inspectorDegradedBadge"], "API 끊김")
        self.assertIn("로컬 봇 API 연결이 끊겨", res["koSnap"]["plain"]["ktmDegradedText"])
        for bid, info in res["koSnap"]["icons"].items():
            with self.subTest(ko_button=bid):
                self.assertTrue(info["svgPreserved"], f"KO applyStaticLang() wiped .kub-ico-slot SVG on #{bid}")
                self.assertTrue(info["label"].strip())


if __name__ == "__main__":
    unittest.main()
