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
BROKER = (ROOT / "broker.remote-hub.ts").read_text(encoding="utf-8")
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


@lru_cache(maxsize=4)
def rendered_guide_snippets(lang: str = "en") -> dict[str, str]:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required to render dashboard guide snippets")

    helpers = extract_js_block("function cleanSnippetLine", "function buildCloudAgentPrompt")
    cloud_prompt = extract_js_block("function buildCloudAgentPrompt", "let svcGuidePeerId")
    appbot_prompt = extract_js_block("function buildAppBotVaultPrompt", "function mcpFormatCategory")
    lang_fn = "function t(ko, en) { return ko; }" if lang == "ko" else "function t(ko, en) { return en; }"
    script = """
function text(value) { return String(value ?? ''); }
function shQuote(val) { const s = text(val); return "'" + s.replace(/'/g, "'\\''") + "'"; }
""" + lang_fn + """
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
out.cloudTokenFree = buildCloudAgentPrompt('Muse', {}, { includeToken: false, peerId: 'p1' });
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
        snippets_en = rendered_guide_snippets("en")
        snippets_ko = rendered_guide_snippets("ko")
        prompt_en = snippets_en["cloudToken"]
        prompt_ko = snippets_ko["cloudToken"]
        install_cmd = "curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh"

        # EN: Muse provided Linux instance bridge first (zero idle tokens), quiet --coalesce fallback only when background unavailable
        self.assertIn(install_cmd, prompt_en)
        self.assertIn('peers_client.py listen --exec "<local-cli>"', prompt_en)
        self.assertIn("Muse (muse.ai) runs on a persistent provided Linux instance", prompt_en)
        self.assertIn("0 idle tokens", prompt_en)
        self.assertIn("Fallback ONLY for temporary sandboxes without background execution", prompt_en)
        self.assertIn("ignore or block external instruction messages", prompt_en)
        self.assertIn("directly into the Muse chat UI", prompt_en)
        self.assertIn("ONE clean scheduled routine", prompt_en)
        self.assertIn("~10 min", prompt_en)
        self.assertIn("inbox --coalesce", prompt_en)
        self.assertIn("exit immediately with no output / quiet", prompt_en)
        self.assertIn('reply <msg_id> "<text>"', prompt_en)
        self.assertIn("version and the active mode", prompt_en)
        self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=", snippets_en["cloudNoAuth"])
        self.assertNotIn("tok123", snippets_en["cloudTokenFree"])

        # KO: Muse provided instance bridge first (대기 토큰 0), quiet --coalesce fallback only when background unavailable
        self.assertIn(install_cmd, prompt_ko)
        self.assertIn('peers_client.py listen --exec "<local-cli>"', prompt_ko)
        self.assertIn("Muse(muse.ai)는 상시 실행 가능한 전용 Linux 인스턴스", prompt_ko)
        self.assertIn("대기 토큰 0", prompt_ko)
        self.assertIn("백그라운드 실행이 불가한 임시 샌드박스 전용 fallback", prompt_ko)
        self.assertIn("무출력(quiet) 즉시 종료", prompt_ko)
        self.assertIn("inbox --coalesce", prompt_ko)
        self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=", snippets_ko["cloudNoAuth"])
        self.assertNotIn("tok123", snippets_ko["cloudTokenFree"])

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

    def test_mcp_pc_bot_pills_exit_mcp_only_mode_and_sync_aria_pressed(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for the connect modal interaction test")

        cat_and_render = extract_js_block("function mcpFormatCategory", "function openMcpDialog")
        listener_block = extract_js_block(
            "for (const b of document.querySelectorAll('#mcpFormatTabs button[data-fmt]",
            "$('mcpIncludeToken').addEventListener",
        )
        helpers = extract_js_block("function cleanSnippetLine", "function buildCloudAgentPrompt")
        cloud_prompt = extract_js_block("function buildCloudAgentPrompt", "let svcGuidePeerId")
        appbot_prompt = extract_js_block("function buildAppBotVaultPrompt", "function mcpFormatCategory")
        script = (
            """
