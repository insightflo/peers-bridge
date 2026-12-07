from __future__ import annotations

import hashlib
import json
import re
import subprocess
import urllib.request
from pathlib import Path
from typing import Any

import pytest

import grokbot_bridge as gb


ROOT = Path(__file__).resolve().parents[1]


def test_parse_row_key_order() -> None:
    assert gb._parse_row_key_order("t211s702@702") == (211, 702)
    assert gb._parse_row_key_order("t211s702") == (211, 702)
    assert gb._parse_row_key_order("t2s10@999") == (2, 10)
    assert gb._parse_row_key_order("row-211-702") is None
    assert gb._parse_row_key_order("") is None
    assert gb._parse_row_key_order("t211s702extra") is None


def test_select_new_assistant_rows_virtualized_collapse() -> None:
    assistants = [
        {"idx": 544, "key": "t211s702@702", "text": "new reply"},
        {"idx": 551, "key": "t210s699@699", "text": "old reply"},
    ]
    selected = gb._select_new_assistant_rows(
        assistants,
        before_keys={"t210s699@699"},
        max_key_before=(210, 699),
        max_idx_before=550,
    )
    assert [row["key"] for row in selected] == ["t211s702@702"]


def test_select_new_assistant_rows_fallback_after_sent_user() -> None:
    row = {"idx": 546, "key": "non-standard-row", "text": "fallback reply"}
    selected = gb._select_new_assistant_rows(
        [row],
        before_keys=set(),
        max_key_before=(211, 702),
        max_idx_before=550,
        sent_user_idx=545,
    )
    assert selected == [row]

    without_user_anchor = gb._select_new_assistant_rows(
        [row],
        before_keys=set(),
        max_key_before=(211, 702),
        max_idx_before=550,
    )
    assert without_user_anchor == []


def test_select_new_assistant_rows_numeric_idx_fallback() -> None:
    row = {"idx": 551, "key": "plain-key", "text": "numeric fallback"}
    selected = gb._select_new_assistant_rows(
        [row],
        before_keys=set(),
        max_key_before=None,
        max_idx_before=550,
    )
    assert selected == [row]


def test_snapshot_table_js_extracts_gfm_and_filters_table_buttons() -> None:
    source = (ROOT / "grokbot_bridge.py").read_text(encoding="utf-8")
    style_match = re.search(r"host\.style\.cssText\s*=\s*'([^']+)'", source)
    assert style_match, "missing offscreen host cssText"
    assert "opacity:0" in style_match.group(1)
    assert "visibility:hidden" not in style_match.group(1)
    assert "visibility" not in style_match.group(1)

    ignore_match = re.search(r"^\s*(const IGNORE_BTN = .*?;)$", source, re.M)
    assert ignore_match, "missing IGNORE_BTN definition"
    start = source.index("const cleanTableCell =")
    end = source.index("const rows = [...document.querySelectorAll('div.sand-virtual-transcript__row", start)
    table_js = source[start:end]

    node_script = f"""
{ignore_match.group(1)}
{table_js}
function cell(text) {{ return {{ innerText: text, textContent: text }}; }}
function row(texts) {{
  const cells = texts.map(cell);
  return {{ querySelectorAll(selector) {{ return selector === 'th,td' ? cells : []; }} }};
}}
function makeTable(rows) {{
  return {{
    replacement: null,
    querySelectorAll(selector) {{ return selector === 'tr' ? rows : []; }},
    replaceWith(node) {{ this.replacement = node; }}
  }};
}}
const table = makeTable([
  row(['H|1', 'H2']),
  row(['A\\nB']),
  row(['C\\tD', 'E|F'])
]);
const root = {{ querySelectorAll(selector) {{ return selector === 'table' ? [table] : []; }} }};
global.document = {{
  createElement(tag) {{ return {{ tag, style: {{ cssText: '' }}, textContent: '' }}; }}
}};
convertTablesToGfm(root);
const result = {{
  copyTable: IGNORE_BTN.test('Copy table'),
  copyOptions: IGNORE_BTN.test('Copy options'),
  downloadCsv: IGNORE_BTN.test('Download CSV'),
  copyPlain: IGNORE_BTN.test('Copy'),
  terminalCommand: IGNORE_BTN.test('terminal ran 2 commands'),
  tag: table.replacement && table.replacement.tag,
  markdown: table.replacement && table.replacement.textContent
}};
console.log(JSON.stringify(result));
"""
    proc = subprocess.run(["node", "-e", node_script], check=True, capture_output=True, text=True)
    result = json.loads(proc.stdout.strip().splitlines()[-1])
    assert result["copyTable"] is True
    assert result["copyOptions"] is True
    assert result["downloadCsv"] is True
    assert result["copyPlain"] is True
    assert result["terminalCommand"] is True
    assert result["tag"] == "pre"
    assert result["markdown"] == "\n\n| H\\|1 | H2 |\n| --- | --- |\n| A B |  |\n| C D | E\\|F |\n\n"


