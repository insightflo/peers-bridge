#!/usr/bin/env python3
"""Tests for Onboarding Round 4 (#135-#144) GitHub Pages landing upgrades."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
INDEX_HTML = REPO_ROOT / "docs" / "index.html"
SITEMAP_XML = REPO_ROOT / "docs" / "sitemap.xml"
PROMO_POSTER = REPO_ROOT / "docs" / "assets" / "promo-poster.jpg"


class _TagCollector(HTMLParser):
    """Lightweight stdlib HTML DOM collector for landing page assertions."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.elements: list[dict[str, object]] = []
        self._stack: list[dict[str, object]] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = {k.lower(): ("" if v is None else v) for k, v in attrs}
        node: dict[str, object] = {
            "tag": tag.lower(),
            "attrs": attr_map,
            "text_parts": [],
            "children": [],
            "parent": self._stack[-1] if self._stack else None,
        }
        if self._stack:
            self._stack[-1]["children"].append(node)
        self.elements.append(node)
        if tag.lower() not in {"meta", "link", "img", "br", "hr", "input", "source"}:
            self._stack.append(node)

    def handle_endtag(self, tag: str) -> None:
        tag_l = tag.lower()
        for idx in range(len(self._stack) - 1, -1, -1):
            if self._stack[idx]["tag"] == tag_l:
                del self._stack[idx:]
                break

    def handle_data(self, data: str) -> None:
        for node in self._stack:
            node["text_parts"].append(data)


def _node_text(node: dict[str, object]) -> str:
    return "".join(node["text_parts"]).strip()  # type: ignore[arg-type]


