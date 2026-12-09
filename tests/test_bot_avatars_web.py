"""Living Animated SVG Slime Bot Avatar System & Picker Web Verification Suite:
1. Pure Node tests for SLIME_SHAPES (14), SLIME_BODY_PALETTES (8), resolvePeerSlimeState,
   slimeDelayForSeed, resolveBotAvatar, buildBotAvatarPayload, pickRandomBotAvatar
2. Node SVG DOM execution tests verifying unique per-instance <defs> IDs (slimeSvgUid),
   valid url(#...) bindings, all 14 eye styles + offline sleepy arcs, and renderTopologySlime
3. Static assertions for all 6 surfaces (Peer Cards, Inspector, Messenger Room List,
   Messenger Header, Message Bubbles & Busy Typing Indicator, Native Vector Topology SVG),
   #botAvatarDialog + 3-button motion preview pill, ARIA labels, KO/EN i18n
4. WCAG AA contrast >= 4.5:1 (dark & light themes) on all avatar palettes & dialog surfaces
   and >= 7.3:1 on all 8 slime mid-tones vs charcoal ink eyes (#1C1726)
5. Security (zero banned APIs including state.peers), 2/2 scripts node --check,
   compositor-only @keyframes (transform + opacity only), transitions <= 180ms &
   @media (prefers-reduced-motion: reduce) disable rules.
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

EXPECTED_CHARACTERS = (
    "openbot",
    "grokbot",
    "muse",
    "claude",
    "codex",
    "herdr",
    "hermes",
    "nous",
    "pickle",
    "bui",
    "radar",
    "spark",
    "shield",
    "sunbeam",
)
EXPECTED_EYE_STYLES = (
    "scribble",
    "grok_slant",
    "brush_calm",
    "soft_oval",
    "pill_focus",
    "twin_scribble",
    "swift",
    "zen_round",
    "cheeky",
    "tall_oval",
    "scan",
    "spark_brush",
    "steady_bar",
    "happy_arc",
)
EXPECTED_SHAPES = ("circle", "squircle", "hex", "badge")
EXPECTED_SHAPE_LABELS = {
    "circle": ("원형", "Circle"),
    "squircle": ("네모", "Square"),
    "hex": ("육각", "Hexagon"),
    "badge": ("물결", "Scallop"),
}
EXPECTED_SLIME_BODY_SHAPES = {
    "circle": {
        "d": "M50,9 C74,9 91,26 91,50 C91,74 74,91 50,91 C26,91 9,74 9,50 C9,26 26,9 50,9 Z",
        "hi": [36, 26, 19, 10, -28],
    },
    "squircle": {
        "d": "M50,10 C80,10 90,20 90,50 C90,80 80,90 50,90 C20,90 10,80 10,50 C10,20 20,10 50,10 Z",
        "hi": [35, 25, 22, 10, -22],
    },
    "hex": {
        "d": "M50,8 C59,8 78,19 85,27 C91,34 91,42 91,50 C91,58 91,66 85,73 C78,81 59,92 50,92 C41,92 22,81 15,73 C9,66 9,58 9,50 C9,42 9,34 15,27 C22,19 41,8 50,8 Z",
        "hi": [37, 25, 19, 10, -24],
    },
    "badge": {
        "d": "M50,9 C59,9 64,15 71,16 C79,17 85,23 85,31 C85,38 91,43 91,50 C91,57 85,62 85,69 C85,77 79,83 71,84 C64,85 59,91 50,91 C41,91 36,85 29,84 C21,83 15,77 15,69 C15,62 9,57 9,50 C9,43 15,38 15,31 C15,23 21,17 29,16 C36,15 41,9 50,9 Z",
        "hi": [37, 27, 18, 9, -24],
    },
}
EXPECTED_COLORS = ("coral", "indigo", "mint", "amber", "emerald", "ocean", "rose", "slate")
EXPECTED_SLIME_KEYFRAMES = (
    "slime-breathe",
    "slime-blink",
    "slime-busy-bounce",
    "slime-busy-scan",
    "slime-sleep",
    "slime-pop",
)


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


class BotAvatarPureHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.html = html
        cls.helpers_js = _extract_js_block(
            html,
            "// --- Bot Character Avatar Pure Helpers ---",
            "// --- End Bot Character Avatar Pure Helpers ---",
        )
        cls.svg_engine_js = _extract_js_block(
            html,
            "// --- Bot Character Avatar Living SVG Slime Engine & Picker Dialog (#botAvatarDialog) ---",
            "function syncKtmRoomAvatarBtn(",
        )

    def test_contract_catalog_slime_shapes_palettes_and_eye_contrast(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
console.log(JSON.stringify({
  chars: BOT_AVATAR_CHARACTERS.map(c => c.id),
  shapes: BOT_AVATAR_SHAPES.map(s => s.id),
  shapeLabels: Object.fromEntries(BOT_AVATAR_SHAPES.map(s => [s.id, [s.nameKo, s.nameEn]])),
  colors: BOT_AVATAR_COLORS.map(c => c.id),
  colorSlimeBound: BOT_AVATAR_COLORS.every(c => c.slime === SLIME_BODY_PALETTES[c.id]),
  slimeBodyShapes: SLIME_BODY_SHAPES,
  fallbackBodyShape: getSlimeBodyShape('unknown-shape'),
  slimeShapes: SLIME_SHAPES,
  slimePalettes: SLIME_BODY_PALETTES,
  eyeInk: SLIME_EYE_INK,
  eyeSoft: SLIME_EYE_SOFT,
}));
"""
        )
        self.assertEqual(tuple(res["chars"]), EXPECTED_CHARACTERS)
        self.assertEqual(tuple(res["shapes"]), EXPECTED_SHAPES)
        for sh_id, (exp_ko, exp_en) in EXPECTED_SHAPE_LABELS.items():
            self.assertEqual(tuple(res["shapeLabels"][sh_id]), (exp_ko, exp_en))
        self.assertEqual(tuple(res["colors"]), EXPECTED_COLORS)
        self.assertTrue(res["colorSlimeBound"])
        self.assertEqual(res["eyeInk"], "#1C1726")
        self.assertEqual(res["eyeSoft"], "#342B44")

        body_shapes = res["slimeBodyShapes"]
        self.assertEqual(tuple(body_shapes.keys()), EXPECTED_SHAPES)
        seen_body_paths = set()
        for sh_id in EXPECTED_SHAPES:
            with self.subTest(body_shape=sh_id):
                entry = body_shapes[sh_id]
                self.assertEqual(entry["d"], EXPECTED_SLIME_BODY_SHAPES[sh_id]["d"])
                self.assertEqual(entry["hi"], EXPECTED_SLIME_BODY_SHAPES[sh_id]["hi"])
                seen_body_paths.add(entry["d"])
        self.assertEqual(len(seen_body_paths), 4, "SLIME_BODY_SHAPES must define 4 distinct body paths")
        self.assertEqual(res["fallbackBodyShape"], EXPECTED_SLIME_BODY_SHAPES["squircle"])

        slime_shapes = res["slimeShapes"]
        self.assertEqual(tuple(slime_shapes.keys()), EXPECTED_CHARACTERS)
        seen_eyes = []
        for cid in EXPECTED_CHARACTERS:
            with self.subTest(slime_shape=cid):
                entry = slime_shapes[cid]
                self.assertTrue(entry["d"].startswith("M") and entry["d"].endswith("Z"))
                self.assertIn(entry["eye"], EXPECTED_EYE_STYLES)
                seen_eyes.append(entry["eye"])
                self.assertEqual(len(entry["hi"]), 5)
                self.assertTrue(all(isinstance(n, (int, float)) for n in entry["hi"]))
        self.assertEqual(set(seen_eyes), set(EXPECTED_EYE_STYLES))

        palettes = res["slimePalettes"]
        self.assertEqual(set(palettes.keys()), set(EXPECTED_COLORS))
        eye_rgb = _parse_hex(res["eyeInk"])
        for col_id in EXPECTED_COLORS:
            with self.subTest(slime_palette=col_id):
                pal = palettes[col_id]
                for tok in ("top", "mid", "deep", "rim", "glow"):
                    _parse_hex(pal[tok])
                mid_rgb = _parse_hex(pal["mid"])
                ratio = _contrast(mid_rgb, eye_rgb)
                self.assertGreaterEqual(ratio, 7.3, f"SLIME_BODY_PALETTES.{col_id}.mid contrast {ratio:.2f}:1 < 7.3:1")

    def test_resolve_peer_slime_state_and_deterministic_delay(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
console.log(JSON.stringify({
  explicitOnline: resolvePeerSlimeState({ status: 'offline' }, { state: 'online' }),
  explicitBusy: resolvePeerSlimeState({ status: 'online' }, { state: 'busy' }),
  explicitOffline: resolvePeerSlimeState({ status: 'online', working: true }, { state: 'offline' }),
  statusOffline: resolvePeerSlimeState({ status: 'offline', working: true }),
  statusBusy: resolvePeerSlimeState({ status: 'busy' }),
  flagWorking: resolvePeerSlimeState({ status: 'online', working: true }),
  actBusy: resolvePeerSlimeState({ status: 'online', activity_state: 'busy' }),
  actWorking: resolvePeerSlimeState({ status: 'online', activity: 'working' }),
  actWaiting: resolvePeerSlimeState({ status: 'online', activity: 'waiting' }),
  defaultOnline: resolvePeerSlimeState({ status: 'online' }),
  nullPeer: resolvePeerSlimeState(null),
  delayA1: slimeDelayForSeed('peer-alpha'),
  delayA2: slimeDelayForSeed('peer-alpha'),
  delayB: slimeDelayForSeed('peer-beta'),
}));
"""
        )
        self.assertEqual(res["explicitOnline"], "online")
        self.assertEqual(res["explicitBusy"], "busy")
        self.assertEqual(res["explicitOffline"], "offline")
        self.assertEqual(res["statusOffline"], "offline")
        self.assertEqual(res["statusBusy"], "busy")
        self.assertEqual(res["flagWorking"], "busy")
        self.assertEqual(res["actBusy"], "busy")
        self.assertEqual(res["actWorking"], "busy")
        self.assertEqual(res["actWaiting"], "busy")
        self.assertEqual(res["defaultOnline"], "online")
        self.assertEqual(res["nullPeer"], "online")
        self.assertEqual(res["delayA1"], res["delayA2"])
        self.assertRegex(res["delayA1"], r"^-\d+\.\d{2}s$")
        self.assertNotEqual(res["delayA1"], res["delayB"])

    def test_svg_slime_dom_unique_defs_ids_eye_modes_and_topology_render(self) -> None:
        res = _run_node_json(
            r"""
const NS = 'http://www.w3.org/2000/svg';
let theme = 'dark';
const text = v => (v == null ? '' : String(v));
function makeNode(ns, tag) {
  return {
    ns,
    tag,
    attrs: {},
    styleMap: {},
    children: [],
    setAttribute(k, v) { this.attrs[k] = String(v); },
    append(...nodes) { for (const n of nodes) if (n) this.children.push(n); },
    style: {
      setProperty(k, v) { this._owner.styleMap[k] = String(v); },
    },
  };
}
const document = {
  createElementNS(ns, tag) {
    const n = makeNode(ns, tag);
    n.style._owner = n;
    return n;
  },
};
function svg(tag, attrs = {}, content) {
  const node = document.createElementNS(NS, tag);
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, text(v));
  if (content != null) node.textContent = text(content);
  return node;
}
"""
            + self.helpers_js
            + "\n"
            + self.svg_engine_js
            + r"""
