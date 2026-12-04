"""Unit and live-broker integration tests for service_bridge.py and service_adapters/."""

from __future__ import annotations

import http.server
import json
import os
import shutil
import socketserver
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"

import sys

if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from service_adapters.api_chat import ApiChatAdapter
from service_adapters.base import IncomingTurn, NeedsLoginError
from service_adapters.web_session import WebSessionAdapter, load_web_preset
from service_adapters.webhook import WebhookAdapter
from service_bridge import HubClient, ServiceBridgeDaemon


def _free_port() -> int:
    import socket

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class _FakeLocator:
    def __init__(self, texts: list[str] | None = None, visible: bool = True, on_fill=None, on_click=None, on_press=None) -> None:
        self._texts = list(texts or [])
        self._visible = visible
        self._on_fill = on_fill
        self._on_click = on_click
        self._on_press = on_press

    @property
    def first(self) -> "_FakeLocator":
        return self

    def count(self) -> int:
        return len(self._texts) if self._texts else (1 if self._visible else 0)

    def is_visible(self) -> bool:
        return self._visible and self.count() > 0

    def nth(self, idx: int) -> "_FakeLocator":
        return _FakeLocator([self._texts[idx]], visible=True)

    def inner_text(self) -> str:
        return self._texts[0] if self._texts else ""

    def click(self) -> None:
        if self._on_click:
            self._on_click()

    def fill(self, value: str) -> None:
        if self._on_fill:
            self._on_fill(value)

    def press(self, key: str) -> None:
        if self._on_press:
            self._on_press(key)

    def set_input_files(self, files: list[str]) -> None:
        pass


class _FakePage:
    def __init__(self, url: str = "https://www.meta.ai/", body_text: str = "Chat ready") -> None:
        self.url = url
        self.body_text = body_text
        self.responses: list[str] = ["Welcome to Muse!"]
        self.composer_visible = True
        self.login_visible = False
        self.busy = False
        self.filled: list[str] = []
        self.submitted = False
        self._closed = False
        self._stream_step = 0
        self.stream_sequence: list[str] = []

    def is_closed(self) -> bool:
        return self._closed

    def goto(self, url: str, **_kwargs: Any) -> None:
        self.url = url

    def evaluate(self, _script: str) -> str:
        return self.body_text

    def locator(self, selector: str) -> _FakeLocator:
        if "textarea" in selector or "contenteditable" in selector:
            return _FakeLocator(
                visible=self.composer_visible,
                on_fill=lambda v: self.filled.append(v),
                on_press=lambda _k: self._trigger_submit(),
            )
        if "Send" in selector or "submit" in selector:
            return _FakeLocator(visible=False)
        if "Stop" in selector or "aria-busy" in selector:
            return _FakeLocator(visible=self.busy)
        if "Log in" in selector or "password" in selector or "로그인" in selector:
            return _FakeLocator(visible=self.login_visible)
        if "assistant" in selector or "article" in selector:
            if self.submitted and self.stream_sequence:
                idx = min(self._stream_step, len(self.stream_sequence) - 1)
                self._stream_step += 1
                self.busy = self._stream_step < len(self.stream_sequence)
                return _FakeLocator(self.responses + [self.stream_sequence[idx]], visible=True)
            return _FakeLocator(self.responses, visible=True)
        return _FakeLocator(visible=False)

    def _trigger_submit(self) -> None:
        self.submitted = True


