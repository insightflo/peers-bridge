import hashlib
import importlib.util
import json
import os
import re
import socket
import subprocess
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD = ROOT / "dashboard.html"
BROKER = ROOT / "broker.remote-hub.ts"
BRIDGE = ROOT / "bridge.py"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def extract_inline_js() -> str:
    html = read(DASHBOARD)
    return "\n;\n".join(re.findall(r"<script[^>]*>(.*?)</script>", html, re.S))


def extract_js_function(source: str, name: str) -> str:
    start = source.index(f"function {name}(")
    brace = source.index("{", start)
    depth = 0
    quote = ""
    escape = False
    line_comment = False
    block_comment = False
    i = brace
    while i < len(source):
        ch = source[i]
        nxt = source[i + 1] if i + 1 < len(source) else ""
        if line_comment:
            if ch == "\n":
                line_comment = False
        elif block_comment:
            if ch == "*" and nxt == "/":
                block_comment = False
                i += 1
        elif quote:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == quote:
                quote = ""
        else:
            if ch == "/" and nxt == "/":
                line_comment = True
                i += 1
            elif ch == "/" and nxt == "*":
                block_comment = True
                i += 1
            elif ch in "'\"`":
                quote = ch
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return source[start : i + 1]
        i += 1
    raise AssertionError(f"unterminated function {name}")


def test_broker_hermes_bundle_entries_and_scoped_role_inheritance():
    src = read(BROKER)
    expected = {
        '"hermes_init.py"': '"./__init__.py"',
        '"hermes_bridge.py"': '"./bridge.py"',
        '"hermes_schemas.py"': '"./schemas.py"',
        '"hermes_plugin.yaml"': '"./plugin.yaml"',
    }
    for key, rel in expected.items():
        assert key in src
        assert rel in src
    assert '"text/x-python; charset=utf-8"' in src or "text/x-python; charset=utf-8" in src
    assert "text/yaml; charset=utf-8" in src
    inheritance_expr = 'String(host.role ?? "").trim().toLowerCase() === "hermes"'
    assert f"if (!hasExplicitRole && {inheritance_expr})" in src
    assert 'role = "hermes";' in src
    inheritance = src.index(inheritance_expr)
    managed = src.index("function createManagedPeer")
    assert managed < inheritance
    assert "host.role === \"grokbot\"" not in src[managed : managed + 5000]