class _FakeResponse:
    def __init__(self, body: bytes) -> None:
        self.body = body

    def read(self) -> bytes:
        return self.body

    def __enter__(self) -> "_FakeResponse":
        return self

    def __exit__(self, *_args: Any) -> None:
        return None


def test_self_update_from_hub_verifies_sha_and_python_syntax(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    script = b"print('updated grokbot bridge')\n"
    sha = hashlib.sha256(script).hexdigest()
    manifest = {
        "version": gb.BRIDGE_VERSION,
        "files": {gb.BRIDGE_ADAPTER: {"sha256": sha}},
    }
    requested: list[str] = []

    def fake_urlopen(req: urllib.request.Request, timeout: float | None = None) -> _FakeResponse:
        requested.append(req.full_url)
        if req.full_url.endswith("/api/bundle/manifest"):
            return _FakeResponse(json.dumps(manifest).encode("utf-8"))
        if req.full_url.endswith("/api/bundle/grokbot_bridge.py"):
            return _FakeResponse(script)
        raise AssertionError(f"unexpected URL: {req.full_url}")

    monkeypatch.setattr(urllib.request, "urlopen", fake_urlopen)
    target = tmp_path / "grokbot_bridge.py"
    target.write_text("# old bridge\n", encoding="utf-8")

    result = gb.self_update_from_hub(
        "http://hub.example",
        "token-1",
        sync_skill=False,
        target_path=target,
    )

    assert result["ok"] is True
    assert result["script_updated"] is True
    assert target.read_bytes() == script
    assert result["updated"][0]["sha256"] == sha
    assert requested == [
        "http://hub.example/api/bundle/manifest",
        "http://hub.example/api/bundle/grokbot_bridge.py",
    ]
    assert not list(tmp_path.glob("*.pyc"))


def test_self_update_from_hub_skips_git_checkout(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    script = b"print('new')\n"
    manifest = {
        "version": gb.BRIDGE_VERSION,
        "files": {gb.BRIDGE_ADAPTER: {"sha256": hashlib.sha256(script).hexdigest()}},
    }

    def fake_urlopen(req: urllib.request.Request, timeout: float | None = None) -> _FakeResponse:
        if req.full_url.endswith("/api/bundle/manifest"):
            return _FakeResponse(json.dumps(manifest).encode("utf-8"))
        raise AssertionError("bundle file must not be fetched for a git checkout")

    monkeypatch.setattr(urllib.request, "urlopen", fake_urlopen)
    (tmp_path / ".git").mkdir()
    target = tmp_path / "grokbot_bridge.py"
    target.write_text("# old bridge\n", encoding="utf-8")

    result = gb.self_update_from_hub(
        "http://hub.example",
        "Bearer token-1",
        sync_skill=False,
        target_path=target,
    )

    assert result["script_updated"] is False
    assert result["updated"] == []
    assert result["skipped"][0]["reason"] == "git_checkout"
    assert target.read_text(encoding="utf-8") == "# old bridge\n"


class _FakeHub:
    def __init__(self) -> None:
        self.broker_url = "http://hub.example"
        self.auth = "Bearer token-1"
        self.calls: list[tuple[str, dict[str, Any]]] = []

    def post_json(self, path: str, payload: dict[str, Any], timeout: float = 15.0) -> dict[str, Any]:
        self.calls.append((path, dict(payload)))
        if path == "/register":
            return {"ok": True, "id": "host-1"}
        return {"ok": True}


class _FakeCdp:
    def list_bots(self) -> list[dict[str, str]]:
        return []

    def close(self) -> None:
        return None


def _make_daemon(tmp_path: Path) -> tuple[gb.GrokBotBridgeDaemon, _FakeHub]:
    hub = _FakeHub()
    daemon = gb.GrokBotBridgeDaemon(hub, _FakeCdp(), state_dir=tmp_path)
    return daemon, hub


def test_register_sends_client_version_adapter_and_sha(tmp_path: Path) -> None:
    daemon, hub = _make_daemon(tmp_path)
    peer_id = daemon.register()
    assert peer_id == "host-1"
    register_payload = next(payload for path, payload in hub.calls if path == "/register")
    expected_version = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
    assert gb.BRIDGE_VERSION == expected_version
    assert register_payload["client_version"] == expected_version
    assert register_payload["client_adapter"] == "grokbot_bridge.py"
    assert re.fullmatch(r"[0-9a-f]{64}", register_payload["client_sha256"])


def test_heartbeat_update_success_reports_status_and_requests_restart(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    daemon, hub = _make_daemon(tmp_path)
    daemon.host_id = "host-1"
    calls: list[dict[str, Any]] = []

    def fake_update(broker_url: str, broker_auth: str, *, force: bool, sync_skill: bool, target_path: str | Path | None = None) -> dict[str, Any]:
        calls.append({"broker_url": broker_url, "broker_auth": broker_auth, "force": force, "sync_skill": sync_skill})
        return {
            "ok": True,
            "hub_version": gb.BRIDGE_VERSION,
            "script_updated": True,
            "updated": [{"file": gb.BRIDGE_ADAPTER}],
            "skipped": [],
        }

    monkeypatch.setattr(gb, "self_update_from_hub", fake_update)
    daemon._process_heartbeat_response({"ok": True, "update_requested": True})

    heartbeat_payloads = [payload for path, payload in hub.calls if path == "/heartbeat"]
    assert [payload.get("update_status") for payload in heartbeat_payloads] == ["updating", "updated"]
    assert all(payload.get("client_version") == gb.BRIDGE_VERSION for payload in heartbeat_payloads)
    detail = json.loads(heartbeat_payloads[-1]["update_detail"])
    assert detail["script_updated"] is True
    assert calls == [{"broker_url": "http://hub.example", "broker_auth": "Bearer token-1", "force": False, "sync_skill": True}]
    assert daemon._restart_for_update is True
    assert daemon._stop.is_set()


def test_heartbeat_update_git_checkout_reports_failed(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    daemon, hub = _make_daemon(tmp_path)
    daemon.host_id = "host-1"

    def fake_update(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
        return {
            "ok": True,
            "hub_version": gb.BRIDGE_VERSION,
            "script_updated": False,
            "updated": [],
            "skipped": [{"path": "/repo/grokbot_bridge.py", "reason": "git_checkout"}],
        }

    monkeypatch.setattr(gb, "self_update_from_hub", fake_update)
    daemon._process_heartbeat_response({"ok": True, "update_requested": True})

    heartbeat_payloads = [payload for path, payload in hub.calls if path == "/heartbeat"]
    assert [payload.get("update_status") for payload in heartbeat_payloads] == ["updating", "failed"]
    assert "git_checkout" in heartbeat_payloads[-1]["update_detail"]
    assert daemon._restart_for_update is False


def test_heartbeat_update_exception_reports_failed(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    daemon, hub = _make_daemon(tmp_path)
    daemon.host_id = "host-1"

    def fake_update(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
        raise RuntimeError("manifest unavailable")

    monkeypatch.setattr(gb, "self_update_from_hub", fake_update)
    daemon._process_heartbeat_response({"ok": True, "update_requested": True})

    heartbeat_payloads = [payload for path, payload in hub.calls if path == "/heartbeat"]
    assert [payload.get("update_status") for payload in heartbeat_payloads] == ["updating", "failed"]
    assert "manifest unavailable" in heartbeat_payloads[-1]["update_detail"]
    assert daemon._restart_for_update is False


def test_self_update_cli_flag(monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
    seen: dict[str, Any] = {}

    def fake_update(broker_url: str, broker_auth: str, *, force: bool, sync_skill: bool, target_path: str | Path | None = None) -> dict[str, Any]:
        seen.update({"force": force, "sync_skill": sync_skill})
        return {"ok": True, "script_updated": False, "updated": [], "skipped": []}

    monkeypatch.setattr(gb, "load_env_file", lambda _path: None)
    monkeypatch.setattr(gb, "self_update_from_hub", fake_update)
    rc = gb.main(["--self-update", "--force", "--no-skill"])
    assert rc == 0
    assert seen == {"force": True, "sync_skill": False}
    assert json.loads(capsys.readouterr().out)["ok"] is True