function walk(node, fn) {
  fn(node);
  for (const ch of node.children) walk(ch, fn);
}

const allDefIds = [];
const unresolvedRefs = [];
const perCharChecks = {};
const offlineArcsOk = [];

const colors = BOT_AVATAR_COLORS.map(c => c.id);
BOT_AVATAR_CHARACTERS.forEach((ch, idx) => {
  const colorId = colors[idx % colors.length];
  const onlineSvg = createSlimeSvgEl(ch.id, colorId, 'online', 'seed-' + ch.id);
  const offlineSvg = createSlimeSvgEl(ch.id, colorId, 'offline', 'seed-' + ch.id);

  const localIds = new Set();
  const localRefs = [];
  let eyeChildrenCount = 0;
  let allNsValid = true;
  walk(onlineSvg, n => {
    if (n.ns !== NS) allNsValid = false;
    if (n.attrs.id) {
      localIds.add(n.attrs.id);
      allDefIds.push(n.attrs.id);
    }
    for (const val of Object.values(n.attrs)) {
      const m = /url\(#([^)]+)\)/.exec(val);
      if (m) localRefs.push(m[1]);
    }
    if (n.attrs.class === 'slime-eyes') eyeChildrenCount = n.children.length;
  });
  for (const ref of localRefs) {
    if (!localIds.has(ref)) unresolvedRefs.push({ char: ch.id, ref });
  }
  perCharChecks[ch.id] = {
    allNsValid,
    charAttr: onlineSvg.attrs['data-slime-char'],
    colorAttr: onlineSvg.attrs['data-slime-color'],
    stateAttr: onlineSvg.attrs['data-slime-state'],
    delay: onlineSvg.styleMap['--slime-delay'],
    eyeChildrenCount,
    defCount: localIds.size,
  };

  let offlinePaths = [];
  walk(offlineSvg, n => {
    if (n.attrs.id) allDefIds.push(n.attrs.id);
    if (n.attrs.class === 'slime-eyes') {
      offlinePaths = n.children.map(c => c.attrs.d);
    }
  });
  offlineArcsOk.push(
    offlineSvg.attrs['data-slime-state'] === 'offline' &&
    offlinePaths.length === 2 &&
    offlinePaths[0] === 'M27,54 Q34.5,61 42,54' &&
    offlinePaths[1] === 'M58,54 Q65.5,61 73,54'
  );
});

const topoDefs = svg('defs');
const topoG1 = renderTopologySlime(topoDefs, 'openbot', 'coral', 'busy', 'p1', { shape: 'circle' });
const topoG2 = renderTopologySlime(topoDefs, 'grokbot', 'indigo', 'offline', 'p2', { shape: 'hex' });
const topoIds = [];
walk(topoDefs, n => { if (n.attrs.id) { topoIds.push(n.attrs.id); allDefIds.push(n.attrs.id); } });

console.log(JSON.stringify({
  totalDefIds: allDefIds.length,
  uniqueDefIds: new Set(allDefIds).size,
  unresolvedRefs,
  perCharChecks,
  allOfflineArcsOk: offlineArcsOk.every(Boolean),
  topoG1Tag: topoG1.tag,
  topoG1State: topoG1.attrs['data-slime-state'],
  topoG2State: topoG2.attrs['data-slime-state'],
  topoDefCount: topoIds.length,
}));
"""
        )
        # 14 chars * 2 states * 4 defs + 2 topo slimes * 4 defs = 120 unique IDs
        self.assertEqual(res["totalDefIds"], 120)
        self.assertEqual(res["uniqueDefIds"], res["totalDefIds"], "SVG <defs> IDs collided across slime instances")
        self.assertEqual(res["unresolvedRefs"], [])
        self.assertTrue(res["allOfflineArcsOk"])
        self.assertEqual(res["topoG1Tag"], "g")
        self.assertEqual(res["topoG1State"], "busy")
        self.assertEqual(res["topoG2State"], "offline")
        self.assertEqual(res["topoDefCount"], 8)

        for cid in EXPECTED_CHARACTERS:
            info = res["perCharChecks"][cid]
            with self.subTest(character=cid):
                self.assertTrue(info["allNsValid"])
                self.assertEqual(info["charAttr"], cid)
                self.assertEqual(info["stateAttr"], "online")
                self.assertRegex(info["delay"], r"^-\d+\.\d{2}s$")
                self.assertGreaterEqual(info["eyeChildrenCount"], 2)
                self.assertEqual(info["defCount"], 4)

    def test_create_bot_slime_svg_and_topology_morph_body_path_by_shape(self) -> None:
        res = _run_node_json(
            r"""
const NS = 'http://www.w3.org/2000/svg';
let theme = 'dark';
const text = v => (v == null ? '' : String(v));
function makeNode(ns, tag) {
  return {
    ns,
    tag,
    className: '',
    dataset: {},
    attrs: {},
    styleMap: {},
    children: [],
    setAttribute(k, v) { this.attrs[k] = String(v); },
    append(...nodes) { for (const n of nodes) if (n) this.children.push(n); },
    style: {
      setProperty(k, v) { this._owner.styleMap[k] = String(v); },
    },
  };
}
const document = {
  createElementNS(ns, tag) {
    const n = makeNode(ns, tag);
    n.style._owner = n;
    return n;
  },
  createElement(tag) {
    const n = makeNode('html', tag);
    n.style._owner = n;
    return n;
  },
};
function el(tag, className, content) {
  const n = document.createElement(tag);
  if (className) n.className = className;
  if (content != null) n.textContent = text(content);
  return n;
}
function svg(tag, attrs = {}, content) {
  const node = document.createElementNS(NS, tag);
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, text(v));
  if (content != null) node.textContent = text(content);
  return node;
}
"""
            + self.helpers_js
            + "\n"
            + self.svg_engine_js
            + "\n"
            + _extract_js_block(self.html, "function resolveLivePeerSlimeState(", "let botAvPeerId = '';")
            + r"""