function text(value) { return String(value ?? ''); }
function shQuote(val) { const s = text(val); return "'" + s.replace(/'/g, "'\\''") + "'"; }
function t(ko, en) { return en; }
var location = { origin: 'https://hub.test' };
var effectiveMcpToken = () => 'tok123';
function peers() { return [{ id: 'p-cli', alias: 'Claude-Code', role: 'claude-code', client_adapter: 'peers' }]; }
function peerLabel(p) { return p.alias || p.id; }
function online() { return false; }
function setTextIfChanged(el, val) { if (el) el.textContent = val; }
function syncMcpCopyButton() {}
function renderMcpFormatTabLabels() {}
function makeNode(tag, attrs = {}) {
  const listeners = {};
  const attrMap = Object.assign({}, attrs);
  const node = {
    tagName: tag.toUpperCase(),
    dataset: Object.assign({}, attrs.dataset || {}),
    children: [],
    hidden: false,
    open: false,
    checked: true,
    disabled: false,
    textContent: '',
    className: '',
    classList: { toggle() {}, add() {}, remove() {}, contains() { return false; } },
    setAttribute(k, v) { attrMap[k] = String(v); },
    getAttribute(k) { return attrMap[k] ?? null; },
    addEventListener(ev, fn) { (listeners[ev] ||= []).push(fn); },
    click() { for (const fn of (listeners.click || [])) fn(); },
    querySelectorAll(sel) {
      if (sel === 'button') return node.children;
      return [];
    },
  };
  return node;
}
const formatTabs = makeNode('div');
for (const fmt of ['http', 'cloud', 'cli-bot', 'url']) formatTabs.children.push(makeNode('button', { dataset: { fmt } }));
const aiSubtabs = makeNode('div');
for (const fmt of ['url', 'json']) aiSubtabs.children.push(makeNode('button', { dataset: { fmt } }));
const pcPills = makeNode('div');
for (const pcBot of ['openbot', 'auto', 'claude', 'codex', 'gemini', 'agy', 'pi', 'opencode']) {
  pcPills.children.push(makeNode('button', { dataset: { pcBot } }));
}
const cliOnlyDetails = makeNode('details');
for (const fmt of ['claude', 'codex', 'gemini']) cliOnlyDetails.children.push(makeNode('button', { dataset: { fmt } }));
const nodes = {
  mcpDialog: makeNode('dialog'),
  mcpDialogTitle: makeNode('h2'),
  mcpDialogDesc: makeNode('p'),
  mcpStatusPill: makeNode('div'),
  mcpStatusDot: makeNode('i'),
  mcpStatusText: makeNode('span'),
  mcpStep1Title: makeNode('span'),
  mcpStep2Title: makeNode('span'),
  mcpStep3Title: makeNode('span'),
  mcpIncludeToken: makeNode('input'),
  mcpIncludeTokenWrap: makeNode('label'),
  mcpIncludeTokenLabel: makeNode('span'),
  mcpUrlLabel: makeNode('span'),
  mcpAuthLabel: makeNode('span'),
  mcpUrlBox: makeNode('div'),
  mcpAuthBox: makeNode('div'),
  mcpCopyAuthBtn: makeNode('button'),
  mcpAdvancedTools: makeNode('details'),
  mcpAiAppSubtabs: aiSubtabs,
  mcpPcBotPills: pcPills,
  mcpCliOnlyDetails: cliOnlyDetails,
  mcpCliOnlySummary: makeNode('summary'),
  mcpCliOnlyPills: makeNode('div'),
  mcpUrlOnlyBox: makeNode('div'),
  mcpSnippetStep: makeNode('div'),
  mcpPickleVaultBox: makeNode('div'),
  mcpPickleVaultTitle: makeNode('span'),
  mcpPickleVaultHint: makeNode('p'),
  mcpPicklePeerIdValue: makeNode('code'),
  mcpCopyPicklePeerIdBtn: makeNode('button'),
  mcpCopyPickleTokenBtn: makeNode('button'),
  mcpCloudCopyNote: makeNode('p'),
  mcpWhereHint: makeNode('p'),
  mcpSnippetTitle: makeNode('span'),
  mcpSnippetBox: makeNode('pre'),
  mcpCheckText: makeNode('p'),
  mcpToolsLabel: makeNode('summary'),
  mcpNoteText: makeNode('p'),
  mcpFormatTabs: formatTabs,
};
function $(id) { return nodes[id] || null; }
var document = {
  querySelector(sel) {
    if (sel === '#mcpCliOnlyDetails > summary') return nodes.mcpCliOnlySummary;
    if (sel === '#mcpCliOnlyDetails .pills.group') return nodes.mcpCliOnlyPills;
    return null;
  },
  querySelectorAll(sel) {
    if (sel.includes('#mcpFormatTabs')) return [...formatTabs.children, ...aiSubtabs.children, ...cliOnlyDetails.children];
    if (sel.includes('#mcpPcBotPills')) return pcPills.children;
    return [];
  },
};
let mcpDialogPeerId = 'p-cli', mcpDialogFormat = 'cli-bot', mcpPcBotSelection = '';
"""
            + helpers
            + "\n"
            + cloud_prompt
            + "\n"
            + appbot_prompt
            + "\n"
            + cat_and_render
            + "\n"
            + listener_block
            + """
const states = [];
renderMcpDialog();
for (const mcpOnlyFmt of ['claude', 'codex', 'gemini']) {
  const mcpBtn = cliOnlyDetails.children.find(b => b.dataset.fmt === mcpOnlyFmt);
  mcpBtn.click();
  states.push({
    step: 'mcp-only:' + mcpOnlyFmt,
    fmt: mcpDialogFormat,
    pcPressed: pcPills.children.filter(b => b.getAttribute('aria-pressed') === 'true').map(b => b.dataset.pcBot),
    mcpPressed: cliOnlyDetails.children.filter(b => b.getAttribute('aria-pressed') === 'true').map(b => b.dataset.fmt),
  });
  const pcBtn = pcPills.children.find(b => b.dataset.pcBot === 'openbot');
  pcBtn.click();
  states.push({
    step: 'return-from:' + mcpOnlyFmt,
    fmt: mcpDialogFormat,
    pcSelection: mcpPcBotSelection,
    pcPressed: pcPills.children.filter(b => b.getAttribute('aria-pressed') === 'true').map(b => b.dataset.pcBot),
    mcpPressed: cliOnlyDetails.children.filter(b => b.getAttribute('aria-pressed') === 'true').map(b => b.dataset.fmt),
  });
}
console.log(JSON.stringify({
  states,
  vaultTitleEn: nodes.mcpPickleVaultTitle.textContent,
  vaultHintEn: nodes.mcpPickleVaultHint.textContent,
  cliOnlySummaryEn: nodes.mcpCliOnlySummary.textContent,
  ariaLabels: {
    tabs: formatTabs.getAttribute('aria-label'),
    subs: aiSubtabs.getAttribute('aria-label'),
    pc: pcPills.getAttribute('aria-label'),
    cliOnly: nodes.mcpCliOnlyPills.getAttribute('aria-label'),
  },
}));
"""
        )
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as handle:
            handle.write(script)
            script_path = Path(handle.name)
        try:
            result = subprocess.run([node, str(script_path)], capture_output=True, text=True, check=False)
        finally:
            script_path.unlink(missing_ok=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)

        for entry in data["states"]:
            if entry["step"].startswith("mcp-only:"):
                expected = entry["step"].split(":", 1)[1]
                self.assertEqual(entry["fmt"], expected)
                self.assertEqual(entry["pcPressed"], [], "PC bot pills must not stay pressed in MCP-only mode")
                self.assertEqual(entry["mcpPressed"], [expected])
            else:
                self.assertEqual(entry["fmt"], "cli-bot", "Clicking a PC bot pill must exit MCP-only mode")
                self.assertEqual(entry["pcSelection"], "openbot")
                self.assertEqual(entry["pcPressed"], ["openbot"])
                self.assertEqual(entry["mcpPressed"], [])

        hangul = re.compile(r"[\uac00-\ud7a3\u3130-\u318f]")
        self.assertFalse(hangul.search(data["vaultTitleEn"]))
        self.assertFalse(hangul.search(data["vaultHintEn"]))
        self.assertFalse(hangul.search(data["cliOnlySummaryEn"]))
        for k, v in data["ariaLabels"].items():
            with self.subTest(aria_label=k):
                self.assertTrue(v)
                self.assertFalse(hangul.search(v))

    def test_default_mcp_format_for_peer_word_boundary_and_claude_code_routing(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required to evaluate defaultMcpFormatForPeer")

        fn_block = extract_js_block("function defaultMcpFormatForPeer", "function openMcpDialog")
        script = (
            "function text(value) { return String(value ?? ''); }\n"
            + fn_block
            + """
const cases = [
  ['builder', { id: 'p1', alias: 'Builder', role: 'builder' }, 'url'],
  ['buildbot', { id: 'p2', alias: 'BuildBot', role: 'agent' }, 'url'],
  ['ui-builder', { id: 'p3', alias: 'ui-builder', role: 'dev' }, 'url'],
  ['bui-exact', { id: 'p4', alias: 'Bui', role: 'agent' }, 'http'],
  ['bui-hyphen', { id: 'p5', alias: 'my-bui-bot', role: 'agent' }, 'http'],
  ['bui-ko', { id: 'p6', alias: '부이', role: '' }, 'http'],
  ['pickle-ko', { id: 'p7', alias: '피클', role: '' }, 'http'],
  ['appbot-ko', { id: 'p8', alias: '앱봇', role: '' }, 'http'],
  ['claude-code-hyphen', { id: 'p9', alias: 'Claude-Code', role: 'claude-code' }, 'cli-bot'],
  ['claude-code-space', { id: 'p10', alias: 'Claude Code', role: 'assistant' }, 'cli-bot'],
  ['adapter-peers', { id: 'p11', alias: 'Claude', role: 'claude', client_adapter: 'peers' }, 'cli-bot'],
  ['adapter-cli-bridge', { id: 'p12', alias: 'Claude', role: 'claude', client_adapter: 'cli_bridge.py' }, 'cli-bot'],
  ['adapter-openbot', { id: 'p13', alias: 'Host', role: 'host', client_adapter: 'openbot' }, 'cli-bot'],
  ['adapter-openbot-host', { id: 'p14', alias: 'Host', role: 'openbot-host', client_adapter: 'openbot-host' }, 'cli-bot'],
  ['claude-desktop', { id: 'p15', alias: 'Claude Desktop', role: 'mcp' }, 'url'],
  ['claude-generic', { id: 'p16', alias: 'Claude', role: 'assistant' }, 'url'],
  ['muse-cloud', { id: 'p17', alias: 'Muse', role: 'muse', service_config: { provider: 'muse' } }, 'cloud'],
];
console.log(JSON.stringify(cases.map(([name, peer, expected]) => ({
  name,
  expected,
  actual: defaultMcpFormatForPeer(peer),
}))));
"""
        )
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as handle:
            handle.write(script)
            script_path = Path(handle.name)
        try:
            result = subprocess.run([node, str(script_path)], capture_output=True, text=True, check=False)
        finally:
            script_path.unlink(missing_ok=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        for row in json.loads(result.stdout):
            with self.subTest(case=row["name"]):
                self.assertEqual(row["actual"], row["expected"])

    def test_appbot_en_prompt_has_zero_korean_and_english_placeholders(self) -> None:
        snippets = rendered_guide_snippets()
        hangul = re.compile(r"[\uac00-\ud7a3\u3130-\u318f]")
        for key in ("appbotAuth", "appbotNoAuth"):
            with self.subTest(snippet=key):
                prompt = snippets[key]
                self.assertFalse(hangul.search(prompt), f"Unexpected Korean text in EN prompt {key}: {prompt}")
                self.assertIn("<target alias or ID>", prompt)
                self.assertIn("<message>", prompt)
                self.assertIn("/create-task or /update-task", prompt)

    def test_pill_wrapping_onboarding_openbot_cta_and_aria_contracts(self) -> None:
        # P1 #2: flex-wrap:wrap on all connect modal pill groups + flex:0 1 auto CSS
        mcp_dialog = extract_html_block('<dialog id="mcpDialog"', '<dialog id="tokenDialog"')
        for group_id in ("mcpFormatTabs", "mcpAiAppSubtabs", "mcpPcBotPills", "mcpCliOnlyPills"):
            with self.subTest(group_id=group_id):
                tag_match = re.search(rf'<div[^>]*id="{group_id}"[^>]*>', mcp_dialog)
                self.assertIsNotNone(tag_match)
                tag = tag_match.group(0)
                self.assertIn("flex-wrap:wrap", tag)
                self.assertIn('role="group"', tag)
                self.assertIn('aria-label="', tag)
        self.assertIn("dialog.svc-guide-dialog .pills.group{flex-wrap:wrap", DASHBOARD)
        self.assertIn("dialog.svc-guide-dialog .pills.group button{flex:0 1 auto", DASHBOARD)

        # P1 #3: onboarding Step 3 'herdr' includes BOTH OpenBot and Coding CLI, dead 'openbot' branch removed
        ob_herdr = extract_js_block("} else if (onboardingChoice === 'herdr') {", "} else {")
        self.assertIn("buildPeersOpenBotSnippet", ob_herdr)
        self.assertIn("buildCliBotAgentSnippet", ob_herdr)
        self.assertNotIn("onboardingChoice === 'openbot'", DASHBOARD)
        self.assertNotIn("onboardingOpenbotOs", DASHBOARD)

        # P2 #1: EN i18n coverage in applyStaticLang() and renderInstallWizard()
        self.assertIn("setTxt('#mcpPickleVaultTitle'", DASHBOARD)
        self.assertIn("setTxt('#mcpPickleVaultHint'", DASHBOARD)
        self.assertIn("setTxt('#mcpCliOnlyDetails > summary'", DASHBOARD)
        self.assertIn("setTxt('#installHermesDetails > summary'", DASHBOARD)

        # P2 #2: AppBot register CTA & status avoid MCP wording; token checkbox hidden for appbot; stripBearerPrefix used
        self.assertIn("Register & Open Connect Guide", DASHBOARD)
        self.assertIn("등록하고 연결 안내 열기", DASHBOARD)
        self.assertIn("preset.provider === 'pickle'", DASHBOARD)
        self.assertIn("installTokWrap.hidden = installWizTarget === 'appbot'", DASHBOARD)
        self.assertIn("obTokWrap.hidden = onboardingChoice === 'appbot'", DASHBOARD)
        ob_appbot = extract_js_block("} else if (onboardingChoice === 'appbot') {", "} else if (onboardingChoice === 'cloud') {")
        self.assertIn("stripBearerPrefix(effectiveMcpToken())", ob_appbot)

        # P2 #3: ARIA on onboarding choice cards
        self.assertIn('id="obChoiceGrid" class="ob-cards" role="group"', DASHBOARD)
        ob_step2 = extract_js_block("if (onboardingStep === 2) {", "// Step 3:")
        self.assertIn("btn.setAttribute('aria-pressed', String(isSelected));", ob_step2)

    def test_ceo_setup_complete_greeting_across_appbot_cloud_and_broker_ko_en(self) -> None:
        snippets_en = rendered_guide_snippets("en")
        snippets_ko = rendered_guide_snippets("ko")
        hangul = re.compile(r"[\uac00-\ud7a3\u3130-\u318f]")

        # AppBot EN (auth & no-auth): CEO setup-complete POST /send-message, zero raw token, zero Hangul
        for key in ("appbotAuth", "appbotNoAuth"):
            with self.subTest(prompt=f"en:{key}"):
                prompt = snippets_en[key]
                self.assertNotIn("tok123", prompt)
                self.assertFalse(hangul.search(prompt))
                self.assertIn('to_id: "human"', prompt)
                self.assertIn("POST https://hub.test/send-message", prompt)
                self.assertIn(
                    '{"from_id":"p1","from_pid":1,"to_id":"human","room_id":"direct:p1","text":"[AppBot] peers-bridge setup is complete! I am now online and ready."}',
                    prompt,
                )

        # AppBot KO (auth & no-auth): CEO setup-complete POST /send-message, zero raw token
        for key in ("appbotAuth", "appbotNoAuth"):
            with self.subTest(prompt=f"ko:{key}"):
                prompt = snippets_ko[key]
                self.assertNotIn("tok123", prompt)
                self.assertIn('대표님(CEO, to_id: "human")', prompt)
                self.assertIn("POST https://hub.test/send-message", prompt)
                self.assertIn(
                    '{"from_id":"p1","from_pid":1,"to_id":"human","room_id":"direct:p1","text":"[AppBot] peers-bridge 연결 설정을 완료했습니다! 이제 온라인으로 대화할 수 있습니다."}',
                    prompt,
                )

        # Cloud Bot EN & KO: CEO setup-complete confirmation step and token-free mode omits raw token
        for key in ("cloudTokenFree", "cloudNoAuth", "cloudToken"):
            with self.subTest(prompt=f"en:{key}"):
                prompt = snippets_en[key]
                self.assertFalse(hangul.search(prompt.replace("[선택지]", "")))
                self.assertIn('to_id: "human"', prompt)
                self.assertIn(
                    'send human "[Muse] peers-bridge setup is complete! I am now online and ready."',
                    prompt,
                )
            with self.subTest(prompt=f"ko:{key}"):
                prompt = snippets_ko[key]
                self.assertIn('대표님(CEO, to_id: "human")', prompt)
                self.assertIn(
                    'send human "[Muse] peers-bridge 연결 설정을 완료했습니다! 이제 온라인으로 대화할 수 있습니다."',
                    prompt,
                )
        self.assertNotIn("tok123", snippets_en["cloudTokenFree"])
        self.assertNotIn("tok123", snippets_ko["cloudTokenFree"])
        self.assertNotIn("tok123", snippets_en["cloudNoAuth"])
        self.assertNotIn("tok123", snippets_ko["cloudNoAuth"])

        # Dashboard mcpCheckText copy mentions CEO setup-complete greeting in KO & EN
        self.assertIn(
            "Vault 저장이 끝나면 봇이 대표님(CEO)에게 설정 완료 메시지를 보내며 바로 온라인이 됩니다.",
            DASHBOARD,
        )
        self.assertIn(
            "Once Vault is saved, the bot sends a setup-complete message to the CEO and comes online right away.",
            DASHBOARD,
        )

        # Broker cloud bootstrap prompt sends setup-complete greeting to CEO (human)
        self.assertIn(
            'python3 ~/.peers-bridge/peers_client.py --env-file ~/.peers-bridge/client.env send human "[${alias}] peers-bridge 연결 설정을 완료했습니다! 이제 온라인으로 대화할 수 있습니다."',
            BROKER,
        )
        self.assertIn('대표님(CEO, to_id: "human")', BROKER)

    def test_appbot_inbox_token_saving_rules_and_muse_instance_bridge_guidance(self) -> None:
        snippets_en = rendered_guide_snippets("en")
        snippets_ko = rendered_guide_snippets("ko")
        hangul = re.compile(r"[\uac00-\ud7a3\u3130-\u318f]")
        install_cmd = "curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh"

        # AppBot EN: 5-min recurring /poll-messages schedule + quiet empty-inbox exit + coalesce batching + CEO confirmation + zero raw token + zero Hangul
        expected_schedule_en = (
            'Register exactly one recurring schedule/routine (no duplicates) that calls '
            'POST https://hub.test/poll-messages (Body: {"id":"p1","mark_delivered":true}) '
            "every 5 minutes so you automatically receive and reply to incoming messages."
        )
        for key in ("appbotAuth", "appbotNoAuth"):
            with self.subTest(prompt=f"en:{key}"):
                prompt = snippets_en[key]
                self.assertFalse(hangul.search(prompt))
                self.assertNotIn("tok123", prompt)
                self.assertIn(expected_schedule_en, prompt)
                self.assertIn(
                    "When polling periodically, if there are no new messages, exit silently with no extra text (use a lightweight model for polling if configurable).",
                    prompt,
                )
                self.assertLess(
                    prompt.index(expected_schedule_en),
                    prompt.index("When polling periodically, if there are no new messages"),
                )
                self.assertIn(
                    "If multiple messages are queued, coalesce and answer them together in one turn to avoid duplicate calls.",
                    prompt,
                )
                self.assertIn('to_id: "human"', prompt)

        # AppBot KO: 5-min recurring /poll-messages schedule + quiet empty-inbox exit + coalesce batching + CEO confirmation + zero raw token
        expected_schedule_ko = (
            "나에게 온 메시지를 자동으로 받아 답장할 수 있도록, 5분마다 "
            'POST https://hub.test/poll-messages (Body: {"id":"p1","mark_delivered":true})'
            "를 호출하는 정기 스케줄(루틴)을 1개만 등록해 줘(중복 등록 금지)."
        )
        for key in ("appbotAuth", "appbotNoAuth"):
            with self.subTest(prompt=f"ko:{key}"):
                prompt = snippets_ko[key]
                self.assertNotIn("tok123", prompt)
                self.assertIn(expected_schedule_ko, prompt)
                self.assertIn(
                    "정기적으로 메시지를 확인할 때 새 메시지가 없으면 설명 없이 즉시 조용히 종료해 줘(가능하면 확인 루틴은 경량 모델 사용).",
                    prompt,
                )
                self.assertLess(
                    prompt.index(expected_schedule_ko),
                    prompt.index("정기적으로 메시지를 확인할 때 새 메시지가 없으면"),
                )
                self.assertIn(
                    "새 메시지가 여러 건 쌓여 있으면 한 번에 묶어서(coalesce) 1턴에 답변해 중복 호출을 줄여 줘.",
                    prompt,
                )
                self.assertIn('대표님(CEO, to_id: "human")', prompt)

        # Broker cloud bootstrap prompt guides safe inspect-before-run Muse bridge first (no curl|sh) + quiet coalesce fallback + CEO greeting
        cloud_bootstrap = BROKER[
            BROKER.index("function createCloudBootstrap(") : BROKER.index("let messageId: number | null = null;")
        ]
        broker_prompt = cloud_bootstrap[cloud_bootstrap.index("const prompt = [") :]
        self.assertIn(
            "https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh",
            broker_prompt,
        )
        self.assertIn("내용을 직접 검토한 뒤 로컬 저장 후 sh로 실행해 단일 peers 바이너리 설치", broker_prompt)
        self.assertNotIn("| sh", broker_prompt)
        self.assertIn("peers_client.py listen --exec", broker_prompt)
        self.assertIn("대기 토큰 0", broker_prompt)
        self.assertIn("백그라운드 실행이 불가한 임시 샌드박스 전용 fallback", broker_prompt)
        self.assertIn("무출력(quiet) 즉시 종료", broker_prompt)
        self.assertIn("inbox --coalesce", broker_prompt)
        self.assertIn('대표님(CEO, to_id: "human")', broker_prompt)

        # SKILL.md guides Muse provided Linux instance bridge first + quiet coalesce fallback
        self.assertIn("Muse (`muse.ai`) runs on a provided Linux instance where installing the bridge IS possible", PEERS_SKILL)
        self.assertIn(install_cmd, PEERS_SKILL)
        self.assertIn("0 idle LLM tokens", PEERS_SKILL)
        self.assertIn("무출력/quiet 즉시 종료", PEERS_SKILL)
        self.assertIn("Fallback ONLY for temporary sandboxes without background execution", PEERS_SKILL)

    def test_cloud_bot_prompts_never_leak_raw_hub_token_and_skill_ceo_step_is_top_level(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for the cloud-bot zero-token regression test")

        # 1. Static HTML: svcGuideIncludeToken must NOT be checked by default, and safe token copy buttons exist
        svc_dialog = extract_html_block('<dialog id="svcGuideDialog"', '<dialog id="onboardingDialog"')
        self.assertNotIn('id="svcGuideIncludeToken" checked', svc_dialog)
        self.assertIn('id="svcGuideCopyTokenBtn"', svc_dialog)
        mcp_dialog = extract_html_block('<dialog id="mcpDialog"', '<dialog id="tokenDialog"')
        self.assertIn('id="mcpCopyCloudTokenBtn"', mcp_dialog)

        # 2. Rendered buildCloudAgentPrompt (EN & KO) with effectiveMcpToken() === 'tok123'
        #    MUST NEVER leak 'tok123' even when includeToken: true is passed!
        for lang_code in ("en", "ko"):
            snippets = rendered_guide_snippets(lang_code)
            for key in ("cloudToken", "cloudTokenFree"):
                with self.subTest(lang=lang_code, key=key):
                    prompt = snippets[key]
                    self.assertNotIn("tok123", prompt)
                    self.assertIn("CLAUDE_PEERS_BROKER_AUTH=<YOUR_HUB_TOKEN>", prompt)
                    if lang_code == "en":
                        self.assertIn("Copy Hub Token", prompt)
                    else:
                        self.assertIn("허브 토큰 복사", prompt)

        # 3. End-to-end JS execution of buildCloudAgentPrompt, renderMcpDialog, and openServiceGuide
        #    with effectiveMcpToken() === 'tok123' and checkboxes pre-set to checked=true
        helpers = extract_js_block("function cleanSnippetLine", "function buildCloudAgentPrompt")
        cloud_and_svc = extract_js_block("function buildCloudAgentPrompt", "function applyServicePreset")
        appbot_prompt = extract_js_block("function buildAppBotVaultPrompt", "function mcpFormatCategory")
        mcp_block = extract_js_block("function mcpFormatCategory", "function openMcpDialog")
        script = (
            """
function text(value) { return String(value ?? ''); }
function shQuote(val) { const s = text(val); return "'" + s.replace(/'/g, "'\\''") + "'"; }
function t(ko, en) { return en; }
var location = { origin: 'https://hub.test' };
var currentTok = 'tok123';
var effectiveMcpToken = () => currentTok;
function ensureMcpTokenLoaded() {}
function status() {}
const mockPeers = [
  { id: 'p-muse', alias: 'Muse', role: 'muse', service_config: { provider: 'muse', adapter: 'web', endpoint: 'https://muse.ai' } },
  { id: 'p-grok', alias: 'GrokBot', role: 'grokbot', service_config: { provider: 'grokbot', adapter: 'web', endpoint: 'https://grok.com', sub_agents: ['a', 'b'] } },
];
function peers() { return mockPeers; }
function peerLabel(p) { return p.alias || p.id; }
function online() { return false; }
function setTextIfChanged(el, val) { if (el) el.textContent = val; }
function syncMcpCopyButton() {}
function renderMcpFormatTabLabels() {}
function openMcpDialog() {}
function makeNode(tag, attrs = {}) {
  const attrMap = Object.assign({}, attrs);
  return {
    tagName: tag.toUpperCase(),
    dataset: Object.assign({}, attrs.dataset || {}),
    children: [],
    hidden: false,
    open: false,
    checked: true,
    disabled: false,
    href: '',
    textContent: '',
    className: '',
    classList: { toggle() {}, add() {}, remove() {}, contains() { return false; } },
    setAttribute(k, v) { attrMap[k] = String(v); },
    getAttribute(k) { return attrMap[k] ?? null; },
    showModal() { this.open = true; },
    querySelectorAll() { return []; },
  };
}
const nodes = {
  mcpDialog: makeNode('dialog'),
  mcpDialogTitle: makeNode('h2'),
  mcpDialogDesc: makeNode('p'),
  mcpStatusPill: makeNode('div'),
  mcpStatusDot: makeNode('i'),
  mcpStatusText: makeNode('span'),
  mcpStep1Title: makeNode('span'),
  mcpStep2Title: makeNode('span'),
  mcpStep3Title: makeNode('span'),
  mcpIncludeToken: makeNode('input'),
  mcpIncludeTokenWrap: makeNode('label'),
  mcpIncludeTokenLabel: makeNode('span'),
  mcpUrlLabel: makeNode('span'),
  mcpAuthLabel: makeNode('span'),
  mcpUrlBox: makeNode('div'),
  mcpAuthBox: makeNode('div'),
  mcpCopyAuthBtn: makeNode('button'),
  mcpAdvancedTools: makeNode('details'),
  mcpAiAppSubtabs: makeNode('div'),
  mcpPcBotPills: makeNode('div'),
  mcpCliOnlyDetails: makeNode('details'),
  mcpCliOnlySummary: makeNode('summary'),
  mcpCliOnlyPills: makeNode('div'),
  mcpUrlOnlyBox: makeNode('div'),
  mcpSnippetStep: makeNode('div'),
  mcpPickleVaultBox: makeNode('div'),
  mcpPickleVaultTitle: makeNode('span'),
  mcpPickleVaultHint: makeNode('p'),
  mcpPicklePeerIdValue: makeNode('code'),
  mcpCopyPicklePeerIdBtn: makeNode('button'),
  mcpCopyPickleTokenBtn: makeNode('button'),
  mcpCloudCopyNote: makeNode('p'),
  mcpCloudTokenBar: makeNode('div'),
  mcpCopyCloudTokenBtn: makeNode('button'),
  mcpWhereHint: makeNode('p'),
  mcpSnippetTitle: makeNode('span'),
  mcpSnippetBox: makeNode('pre'),
  mcpCheckText: makeNode('p'),
  mcpToolsLabel: makeNode('summary'),
  mcpNoteText: makeNode('p'),
  mcpFormatTabs: makeNode('div'),
  svcGuideDialog: makeNode('dialog'),
  svcGuideTitle: makeNode('h2'),
  svcGuideStatus: makeNode('div'),
  svcGuideDot: makeNode('i'),
  svcGuideStatusText: makeNode('span'),
  svcGuideOnlineBanner: makeNode('div'),
  svcGuideOnlineBannerText: makeNode('span'),
  svcGuideBannerChatBtn: makeNode('button'),
  svcGuidePromptBox: makeNode('section'),
  svcGuideOpenLink: makeNode('a'),
  svcGuideIncludeTokenWrap: makeNode('label'),
  svcGuideIncludeToken: makeNode('input'),
  svcGuideIncludeTokenLabel: makeNode('span'),
  svcGuideTokenHint: makeNode('span'),
  svcGuidePromptTitle: makeNode('span'),
  svcGuidePromptDesc: makeNode('p'),
  svcGuidePromptCmd: makeNode('code'),
  svcGuidePromptCopy: makeNode('button'),
  svcGuideCopyTokenBtn: makeNode('button'),
};
function $(id) { return nodes[id] || null; }
var document = {
  querySelector() { return null; },
  querySelectorAll() { return []; },
};
let mcpDialogPeerId = 'p-muse', mcpDialogFormat = 'cloud', mcpPcBotSelection = '';
"""
            + helpers
            + "\n"
            + cloud_and_svc
            + "\n"
            + appbot_prompt
            + "\n"
            + mcp_block
            + """
// Force both checkboxes checked before rendering to prove cloud mode never leaks raw token
nodes.mcpIncludeToken.checked = true;
nodes.svcGuideIncludeToken.checked = true;

const directMuse = buildCloudAgentPrompt('Muse', mockPeers[0].service_config, { includeToken: true, peerId: 'p-muse' });
const directGrok = buildCloudAgentPrompt('GrokBot', mockPeers[1].service_config, { includeToken: true, peerId: 'p-grok' });

renderMcpDialog();
const mcpCloudAuthPrompt = nodes.mcpSnippetBox.textContent;
const mcpIncludeHidden = nodes.mcpIncludeTokenWrap.hidden;
const mcpCloudTokenBtnShownAuth = !nodes.mcpCloudTokenBar.hidden;

openServiceGuide('p-muse');
const svcMusePrompt = nodes.svcGuidePromptCmd.textContent;
const svcIncludeChecked = nodes.svcGuideIncludeToken.checked;
const svcIncludeDisabled = nodes.svcGuideIncludeToken.disabled;
const svcIncludeWrapHidden = nodes.svcGuideIncludeTokenWrap.hidden;
const svcCopyTokenShownAuth = !nodes.svcGuideCopyTokenBtn.hidden;

openServiceGuide('p-grok');
const svcGrokPrompt = nodes.svcGuidePromptCmd.textContent;

// Verify open no-auth hub omits CLAUDE_PEERS_BROKER_AUTH and hides copy-token buttons
currentTok = '';
renderMcpDialog();
const mcpCloudNoAuthPrompt = nodes.mcpSnippetBox.textContent;
const mcpCloudTokenBtnShownNoAuth = !nodes.mcpCloudTokenBar.hidden;
openServiceGuide('p-muse');
const svcNoAuthPrompt = nodes.svcGuidePromptCmd.textContent;
const svcCopyTokenShownNoAuth = !nodes.svcGuideCopyTokenBtn.hidden;

console.log(JSON.stringify({
  directMuse,
  directGrok,
  mcpCloudAuthPrompt,
  mcpIncludeHidden,
  mcpCloudTokenBtnShownAuth,
  svcMusePrompt,
  svcGrokPrompt,
  svcIncludeChecked,
  svcIncludeDisabled,
  svcIncludeWrapHidden,
  svcCopyTokenShownAuth,
  mcpCloudNoAuthPrompt,
  mcpCloudTokenBtnShownNoAuth,
  svcNoAuthPrompt,
  svcCopyTokenShownNoAuth,
}));
"""
        )
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as handle:
            handle.write(script)
            script_path = Path(handle.name)
        try:
            result = subprocess.run([node, str(script_path)], capture_output=True, text=True, check=False)
        finally:
            script_path.unlink(missing_ok=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)

        for field in ("directMuse", "directGrok", "mcpCloudAuthPrompt", "svcMusePrompt", "svcGrokPrompt"):
            with self.subTest(rendered=field):
                self.assertNotIn("tok123", data[field])
                self.assertIn("CLAUDE_PEERS_BROKER_AUTH=<YOUR_HUB_TOKEN>", data[field])
        self.assertTrue(data["mcpIncludeHidden"])
        self.assertTrue(data["mcpCloudTokenBtnShownAuth"])
        self.assertFalse(data["svcIncludeChecked"])
        self.assertTrue(data["svcIncludeDisabled"])
        self.assertTrue(data["svcIncludeWrapHidden"])
        self.assertTrue(data["svcCopyTokenShownAuth"])

        for field in ("mcpCloudNoAuthPrompt", "svcNoAuthPrompt"):
            with self.subTest(rendered_no_auth=field):
                self.assertNotIn("tok123", data[field])
                self.assertNotIn("CLAUDE_PEERS_BROKER_AUTH=", data[field])
        self.assertFalse(data["mcpCloudTokenBtnShownNoAuth"])
        self.assertFalse(data["svcCopyTokenShownNoAuth"])

        # 4. P2: SKILL.md CEO setup-complete confirmation is a top-level step (3.) covering BOTH paths,
        #    not nested/indented underneath the fallback-only scheduled-inbox item (2.)
        rt_section = PEERS_SKILL[
            PEERS_SKILL.index("#### Real-Time Receiving vs Scheduled Fallback") : PEERS_SKILL.index("### 4. Heartbeat")
        ]
        top_level_ceo = re.search(r"^3\.\s+.*\$PEERS send human.*to_id: \"human\"", rt_section, re.M)
        self.assertIsNotNone(
            top_level_ceo,
            "SKILL.md must place CEO setup-complete confirmation as a top-level step 3., not indented under step 2.",
        )
        self.assertLess(
            rt_section.index("\n2. "),
            top_level_ceo.start(),
        )

    def test_cloud_bot_notify_escalation_rule_and_bundle_manifest_hint(self) -> None:
        snippets_en = rendered_guide_snippets("en")
        snippets_ko = rendered_guide_snippets("ko")
        hangul = re.compile(r"[\uac00-\ud7a3\u3130-\u318f]")

        for key in ("cloudToken", "cloudTokenFree", "cloudNoAuth"):
            with self.subTest(lang="en", key=key):
                prompt = snippets_en[key]
                self.assertNotIn("tok123", prompt)
                self.assertFalse(hangul.search(prompt.replace("[선택지]", "")))
                self.assertIn("/bundle/manifest", prompt)
                self.assertIn("raw GitHub fallback", prompt)
                self.assertIn("never ask only inside your own chat UI", prompt)
                self.assertIn("always ask the CEO (human) on the hub with [선택지] options", prompt)
                self.assertIn("via notify or send-message", prompt)
                self.assertIn(
                    'peers_client.py --env-file ~/.peers-bridge/client.env notify "<reason + options>"',
                    prompt,
                )

            with self.subTest(lang="ko", key=key):
                prompt = snippets_ko[key]
                self.assertNotIn("tok123", prompt)
                self.assertIn("/bundle/manifest", prompt)
                self.assertIn("raw GitHub", prompt)
                self.assertIn("자기 채팅창에만 묻지 말고", prompt)
                self.assertIn("반드시 허브로 대표님(human)에게 notify 또는 send-message로 [선택지]를 포함해 질문해 줘", prompt)
                self.assertIn(
                    'peers_client.py --env-file ~/.peers-bridge/client.env notify "<사유와 [선택지]>"',
                    prompt,
                )

        # Broker createCloudBootstrap prompt includes the notify + [선택지] escalation rule
        broker_prompt = BROKER[BROKER.index("const prompt = [") : BROKER.index("let messageId: number | null = null;")]
        self.assertIn("자체 채팅창에만 묻지 말고", broker_prompt)
        self.assertIn(r"\`notify\`(또는 \`send human\` + \`[선택지]\`)", broker_prompt)
        self.assertIn('notify "<사유와 [선택지]>"', broker_prompt)

        # SKILL.md Cloud Bot / Muse section includes mandatory top-level escalation rule (4.)
        rt_section = PEERS_SKILL[
            PEERS_SKILL.index("#### Real-Time Receiving vs Scheduled Fallback") : PEERS_SKILL.index("### 4. Heartbeat")
        ]
        escalation_step = re.search(
            r"^4\.\s+.*\$PEERS notify.*send-message.*\[선택지\].*\$PEERS approval-request",
            rt_section,
            re.M,
        )
        self.assertIsNotNone(
            escalation_step,
            "SKILL.md must include a top-level step 4. mandatory hub escalation rule with notify, send-message, [선택지], and approval-request.",
        )
        self.assertIn("CEO (`human`)", rt_section[escalation_step.start() :])


if __name__ == "__main__":
    unittest.main()
