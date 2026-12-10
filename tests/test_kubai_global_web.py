"""Regression tests for Global Kubai Duotone Icons & Unified Menus/Tabs across dashboard.html."""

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

FORBIDDEN_OS_EMOJIS = (
    "💬",
    "📋",
    "🔎",
    "☀️",
    "⚡",
    "📄",
    "🚀",
    "🧭",
    "🧘",
    "🌙",
    "🔔",
    "🔕",
    "📞",
    "📲",
    "⬆️",
    "🌐",
    "🫧",
    "💾",
    "📥",
    "📊",
    "📡",
    "🗑️",
    "📱",
    "☁️",
    "💻",
    "🪽",
    "🎨",
    "🔌",
    "⏸",
    "⏹",
    "📜",
    "🎙️",
    "♻️",
    "🗓",
    "🎛",
    "⬇",
    "📝",
    "🧾",
    "🔥",
    "🤖",
    "⏳",
    "👀",
    "✅",
    "☑",
    "☰",
    "🔑",
    "▶️",
    "⏸️",
    "⭐",
    "⌨️",
    "🗂",
    "🏷️",
    "🍎",
    "🖥️",
    "🔗",
    "📷",
    "🔊",
    "📨",
    "🎉",
    "📖",
    "📻",
    "✋",
    "↗️",
    "🎲",
    "🔐",
    "🆔",
    "🗑️",
    "🗑",
    "🔴",
    "🟡",
    "🟢",
    "⚪",
)

REQUIRED_KUB_ICONS = (
    "chat",
    "board",
    "plus",
    "search",
    "more",
    "menu",
    "sun",
    "bolt",
    "doc",
    "rocket",
    "compass",
    "zen",
    "moon",
    "bell",
    "bell-off",
    "phone",
    "mobile-install",
    "update-arrow",
    "globe",
    "bubbles",
    "save",
    "download",
    "chart",
    "panel",
    "pause",
    "play",
    "stop",
    "key",
    "filter",
    "export",
    "trash",
    "palette",
    "plug",
    "mic",
    "calendar",
    "list",
    "check",
    "eye",
    "flame",
    "clock",
    "chevron",
    "refresh",
    "host",
    "bot",
    "cloud",
    "laptop",
    "shield",
    "keyboard",
    "pin",
    "copy",
    "tag",
    "smartphone",
    "link",
    "qr",
    "speaker",
    "mic-off",
    "hand",
    "share",
    "edit",
    "target",
    "spark",
    "paperclip",
    "gear",
    "dice",
    "book",
    "mail",
    "feather",
    "id-card",
    "user",
    "alert",
)

EXPECTED_GLOBAL_KUBAI_KEYFRAMES = (
    "kubIcoSunSpin",
    "kubIcoBoltZap",
    "kubIcoRocketLift",
    "kubIcoCompassTilt",
    "kubIcoPlusPop",
    "kubIcoRefreshSpin",
    "kubIcoSlidersNudge",
    "kubIcoDownloadDrop",
    "kubIcoUploadLift",
    "kubIcoSparkPulse",
    "kubIcoKeyTurn",
)


def _extract_style_css(html: str) -> str:
    m = re.search(r"<style>([\s\S]*?)</style>", html, re.IGNORECASE)
    assert m is not None
    return m.group(1)


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _parse_root_vars(rule_body: str) -> dict[str, str]:
    return {
        m.group(1): m.group(2).strip()
        for m in re.finditer(r"(--[a-z0-9-]+)\s*:\s*([^;]+)", rule_body, re.IGNORECASE)
    }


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


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for JS behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


def _extract_element_block(html: str, open_prefix: str, tag_name: str) -> str:
    start = html.index(open_prefix)
    tag_re = re.compile(rf"<(/?){tag_name}\b", re.IGNORECASE)
    depth = 0
    for m in tag_re.finditer(html, start):
        if m.group(1) == "/":
            depth -= 1
            if depth == 0:
                close_end = html.index(">", m.end()) + 1
                return html[start:close_end]
        else:
            depth += 1
    raise AssertionError(f"Unclosed <{tag_name}> starting at {open_prefix!r}")