function walk(node, fn) {
  fn(node);
  for (const ch of node.children) walk(ch, fn);
}
function inspectSlime(root) {
  let bodyPathD = '';
  let clipPathD = '';
  let hiEllipse = null;
  let eyePaths = [];
  walk(root, n => {
    if (n.tag === 'path' && n.attrs.class === 'slime-body-path') bodyPathD = n.attrs.d;
    if (n.tag === 'clipPath' && n.children[0]) clipPathD = n.children[0].attrs.d;
    if (n.tag === 'ellipse' && n.attrs.fill && n.attrs.fill.startsWith('url(#slime-hi-')) {
      hiEllipse = [Number(n.attrs.cx), Number(n.attrs.cy), Number(n.attrs.rx), Number(n.attrs.ry), n.attrs.transform];
    }
    if (n.attrs.class === 'slime-eyes') {
      eyePaths = n.children.map(c => c.attrs.d);
    }
  });
  return {
    shapeAttr: root.attrs['data-slime-shape'],
    charAttr: root.attrs['data-slime-char'],
    colorAttr: root.attrs['data-slime-color'],
    stateAttr: root.attrs['data-slime-state'],
    bodyPathD,
    clipPathD,
    hiEllipse,
    eyePaths,
  };
}

const byShape = {};
const topoByShape = {};
const badgeByShape = {};
const topoDefs = svg('defs');

