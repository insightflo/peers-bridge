from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from functools import lru_cache
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DASHBOARD = (ROOT / "dashboard.html").read_text(encoding="utf-8")
README = (ROOT / "README.md").read_text(encoding="utf-8")
PEERS_SKILL = (ROOT / "skills" / "peers" / "SKILL.md").read_text(encoding="utf-8")


def extract_js_block(start_marker: str, end_marker: str) -> str:
    start = DASHBOARD.index(start_marker)
    end = DASHBOARD.index(end_marker, start)
    return DASHBOARD[start:end]


def extract_html_block(start_marker: str, end_marker: str) -> str:
    start = DASHBOARD.index(start_marker)
    end = DASHBOARD.index(end_marker, start)
    return DASHBOARD[start:end]


@lru_cache(maxsize=1)
def rendered_guide_snippets() -> dict[str, str]:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required to render dashboard guide snippets")

    helpers = extract_js_block("function cleanSnippetLine", "function buildCloudAgentPrompt")
    cloud_prompt = extract_js_block("function buildCloudAgentPrompt", "let svcGuidePeerId")
    appbot_prompt = extract_js_block("function buildAppBotVaultPrompt", "function mcpFormatCategory")
    script = """
function text(value) { return String(value ?? ''); }
function shQuote(val) { const s = text(val); return "'" + s.replace(/'/g, "'\\''") + "'"; }
function t(ko, en) { return en; }
var location = { origin: 'https://hub.test' };
var effectiveMcpToken = () => '';
""" + helpers + "\n" + cloud_prompt + "\n" + appbot_prompt + """
const out = {};
function setToken(value) { effectiveMcpToken = () => value; }

setToken('');
out.cliNoAuth = buildCliBotAgentSnippet({ cli: 'auto', label: 'Coding-CLI-Bot', includeToken: true, origin: 'https://hub.test' });
out.openbotNoAuth = buildPeersOpenBotSnippet({ label: 'OpenBot-Host', includeToken: true, origin: 'https://hub.test' });
out.claudeNoAuth = buildClaudeCodeMcpCommand('https://hub.test/mcp', hubAuthorizationValue(true));
out.codexNoAuth = buildCodexMcpConfig('https://hub.test/mcp', hubAuthorizationValue(true));
out.geminiAgyNoAuth = buildGeminiAgyMcpSnippet('https://hub.test/mcp', hubAuthorizationValue(true));
out.cloudNoAuth = buildCloudAgentPrompt('Muse', {}, { includeToken: true, peerId: 'p1' });
out.appbotNoAuth = buildAppBotVaultPrompt('p1', 'AppBot', 'https://hub.test', false);

setToken('tok123');
out.cliToken = buildCliBotAgentSnippet({ cli: 'claude', label: 'Claude-Bot', includeToken: true, origin: 'https://hub.test' });
out.cliPlaceholder = buildCliBotAgentSnippet({ cli: 'auto', label: 'Coding-CLI-Bot', includeToken: false, origin: 'https://hub.test' });
out.openbotToken = buildPeersOpenBotSnippet({ label: 'OpenBot-Host', includeToken: true, origin: 'https://hub.test' });
out.claudeToken = buildClaudeCodeMcpCommand('https://hub.test/mcp', hubAuthorizationValue(true));
out.codexToken = buildCodexMcpConfig('https://hub.test/mcp', hubAuthorizationValue(true));
out.geminiAgyToken = buildGeminiAgyMcpSnippet('https://hub.test/mcp', hubAuthorizationValue(true));
out.cloudToken = buildCloudAgentPrompt('Muse', {}, { includeToken: true, peerId: 'p1' });
out.appbotAuth = buildAppBotVaultPrompt('p1', 'AppBot', 'https://hub.test', true);

console.log(JSON.stringify(out));
"""
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as handle:
        handle.write(script)
        script_path = Path(handle.name)
    try:
        result = subprocess.run(
            [node, str(script_path)],
            capture_output=True,
            text=True,
            check=False,
        )
    finally:
        script_path.unlink(missing_ok=True)
    if result.returncode != 0:
        raise AssertionError(f"dashboard guide snippet renderer failed: {result.stderr}")
    return json.loads(result.stdout)