class TestWebSessionAndPresets(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="peers-web-test-"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_muse_and_generic_presets_load(self) -> None:
        muse = load_web_preset("muse")
        self.assertEqual(muse["preset"], "muse")
        self.assertTrue(muse["url"].startswith("https://"))
        self.assertIn("kauth.kakao.com", muse["login_url_patterns"])
        generic = load_web_preset("generic-web")
        self.assertEqual(generic["preset"], "generic-web")

    def test_missing_profile_requests_login(self) -> None:
        adapter = WebSessionAdapter("Muse", self.tmp / "muse", {"preset": "muse"})
        ok, detail = adapter.check_auth()
        self.assertFalse(ok)
        self.assertIn("--login", detail)

    def test_login_redirect_and_captcha_raise_needs_login(self) -> None:
        adapter = WebSessionAdapter("Muse", self.tmp / "muse", {"preset": "muse", "stable_ms": 50})
        fake_kakao = _FakePage(url="https://kauth.kakao.com/oauth/authorize?client_id=123")
        self.assertIn("kauth.kakao.com", adapter._detect_auth_or_gate_block(fake_kakao) or "")

        fake_captcha = _FakePage(url="https://www.meta.ai/", body_text="Please verify you are human to continue")
        block = adapter._detect_auth_or_gate_block(fake_captcha)
        self.assertIsNotNone(block)
        self.assertIn("verification", (block or "").lower())

    def test_web_session_streams_and_stabilizes_reply(self) -> None:
        adapter = WebSessionAdapter("Muse", self.tmp / "muse", {"preset": "muse", "stable_ms": 150})
        fake = _FakePage(url="https://www.meta.ai/")
        fake.stream_sequence = ["초안 작성 중", "최종 Muse 분석 결과입니다."]
        adapter._page = fake

        progress_updates: list[str] = []
        reply = adapter.handle_turn(
            IncomingTurn(message_id=1, from_id="ceo", from_alias="CEO", text="오늘 시장 요약해줘"),
            on_progress=progress_updates.append,
        )
        self.assertEqual(reply.text, "최종 Muse 분석 결과입니다.")
        self.assertEqual(fake.filled, ["오늘 시장 요약해줘"])
        self.assertTrue(progress_updates)
        meta = json.loads((self.tmp / "muse" / "session.json").read_text(encoding="utf-8"))
        self.assertEqual(meta["status"], "ok")


class TestServiceBridgeLiveBroker(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="peers-svc-live-"))
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.token = "svc-test-token"

        env = os.environ.copy()
        env["CLAUDE_PEERS_HUB_TOKEN"] = self.token
        env["CLAUDE_PEERS_PORT"] = str(self.port)
        env["CLAUDE_PEERS_DB"] = str(self.tmp / "peers.db")
        env["CLAUDE_PEERS_ATTACHMENT_DIR"] = str(self.tmp / "attachments")
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=str(REPO_ROOT),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        for _ in range(40):
            try:
                req = urllib.request.Request(f"{self.base}/health", headers={"Authorization": f"Bearer {self.token}"})
                with urllib.request.urlopen(req, timeout=2) as resp:
                    if json.loads(resp.read().decode()).get("status") == "ok":
                        break
            except Exception:
                time.sleep(0.15)
        else:
            raise RuntimeError("Broker failed to start")

        self.hub = HubClient(self.base, self.token)

    def tearDown(self) -> None:
        self.broker.terminate()
        try:
            self.broker.wait(timeout=3)
        except Exception:
            self.broker.kill()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _start_mock_server(self, handler_cls: type[http.server.BaseHTTPRequestHandler]):
        httpd = socketserver.TCPServer(("127.0.0.1", 0), handler_cls)
        port = httpd.server_address[1]
        th = threading.Thread(target=httpd.serve_forever, daemon=True)
        th.start()
        return httpd, f"http://127.0.0.1:{port}"

    def test_api_adapter_roundtrip_memory_and_401_waiting(self) -> None:
        seen_payloads: list[dict[str, Any]] = []
        fail_auth = {"flag": False}

        class MockGrokHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                seen_payloads.append(body)
                if fail_auth["flag"]:
                    self.send_response(401)
                    self.end_headers()
                    self.wfile.write(b'{"error":"invalid_api_key"}')
                    return
                last_msg = body["messages"][-1]["content"]
                reply = f"Grok ACK ({len(body['messages'])} msgs): {last_msg[:60]}"
                out = json.dumps({"choices": [{"message": {"role": "assistant", "content": reply}}]}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        httpd, mock_url = self._start_mock_server(MockGrokHandler)
        try:
            # Register human operator
            op = self.hub.post_json("/api/peers", {"alias": "CEO", "role": "human"})
            op_id = op.get("id") or op["peer"]["id"]

            state_dir = self.tmp / "grok-state"
            adapter = ApiChatAdapter(
                "GrokBot",
                state_dir,
                {"provider": "grok", "base_url": mock_url, "model": "grok-4", "api_key": "test-key"},
            )
            daemon = ServiceBridgeDaemon(
                hub=self.hub,
                adapter=adapter,
                alias="GrokBot",
                state_dir=state_dir,
                attachment_dir=str(self.tmp / "dl"),
            )
            bot_id = daemon.register()

            # Upload a text attachment and send a group message
            note = self.tmp / "notes.txt"
            note.write_text("Disk free: 75GB", encoding="utf-8")
            att_id = self.hub.upload_attachment(note, op_id)
            sent = self.hub.post_json("/api/messages", {
                "from_id": op_id,
                "to_id": bot_id,
                "room_id": "grp:release",
                "text": "첨부 확인해줘",
                "attachments": [att_id],
            })
            sent_id = sent.get("id") or (sent.get("messages") or [{}])[0].get("id")

            # Daemon polls and replies
            self.assertEqual(daemon.poll_once(), 1)
            self.assertIn("Disk free: 75GB", seen_payloads[0]["messages"][-1]["content"])

            # Verify reply landed in same room with reply_to_id
            req = urllib.request.Request(f"{self.base}/api/messages", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req, timeout=5) as resp:
                msgs = json.loads(resp.read().decode())["messages"]
            bot_replies = [m for m in msgs if m["from_id"] == bot_id]
            self.assertEqual(len(bot_replies), 1)
            self.assertEqual(bot_replies[0]["room_id"], "grp:release")
            self.assertEqual(bot_replies[0]["reply_to_id"], sent_id)
            self.assertIn("Grok ACK", bot_replies[0]["text"])

            # Simulate restart/update: new adapter instance loads persisted room memory!
            adapter2 = ApiChatAdapter(
                "GrokBot",
                state_dir,
                {"provider": "grok", "base_url": mock_url, "model": "grok-4", "api_key": "test-key"},
            )
            self.assertEqual(len(adapter2.memory.get("grp:release")), 2)

            # Simulate 401 auth expiry -> peer switches to `waiting` + notifies chat
            fail_auth["flag"] = True
            self.hub.post_json("/api/messages", {
                "from_id": op_id,
                "to_id": bot_id,
                "room_id": "grp:release",
                "text": "두번째 질문",
            })
            daemon.poll_once()
            req_peers = urllib.request.Request(f"{self.base}/api/peers", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req_peers, timeout=5) as resp:
                peers_list = json.loads(resp.read().decode())["peers"]
            grok_peer = next(p for p in peers_list if p["id"] == bot_id)
            self.assertEqual(grok_peer["activity"], "waiting")
            self.assertIn("재로그인 필요", grok_peer["activity_detail"])
            daemon.stop()
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_webhook_adapter_reply_with_file_upload(self) -> None:
        out_file = self.tmp / "summary.txt"
        out_file.write_text("Webhook generated report", encoding="utf-8")

        class MockWebhookHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                out = json.dumps({
                    "reply": f"Pickle received: {body['text']}",
                    "files": [str(out_file)],
                }).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        httpd, mock_url = self._start_mock_server(MockWebhookHandler)
        try:
            op = self.hub.post_json("/api/peers", {"alias": "CEO", "role": "human"})
            op_id = op.get("id") or op["peer"]["id"]
            adapter = WebhookAdapter("PickleBot", self.tmp / "pickle-state", {"url": mock_url})
            daemon = ServiceBridgeDaemon(hub=self.hub, adapter=adapter, alias="PickleBot", state_dir=self.tmp / "pickle-state")
            bot_id = daemon.register()
            self.hub.post_json("/api/messages", {"from_id": op_id, "to_id": bot_id, "text": "리포트 줘"})
            self.assertEqual(daemon.poll_once(), 1)

            req = urllib.request.Request(f"{self.base}/api/messages", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req, timeout=5) as resp:
                msgs = json.loads(resp.read().decode())["messages"]
            reply = next(m for m in msgs if m["from_id"] == bot_id)
            self.assertIn("Pickle received: 리포트 줘", reply["text"])
            self.assertEqual(len(reply["attachments"]), 1)
            self.assertEqual(reply["attachments"][0]["name"], "summary.txt")
            daemon.stop()
        finally:
            httpd.shutdown()
            httpd.server_close()


if __name__ == "__main__":
    unittest.main()