for (const shape of ['circle', 'squircle', 'hex', 'badge']) {
  const s = createBotSlimeSvg({ character: 'openbot', shape, color: 'coral' }, { state: 'online', seed: 'ob-' + shape });
  byShape[shape] = inspectSlime(s);

  const tg = renderTopologySlime(topoDefs, 'openbot', 'coral', 'busy', 'topo-' + shape, { shape });
  const tInfo = inspectSlime(tg);
  tInfo.clipPathD = '';
  walk(topoDefs, n => {
    if (n.tag === 'clipPath' && n.attrs.id && tg.children[0]) {
      const inner = tg.children[0].children.find(c => c.attrs['clip-path'] === 'url(#' + n.attrs.id + ')');
      if (inner && n.children[0]) tInfo.clipPathD = n.children[0].attrs.d;
    }
  });
  topoByShape[shape] = tInfo;

  const badge = createBotAvatarEl(
    { id: 'ob-' + shape, alias: 'OpenBot', avatar_character: 'openbot', avatar_shape: shape, avatar_color: 'coral' },
    'md',
    { state: 'online' },
  );
  badgeByShape[shape] = {
    className: badge.className,
    avatarShape: badge.dataset.avatarShape,
    botAvatarShape: badge.dataset.botAvatarShape,
    svgShape: badge.children[0].children[0].attrs['data-slime-shape'],
    bodyPathD: inspectSlime(badge.children[0].children[0]).bodyPathD,
  };
}