class _SurfaceButtonAudit(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.buttons: dict[str, dict] = {}
        self._cur: dict | None = None
        self._in_svg = False

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        amap = {k.lower(): ("" if v is None else v) for k, v in attrs}
        if t == "button":
            self._cur = {
                "attrs": amap,
                "svgs": [],
                "duo": [],
                "slots": [],
                "lbls": [],
                "text": [],
            }
            if amap.get("id"):
                self.buttons[amap["id"]] = self._cur
        elif self._cur is not None:
            if t == "svg":
                self._in_svg = True
                self._cur["svgs"].append(amap)
            elif self._in_svg and "ktm-ico-duo" in amap.get("class", "").split():
                self._cur["duo"].append((t, amap))
            elif t == "span":
                cls = set(amap.get("class", "").split())
                if "kub-ico-slot" in cls and amap.get("data-kub-ico"):
                    self._cur["slots"].append(amap["data-kub-ico"])
                if "kub-lbl" in cls:
                    self._cur["lbls"].append(amap)

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t == "svg":
            self._in_svg = False
        elif t == "button":
            self._cur = None

    def handle_data(self, data: str) -> None:
        if self._cur is not None and data.strip():
            self._cur["text"].append(data.strip())


class KubaiGlobalWebStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)

    def test_security_zero_innerhtml_settxt_untouched_and_node_check(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        self.assertIn(
            "const setTxt = (sel, ko, en) => { const n = document.querySelector(sel); if (n) n.textContent = t(ko, en); };",
            self.html,
        )
        self.assertIn("document.createElementNS(KUB_SVG_NS, 'svg')", self.html)
        self.assertIn("const KUB_SVG_NS = 'http://www.w3.org/2000/svg';", self.html)

        # Prompt builders untouched & keep approval/completion reporting contracts
        cloud_start = self.html.index("function buildCloudAgentPrompt(")
        cloud_end = self.html.index("\n}\n", cloud_start)
        cloud_body = self.html[cloud_start:cloud_end]
        self.assertIn("buildCloudAgentPrompt", cloud_body)
        self.assertNotIn("createKubaiIcon", cloud_body)

        vault_start = self.html.index("function buildAppBotVaultPrompt(")
        vault_end = self.html.index("\n}\n", vault_start)
        vault_body = self.html[vault_start:vault_end]
        self.assertIn("buildAppBotVaultPrompt", vault_body)
        self.assertNotIn("createKubaiIcon", vault_body)

        # Verify #mcpDialog stays before #tokenDialog and <YOUR_HUB_TOKEN> + announceSr + ONBOARDING_MILESTONES preserved
        self.assertLess(self.html.index('id="mcpDialog"'), self.html.index('id="tokenDialog"'))
        self.assertIn("<YOUR_HUB_TOKEN>", self.html)
        self.assertIn("announceSr", self.html)
        self.assertIn("ONBOARDING_MILESTONES", self.html)

        # node --check on EVERY extracted <script> block
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for script syntax verification")
        scripts = _extract_scripts(self.html)
        self.assertGreaterEqual(len(scripts), 2)
        for idx, script in enumerate(scripts):
            if not script.strip():
                continue
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_zero_os_emojis_across_primary_html_surfaces_and_icons_attached(self) -> None:
        surfaces = {
            "topline": _extract_element_block(self.html, '<div class="topline">', "div"),
            "moreToolsMenu": _extract_element_block(self.html, '<div id="moreToolsMenu"', "div"),
            "topoContextMenu": _extract_element_block(self.html, '<div id="topoContextMenu"', "div"),
            "boardViewSwitcher": _extract_element_block(self.html, '<div id="boardViewSwitcher"', "div"),
            "boardGroupBy": _extract_element_block(self.html, '<div id="boardGroupBy"', "div"),
            "boardExportMenu": _extract_element_block(self.html, '<div id="boardExportMenu"', "div"),
            "boardColumns": _extract_element_block(self.html, '<div id="boardColumns"', "div"),
            "boardBulkBar": _extract_element_block(self.html, '<div id="boardBulkBar"', "div"),
            "sidebarTabs": _extract_element_block(self.html, '<div class="tabs kub-tabset', "div"),
            "manageActions": _extract_element_block(self.html, '<div class="manage-actions">', "div"),
            "installTargetTabs": _extract_element_block(self.html, '<div class="wiz-target-pills" id="installTargetTabs"', "div"),
            "todayOverviewDialog": _extract_element_block(self.html, '<dialog id="todayOverviewDialog"', "dialog"),
            "activityFeedDialog": _extract_element_block(self.html, '<dialog id="activityFeedDialog"', "dialog"),
            "cmdPaletteDialog": _extract_element_block(self.html, '<dialog id="cmdPaletteDialog"', "dialog"),
            "mobileMenuDialog": _extract_element_block(self.html, '<dialog id="mobileMenuDialog"', "dialog"),
            "installAppDialog": _extract_element_block(self.html, '<dialog id="installAppDialog"', "dialog"),
            "updateDialog": _extract_element_block(self.html, '<dialog id="updateDialog"', "dialog"),
            "peerUpdateDialog": _extract_element_block(self.html, '<dialog id="peerUpdateDialog"', "dialog"),
            "taskDialog": _extract_element_block(self.html, '<dialog id="taskDialog"', "dialog"),
            "mcpDialog": _extract_element_block(self.html, '<dialog id="mcpDialog"', "dialog"),
            "tokenDialog": _extract_element_block(self.html, '<dialog id="tokenDialog"', "dialog"),
            "voiceSettingsDialog": _extract_element_block(self.html, '<dialog id="voiceSettingsDialog"', "dialog"),
            "telephonySettingsDialog": _extract_element_block(self.html, '<dialog id="telephonySettingsDialog"', "dialog"),
            "linkSafetyDialog": _extract_element_block(self.html, '<dialog id="linkSafetyDialog"', "dialog"),
            "mediaLightbox": _extract_element_block(self.html, '<dialog id="mediaLightbox"', "dialog"),
            "svcGuideDialog": _extract_element_block(self.html, '<dialog id="svcGuideDialog"', "dialog"),
            "onboardingDialog": _extract_element_block(self.html, '<dialog id="onboardingDialog"', "dialog"),
            "peerHistoryDialog": _extract_element_block(self.html, '<dialog id="peerHistoryDialog"', "dialog"),
            "voiceCallOverlay": _extract_element_block(self.html, '<dialog id="voiceCallOverlay"', "dialog"),
            "pwaFilePreviewDialog": _extract_element_block(self.html, '<dialog id="pwaFilePreviewDialog"', "dialog"),
            "getStartedDialog": _extract_element_block(self.html, '<dialog id="getStartedDialog"', "dialog"),
            "hostCliManagerDialog": _extract_element_block(self.html, '<dialog id="hostCliManagerDialog"', "dialog"),
            "botAvatarDialog": _extract_element_block(self.html, '<dialog id="botAvatarDialog"', "dialog"),
        }
        for name, snippet in surfaces.items():
            for emoji in FORBIDDEN_OS_EMOJIS:
                with self.subTest(surface=name, emoji=emoji):
                    self.assertNotIn(emoji, snippet, f"OS emoji {emoji!r} still present in {name}")

        # Verify #registerDialog non-<option> controls use Kubai icon slots and ZERO OS emojis
        reg_dialog = _extract_element_block(self.html, '<dialog id="registerDialog"', "dialog")
        reg_no_options = re.sub(r"<option\b[^>]*>.*?</option>", "", reg_dialog, flags=re.S | re.I)
        for emoji in FORBIDDEN_OS_EMOJIS:
            with self.subTest(surface="registerDialog_non_option", emoji=emoji):
                self.assertNotIn(emoji, reg_no_options, f"OS emoji {emoji!r} still present in #registerDialog outside <option>")
        for ico in ("host", "bot", "feather"):
            self.assertIn(f'data-kub-ico="{ico}"', reg_no_options)

        # Verify every polished dialog embeds at least one Kubai icon slot
        for dlg_name in (
            "installAppDialog",
            "updateDialog",
            "peerUpdateDialog",
            "taskDialog",
            "mcpDialog",
            "tokenDialog",
            "voiceSettingsDialog",
            "telephonySettingsDialog",
            "linkSafetyDialog",
            "mediaLightbox",
            "svcGuideDialog",
            "onboardingDialog",
            "peerHistoryDialog",
            "voiceCallOverlay",
            "pwaFilePreviewDialog",
            "getStartedDialog",
            "hostCliManagerDialog",
            "botAvatarDialog",
        ):
            with self.subTest(dialog_has_kub_slot=dlg_name):
                self.assertIn('class="kub-ico-slot" data-kub-ico="', surfaces[dlg_name])

        # Audit .topline buttons: inline Kubai line-duo SVGs + explicit aria-label
        top_audit = _SurfaceButtonAudit()
        top_audit.feed(surfaces["topline"])
        for bid in ("openMessenger", "toggleBoard", "newPeer", "globalSearchBtn", "moreToolsBtn", "mobileMenuBtn"):
            with self.subTest(topline_btn=bid):
                btn = top_audit.buttons[bid]
                self.assertTrue(btn["attrs"].get("aria-label", "").strip())
                self.assertGreaterEqual(len(btn["svgs"]), 1, f"#{bid} missing Kubai SVG")
                self.assertGreaterEqual(len(btn["duo"]), 1, f"#{bid} missing .ktm-ico-duo layer")
                for svg in btn["svgs"]:
                    self.assertEqual(svg.get("aria-hidden"), "true")
                    self.assertEqual(svg.get("focusable"), "false")

        # Audit ALL 20 #moreToolsMenu buttons (including previously blank 4 slots)
        mtm_audit = _SurfaceButtonAudit()
        mtm_audit.feed(surfaces["moreToolsMenu"])
        self.assertEqual(len(mtm_audit.buttons), 20)
        for bid, btn in mtm_audit.buttons.items():
            with self.subTest(more_tools_btn=bid):
                has_icon = bool(btn["slots"]) or bool(btn["svgs"])
                self.assertTrue(has_icon, f"#moreToolsMenu button #{bid} has no Kubai icon slot or SVG")
                self.assertTrue(btn["attrs"].get("aria-label", "").strip(), f"#{bid} missing aria-label")

        for previously_blank in ("toggleInstruments", "toggleInspector", "pause", "tokenButton"):
            with self.subTest(filled_blank_slot=previously_blank):
                self.assertGreaterEqual(len(mtm_audit.buttons[previously_blank]["slots"]), 1)
                self.assertGreaterEqual(len(mtm_audit.buttons[previously_blank]["lbls"]), 1)

    def test_zero_os_emojis_in_runtime_renderers_and_kubai_factory_used(self) -> None:
        # 1. renderMobileMenuSheet
        m_start = self.html.index("function renderMobileMenuSheet()")
        m_end = self.html.index("if ($('mobileMenuBtn'))", m_start)
        mob_fn = self.html[m_start:m_end]
        self.assertIn("createKubaiIcon(item.kubIcon)", mob_fn)
        for emoji in FORBIDDEN_OS_EMOJIS:
            self.assertNotIn(emoji, mob_fn, f"OS emoji {emoji!r} found in renderMobileMenuSheet()")

        # 2. renderTodayOverview
        t_start = self.html.index("function renderTodayOverview()")
        t_end = self.html.index("function openTodayOverviewDialog(", t_start)
        today_fn = self.html[t_start:t_end]
        self.assertIn("createKubaiIcon(", today_fn)
        for emoji in ("🔔", "🔥", "💬", "☀️", "📄"):
            self.assertNotIn(emoji, today_fn, f"OS emoji {emoji!r} found in renderTodayOverview()")

        # 3. renderActivityFeed
        a_start = self.html.index("function renderActivityFeed()")
        a_end = self.html.index("function renderActivityFeedIfOpen(", a_start)
        af_fn = self.html[a_start:a_end]
        self.assertIn("createKubaiIcon(", af_fn)
        for emoji in ("💬", "📋", "🔔", "🤖"):
            self.assertNotIn(emoji, af_fn, f"OS emoji {emoji!r} found in renderActivityFeed()")

        # 4. Command Palette catalog + renderer
        c_start = self.html.index("function buildCommandPaletteCatalog()")
        c_end = self.html.index("const segs =", c_start)
        cmd_src = self.html[c_start:c_end]
        self.assertIn("createKubaiIcon(item.kubIcon", cmd_src)
        for emoji in ("⏳", "📢", "📝", "👥", "💬", "📋", "🕸️", "🔌", "🔄", "🔎", "⌨️", "📌", "🔔", "⚡", "🕒", "🟢", "⚪", "🌙", "☀️"):
            self.assertNotIn(emoji, cmd_src, f"OS emoji {emoji!r} found in Command Palette")

        # 5. renderPeers & renderDeletedPeers
        p_start = self.html.index("function renderPeers()")
        p_end = self.html.index("function renderFlow()", p_start)
        peers_src = self.html[p_start:p_end]
        self.assertIn("createKubaiIcon(", peers_src)
        for emoji in ("🚀", "⏸", "🔕", "⏳", "⚡", "♻️"):
            self.assertNotIn(emoji, peers_src, f"OS emoji {emoji!r} found in renderPeers/renderDeletedPeers")

    def test_unified_popovers_tab_strips_theme_tokens_and_wcag_aa_contrast(self) -> None:
        # Popover rules must NOT contain hardcoded #0e1725 or #0f1724
        for sel in (".board-export-menu", ".topo-ctx-menu", ".bmf-popover"):
            m = re.search(rf"{re.escape(sel)}\{{([^}}]+)\}}", self.css)
            self.assertIsNotNone(m, f"Missing CSS rule for {sel}")
            assert m is not None
            body = m.group(1).lower()
            self.assertNotIn("#0e1725", body, f"Hardcoded #0e1725 still in {sel}")
            self.assertNotIn("#0f1724", body, f"Hardcoded #0f1724 still in {sel}")
            self.assertIn("var(--kub-pop-bg)", body, f"{sel} must use theme-aware var(--kub-pop-bg)")
            self.assertIn("border-radius:14px", body, f"{sel} must use unified 14px floating card radius")

        # .kub-pop-card class attached to all 7 unified popover/drawer surfaces
        for el_id in (
            "moreToolsMenu",
            "boardMultiFilterPopover",
            "boardExportMenu",
            "topoContextMenu",
            "pairPopover",
            "hostPopover",
            "mobileMenuDialog",
        ):
            with self.subTest(popover_card=el_id):
                self.assertRegex(self.html, rf'id="{el_id}"[^>]*class="[^"]*\bkub-pop-card\b')

        # .kub-tabset attached to unified tab strips (+ #mcpFormatTabs styled in CSS)
        for el_id in (
            "boardViewSwitcher",
            "boardGroupBy",
            "boardMobileTabs",
            "activityFeedTabs",
            "ktmGalleryTabs",
            "codeArtifactMermaidTabs",
        ):
            with self.subTest(tabset=el_id):
                self.assertRegex(self.html, rf'id="{el_id}"[^>]*class="[^"]*\bkub-tabset\b')
        self.assertIn('class="tabs kub-tabset kub-tabset--folder"', self.html)
        self.assertIn('class="ktm-split-tabs kub-tabset"', self.html)
        self.assertIn(".kub-tabset,#mcpFormatTabs{", self.css)

        # WCAG AA contrast verification in both dark & light themes
        m_dark = re.search(r":root\{([^}]+)\}", self.css)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.css)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))

        for theme, vmap in (("dark", dark_vars), ("light", light_vars)):
            # Popover text >= 4.5:1 on --kub-pop-bg
            ratio_pop_txt = _contrast(_parse_hex(vmap["--text"]), _parse_hex(vmap["--kub-pop-bg"]))
            self.assertGreaterEqual(ratio_pop_txt, 4.5, f"{theme} popover text contrast {ratio_pop_txt:.2f}:1 < 4.5:1")
            # Icon strokes >= 3.0:1 on --kub-pop-bg
            ratio_ico = _contrast(_parse_hex(vmap["--kub-ico-fg"]), _parse_hex(vmap["--kub-pop-bg"]))
            self.assertGreaterEqual(ratio_ico, 3.0, f"{theme} icon stroke contrast {ratio_ico:.2f}:1 < 3.0:1")
            # Tab text >= 4.5:1 on strip & active bg
            ratio_tab = _contrast(_parse_hex(vmap["--kub-tab-fg"]), _parse_hex(vmap["--kub-tab-strip-bg"]))
            self.assertGreaterEqual(ratio_tab, 4.5, f"{theme} tab text contrast {ratio_tab:.2f}:1 < 4.5:1")
            ratio_tab_act = _contrast(_parse_hex(vmap["--kub-tab-active-fg"]), _parse_hex(vmap["--kub-tab-active-bg"]))
            self.assertGreaterEqual(ratio_tab_act, 4.5, f"{theme} active tab contrast {ratio_tab_act:.2f}:1 < 4.5:1")

    def test_gpu_only_motion_150ms_cap_and_nested_reduced_motion_hover_guards(self) -> None:
        kub_start = self.css.index("/* --- Global Kubai Duotone Icons & Unified Menus/Tabs --- */")
        kub_css = self.css[kub_start:]

        # Every transition in Global Kubai CSS uses ONLY transform/opacity and <= 150ms
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", kub_css):
            tr = m.group(1).strip()
            if tr.startswith("none"):
                continue
            with self.subTest(transition=tr):
                self.assertNotRegex(tr, r"\b(width|height|left|right|top|bottom|margin|padding|all|background|color|border|filter)\b")
                for ms in re.finditer(r"(\d+)ms", tr):
                    self.assertLessEqual(int(ms.group(1)), 150, f"Transition > 150ms: {tr!r}")

        self.assertNotIn("will-change", kub_css)
        self.assertNotIn("blur(", kub_css)

        # Nested @media (prefers-reduced-motion: no-preference){ @media (hover: hover){ ... } }
        nested = re.search(
            r"@media\s*\(\s*prefers-reduced-motion\s*:\s*no-preference\s*\)\s*\{\s*@media\s*\(\s*hover\s*:\s*hover\s*\)\s*\{([\s\S]*?)\}\s*\}",
            self.css,
        )
        self.assertIsNotNone(nested)
        assert nested is not None
        nested_body = nested.group(1)

        for kf in EXPECTED_GLOBAL_KUBAI_KEYFRAMES:
            with self.subTest(keyframe=kf):
                self.assertIn(kf, nested_body, f"{kf} must be gated inside nested prefers-reduced-motion + hover: hover")
                km = re.search(rf"@keyframes\s+{kf}\s*\{{([\s\S]*?)\}}\s*(?=@|\.|#|:|\s)", self.css)
                self.assertIsNotNone(km, f"Missing @keyframes {kf}")
                assert km is not None
                props = re.findall(r"([a-z-]+)\s*:", km.group(1))
                self.assertTrue(props)
                for p in props:
                    self.assertIn(p, ("transform", "opacity"), f"@keyframes {kf} mutates non-GPU property {p!r}")


class KubaiGlobalWebNodeBehavioralTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_create_kubai_icon_namespace_duotone_and_ko_en_i18n_preserves_svgs(self) -> None:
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
  classList: {
   _s: new Set(),
   contains(c) { return this._s.has(c); },
   toggle(c, f) { const n = f === undefined ? !this._s.has(c) : Boolean(f); if (n) this._s.add(c); else this._s.delete(c); },
  },
  setAttribute(k, v) { attrs[k] = String(v); if (k.startsWith('data-')) this.dataset[k.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = String(v); },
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
  set textContent(v) { _text = String(v); if (children.length && !selLock(node)) children.length = 0; },
 };
 return node;
}
function selLock() { return false; }

const byId = {};
const bySel = {};
function makeIconBtn(id, iconName, lblText) {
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
let lang = 'ko';
let paused = false;
let boardOpen = false;
let inspectorCollapsed = true;
let selected = '';
let registerKind = 'service';
let ktmReplyTo = null;
const I18N = {};
const t = (ko, en) => (lang === 'ko' ? ko : en);
const resolveLangToggleMeta = l => ({ label: l === 'ko' ? 'EN' : '한', ariaLabel: 'Switch language' });
const setRegisterKind = () => {};
const syncGithubStarUi = () => {};
const renderMcpFormatTabLabels = () => {};
const syncMcpCopyButton = () => {};
const renderTokenDialogMeta = () => {};
const syncAutoReadBtnUi = () => {};
const renderTelephonyPeerOptions = () => {};
const renderTelephonyIfOpen = () => {};
const renderLinkSafetyIfOpen = () => {};
const syncThemeButton = () => {};
const renderInstallWizard = () => {};
const renderServiceGuideIfOpen = () => {};
const renderOnboardingIfOpen = () => {};
const renderMcpDialogIfOpen = () => {};
const renderPeerUpdateIfOpen = () => {};
const setKtmBtnLabel = () => {};
byId.viewFilters = makeNode('nav');
"""
            + "\n"
            + factory_src
            + "\n"
            + lang_src
            + r"""
const testIds = [
 ['openOnboardingBtn', 'compass', '시작'],
 ['toggleInspector', 'inspector', '봇 관리'],
 ['pause', 'pause', '일시정지'],
 ['installAppBtn', 'mobile-install', '앱 설치'],
 ['tokenButton', 'key', '연결 설정'],
 ['tab-peers', 'bot', '봇 목록'],
 ['tab-flow', 'activity', '전달 로그'],
 ['deletedPeersTitle', 'trash', '삭제된 봇'],
 ['openDirectChat', 'chat', '대화방'],
 ['boardViewKanbanBtn', 'board', '보드'],
 ['boardViewListBtn', 'list', '리스트'],
 ['boardExportCopyMd', 'doc', '마크다운 복사'],
 ['colTitleQueued', 'clock', '대기'],
 ['bulkMoveDone', 'check', '완료'],
 ['topoCtxChatBtn', 'chat', '대화방 열기'],
 ['todayOverviewTitle', 'sun', '오늘의 워크스페이스 요약'],
];
for (const [id, ico, lbl] of testIds) makeIconBtn(id, ico, lbl);

// Hydrate icon slots via createKubaiIcon
hydrateKubaiIconSlots(document);

// Verify all KUB_ICONS produce valid SVG namespace + .ktm-ico-duo layer
const iconAudit = {};
for (const key of Object.keys(KUB_ICONS)) {
 const svg = createKubaiIcon(key);
 const hasDuo = Boolean(svg.querySelector('.ktm-ico-duo'));
 iconAudit[key] = {
  ns: svg.namespaceURI,
  tag: svg.tagName,
  viewBox: svg.getAttribute('viewBox'),
  stroke: svg.getAttribute('stroke'),
  ariaHidden: svg.getAttribute('aria-hidden'),
  focusable: svg.getAttribute('focusable'),
  hasDuo,
 };
}

// Toggle KO -> EN -> KO and verify every button keeps its SVG child AND has zero emojis
lang = 'en';
applyStaticLang();
const enLabels = {};
const enSvgPreserved = {};
for (const [id] of testIds) {
 const btn = byId[id];
 const slot = btn.querySelector('.kub-ico-slot');
 enSvgPreserved[id] = Boolean(slot && slot.children.length === 1 && slot.children[0].tagName === 'svg' && slot.children[0].namespaceURI === SVG_NS);
 enLabels[id] = btn.querySelector('.kub-lbl').textContent;
}

lang = 'ko';
applyStaticLang();
const koLabels = {};
const koSvgPreserved = {};
for (const [id] of testIds) {
 const btn = byId[id];
 const slot = btn.querySelector('.kub-ico-slot');
 koSvgPreserved[id] = Boolean(slot && slot.children.length === 1 && slot.children[0].tagName === 'svg' && slot.children[0].namespaceURI === SVG_NS);
 koLabels[id] = btn.querySelector('.kub-lbl').textContent;
}

console.log(JSON.stringify({
 iconCount: Object.keys(KUB_ICONS).length,
 iconAudit,
 enLabels,
 enSvgPreserved,
 koLabels,
 koSvgPreserved,
}));
"""
        )

        self.assertGreaterEqual(res["iconCount"], len(REQUIRED_KUB_ICONS))
        for icon_key in REQUIRED_KUB_ICONS:
            with self.subTest(kub_icon=icon_key):
                self.assertIn(icon_key, res["iconAudit"])
                info = res["iconAudit"][icon_key]
                self.assertEqual(info["ns"], "http://www.w3.org/2000/svg")
                self.assertEqual(info["tag"], "svg")
                self.assertEqual(info["viewBox"], "0 0 24 24")
                self.assertEqual(info["stroke"], "currentColor")
                self.assertEqual(info["ariaHidden"], "true")
                self.assertEqual(info["focusable"], "false")
                self.assertTrue(info["hasDuo"], f"KUB_ICONS[{icon_key!r}] missing .ktm-ico-duo layer")

        for btn_id, ok in res["enSvgPreserved"].items():
            with self.subTest(en_svg_preserved=btn_id):
                self.assertTrue(ok, f"EN toggle erased SVG icon inside #{btn_id}")
        for btn_id, ok in res["koSvgPreserved"].items():
            with self.subTest(ko_svg_preserved=btn_id):
                self.assertTrue(ok, f"KO toggle erased SVG icon inside #{btn_id}")

        # Verify KO/EN labels contain ZERO restored OS emojis
        for lang_name, labels in (("en", res["enLabels"]), ("ko", res["koLabels"])):
            for btn_id, text_val in labels.items():
                with self.subTest(lang=lang_name, label_id=btn_id):
                    self.assertTrue(text_val.strip(), f"Empty {lang_name} label for #{btn_id}")
                    for emoji in FORBIDDEN_OS_EMOJIS:
                        self.assertNotIn(emoji, text_val, f"{lang_name} label for #{btn_id} restored emoji {emoji!r}")

        self.assertEqual(res["enLabels"]["openOnboardingBtn"], "Start")
        self.assertEqual(res["koLabels"]["openOnboardingBtn"], "시작")
        self.assertEqual(res["enLabels"]["boardViewKanbanBtn"], "Board")
        self.assertEqual(res["koLabels"]["boardViewKanbanBtn"], "보드")
        self.assertEqual(res["enLabels"]["topoCtxChatBtn"], "Open Chat")
        self.assertEqual(res["koLabels"]["topoCtxChatBtn"], "대화방 열기")

    def test_dialog_ko_en_i18n_preserves_kubai_svgs_without_restoring_emojis(self) -> None:
        i18n_start = self.html.index("const I18N = Object.freeze({")
        i18n_end = self.html.index("// Untrusted strings", i18n_start)
        i18n_src = self.html[i18n_start:i18n_end]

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
  classList: {
   _s: new Set(),
   contains(c) { return this._s.has(c); },
   toggle(c, f) { const n = f === undefined ? !this._s.has(c) : Boolean(f); if (n) this._s.add(c); else this._s.delete(c); },
  },
  setAttribute(k, v) { attrs[k] = String(v); if (k.startsWith('data-')) this.dataset[k.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = String(v); },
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
const i18nNodes = [];
function makeDialogNode(id, iconName, lblText, i18nKey = '') {
 const host = makeNode('div');
 host.setAttribute('id', id);
 if (i18nKey) { host.setAttribute('data-i18n', i18nKey); i18nNodes.push(host); }
 const slot = makeNode('span');
 slot.setAttribute('class', 'kub-ico-slot');
 slot.setAttribute('data-kub-ico', iconName);
 const lbl = makeNode('span');
 lbl.setAttribute('class', 'kub-lbl');
 lbl.textContent = lblText;
 host.append(slot, lbl);
 byId[id] = host;
 bySel['#' + id] = host;
 bySel['#' + id + ' .kub-lbl'] = lbl;
 return host;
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
  if (sel === '[data-i18n]') return i18nNodes;
  return [];
 },
};
const $ = id => document.getElementById(id);
let lang = 'ko';
let paused = false;
let boardOpen = false;
let inspectorCollapsed = true;
let selected = '';
let registerKind = 'service';
let ktmReplyTo = null;
const t = (ko, en) => (lang === 'ko' ? ko : en);
const resolveLangToggleMeta = l => ({ label: l === 'ko' ? 'EN' : '한', ariaLabel: 'Switch language' });
const setRegisterKind = () => {};
const syncGithubStarUi = () => {};
const renderMcpFormatTabLabels = () => {};
const syncMcpCopyButton = (id, ko, en) => { setKubBtnLabel(id, t(ko, en)); };
const renderTokenDialogMeta = () => {};
const syncAutoReadBtnUi = () => {};
const renderTelephonyPeerOptions = () => {};
const renderTelephonyIfOpen = () => {};
const renderLinkSafetyIfOpen = () => {};
const syncThemeButton = () => {};
const renderInstallWizard = () => {};
const renderServiceGuideIfOpen = () => {};
const renderOnboardingIfOpen = () => {};
const renderMcpDialogIfOpen = () => {};
const renderPeerUpdateIfOpen = () => {};
const setKtmBtnLabel = () => {};
byId.viewFilters = makeNode('nav');
"""
            + "\n"
            + i18n_src
            + "\n"
            + factory_src
            + "\n"
            + lang_src
            + r"""
const dialogNodes = [
 ['installAppTitle', 'mobile-install', '스마트폰 · PC 앱 설치', ''],
 ['installApkDownloadBtn', 'download', '최신 Android 앱 (APK) 다운로드', ''],
 ['updateDialogTitle', 'update-arrow', '앱 · 서버 버전 및 업데이트', ''],
 ['updateServerHead', 'host', '허브 서버 업데이트', ''],
 ['mcpDialogTitle', 'plug', '봇 연결하기', ''],
 ['mcpCopyPicklePeerIdBtn', 'id-card', 'ID 복사 (Peer ID)', ''],
 ['mcpCopyPickleTokenBtn', 'key', 'PW 복사 (허브 토큰)', ''],
 ['savedTokenTitle', 'smartphone', '모바일 앱 연결용 복사', ''],
 ['tokenSubmitBtn', 'plug', '연결 테스트 후 계속', ''],
 ['voiceSettingsTitle', 'mic', '음성 입력 · 목소리 · 통화 설정', ''],
 ['voiceTtsTestBtn', 'speaker', '음성 읽기 테스트', ''],
 ['telephonySettingsTitle', 'phone', '전화·문자(010) 연동 설정', ''],
 ['telephonyTestBtn', 'mail', '테스트 알림 보내기', ''],
 ['registerOpenHostWizardBtn', 'host', '내 PC·서버(Host) 연결 안내', ''],
 ['registerOpenHermesWizardBtn', 'feather', 'Hermes 3단계 연결 마법사 열기', ''],
 ['linkSafetyTitle', 'link', '링크 안전 검사', ''],
 ['mlbDownload', 'download', '다운로드', ''],
 ['svcGuidePromptCopy', 'copy', '프롬프트 복사', ''],
 ['obTitle', 'compass', 'peers-bridge 빠른 시작', 'onboarding.dialog.title'],
 ['peerHistoryChatBtn', 'chat', '대화방 열기', ''],
 ['gsDialogTitle', 'rocket', '시작하기', 'onboarding.gs.title'],
 ['botAvDialogTitle', 'palette', '봇 아바타 설정', ''],
 ['botAvRandomBtn', 'dice', '랜덤', ''],
];
for (const [id, ico, lbl, key] of dialogNodes) makeDialogNode(id, ico, lbl, key);
hydrateKubaiIconSlots(document);

lang = 'en';
applyStaticLang();
const enLabels = {};
const enSvgOk = {};
for (const [id] of dialogNodes) {
 const n = byId[id];
 const slot = n.querySelector('.kub-ico-slot');
 enSvgOk[id] = Boolean(slot && slot.children.length === 1 && slot.children[0].tagName === 'svg' && slot.children[0].namespaceURI === SVG_NS);
 enLabels[id] = n.querySelector('.kub-lbl').textContent;
}

lang = 'ko';
applyStaticLang();
const koLabels = {};
const koSvgOk = {};
for (const [id] of dialogNodes) {
 const n = byId[id];
 const slot = n.querySelector('.kub-ico-slot');
 koSvgOk[id] = Boolean(slot && slot.children.length === 1 && slot.children[0].tagName === 'svg' && slot.children[0].namespaceURI === SVG_NS);
 koLabels[id] = n.querySelector('.kub-lbl').textContent;
}

console.log(JSON.stringify({ enLabels, enSvgOk, koLabels, koSvgOk }));
"""
        )

        for node_id, ok in res["enSvgOk"].items():
            with self.subTest(dialog_en_svg=node_id):
                self.assertTrue(ok, f"EN applyStaticLang erased Kubai SVG inside dialog #{node_id}")
        for node_id, ok in res["koSvgOk"].items():
            with self.subTest(dialog_ko_svg=node_id):
                self.assertTrue(ok, f"KO applyStaticLang erased Kubai SVG inside dialog #{node_id}")

        for lang_name, labels in (("en", res["enLabels"]), ("ko", res["koLabels"])):
            for node_id, val in labels.items():
                with self.subTest(dialog_lang=lang_name, node_id=node_id):
                    self.assertTrue(val.strip(), f"Empty {lang_name} dialog label for #{node_id}")
                    for emoji in FORBIDDEN_OS_EMOJIS:
                        self.assertNotIn(emoji, val, f"{lang_name} dialog label #{node_id} restored emoji {emoji!r}")

        self.assertEqual(res["enLabels"]["obTitle"], "peers-bridge Quick Start")
        self.assertEqual(res["koLabels"]["obTitle"], "peers-bridge 빠른 시작")
        self.assertEqual(res["enLabels"]["gsDialogTitle"], "Get started")
        self.assertEqual(res["koLabels"]["gsDialogTitle"], "시작하기")
        self.assertEqual(res["enLabels"]["botAvDialogTitle"], "Bot Avatar")
        self.assertEqual(res["koLabels"]["botAvDialogTitle"], "봇 아바타 설정")

    def test_no_root_settxt_or_textcontent_overwrite_on_kub_ico_slot_elements(self) -> None:
        """Regression guard: no element containing a .kub-ico-slot may receive a root-level setTxt('#id', ...) write."""
        clean_html = re.sub(r"<script\b[^>]*>.*?</script>", "", self.html, flags=re.S | re.I)
        clean_html = re.sub(r"<style\b[^>]*>.*?</style>", "", clean_html, flags=re.S | re.I)

        void_tags = {
            "area", "base", "br", "col", "embed", "hr", "img",
            "input", "link", "meta", "param", "source", "track", "wbr",
        }

        class _SlotTreeParser(HTMLParser):
            def __init__(self) -> None:
                super().__init__()
                self.stack: list[list[object]] = []  # [tag, id, has_desc_slot, has_direct_slot]
                self.ids_with_desc_slot: set[str] = set()
                self.ids_with_direct_slot: set[str] = set()

            def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
                ad = dict(attrs)
                cls = set((ad.get("class") or "").split())
                is_slot = "kub-ico-slot" in cls or "data-kub-ico" in ad
                if is_slot and self.stack:
                    self.stack[-1][3] = True
                    for item in self.stack:
                        item[2] = True
                if tag.lower() in void_tags:
                    return
                self.stack.append([tag.lower(), ad.get("id") or "", False, False])

            def handle_endtag(self, tag: str) -> None:
                t = tag.lower()
                for i in range(len(self.stack) - 1, -1, -1):
                    if self.stack[i][0] == t:
                        popped = self.stack[i:]
                        del self.stack[i:]
                        for item in popped:
                            eid = str(item[1])
                            if eid and item[2]:
                                self.ids_with_desc_slot.add(eid)
                            if eid and item[3]:
                                self.ids_with_direct_slot.add(eid)
                        break

        parser = _SlotTreeParser()
        parser.feed(clean_html)

        self.assertGreaterEqual(len(parser.ids_with_direct_slot), 50)
        self.assertIn("registerOpenHostWizardBtn", parser.ids_with_direct_slot)
        self.assertIn("ktmOfflineSvcGuide", parser.ids_with_direct_slot)

        # No root-level setTxt('#<id>', ...) may target any element containing a .kub-ico-slot
        root_settxt_offenders: list[str] = []
        for m in re.finditer(r"setTxt\(\s*(['\"])#([A-Za-z0-9_-]+)\1\s*,", self.html):
            eid = m.group(2)
            if eid in parser.ids_with_desc_slot:
                root_settxt_offenders.append(eid)
        self.assertEqual(
            root_settxt_offenders,
            [],
            f"Root-level setTxt('#<id>', ...) wipes .kub-ico-slot SVG on: {root_settxt_offenders}",
        )

        # Explicit check for #registerOpenHostWizardBtn retargeting
        self.assertIn("setTxt('#registerOpenHostWizardBtn .kub-lbl',", self.html)
        self.assertNotIn("setTxt('#registerOpenHostWizardBtn',", self.html)

        # No direct $('<id>').textContent = ... write on elements with a direct .kub-ico-slot child
        direct_tc_offenders: list[str] = []
        for eid in sorted(parser.ids_with_direct_slot):
            if re.search(rf"\$\(\s*['\"]{re.escape(eid)}['\"]\s*\)\s*\.textContent\s*=", self.html):
                direct_tc_offenders.append(eid)
        self.assertEqual(
            direct_tc_offenders,
            [],
            f"Direct $('<id>').textContent = wipes .kub-ico-slot SVG on: {direct_tc_offenders}",
        )


if __name__ == "__main__":
    unittest.main()