def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def test_broker_runtime_hermes_bundle_and_child_role_inheritance():
    port = _free_port()
    base = f"http://127.0.0.1:{port}"
    token = "hermes-test-token"
    with tempfile.TemporaryDirectory() as sandbox:
        env = os.environ.copy()
        env.update({
            "CLAUDE_PEERS_PORT": str(port),
            "CLAUDE_PEERS_HOST": "127.0.0.1",
            "CLAUDE_PEERS_DB": str(Path(sandbox) / "peers.db"),
            "CLAUDE_PEERS_HUB_TOKEN": token,
            "CLAUDE_PEERS_VERSION": "0.8.12",
        })
        proc = subprocess.Popen(
            ["bun", str(BROKER)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.time() + 10
            while time.time() < deadline:
                try:
                    with urllib.request.urlopen(f"{base}/health", timeout=0.5) as resp:
                        if resp.status == 200:
                            break
                except Exception:
                    time.sleep(0.1)
            else:
                raise RuntimeError("broker did not start")

            def req(method: str, path: str, body: dict | None = None) -> dict:
                headers = {"Authorization": f"Bearer {token}"}
                data = None
                if body is not None:
                    headers["Content-Type"] = "application/json"
                    data = json.dumps(body).encode("utf-8")
                request = urllib.request.Request(f"{base}{path}", data=data, headers=headers, method=method)
                with urllib.request.urlopen(request, timeout=5) as resp:
                    return json.loads(resp.read().decode("utf-8"))

            manifest = req("GET", "/api/bundle/manifest")
            files = manifest["files"]
            for key in ("hermes_init.py", "hermes_bridge.py", "hermes_schemas.py", "hermes_plugin.yaml"):
                assert key in files
                assert len(files[key]["sha256"]) == 64
            assert files["hermes_bridge.py"]["sha256"] == hashlib.sha256((ROOT / "bridge.py").read_bytes()).hexdigest()

            host = req("POST", "/register", {
                "pid": 4242,
                "cwd": "/tmp",
                "summary": "Hermes host",
                "logical_name": "HermesHost",
                "kind": "openbot-host",
                "role": "Hermes",
                "client_adapter": "peers-go",
                "agents": [
                    {"id": "hermes:default", "name": "Hermes"},
                    {"id": "hermes:coder", "name": "Coder"},
                ],
            })
            inherited = req("POST", "/api/peers", {
                "alias": "Hermes-default",
                "kind": "openbot",
                "host_id": host["id"],
                "agent_id": "hermes:default",
            })
            assert inherited["role"] == "hermes"
            explicit = req("POST", "/api/peers", {
                "alias": "Hermes-explicit",
                "kind": "openbot",
                "role": "openbot",
                "host_id": host["id"],
                "agent_id": "hermes:coder",
            })
            assert explicit["role"] == "openbot"

            grok_host = req("POST", "/register", {
                "pid": 4243,
                "cwd": "/tmp",
                "summary": "Grok host",
                "logical_name": "GrokHost",
                "kind": "openbot-host",
                "role": "grokbot",
                "agents": [{"id": "grokbot:main", "name": "Grok"}],
            })
            grok_child = req("POST", "/api/peers", {
                "alias": "Grok-child",
                "kind": "openbot",
                "host_id": grok_host["id"],
                "agent_id": "grokbot:main",
            })
            assert grok_child["role"] == "openbot"
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()

def test_dashboard_embedded_js_passes_node_check(tmp_path):
    js = extract_inline_js()
    assert js.strip()
    path = tmp_path / "dashboard-inline.js"
    path.write_text(js, encoding="utf-8")
    result = subprocess.run(["node", "--check", str(path)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr


def test_dashboard_hermes_onboarding_detection_and_references():
    src = read(DASHBOARD)
    assert "id: 'hermes'" in src
    assert "nameKo: 'Hermes Bot'" in src
    assert "transport: 'peers connect --hermes'" in src
    assert "avatar: 'hermes'" in src
    detect_start = src.index("function detectOnlineTemplateIds")
    detect_end = src.index("function normalizeHostCliState", detect_start)
    detect = src[detect_start:detect_end]
    assert "b.agent_id" in detect
    assert "   b.agent_id,\n" not in detect
    assert "startsWith('hermes:')" in detect
    assert "found.add('hermes')" in detect
    assert "claude_peers_bridge" in detect
    assert "if (target === 'hermes')" in src
    assert "peers connect --hermes" in src
    assert "docs/hermes-bot.md" in src
    for bundle_key in (
        "hermes_bridge.py",
        "hermes_init.py",
        "hermes_schemas.py",
        "hermes_plugin.yaml",
    ):
        assert f"/api/bundle/{bundle_key}" in src


def test_dashboard_detect_online_template_ids_hermes_agent_id_regression(tmp_path):
    fn = extract_js_function(extract_inline_js(), "detectOnlineTemplateIds")
    runner = tmp_path / "detect-online-templates.js"
    runner.write_text(
        fn
        + "\nconst hermes = detectOnlineTemplateIds([{alias: 'Researcher', kind: 'openbot', agent_id: 'hermes:researcher', status: 'online'}]);\n"
        + "const hermesx = detectOnlineTemplateIds([{alias: 'OtherBot', kind: 'openbot', agent_id: 'hermesx:1', status: 'online'}]);\n"
        + "const claudeWorker = detectOnlineTemplateIds([{alias: 'Worker', kind: 'openbot', agent_id: 'claude-worker-0', status: 'online'}]);\n"
        + "console.log(JSON.stringify({hermes, hermesx, claudeWorker}));\n",
        encoding="utf-8",
    )
    result = subprocess.run(["node", str(runner)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    data = json.loads(result.stdout)
    assert "hermes" in data["hermes"]
    assert "hermes" not in data["hermesx"]
    assert "claude" not in data["claudeWorker"]


def test_dashboard_install_wizard_unknown_target_never_falls_through_to_hermes(tmp_path):
    source = extract_inline_js()
    fn = extract_js_function(source, "buildInstallWizardSteps")
    runner = tmp_path / "wizard-check.js"
    runner.write_text(
        "const location={origin:'https://hub.example'};\n"
        "const selected='';\n"
        "function text(v){return String(v ?? '');}\n"
        "function t(ko,en){return en || ko;}\n"
        "function pick(){return ''}\n"
        "function installWizardToken(){return ''}\n"
        "function snippetHubToken(){return ''}\n"
        "function hubAuthorizationValue(){return ''}\n"
        "function hubEnvFileLines(){return ['CLAUDE_PEERS_BROKER_URL=https://hub.example']}\n"
        + fn
        + "\nconst unknown=buildInstallWizardSteps('unknown-target',false);\n"
        + "const hermes=buildInstallWizardSteps('hermes',false);\n"
        + "console.log(JSON.stringify({unknown:JSON.stringify(unknown),hermes:JSON.stringify(hermes)}));\n",
        encoding="utf-8",
    )
    result = subprocess.run(["node", str(runner)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    data = json.loads(result.stdout)
    assert "Hermes Gateway API Server" not in data["unknown"]
    assert "peers connect --hermes" not in data["unknown"]
    assert "Hermes Gateway API Server" in data["hermes"]
    assert "peers --env-file ~/.config/peers-bridge/hub.env --name Hermes connect --hermes" in data["hermes"]
    assert "docs/hermes-bot.md" in data["hermes"]


def test_dashboard_adapter_precedence_legacy_plugin_before_hermes_role():
    src = read(DASHBOARD)
    for fn_name in ("adapterUpdateCommand", "defaultMcpFormatForPeer"):
        fn = extract_js_function(extract_inline_js(), fn_name)
        legacy = fn.index("claude_peers_bridge")
        role = fn.index("role === 'hermes'")
        assert legacy < role
    fn = extract_js_function(extract_inline_js(), "adapterUpdateCommand")
    assert fn.index("hermesLegacyPluginUpdateCommand") < fn.index("peers self-update")
    assert "if (adapter === 'claude_peers_bridge') return 'manual';" in extract_inline_js()


def load_bridge_module():
    spec = importlib.util.spec_from_file_location("hermes_legacy_bridge", BRIDGE)
    module = importlib.util.module_from_spec(spec)
    import sys
    sys.modules[spec.name] = module
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


def test_legacy_bridge_register_and_heartbeat_send_hermes_client_metadata():
    module = load_bridge_module()
    assert module.CLIENT_ADAPTER == "claude_peers_bridge"
    assert module.PLUGIN_VERSION == "0.8.12"
    client = object.__new__(module.ClaudePeersBridge)
    client._lock = threading.RLock()
    client._revoked = False
    client._state = module.BrokerPeerState(logical_name="Hermes-Test", summary="test")
    client._cwd = str(ROOT)
    client._git_root = None
    client._tty = None
    client._ensure_broker = lambda: None
    calls = []

    def fake_post(path, payload):
        calls.append((path, dict(payload)))
        if path == "/register":
            return {"id": "peer-test", "alias": "Hermes-Test"}
        return {}

    client._post_json = fake_post
    client._set_peer_id = lambda peer_id: setattr(client._state, "peer_id", peer_id)
    client._ensure_registered()
    assert calls[0][0] == "/register"
    register_payload = calls[0][1]
    assert register_payload["role"] == "hermes"
    assert register_payload["client_adapter"] == "claude_peers_bridge"
    assert register_payload["client_version"] == "0.8.12"

    calls.clear()
    client._state.peer_id = "peer-test"
    client._heartbeat()
    assert calls[0][0] == "/heartbeat"
    heartbeat_payload = calls[0][1]
    assert heartbeat_payload["id"] == "peer-test"
    assert heartbeat_payload["role"] == "hermes"
    assert heartbeat_payload["client_adapter"] == "claude_peers_bridge"
    assert heartbeat_payload["client_version"] == "0.8.12"


def test_hermes_docs_and_readmes_document_recommended_bot_mode():
    required = (
        "peers connect --hermes",
        "API_SERVER_ENABLED",
        "API_SERVER_KEY",
        "systemd --user",
        "Bot Chat",
        "127.0.0.1:8642",
        "--hermes-url",
        "--profiles",
    )
    for rel in ("docs/hermes-bot.md", "README.md", "README.ko.md"):
        text = read(ROOT / rel)
        for needle in required:
            if rel.startswith("README") and needle in {"systemd --user", "Bot Chat", "127.0.0.1:8642", "--hermes-url", "--profiles"}:
                continue
            assert needle in text, f"{rel} missing {needle}"
        assert "docs/hermes-bot.md" in text or rel == "docs/hermes-bot.md"
        assert "hermes_bridge.py" in text
        assert "hermes_init.py" in text
        assert "hermes_schemas.py" in text
        assert "hermes_plugin.yaml" in text