const fallback = inspectSlime(createBotSlimeSvg({ character: 'openbot', shape: 'invalid', color: 'coral' }));
console.log(JSON.stringify({ byShape, topoByShape, badgeByShape, fallback }));
"""
        )
        body_paths = []
        topo_paths = []
        first_eyes = res["byShape"]["circle"]["eyePaths"]
        self.assertEqual(len(first_eyes), 4)
        self.assertTrue(first_eyes[0].startswith("M25.5,43.5"))
        self.assertTrue(first_eyes[1].startswith("M57.5,43.5"))

        for sh in EXPECTED_SHAPES:
            exp_d = EXPECTED_SLIME_BODY_SHAPES[sh]["d"]
            exp_hi = EXPECTED_SLIME_BODY_SHAPES[sh]["hi"]
            with self.subTest(morph_shape=sh):
                info = res["byShape"][sh]
                self.assertEqual(info["shapeAttr"], sh)
                self.assertEqual(info["charAttr"], "openbot")
                self.assertEqual(info["colorAttr"], "coral")
                self.assertEqual(info["stateAttr"], "online")
                self.assertEqual(info["bodyPathD"], exp_d)
                self.assertEqual(info["clipPathD"], exp_d)
                self.assertEqual(info["hiEllipse"][:4], exp_hi[:4])
                self.assertEqual(info["hiEllipse"][4], f"rotate({exp_hi[4]} {exp_hi[0]} {exp_hi[1]})")
                self.assertEqual(info["eyePaths"], first_eyes, "Morphing body shape must keep character eyes intact")
                body_paths.append(info["bodyPathD"])

                tinfo = res["topoByShape"][sh]
                self.assertEqual(tinfo["shapeAttr"], sh)
                self.assertEqual(tinfo["charAttr"], "openbot")
                self.assertEqual(tinfo["stateAttr"], "busy")
                self.assertEqual(tinfo["bodyPathD"], exp_d)
                self.assertEqual(tinfo["clipPathD"], exp_d)
                self.assertEqual(tinfo["eyePaths"], first_eyes)
                topo_paths.append(tinfo["bodyPathD"])

                binfo = res["badgeByShape"][sh]
                self.assertIn(f"shape-{sh}", binfo["className"])
                self.assertIn(f"bot-av--shape-{sh}", binfo["className"])
                self.assertEqual(binfo["avatarShape"], sh)
                self.assertEqual(binfo["botAvatarShape"], sh)
                self.assertEqual(binfo["svgShape"], sh)
                self.assertEqual(binfo["bodyPathD"], exp_d)

        self.assertEqual(len(set(body_paths)), 4, "4 shapes must produce 4 distinct SVG body paths")
        self.assertEqual(len(set(topo_paths)), 4, "4 shapes in topology must produce 4 distinct SVG body paths")
        self.assertEqual(res["fallback"]["shapeAttr"], "squircle")
        self.assertEqual(res["fallback"]["bodyPathD"], EXPECTED_SLIME_BODY_SHAPES["squircle"]["d"])

    def test_resolve_bot_avatar_explicit_override_inference_fallback_and_human_skip(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const humanByRole = resolveBotAvatar({ id: 'c3ibh36n', alias: 'Me', role: 'human' });
const humanByKind = resolveBotAvatar({ id: 'h2', alias: 'CEO', kind: 'human' });
const explicit = resolveBotAvatar({
  id: 'p-muse',
  alias: 'Muse',
  role: 'muse',
  avatar_character: 'spark',
  avatar_shape: 'hex',
  avatar_color: 'rose',
});
const invalidExplicit = resolveBotAvatar({
  id: 'p-muse',
  alias: 'Muse',
  role: 'muse',
  avatar_character: '../etc/passwd',
  avatar_shape: 'triangle',
  avatar_color: 'neon',
});
const inferred = {
  openbot: resolveBotAvatar({ id: 'ob1', alias: 'OpenBot-Host', kind: 'openbot-host' }),
  grokbot: resolveBotAvatar({ id: 'gb1', alias: 'GrokBot', role: 'grokbot' }),
  muse: resolveBotAvatar({ id: 'm1', alias: '뮤즈', role: 'web' }),
  claude: resolveBotAvatar({ id: 'c1', alias: 'Claude-Code', role: 'claude-code' }),
  codex: resolveBotAvatar({ id: 'cx1', alias: 'Codex', role: 'codex' }),
  herdr: resolveBotAvatar({ id: 'hd1', alias: '리드', kind: 'openbot' }),
  hermes: resolveBotAvatar({ id: 'hm1', alias: 'Hermes', role: 'hermes' }),
  hermesKo: resolveBotAvatar({ id: 'hm2', alias: '헤르메스', kind: 'openbot' }),
  nous: resolveBotAvatar({ id: 'ns1', alias: 'Nous', role: 'nous' }),
  nousKo: resolveBotAvatar({ id: 'ns2', alias: '누스', kind: 'openbot' }),
  pickle: resolveBotAvatar({ id: 'pk1', alias: '피클', role: 'pickle' }),
  bui: resolveBotAvatar({ id: 'bu1', alias: '부이', role: 'pickle' }),
  radar: resolveBotAvatar({ id: 'rd1', alias: '헌터', kind: 'openbot' }),
  spark: resolveBotAvatar({ id: 'sp1', alias: '브랜미', kind: 'openbot' }),
  shield: resolveBotAvatar({ id: 'sh1', alias: '시스', kind: 'openbot' }),
  sunbeam: resolveBotAvatar({ id: 'sb1', alias: '맥모닝', kind: 'openbot' }),
};
const fb1 = resolveBotAvatar({ id: 'custom-bot-42', alias: 'ZetaWorker', role: 'worker' });
const fb2 = resolveBotAvatar({ id: 'custom-bot-42', alias: 'ZetaWorker', role: 'worker' });
const payloadValid = buildBotAvatarPayload({ character: 'RADAR', shape: 'BADGE', color: 'OCEAN' });
const payloadInvalid = buildBotAvatarPayload({ character: 'bad', shape: 'bad', color: 'bad' });
const payloadReset = buildBotAvatarPayload({ character: '', shape: '', color: '' });
const rnd = pickRandomBotAvatar(() => 0.5);
console.log(JSON.stringify({
  humanByRole,
  humanByKind,
  explicit,
  invalidExplicit,
  inferred,
  fb1,
  fb2,
  payloadValid,
  payloadInvalid,
  payloadReset,
  rnd,
}));
"""
        )
        self.assertIsNone(res["humanByRole"])
        self.assertIsNone(res["humanByKind"])

        self.assertEqual(res["explicit"]["character"], "spark")
        self.assertEqual(res["explicit"]["shape"], "hex")
        self.assertEqual(res["explicit"]["color"], "rose")
        self.assertEqual(res["explicit"]["imageUrl"], "/assets/bot-avatars/spark.png")
        self.assertTrue(res["explicit"]["isCustom"])

        # Invalid explicit values are rejected and safely fall back to auto inference
        self.assertEqual(res["invalidExplicit"]["character"], "muse")
        self.assertEqual(res["invalidExplicit"]["shape"], "circle")
        self.assertEqual(res["invalidExplicit"]["color"], "mint")
        self.assertFalse(res["invalidExplicit"]["isCustom"])

        expected_defaults = {
            "openbot": ("openbot", "coral"),
            "grokbot": ("grokbot", "indigo"),
            "muse": ("muse", "mint"),
            "claude": ("claude", "amber"),
            "codex": ("codex", "emerald"),
            "herdr": ("herdr", "ocean"),
            "hermes": ("hermes", "ocean"),
            "hermesKo": ("hermes", "ocean"),
            "nous": ("nous", "amber"),
            "nousKo": ("nous", "amber"),
            "pickle": ("pickle", "mint"),
            "bui": ("bui", "amber"),
            "radar": ("radar", "ocean"),
            "spark": ("spark", "rose"),
            "shield": ("shield", "slate"),
            "sunbeam": ("sunbeam", "amber"),
        }
        for key, (exp_char, exp_color) in expected_defaults.items():
            with self.subTest(archetype=key):
                got = res["inferred"][key]
                self.assertEqual(got["character"], exp_char)
                self.assertEqual(got["color"], exp_color)
                self.assertEqual(got["shape"], "circle")
                self.assertEqual(got["imageUrl"], f"/assets/bot-avatars/{exp_char}.png")

        # Deterministic hash fallback for unknown bots
        self.assertEqual(res["fb1"], res["fb2"])
        self.assertIn(res["fb1"]["character"], EXPECTED_CHARACTERS)
        self.assertIn(res["fb1"]["color"], EXPECTED_COLORS)
        self.assertEqual(res["fb1"]["shape"], "circle")

        # Payload sanitization & random picker
        self.assertEqual(res["payloadValid"], {"character": "radar", "shape": "badge", "color": "ocean"})
        self.assertEqual(res["payloadInvalid"], {"character": "", "shape": "", "color": ""})
        self.assertEqual(res["payloadReset"], {"character": "", "shape": "", "color": ""})
        self.assertIn(res["rnd"]["character"], EXPECTED_CHARACTERS)
        self.assertIn(res["rnd"]["shape"], EXPECTED_SHAPES)
        self.assertIn(res["rnd"]["color"], EXPECTED_COLORS)


