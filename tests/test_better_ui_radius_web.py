"""Regression tests for the better-ui concentric radius & smooth-surface polish layer.

Guards three things in `dashboard.html`:
1. the smooth radius / surface-ring / image-outline design tokens exist for both themes,
2. the consolidated `/* better-ui concentric radius & smooth surfaces */` layer stays
   strictly BEFORE `/* --- Global Kubai Duotone Icons & Unified Menus/Tabs --- */`
   (tests/test_kubai_global_web.py scans from that marker to `</style>`),
3. motion / touch / scroll hygiene: `scale(0.96)` only on `:not(:disabled):active`
   under `prefers-reduced-motion: no-preference`, hover shifts only under
   `@media (hover: hover)`, `overscroll-behavior: contain`, and zero
   `transition: all` / `filter` / `innerHTML`-style DOM injection.
"""

from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"

KUB_MARKER = "/* --- Global Kubai Duotone Icons & Unified Menus/Tabs --- */"
BETTER_UI_MARKER = "/* better-ui concentric radius & smooth surfaces */"

REDUCED_MOTION_QUERY = "@media (prefers-reduced-motion: no-preference)"
HOVER_QUERY = "@media (hover: hover)"

# better-ui/surfaces.md exact radius scale.
RADIUS_TOKENS = {
    "--r-xs": "8px",
    "--r-sm": "12px",
    "--r-md": "14px",
    "--r-card": "18px",
    "--r-lg": "20px",
    "--r-dialog": "24px",
    "--r-sheet": "26px",
    "--r-pill": "999px",
}


def _extract_style_css(html: str) -> str:
    m = re.search(r"<style>([\s\S]*?)</style>", html, re.IGNORECASE)
    assert m is not None, "dashboard.html lost its <style> block"
    return m.group(1)


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _parse_root_vars(rule_body: str) -> dict[str, str]:
    return {
        m.group(1): m.group(2).strip()
        for m in re.finditer(r"(--[a-z0-9-]+)\s*:\s*([^;]+)", rule_body, re.IGNORECASE)
    }


def _media_block_span(css: str, query: str) -> tuple[int, int]:
    """Return (start, end) of the first `@media (query){ ... }` block, braces balanced."""
    m = re.search(rf"@media\s*\(\s*{re.escape(query)}\s*\)\s*\{{", css)
    assert m is not None, f"missing @media ({query}) block"
    depth = 0
    for idx in range(m.end() - 1, len(css)):
        if css[idx] == "{":
            depth += 1
        elif css[idx] == "}":
            depth -= 1
            if depth == 0:
                return (m.start(), idx + 1)
    raise AssertionError(f"unbalanced @media ({query}) block")


def _strip_media_blocks(css: str, query: str) -> str:
    """Remove every one-level-deep `@media (query){ ... }` block."""
    return re.sub(
        rf"@media\s*\(\s*{re.escape(query)}\s*\)\s*\{{(?:[^{{}}]|\{{[^{{}}]*\}})*\}}",
        "",
        css,
    )


class BetterUiRadiusWebStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)

    def _block(self) -> str:
        start = self.css.index(BETTER_UI_MARKER)
        end = self.css.index(KUB_MARKER, start)
        return self.css[start:end]

    def test_radius_and_surface_tokens_defined_for_both_themes(self) -> None:
        m_dark = re.search(r":root\{([^}]+)\}", self.css)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.css)
        self.assertIsNotNone(m_dark, "missing dark `:root` token block")
        self.assertIsNotNone(m_light, "missing `:root[data-theme=\"light\"]` token block")
        assert m_dark is not None and m_light is not None
        dark = _parse_root_vars(m_dark.group(1))

        # Radius tokens are theme-independent, so the dark `:root` carries them.
        for token, value in RADIUS_TOKENS.items():
            with self.subTest(radius_token=token):
                self.assertIn(token, dark, f"{token} missing from :root")
                self.assertEqual(dark[token], value, f"{token} must be exactly {value}")

        # Light mode: three-layer black shadow ring + pure-black image outline.
        light = _parse_root_vars(m_light.group(1))
        for token in ("--shadow-surface-ring", "--shadow-surface-hover", "--image-outline"):
            with self.subTest(light_token=token):
                self.assertIn(token, light, f"{token} missing from the light theme block")
        self.assertEqual(light["--image-outline"], "oklch(0 0 0 / 0.1)")
        for layer in ("0px 0px 0px 1px oklch(0 0 0 / 0.06)", "0px 1px 2px -1px oklch(0 0 0 / 0.06)", "0px 2px 4px 0px oklch(0 0 0 / 0.04)"):
            with self.subTest(light_ring_layer=layer):
                self.assertIn(layer, light["--shadow-surface-ring"])
        self.assertIn("0px 0px 0px 1px oklch(0 0 0 / 0.08)", light["--shadow-surface-hover"])

        # Dark mode: depth vanishes, so a single white ring is kept.
        for token in ("--shadow-surface-ring", "--shadow-surface-hover", "--image-outline"):
            with self.subTest(dark_token=token):
                self.assertIn(token, dark, f"{token} missing from :root")
        self.assertEqual(dark["--image-outline"], "oklch(1 0 0 / 0.1)")
        self.assertEqual(dark["--shadow-surface-ring"], "0 0 0 1px oklch(1 0 0 / 0.08)")
        self.assertEqual(dark["--shadow-surface-hover"], "0 0 0 1px oklch(1 0 0 / 0.13)")

    def test_polish_layer_precedes_kubai_layer_and_uses_concentric_tokens(self) -> None:
        self.assertEqual(self.css.count(BETTER_UI_MARKER), 1, "the better-ui layer must be declared exactly once")
        better_idx = self.css.index(BETTER_UI_MARKER)
        kub_idx = self.css.index(KUB_MARKER)
        self.assertLess(
            better_idx,
            kub_idx,
            "the better-ui block must sit BEFORE the Global Kubai marker (that marker's slice forbids "
            "background/color/border/filter in transitions)",
        )

        block = self._block()

        # Every radius token is consumed by the polish layer.
        for token in RADIUS_TOKENS:
            with self.subTest(consumed_token=token):
                self.assertIn(f"var({token})", block, f"{token} is defined but never applied")

        # Outer containers, nested items and form controls.
        for fragment in (
            "dialog{border-radius:var(--r-dialog)",
            "dialog.kt-messenger{border-radius:var(--r-dialog)",
            ".cmd-palette-dialog{border-radius:var(--r-dialog)",
            ".board-col{border-radius:var(--r-dialog)",
            ".task-card{border-radius:var(--r-md)",
            ".peer-card{border-radius:var(--r-dialog)",
            ".gs-tpl-card{border-radius:var(--r-card)",
            ".hubbot-card{border-radius:var(--r-card)",
            ".kt-bubble{border-radius:var(--r-card)",
            ".ktm-compose-box{border-radius:var(--r-lg)",
            ".ktm-input-row textarea{border-radius:var(--r-sm)",
            "input:not([type=checkbox]):not([type=radio]),select,textarea{border-radius:var(--r-md)",
            ".ktm-util-btn,.ktm-attach-btn,.ktm-send-btn{border-radius:var(--r-pill)",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, block)

        # Content chat bubbles keep a 6px tail corner on the sender side.
        self.assertIn(".kt-row.left.first .kt-bubble{border-top-left-radius:6px}", block)
        self.assertIn(".kt-row.right.first .kt-bubble{border-top-right-radius:6px}", block)

        # Content images: 1px inset outline in pure black/white by token.
        self.assertIn("outline:1px solid var(--image-outline)", block)
        self.assertIn("outline-offset:-1px", block)

        # Concentric math: outer >= inner + padding for the nested pairs we radius.
        radius = {k: int(v.replace("px", "")) for k, v in RADIUS_TOKENS.items() if v.endswith("px")}
        # .board-col (24) wraps .board-col-body{padding:10px} holding .task-card (14).
        self.assertGreaterEqual(radius["--r-dialog"], radius["--r-md"] + 10)
        # .ktm-compose-box (20) pads 8px on the textarea side holding .ktm-input-row textarea (12).
        self.assertGreaterEqual(radius["--r-lg"], radius["--r-sm"] + 8)
        # .peer-card (24) pads 12px holding footer chips (12).
        self.assertGreaterEqual(radius["--r-dialog"], radius["--r-sm"] + 12)

    def test_motion_hover_touch_and_scroll_hygiene(self) -> None:
        block = self._block()

        # Named GPU-only transition trio, never `transition: all`.
        self.assertIn("transition-property: transform, box-shadow", block)
        self.assertIn("transition-duration: 150ms", block)
        self.assertIn("transition-timing-function: ease-out", block)
        self.assertNotIn("transition: all", block)
        self.assertNotIn("transition:all", block)
        # No un-named transition property lists anywhere in the layer.
        for m in re.finditer(r"transition-property:\s*([^;}]+)", block):
            props = {p.strip() for p in m.group(1).split(",")}
            with self.subTest(transition_property=m.group(1)):
                self.assertNotIn("all", props)
                self.assertTrue(props <= {"transform", "box-shadow", "opacity", "background-color", "border-color"}, props)

        # Press feedback: scale(0.96) only, only on :not(:disabled):active, only motion-safe.
        self.assertIn(REDUCED_MOTION_QUERY, block)
        m_start, m_end = _media_block_span(block, "prefers-reduced-motion: no-preference")
        motion_safe = block[m_start:m_end]
        self.assertIn("transform:scale(0.96)", motion_safe)
        self.assertIn(":not(:disabled):active", motion_safe)

        without_motion_safe = _strip_media_blocks(block, "prefers-reduced-motion: no-preference")
        self.assertNotIn("scale(", without_motion_safe, "scale() must never escape the motion-safe gate")
        self.assertNotIn("scale(0.95)", block)
        for m in re.finditer(r"([^{};]+)\{[^{}]*scale\(([\d.]+)\)", block):
            with self.subTest(selector=m.group(1).strip()):
                self.assertEqual(m.group(2), "0.96", "press scale must be exactly 0.96")
                self.assertIn(":not(:disabled):active", m.group(1), "disabled controls must never scale")
                self.assertGreaterEqual(m.start(), m_start, "press scale must live inside the motion-safe block")
                self.assertLessEqual(m.start(), m_end, "press scale must live inside the motion-safe block")

        # Hover-only visual shifts live behind @media (hover: hover).
        self.assertIn(HOVER_QUERY, block)
        self.assertNotIn(":hover", _strip_media_blocks(block, "hover: hover"))
        self.assertIn("-webkit-tap-highlight-color:transparent", block)

        # Overlays contain their scroll.
        self.assertIn("overscroll-behavior:contain", block)

        # Zero DOM-injection or filter gymnastics in the polish layer.
        for forbidden in ("transition: all", "transition:all", "filter", "innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function", "will-change"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, block)

        # Every short-hand transition in the layer stays GPU-only and <= 150ms.
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", block):
            tr = m.group(1)
            with self.subTest(transition=tr):
                self.assertNotRegex(tr, r"\b(all|width|height|left|right|top|bottom|margin|padding|background|color|border|filter)\b")
                for ms in re.finditer(r"(\d+)ms", tr):
                    self.assertLessEqual(int(ms.group(1)), 150)

        # The document as a whole still has no injection API.
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML"):
            with self.subTest(html_forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

    def test_inline_scripts_pass_node_check(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline JS syntax verification")
        scripts = _extract_scripts(self.html)
        self.assertGreaterEqual(len(scripts), 2)
        checked = 0
        for idx, script in enumerate(scripts):
            if not script.strip():
                continue
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")
                    checked += 1
        self.assertGreaterEqual(checked, 2)


if __name__ == "__main__":
    unittest.main()