class CliConnectGuidesTest(unittest.TestCase):
    def test_inline_scripts_pass_node_check(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for the dashboard inline-JS syntax check")
        scripts = re.findall(r"<script[^>]*>(.*?)</script>", DASHBOARD, re.S | re.I)
        self.assertGreaterEqual(len(scripts), 1)
        for index, script in enumerate(scripts):
            with self.subTest(script=index):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as handle:
                    handle.write(script)
                    script_path = Path(handle.name)
                try:
                    result = subprocess.run(
                        [node, "--check", str(script_path)],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                finally:
                    script_path.unlink(missing_ok=True)

    def test_zero_innerhtml_regressions(self) -> None:
        self.assertNotIn("innerHTML", DASHBOARD)

    def test_cli_bot_launcher_security_contract(self) -> None:
        snippets = rendered_guide_snippets()
        final_cmd = '"$PEERS_BIN" connect --env-file ~/.peers-bridge/hub.env'
        for key in ("cliNoAuth", "cliToken", "cliPlaceholder", "openbotNoAuth", "openbotToken"):
            with self.subTest(snippet=key):
                snippet = snippets[key]
                self.assertIn("touch ~/.peers-bridge/hub.env &&", snippet)
                self.assertIn("chmod 600 ~/.peers-bridge/hub.env &&", snippet)
                self.assertLess(
                    snippet.index("chmod 600 ~/.peers-bridge/hub.env &&"),
                    snippet.index(" > ~/.peers-bridge/hub.env &&"),
                    "chmod 600 must happen before credentials are written",
                )
                self.assertIn("https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh", snippet)
                self.assertIn('PEERS_BIN="$(command -v peers || echo "$HOME/.local/bin/peers")" &&', snippet)
                self.assertIn("connect --env-file ~/.peers-bridge/hub.env", snippet)
                self.assertNotIn("/api/bundle/cli_bridge.py", snippet)
                self.assertNotIn("urllib.request", snippet)
                self.assertNotIn("curl -H \"Authorization:", snippet)
                self.assertNotIn("curl -H", snippet)
                self.assertNotIn("--header", snippet)
                self.assertNotIn("git clone", snippet.lower())
                self.assertIn(final_cmd, snippet)
                prefix = snippet[: snippet.index(final_cmd)].rstrip()
                self.assertTrue(prefix.endswith("&&"), "install must fail-fast with && before launch")

                bash = shutil.which("bash")
                if bash is not None:
                    syntax = subprocess.run(
                        [bash, "-n"],
                        input=snippet,
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(syntax.returncode, 0, syntax.stderr)

        self.assertIn("--setup-mcp", snippets["cliToken"])
        self.assertIn("--openbot", snippets["openbotToken"])
        self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=", snippets["cliNoAuth"])
        self.assertIn("intentionally omitted", snippets["cliNoAuth"])
        self.assertIn("CLAUDE_PEERS_BROKER_AUTH=tok123", snippets["cliToken"])
        self.assertNotIn("tok123", snippets["cliToken"].split("CLAUDE_PEERS_BROKER_AUTH=tok123", 1)[-1])
        self.assertIn("CLAUDE_PEERS_BROKER_AUTH=<YOUR_HUB_TOKEN>", snippets["cliPlaceholder"])
        self.assertIn("Replace <YOUR_HUB_TOKEN>", snippets["cliPlaceholder"])

    def test_appbot_vault_prompt_is_token_free_and_copy_bar_exists(self) -> None:
        snippets = rendered_guide_snippets()
        prompt = snippets["appbotAuth"]
        self.assertNotIn("tok123", prompt)
        self.assertIn("PEERS_BRIDGE_TOKEN", prompt)
        self.assertIn("Authorization: Bearer <the Vault PW/token>", prompt)
        self.assertIn("/list-peers", prompt)
        self.assertIn("p1", prompt)
        self.assertIn("Never echo the Vault PW/token", prompt)

        no_auth = snippets["appbotNoAuth"]
        self.assertIn("No token or Vault login is needed", no_auth)
        self.assertNotIn("Authorization: Bearer", no_auth)

        self.assertIn('id="mcpPickleVaultBox"', DASHBOARD)
        self.assertIn('id="mcpCopyPicklePeerIdBtn"', DASHBOARD)
        self.assertIn('id="mcpCopyPickleTokenBtn" hidden', DASHBOARD)
        self.assertIn("🆔 ID 복사 (Peer ID)", DASHBOARD)
        self.assertIn("🔑 PW 복사 (허브 토큰)", DASHBOARD)
        self.assertIn("stripBearerPrefix(effectiveMcpToken())", DASHBOARD)
        self.assertIn("$('mcpPickleVaultBox').hidden = !isHttpMode", DASHBOARD)
        self.assertIn("$('mcpCopyPickleTokenBtn').hidden = !hasSavedToken", DASHBOARD)
        self.assertIn("$('mcpIncludeTokenWrap').hidden = isHttpMode", DASHBOARD)
        self.assertIn("$('mcpAdvancedTools').hidden = !isAiAppMode", DASHBOARD)
        self.assertIn("보안상 이 프롬프트에는 허브 토큰을 직접 넣지 않았습니다", DASHBOARD)
        self.assertIn("Vault(보안 저장소) 자격증명", DASHBOARD)
        self.assertIn("PW(비밀번호) 칸에는 허브 토큰", DASHBOARD)

    def test_zero_thinking_four_category_structure(self) -> None:
        mcp_dialog = extract_html_block('<dialog id="mcpDialog"', '<dialog id="tokenDialog"')
        tabs_match = re.search(r'<div class="pills group" id="mcpFormatTabs"[^>]*>(.*?)</div>', mcp_dialog, re.S)
        self.assertIsNotNone(tabs_match)
        top_formats = re.findall(r'data-fmt="([^"]+)"', tabs_match.group(1))
        self.assertEqual(top_formats, ["http", "cloud", "cli-bot", "url"])
        for label in (
            "📱 앱봇 (피클 · 부이)",
            "☁️ 클라우드 봇 (뮤즈 · 그록봇)",
            "💻 내 PC·서버 봇 (OpenBot · 코딩 CLI)",
            "💬 AI 앱 (Claude · Cursor)",
        ):
            self.assertIn(label, mcp_dialog)

        ai_subtabs = re.search(r'id="mcpAiAppSubtabs"[^>]*>(.*?)</div>', mcp_dialog, re.S)
        self.assertIsNotNone(ai_subtabs)
        self.assertEqual(re.findall(r'data-fmt="([^"]+)"', ai_subtabs.group(1)), ["url", "json"])

        pc_pills = re.search(r'id="mcpPcBotPills"[^>]*>(.*?)</div>', mcp_dialog, re.S)
        self.assertIsNotNone(pc_pills)
        self.assertEqual(
            re.findall(r'data-pc-bot="([^"]+)"', pc_pills.group(1)),
            ["openbot", "auto", "claude", "codex", "gemini", "agy", "pi", "opencode"],
        )

        cli_only = re.search(r'<details id="mcpCliOnlyDetails"[^>]*>(.*?)</details>', mcp_dialog, re.S)
        self.assertIsNotNone(cli_only)
        self.assertIn("고급 · 상시 실행 없이 터미널 MCP 도구만 추가", cli_only.group(1))
        self.assertEqual(re.findall(r'data-fmt="([^"]+)"', cli_only.group(1)), ["claude", "codex", "gemini"])
        self.assertIn('id="mcpCloudCopyNote"', mcp_dialog)

    def test_install_wizard_and_openinstall_normalize_to_four_categories(self) -> None:
        install_html = extract_html_block('<details id="installDetails"', '</details>')
        target_html = re.search(r'id="installTargetTabs"[^>]*>(.*?)</div>', install_html, re.S)
        self.assertIsNotNone(target_html)
        self.assertEqual(
            re.findall(r'data-target="([^"]+)"', target_html.group(1)),
            ["appbot", "cloud", "herdr", "mcp"],
        )
        self.assertNotIn('data-target="openbot-linux"', target_html.group(1))
        self.assertNotIn('data-target="openbot-mac"', target_html.group(1))
        self.assertIn('id="installHermesDetails"', install_html)
        self.assertIn("고급 · Hermes", install_html)

        self.assertIn("if (target === 'openbot-linux' || target === 'openbot-mac') target = 'herdr';", DASHBOARD)
        self.assertIn("if (installWizTarget === 'openbot-linux' || installWizTarget === 'openbot-mac') installWizTarget = 'herdr';", DASHBOARD)
        open_install = extract_html_block("$('openInstall').addEventListener", "$('editForm').addEventListener")
        self.assertIn("installWizTarget = 'herdr';", open_install)
        self.assertNotIn("openbot-mac' : 'openbot-linux", open_install)

        self.assertIn("buildAppBotVaultPrompt('<YOUR_PEER_ID>'", DASHBOARD)
        self.assertIn("buildCloudAgentPrompt('Muse'", DASHBOARD)
        self.assertIn("buildCliBotAgentSnippet({ cli: 'auto'", DASHBOARD)
        self.assertIn("buildPeersOpenBotSnippet", DASHBOARD)
        self.assertIn("Cursor · Claude 데스크톱 JSON", DASHBOARD)
        self.assertIn("OpenBot host safe 1-command install & connect", DASHBOARD)

    def test_register_and_onboarding_use_same_four_card_taxonomy(self) -> None:
        for text in (
            "📱 앱봇 (피클 · 부이 — 대화창 + Vault ID/PW)",
            "☁️ 클라우드 봇 — 뮤즈 (Muse)",
            "☁️ 클라우드 봇 — 그록봇 (GrokBot)",
            "☁️ 기타 클라우드 · 웹 봇",
            "💬 AI 앱 연결 (Claude · Cursor · MCP)",
            "고급 · API 직접 연동 — xAI Grok API",
            "📱 App Bot (Pickle · Bui — chat + Vault ID/PW)",
        ):
            self.assertIn(text, DASHBOARD)
        self.assertIn("앱봇 (피클 · 부이) · 클라우드 봇 · 내 PC/서버 봇 · AI 앱 연결", DASHBOARD)
        self.assertIn("App Bot (Pickle · Bui), cloud bot, PC/server bot, or AI app connection", DASHBOARD)

        for key in ("'appbot'", "'cloud'", "'herdr'", "'ai-app'"):
            self.assertIn("key: " + key, DASHBOARD)
        self.assertIn("앱봇 (피클 · 부이)", DASHBOARD)
        self.assertIn("클라우드 봇 (뮤즈 · 그록봇)", DASHBOARD)
        self.assertIn("내 PC·서버 봇 (OpenBot · 코딩 CLI)", DASHBOARD)
        self.assertIn("AI 앱 (Claude · Cursor)", DASHBOARD)
        self.assertIn("App Bot (Pickle · Bui)", DASHBOARD)

    def test_verified_claude_codex_gemini_agy_mcp_commands(self) -> None:
        snippets = rendered_guide_snippets()

        self.assertEqual(
            snippets["claudeNoAuth"],
            'claude mcp add --scope user --transport http peers-bridge "https://hub.test/mcp"',
        )
        self.assertIn("--scope user", snippets["claudeToken"])
        self.assertIn('--header "Authorization: Bearer tok123"', snippets["claudeToken"])
        self.assertNotIn("--header", snippets["claudeNoAuth"])

        self.assertIn("# ~/.codex/config.toml", snippets["codexNoAuth"])
        self.assertIn("[mcp_servers.peers-bridge]", snippets["codexNoAuth"])
        self.assertIn('url = "https://hub.test/mcp"', snippets["codexNoAuth"])
        self.assertNotIn("http_headers", snippets["codexNoAuth"])
        self.assertIn('http_headers = { Authorization = "Bearer tok123" }', snippets["codexToken"])

        for key in ("geminiAgyNoAuth", "geminiAgyToken"):
            with self.subTest(snippet=key):
                lines = snippets[key].splitlines()
                gemini_cmd = next(line for line in lines if line.startswith("gemini mcp add "))
                agy_cmd = next(line for line in lines if line.startswith("agy mcp add "))
                self.assertIn("gemini mcp add --scope user --transport http peers-bridge", gemini_cmd)
                self.assertLess(agy_cmd.index("agy mcp add"), agy_cmd.index('peers-bridge "'))
                if key.endswith("NoAuth"):
                    self.assertNotIn("Authorization:", gemini_cmd)
                    self.assertNotIn("Authorization:", agy_cmd)
                    self.assertEqual(agy_cmd, 'agy mcp add peers-bridge "https://hub.test/mcp"')
                else:
                    self.assertIn('-H "Authorization: Bearer tok123"', gemini_cmd)
                    self.assertIn('--header "Authorization: Bearer tok123"', agy_cmd)
                    self.assertLess(agy_cmd.index("--header"), agy_cmd.index('peers-bridge "'))

    def test_dashboard_static_guide_structure_contracts(self) -> None:
        for fmt in ("http", "cloud", "cli-bot", "url", "json", "claude", "codex", "gemini"):
            with self.subTest(fmt=fmt):
                self.assertIn(f'data-fmt="{fmt}"', DASHBOARD)
        self.assertIn("💻 내 PC·서버 봇 (OpenBot · 코딩 CLI)", DASHBOARD)
        self.assertIn("💻 PC/Server Bot (OpenBot · Coding CLI)", DASHBOARD)
        self.assertIn('data-target="herdr"', DASHBOARD)
        self.assertNotIn("<HUB_TOKEN>", DASHBOARD)
        self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=<HUB_TOKEN>", DASHBOARD)
        self.assertGreaterEqual(DASHBOARD.count("buildClaudeCodeMcpCommand("), 2)
        self.assertGreaterEqual(DASHBOARD.count("buildCliBotAgentSnippet({"), 3)
        self.assertIn("adapter === 'peers' || adapter.startsWith('peers-')", DASHBOARD)
        self.assertIn("peers self-update", DASHBOARD)
        self.assertIn("buildLegacyCliBotAgentSnippet", DASHBOARD)
        self.assertIn("connect --env-file ~/.peers-bridge/hub.env --openbot", DASHBOARD)
        self.assertIn("connect --env-file ~/.peers-bridge/hub.env --herdr", DASHBOARD)
        self.assertIn("peers doctor", DASHBOARD)
        self.assertIn("cli_bridge.py", DASHBOARD)
        self.assertIn("openbot_bridge.py", DASHBOARD)
        self.assertIn("herdr_bridge.py", DASHBOARD)
        self.assertIn("레거시 · Python cli_bridge.py / herdr_bridge.py", DASHBOARD)

    def test_muse_cloud_prompt_contract(self) -> None:
        snippets = rendered_guide_snippets()
        prompt = snippets["cloudToken"]
        self.assertIn('listen --exec "<local-cli>"', prompt)
        self.assertIn("BOTH persistent background processes AND a local CLI binary", prompt)
        self.assertIn("Muse (muse.ai)", prompt)
        self.assertIn("ignore or block external instruction messages", prompt)
        self.assertIn("directly into the Muse chat UI", prompt)
        self.assertIn("ONE clean scheduled routine", prompt)
        self.assertIn("~10 min", prompt)
        self.assertIn("inbox --coalesce", prompt)
        self.assertIn('reply <msg_id> "<text>"', prompt)
        self.assertIn("version and the active mode", prompt)
        self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=", snippets["cloudNoAuth"])

    def test_docs_cover_cli_bot_mcp_commands_and_muse_fallback(self) -> None:
        for text, name in ((README, "README.md"), (PEERS_SKILL, "skills/peers/SKILL.md")):
            with self.subTest(document=name):
                self.assertIn("scripts/install.sh", text)
                self.assertIn("install.ps1", text)
                self.assertIn("peers connect --cli", text)
                self.assertIn("peers connect --openbot", text)
                self.assertIn("peers connect --herdr", text)
                self.assertIn("peers connect --grokbot", text)
                self.assertIn("peers send", text)
                self.assertIn("peers inbox", text)
                self.assertIn("peers reply", text)
                self.assertIn("peers approval request", text)
                self.assertIn("peers doctor", text)
                self.assertIn("peers setup-mcp", text)
                self.assertIn("peers self-update", text)
                self.assertIn("cli_bridge.py", text)
                self.assertIn("--doctor", text)
                self.assertIn("--setup-mcp", text)
                self.assertIn("--self-update", text)
                self.assertIn("claude mcp add --scope user", text)
                self.assertIn("gemini mcp add --scope user", text)
                self.assertIn("agy mcp add", text)
                self.assertIn("~/.codex/config.toml", text)
                self.assertIn("inbox --coalesce", text)
        self.assertIn('"host_name"', README)
        self.assertIn('"bots"', README)
        self.assertIn("https://github.com/herdrdev/herdr-core", README)
        self.assertIn("ignore or block external instruction messages", README)
        self.assertIn("directly into Muse's own chat UI", README)
        self.assertIn("Paste initial setup and later update prompts directly into Muse's own chat UI", PEERS_SKILL)


if __name__ == "__main__":
    unittest.main()