class BotAvatarStaticA11yAndSecurityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_scripts_dialog_placement_and_wiring(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        # Exactly 2 inline <script> blocks passing node --check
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

        # #botAvatarDialog MUST be a top-level sibling AFTER #messengerDialog and use .showModal()
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        av_idx = self.html.index('<dialog id="botAvatarDialog"')
        self.assertGreater(av_idx, m_end, "#botAvatarDialog must be sibling AFTER #messengerDialog")

        open_fn = _extract_js_block(self.html, "function openBotAvatarDialog(", "function closeBotAvatarDialog(")
        self.assertIn("dlg.showModal()", open_fn)

        # Required endpoints, living SVG slime helpers, and all 6 web surfaces
        for required in (
            "'/api/peers/' + encodeURIComponent(peerId) + '/avatar'",
            "const SLIME_BODY_PALETTES =",
            "const SLIME_BODY_SHAPES =",
            "const SLIME_SHAPES =",
            "function getSlimeBodyShape(",
            "function resolvePeerSlimeState(peer,",
            "function resolveBotAvatar(peer)",
            "function createSlimeSvgEl(",
            "function createBotSlimeSvg(",
            "function renderTopologySlime(",
            "function createBotAvatarEl(peer,",
            "let slimeSvgUid = 0;",
            "createBotAvatarEl(tpPeer, 'sm', { state: 'busy' })",
            'id="inspectorAvatarBtn"',
            'id="editorAvatarBtn"',
            'id="ktmRoomAvatarBtn"',
            'id="botAvatarDialog"',
            'id="botAvMotionPill"',
            'id="botAvMotionOnline"',
            'id="botAvMotionBusy"',
            'id="botAvMotionOffline"',
            "bigAv.id = 'botAvatarPreview'",
            "bot-av-shape-slime",
            "봇 모양",
            "눈 표정 · 캐릭터 (14종 + 자동)",
            "슬라임 색상",
        ):
            self.assertIn(required, self.html)

        # Topology SVG must use native vector slime <g> with NO outer frame/ring boxing the silhouette
        topo_fn = _extract_js_block(self.html, "function renderTopology()", "function appendArcEndpointDots(")
        self.assertIn("renderTopologySlime(", topo_fn)
        self.assertNotIn("svg('image'", topo_fn)
        self.assertNotIn("ringAttrs", topo_fn)
        self.assertNotIn("svg('polygon'", topo_fn)

        # Frameless .bot-avatar-badge & shape classes: NO background box, NO border, NO clip-path frame
        for sel in (".bot-av", ".bot-avatar-badge", ".bot-av-inner"):
            with self.subTest(frameless_selector=sel):
                bg = _extract_css_decl(self.html, sel, "background").replace(" ", "")
                bd = _extract_css_decl(self.html, sel, "border").replace(" ", "")
                bs = _extract_css_decl(self.html, sel, "box-shadow").replace(" ", "")
                cp = _extract_css_decl(self.html, sel, "clip-path").replace(" ", "")
                ov = _extract_css_decl(self.html, sel, "overflow").replace(" ", "")
                self.assertEqual(bg, "transparent!important")
                self.assertEqual(bd, "none!important")
                self.assertEqual(bs, "none!important")
                self.assertEqual(cp, "none!important")
                self.assertEqual(ov, "visible")

        slime_svg_w = _extract_css_decl(self.html, ".slime-svg", "width").replace(" ", "")
        slime_svg_h = _extract_css_decl(self.html, ".slime-svg", "height").replace(" ", "")
        slime_svg_filter = _extract_css_decl(self.html, ".slime-svg", "filter")
        self.assertEqual(slime_svg_w, "100%")
        self.assertEqual(slime_svg_h, "100%")
        self.assertIn("drop-shadow(", slime_svg_filter)

        # All 4 shapes (both semantic .shape-* and .bot-av--shape-*) & 8 colors present in CSS without polygon clip frame
        for sh in EXPECTED_SHAPES:
            self.assertIn(f".bot-av--shape-{sh}", self.html)
            self.assertIn(f".shape-{sh}", self.html)
        for col in EXPECTED_COLORS:
            self.assertIn(f".bot-av--color-{col}", self.html)

    def test_aria_labels_i18n_compositor_motion_and_wcag_aa_contrast(self) -> None:
        required_buttons = [
            "inspectorAvatarBtn",
            "editorAvatarBtn",
            "ktmRoomAvatarBtn",
            "botAvCloseBtn",
            "botAvRandomBtn",
            "botAvResetBtn",
            "botAvMotionOnline",
            "botAvMotionBusy",
            "botAvMotionOffline",
            "botAvCancelBtn",
            "botAvSaveBtn",
        ]
        for bid in required_buttons:
            with self.subTest(button_id=bid):
                self.assertIn(bid, self.buttons_by_id)
                self.assertTrue(self.buttons_by_id[bid].get("aria-label", "").strip(), f"Missing aria-label on #{bid}")

        # KO/EN static language wiring in applyStaticLang()
        lang_block = _extract_js_block(self.html, "function applyStaticLang()", "function applyTheme(")
        for key in (
            "#inspectorAvatarBtn",
            "inspectorAvatarBtn",
            "ktmRoomAvatarBtn",
            "#botAvDialogTitle",
            "#botAvShapeHeading",
            "#botAvCharHeading",
            "#botAvColorHeading",
            "Bot Shape",
            "Expression · Character (14 + Auto)",
            "Slime Color",
            "#botAvRandomBtn",
            "#botAvResetBtn",
            "botAvMotionPill",
            "#botAvMotionOnline",
            "#botAvMotionBusy",
            "#botAvMotionOffline",
            "#botAvSaveBtn",
            "#botAvCancelBtn",
        ):
            self.assertIn(key, lang_block)

        # Compositor-only transitions <= 180ms, compositor-only @keyframes & prefers-reduced-motion
        av_css_start = self.html.index("/* --- Bot Character Avatar System & Picker (#botAvatarDialog) --- */")
        style_end = self.html.index("</style>", av_css_start)
        av_css = self.html[av_css_start:style_end]
        self.assertIn("@media (prefers-reduced-motion: reduce)", av_css)
        self.assertIn(":focus-visible", av_css)
        self.assertIn(".peer-avatar-btn:focus-visible", av_css)
        self.assertIn(".bot-avatar-badge:hover .slime-body", av_css)
        self.assertIn(".slime-pop", av_css)
        self.assertNotIn("clip-path:polygon(", av_css.replace(" ", ""))

        # Verify reduced-motion explicitly disables .slime-body, .slime-eyes, .slime-pop
        rm_idx = av_css.index("@media (prefers-reduced-motion: reduce)")
        rm_block = av_css[rm_idx:]
        for sel in (".slime-body", ".slime-eyes", ".slime-pop"):
            self.assertIn(sel, rm_block)
        self.assertIn("animation:none!important;transition:none!important", rm_block.replace(" ", ""))

        # Verify all 6 slime @keyframes exist and animate ONLY transform and opacity
        for kf in EXPECTED_SLIME_KEYFRAMES:
            with self.subTest(keyframe=kf):
                m = re.search(rf"@keyframes\s+{re.escape(kf)}\s*\{{((?:[^{{}}]*\{{[^{{}}]*\}}[^{{}}]*)+)\}}", av_css)
                self.assertIsNotNone(m, f"Missing @keyframes {kf}")
                kf_body = m.group(1)
                for decl_block in re.findall(r"\{([^{}]+)\}", kf_body):
                    for decl in decl_block.split(";"):
                        decl = decl.strip()
                        if not decl:
                            continue
                        prop = decl.split(":", 1)[0].strip().lower()
                        self.assertIn(
                            prop,
                            ("transform", "opacity"),
                            f"Non-compositor property {prop!r} in @keyframes {kf}",
                        )
                self.assertNotRegex(kf_body, r"\b(filter|blur|box-shadow|width|height|top|left|margin|padding)\b")

        for m in re.finditer(r"transition\s*:\s*([^;}]+)", av_css):
            self.assertNotRegex(m.group(1), r"\b(width|height|left|right|top|bottom|margin|padding|all|border-color|background)\b")
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 180)

        # WCAG AA >= 4.5:1 on all 8 bot avatar palettes (dark & light)
        for col in EXPECTED_COLORS:
            for sel in (f".bot-av--color-{col}", f':root[data-theme="light"] .bot-av--color-{col}'):
                with self.subTest(palette=sel):
                    fg = _parse_hex(_extract_css_decl(self.html, sel, "--bot-av-fg"))
                    bg = _parse_hex(_extract_css_decl(self.html, sel, "--bot-av-bg"))
                    ratio = _contrast(fg, bg)
                    self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

        # WCAG AA >= 4.5:1 on all dialog surfaces, tiles, motion pills, buttons (dark & light)
        surface_selectors = [
            ".bot-av-trigger-btn",
            ':root[data-theme="light"] .bot-av-trigger-btn',
            "dialog.bot-av-dialog",
            ':root[data-theme="light"] dialog.bot-av-dialog',
            ".bot-av-head",
            ':root[data-theme="light"] .bot-av-head',
            ".bot-av-preview-card",
            ':root[data-theme="light"] .bot-av-preview-card',
            ".bot-av-motion-btn",
            ':root[data-theme="light"] .bot-av-motion-btn',
            '.bot-av-motion-btn[aria-pressed="true"]',
            ':root[data-theme="light"] .bot-av-motion-btn[aria-pressed="true"]',
            ".bot-av-sec-title",
            ':root[data-theme="light"] .bot-av-sec-title',
            ".bot-av-char-tile",
            ':root[data-theme="light"] .bot-av-char-tile',
            '.bot-av-char-tile[aria-pressed="true"]',
            ':root[data-theme="light"] .bot-av-char-tile[aria-pressed="true"]',
            ".bot-av-shape-btn",
            ':root[data-theme="light"] .bot-av-shape-btn',
            '.bot-av-shape-btn[aria-pressed="true"]',
            ':root[data-theme="light"] .bot-av-shape-btn[aria-pressed="true"]',
            ".bot-av-color-btn",
            ':root[data-theme="light"] .bot-av-color-btn',
            '.bot-av-color-btn[aria-pressed="true"]',
            ':root[data-theme="light"] .bot-av-color-btn[aria-pressed="true"]',
            ".bot-av-action-btn",
            ':root[data-theme="light"] .bot-av-action-btn',
            ".bot-av-primary-btn",
            ':root[data-theme="light"] .bot-av-primary-btn',
            ".bot-av-foot",
            ':root[data-theme="light"] .bot-av-foot',
        ]
        for sel in surface_selectors:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, "color"))
                bg = _parse_hex(_extract_css_decl(self.html, sel, "background"))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")


if __name__ == "__main__":
    unittest.main()