def _extract_i18n_keys(script_text: str, lang: str) -> dict[str, str]:
    """Parse key/value strings inside I18N.<lang> using node JSON output."""
    js_probe = (
        f"{script_text}\n"
        f"console.log(JSON.stringify(I18N[{json.dumps(lang)}]));\n"
    )
    # Only extract the `const I18N = { ... };` literal so DOM code does not run.
    match = re.search(r"const\s+I18N\s*=\s*(\{.*?\n\s*\});", script_text, re.DOTALL)
    if not match:
        raise AssertionError("Could not locate `const I18N = { ... };` in docs/index.html")
    node_bin = shutil.which("node")
    if not node_bin:
        raise AssertionError("node is required to inspect I18N dictionary")
    expr = f"const I18N = {match.group(1)}; process.stdout.write(JSON.stringify(I18N[{json.dumps(lang)}]));"
    proc = subprocess.run(
        [node_bin, "-e", expr],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(proc.stdout)


class TestDocsLandingOnboarding(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = INDEX_HTML.read_text(encoding="utf-8")
        parser = _TagCollector()
        parser.feed(cls.html)
        cls.elements = parser.elements
        cls.by_id = {
            el["attrs"]["id"]: el
            for el in cls.elements
            if "id" in el["attrs"]
        }
        cls.scripts = [el for el in cls.elements if el["tag"] == "script"]
        cls.js_scripts = [
            el for el in cls.scripts
            if el["attrs"].get("type", "").strip().lower() in {"", "text/javascript", "application/javascript", "module"}
        ]
        cls.jsonld_scripts = [
            el for el in cls.scripts
            if el["attrs"].get("type", "").strip().lower() == "application/ld+json"
        ]
        cls.main_js = "\n".join(_node_text(s) for s in cls.js_scripts)
        cls.i18n_ko = _extract_i18n_keys(cls.main_js, "ko")
        cls.i18n_en = _extract_i18n_keys(cls.main_js, "en")

    # ── #135: Tailscale 4th Step-1 quickstart mode ───────────────────────────
    def test_135_tailscale_quickstart_tab_and_panel(self) -> None:
        ts_buttons = [
            el for el in self.elements
            if el["tag"] == "button" and el["attrs"].get("data-s1") == "tailscale"
        ]
        self.assertEqual(len(ts_buttons), 1, "Expected exactly one data-s1='tailscale' button")

        ts_panels = [
            el for el in self.elements
            if el["attrs"].get("data-s1-panel") == "tailscale"
        ]
        self.assertEqual(len(ts_panels), 1, "Expected exactly one data-s1-panel='tailscale' panel")
        panel_text = _node_text(ts_panels[0])
        self.assertIn("tailscale serve --bg 7899", panel_text)
        self.assertIn("MagicDNS", panel_text)
        self.assertIn("Web Push", panel_text)

        # Verify copy button carries tailscale serve command
        copy_btns = [
            el for el in self.elements
            if el["tag"] == "button"
            and "tailscale serve --bg 7899" in el["attrs"].get("data-copy", "")
        ]
        self.assertGreaterEqual(len(copy_btns), 1)
        self.assertIn("s1_tailscale", self.i18n_ko)
        self.assertIn("s1_tailscale", self.i18n_en)
        self.assertIn("Web Push", self.i18n_en["s1_tailscale_push"])

    # ── #136: Cloud deployment chips 1:1 parity with README.md ───────────────
    def test_136_cloud_deploy_chips_parity(self) -> None:
        cloud_panel = next(
            el for el in self.elements if el["attrs"].get("data-s1-panel") == "cloud"
        )
        cloud_text = _node_text(cloud_panel)
        for platform in ("Railway", "Zeabur", "Render", "Koyeb", "Fly.io", "ClawCloud", "Coolify", "Dokploy"):
            self.assertIn(platform, cloud_text, f"Missing cloud deploy chip for {platform}")

    # ── #137 & #138: Safe --env-file CLI & OpenBot snippets, zero argv leaks ─
    def test_137_step2_cli_uses_safe_env_file(self) -> None:
        cli_panel = next(
            el for el in self.elements if el["attrs"].get("data-s2-panel") == "cli"
        )
        expected = "peers connect --cli auto --env-file ~/.peers-bridge/hub.env"
        self.assertIn(expected, _node_text(cli_panel))
        self.assertNotIn("herdr_bridge.py", _node_text(cli_panel))
        self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=", _node_text(cli_panel))
        copy_matches = [
            el for el in self.elements
            if el["attrs"].get("data-copy") == expected
        ]
        self.assertEqual(len(copy_matches), 1)

    def test_138_step2_openbot_uses_safe_env_file(self) -> None:
        openbot_panel = next(
            el for el in self.elements if el["attrs"].get("data-s2-panel") == "openbot"
        )
        expected = 'peers connect --openbot --name "OpenBot" --env-file ~/.peers-bridge/hub.env'
        self.assertIn(expected, _node_text(openbot_panel))
        self.assertNotIn("openbot_bridge.py", _node_text(openbot_panel))
        self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=", _node_text(openbot_panel))
        copy_matches = [
            el for el in self.elements
            if el["attrs"].get("data-copy") == expected
        ]
        self.assertEqual(len(copy_matches), 1)

    def test_no_argv_token_leaks_anywhere_in_html(self) -> None:
        self.assertNotRegex(
            self.html,
            r"CLAUDE_PEERS_BROKER_AUTH\s*=",
            "docs/index.html must not contain CLAUDE_PEERS_BROKER_AUTH=<TOKEN> argv snippets",
        )
        self.assertNotRegex(
            self.html,
            r"[?&]token=",
            "docs/index.html must not contain ?token= or &token= query strings",
        )

    # ── #139: chmod 600 ~/.peers-bridge/hub.env callout in Step-1 cloud ──────
    def test_139_cloud_panel_chmod_600_callout(self) -> None:
        cloud_panel = next(
            el for el in self.elements if el["attrs"].get("data-s1-panel") == "cloud"
        )
        self.assertIn("chmod 600 ~/.peers-bridge/hub.env", _node_text(cloud_panel))
        self.assertIn("s1_env_callout_title", self.i18n_ko)
        self.assertIn("s1_env_callout_title", self.i18n_en)
        self.assertIn("s1_env_callout_desc", self.i18n_ko)
        self.assertIn("s1_env_callout_desc", self.i18n_en)

    # ── #140: Collapsible #faq section + top nav link ────────────────────────
    def test_140_faq_section_and_nav_link(self) -> None:
        nav_faq_links = [
            el for el in self.elements
            if el["tag"] == "a" and el["attrs"].get("href") == "#faq"
        ]
        self.assertGreaterEqual(len(nav_faq_links), 1, "Top nav must link to #faq")

        faq_section = self.by_id.get("faq")
        self.assertIsNotNone(faq_section, "Missing #faq section")
        details_nodes = [
            el for el in self.elements
            if el["tag"] == "details" and self._is_descendant(el, faq_section)
        ]
        self.assertGreaterEqual(len(details_nodes), 4, "Expected at least 4 collapsible <details> FAQ items")
        for item in details_nodes:
            summaries = [c for c in item["children"] if c["tag"] == "summary"]
            self.assertEqual(len(summaries), 1, "Each FAQ <details> must have one <summary>")

        en_faq_blob = " ".join(self.i18n_en[f"faq{i}_{p}"] for i in range(1, 5) for p in ("q", "a"))
        self.assertIn("unreachable", en_faq_blob.lower())
        self.assertIn("offline", en_faq_blob.lower())
        self.assertIn("401", en_faq_blob)
        self.assertIn("Cloudflare Access", en_faq_blob)
        self.assertIn("HTTPS", en_faq_blob)
        self.assertIn("push", en_faq_blob.lower())

    # ── #141: #security trust & architecture summary section ─────────────────
    def test_141_security_section_pillars(self) -> None:
        sec_section = self.by_id.get("security")
        self.assertIsNotNone(sec_section, "Missing #security section")
        en_sec_blob = " ".join(self.i18n_en[f"sec{i}_{p}"] for i in range(1, 5) for p in ("t", "d"))
        self.assertIn("Outbound-only", en_sec_blob)
        self.assertIn("Zero telemetry", en_sec_blob)
        self.assertIn("MCP_ALLOWED_HOSTS", en_sec_blob)
        self.assertIn("Tailscale", en_sec_blob)
        self.assertIn("Cloudflare Tunnel", en_sec_blob)
        self.assertIn("reverse proxy", en_sec_blob.lower())

        ko_sec_blob = " ".join(self.i18n_ko[f"sec{i}_{p}"] for i in range(1, 5) for p in ("t", "d"))
        self.assertIn("아웃바운드", ko_sec_blob)
        self.assertIn("텔레메트리", ko_sec_blob)
        self.assertIn("MCP_ALLOWED_HOSTS", ko_sec_blob)
        self.assertIn("Tailscale", ko_sec_blob)

    # ── #142: Footer docs links & expanded sitemap.xml ───────────────────────
    def test_142_footer_docs_links_and_sitemap(self) -> None:
        footer = next(el for el in self.elements if el["tag"] == "footer")
        footer_hrefs = [
            el["attrs"].get("href", "")
            for el in self.elements
            if el["tag"] == "a" and self._is_descendant(el, footer)
        ]
        required_doc_suffixes = (
            "docs/README.md",
            "docs/local-hub.md",
            "docs/coolify.md",
            "docs/hermes-bot.md",
            "docs/telephony-mcp-bridge.md",
            "docs/troubleshooting.md",
            "README.ko.md",
        )
        for suffix in required_doc_suffixes:
            self.assertTrue(
                any(h.endswith(suffix) for h in footer_hrefs),
                f"Footer missing documentation link ending with {suffix}",
            )

        tree = ET.parse(SITEMAP_XML)
        root = tree.getroot()
        ns = {"sm": "http://www.sitemaps.org/schemas/sitemap/0.9"}
        locs = [el.text.strip() for el in root.findall("sm:url/sm:loc", ns) if el.text]
        self.assertGreaterEqual(len(locs), 8, "sitemap.xml should include expanded canonical pages")
        for loc in locs:
            self.assertTrue(loc.startswith("https://peers-bridge.insightflo.si/"), f"Unexpected sitemap loc: {loc}")
        for required_loc in (
            "https://peers-bridge.insightflo.si/",
            "https://peers-bridge.insightflo.si/?lang=en",
            "https://peers-bridge.insightflo.si/?lang=ko",
            "https://peers-bridge.insightflo.si/local-hub.html",
            "https://peers-bridge.insightflo.si/coolify.html",
            "https://peers-bridge.insightflo.si/hermes-bot.html",
            "https://peers-bridge.insightflo.si/telephony-mcp-bridge.html",
            "https://peers-bridge.insightflo.si/troubleshooting.html",
            "https://peers-bridge.insightflo.si/privacy.html",
        ):
            self.assertIn(required_loc, locs)

    # ── #143: hreflang, ?lang=, JSON-LD SoftwareApplication, og:image ────────
    def test_143_seo_hreflang_jsonld_and_og_images(self) -> None:
        alternates = {
            el["attrs"].get("hreflang"): el["attrs"].get("href")
            for el in self.elements
            if el["tag"] == "link" and el["attrs"].get("rel") == "alternate"
        }
        self.assertEqual(alternates.get("ko"), "https://peers-bridge.insightflo.si/?lang=ko")
        self.assertEqual(alternates.get("en"), "https://peers-bridge.insightflo.si/?lang=en")
        self.assertEqual(alternates.get("x-default"), "https://peers-bridge.insightflo.si/")

        # Verify URL ?lang= parsing + replaceState sync
        self.assertIn('new URLSearchParams(location.search).get("lang")', self.main_js)
        self.assertIn("replaceState", self.main_js)

        # Verify JSON-LD SoftwareApplication
        self.assertGreaterEqual(len(self.jsonld_scripts), 1, "Missing application/ld+json script")
        ld = json.loads(_node_text(self.jsonld_scripts[0]))
        self.assertEqual(ld.get("@type"), "SoftwareApplication")
        self.assertEqual(ld.get("softwareVersion"), "0.8.10")
        self.assertTrue(ld.get("applicationCategory"))
        self.assertTrue(ld.get("license"))
        self.assertEqual(ld.get("codeRepository"), "https://github.com/insightflo/peers-bridge")

        # Verify og:image & twitter:image match existing asset
        metas = [el["attrs"] for el in self.elements if el["tag"] == "meta"]
        og_img = next((m.get("content") for m in metas if m.get("property") == "og:image"), None)
        tw_img = next((m.get("content") for m in metas if m.get("name") == "twitter:image"), None)
        self.assertEqual(og_img, "https://peers-bridge.insightflo.si/assets/promo-poster.jpg")
        self.assertEqual(tw_img, "https://peers-bridge.insightflo.si/assets/promo-poster.jpg")
        self.assertTrue(PROMO_POSTER.is_file(), f"Missing asset file: {PROMO_POSTER}")

    # ── #144: Complete WAI-ARIA tablists, copy fallback toast, i18n parity ───
    def test_144_wai_aria_tabs_and_copy_fallback_status(self) -> None:
        tablists = [el for el in self.elements if el["attrs"].get("role") == "tablist"]
        # showcase + wizard-stepper + step1 modes + step2 modes = 4 tablists
        self.assertGreaterEqual(len(tablists), 4, "Expected at least 4 WAI-ARIA tablists")

        tabs = [el for el in self.elements if el["attrs"].get("role") == "tab"]
        self.assertGreaterEqual(len(tabs), 13)
        for tab in tabs:
            tab_id = tab["attrs"].get("id", "")
            controls = tab["attrs"].get("aria-controls", "")
            selected = tab["attrs"].get("aria-selected", "")
            self.assertTrue(tab_id, f"Tab missing id: {tab['attrs']}")
            self.assertTrue(controls, f"Tab {tab_id} missing aria-controls")
            self.assertIn(selected, {"true", "false"}, f"Tab {tab_id} invalid aria-selected")
            panel = self.by_id.get(controls)
            self.assertIsNotNone(panel, f"Tab {tab_id} aria-controls='{controls}' target missing")
            self.assertEqual(panel["attrs"].get("role"), "tabpanel")
            self.assertTrue(panel["attrs"].get("aria-labelledby"), f"Panel {controls} missing aria-labelledby")

        # Copy fallback status region
        status_el = self.by_id.get("copyStatus")
        self.assertIsNotNone(status_el, "Missing #copyStatus live feedback element")
        self.assertEqual(status_el["attrs"].get("role"), "status")
        self.assertEqual(status_el["attrs"].get("aria-live"), "polite")
        self.assertIn("copy_failed_toast", self.i18n_ko)
        self.assertIn("copy_failed_toast", self.i18n_en)
        self.assertIn("copy_ok_toast", self.i18n_ko)
        self.assertIn("copy_ok_toast", self.i18n_en)

    def test_i18n_complete_bilingual_parity(self) -> None:
        used_keys = {
            el["attrs"]["data-i18n"]
            for el in self.elements
            if "data-i18n" in el["attrs"]
        }
        missing_ko = sorted(k for k in used_keys if k not in self.i18n_ko)
        missing_en = sorted(k for k in used_keys if k not in self.i18n_en)
        self.assertEqual(missing_ko, [], f"Missing KO i18n keys: {missing_ko}")
        self.assertEqual(missing_en, [], f"Missing EN i18n keys: {missing_en}")
        self.assertEqual(
            set(self.i18n_ko.keys()),
            set(self.i18n_en.keys()),
            "I18N ko and en dictionaries must have identical key sets",
        )

    def test_all_js_script_blocks_pass_node_check(self) -> None:
        node_bin = shutil.which("node")
        self.assertIsNotNone(node_bin, "node binary must be installed to run node --check")
        self.assertGreaterEqual(len(self.js_scripts), 1)
        with tempfile.TemporaryDirectory() as tmpdir:
            for idx, script_el in enumerate(self.js_scripts):
                js_file = Path(tmpdir) / f"script_{idx}.js"
                js_file.write_text(_node_text(script_el), encoding="utf-8")
                proc = subprocess.run(
                    [node_bin, "--check", str(js_file)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(
                    proc.returncode,
                    0,
                    f"node --check failed for script #{idx}:\n{proc.stderr}",
                )

    def test_zero_new_inner_html_and_accessibility_css_guards(self) -> None:
        inner_html_matches = re.findall(r"\.innerHTML\s*[+]?=", self.html)
        self.assertLessEqual(
            len(inner_html_matches),
            1,
            f"Expected zero new .innerHTML assignments (only legacy hero_title line allowed), found {len(inner_html_matches)}",
        )
        self.assertIn("@media (hover: hover)", self.html)
        self.assertIn("prefers-reduced-motion", self.html)

    @staticmethod
    def _is_descendant(node: dict[str, object], ancestor: dict[str, object]) -> bool:
        cur = node.get("parent")
        while cur is not None:
            if cur is ancestor:
                return True
            cur = cur.get("parent")  # type: ignore[union-attr]
        return False


if __name__ == "__main__":
    unittest.main()
