"""Tests for server-persisted hidden completed task room preferences.

Covers both the `/api/rooms/*` surface and the non-`/api` direct aliases, with
real bearer-token auth parity (the broker always runs with HUB_TOKEN set).
"""

from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-hide-completed-task-rooms-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class HideCompletedTaskRoomsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp.name) / "peers.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
            }
        )
        self.proc = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(f"{self.base}/health", timeout=0.5) as resp:
                    if resp.status == 200:
                        return
            except Exception:
                time.sleep(0.1)
        raise RuntimeError("Broker failed to start in time")

    def tearDown(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.tmp.cleanup()

    def _req(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        *,
        authenticated: bool = True,
        raw_body: bytes | None = None,
        content_type: str | None = "application/json",
    ) -> tuple[int, dict]:
        headers: dict[str, str] = {}
        if authenticated:
            headers["Authorization"] = f"Bearer {TOKEN}"
        data = raw_body
        if body is not None:
            data = json.dumps(body).encode("utf-8")
        if data is not None and content_type:
            headers["Content-Type"] = content_type
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            raw = err.read().decode("utf-8", errors="replace")
            try:
                parsed = json.loads(raw)
            except Exception:
                parsed = {"raw": raw}
            return err.code, parsed

    def _create_task(self, title: str, status: str) -> int:
        code, data = self._req("POST", "/api/tasks", {"title": title, "status": status})
        self.assertEqual(code, 201, data)
        return int(data["task"]["id"])

    def test_unauthenticated_requests_return_json_401(self) -> None:
        cases = (
            ("GET", "/api/rooms/hidden", None),
            ("GET", "/rooms/hidden", None),
            ("POST", "/api/rooms/hide-completed", None),
            ("POST", "/rooms/hide-completed", None),
        )
        for method, path, body in cases:
            code, data = self._req(method, path, body, authenticated=False)
            self.assertEqual(code, 401, f"{method} {path} -> {code} {data}")
            self.assertEqual(data.get("error"), "unauthorized", f"{method} {path} -> {data}")

    def test_default_preferences_are_empty(self) -> None:
        code, data = self._req("GET", "/api/rooms/hidden")
        self.assertEqual(code, 200)
        self.assertEqual(
            data,
            {"ok": True, "hidden_room_ids": [], "auto_hide_completed": False},
        )

    def test_put_filters_invalid_ids_and_supports_partial_updates(self) -> None:
        code, data = self._req(
            "PUT",
            "/api/rooms/hidden",
            {
                "hidden_room_ids": [
                    "task:12",
                    "  task:34  ",
                    "task:12",
                    "direct:hubbot",
                    "grp:1",
                    "",
                    "task:abc",
                ],
                "auto_hide_completed": True,
            },
        )
        self.assertEqual(code, 200, data)
        self.assertEqual(data["ok"], True)
        self.assertEqual(data["hidden_room_ids"], ["task:12", "task:34"])
        self.assertEqual(data["auto_hide_completed"], True)

        # Partial update: omitted auto_hide_completed keeps the persisted value.
        code, data = self._req("PUT", "/api/rooms/hidden", {"hidden_room_ids": ["task:99"]})
        self.assertEqual(code, 200, data)
        self.assertEqual(data["hidden_room_ids"], ["task:99"])
        self.assertEqual(data["auto_hide_completed"], True)

        # Partial update: omitted hidden_room_ids keeps the persisted IDs.
        code, data = self._req("PUT", "/api/rooms/hidden", {"auto_hide_completed": False})
        self.assertEqual(code, 200, data)
        self.assertEqual(data["hidden_room_ids"], ["task:99"])
        self.assertEqual(data["auto_hide_completed"], False)

        code, data = self._req("GET", "/api/rooms/hidden")
        self.assertEqual(code, 200)
        self.assertEqual(
            data,
            {"ok": True, "hidden_room_ids": ["task:99"], "auto_hide_completed": False},
        )

    def test_hide_completed_adds_only_done_tasks_and_is_idempotent(self) -> None:
        done_a = self._create_task("완료된 작업 A", "done")
        done_b = self._create_task("완료된 작업 B", "done")
        queued = self._create_task("대기 중 작업", "queued")
        in_progress = self._create_task("진행 중 작업", "in_progress")
        review = self._create_task("검토 중 작업", "review")

        code, data = self._req("POST", "/api/rooms/hide-completed", body=None, raw_body=None)
        self.assertEqual(code, 200, data)
        self.assertEqual(data["ok"], True)
        self.assertEqual(data["added_count"], 2)
        self.assertEqual(data["hidden_room_ids"], [f"task:{done_a}", f"task:{done_b}"])
        self.assertEqual(data["auto_hide_completed"], False)
        for ignored in (queued, in_progress, review):
            self.assertNotIn(f"task:{ignored}", data["hidden_room_ids"])

        code, data = self._req("POST", "/api/rooms/hide-completed")
        self.assertEqual(code, 200, data)
        self.assertEqual(data["added_count"], 0)
        self.assertEqual(data["hidden_room_ids"], [f"task:{done_a}", f"task:{done_b}"])

    def test_non_api_aliases_match_api_surface_with_empty_post_body(self) -> None:
        code, alias_default = self._req("GET", "/rooms/hidden")
        self.assertEqual(code, 200, alias_default)
        self.assertEqual(
            alias_default,
            {"ok": True, "hidden_room_ids": [], "auto_hide_completed": False},
        )

        code, put_alias = self._req(
            "PUT",
            "/rooms/hidden",
            {"hidden_room_ids": ["task:7"], "auto_hide_completed": True},
        )
        self.assertEqual(code, 200, put_alias)
        code, api_get = self._req("GET", "/api/rooms/hidden")
        self.assertEqual(code, 200, api_get)
        self.assertEqual(api_get["hidden_room_ids"], ["task:7"])
        self.assertEqual(api_get["auto_hide_completed"], True)

        done = self._create_task("별칭 완료 작업", "done")
        # Empty POST body with no Content-Type header must succeed.
        code, alias_post = self._req(
            "POST",
            "/rooms/hide-completed",
            body=None,
            raw_body=None,
            content_type=None,
        )
        self.assertEqual(code, 200, alias_post)
        self.assertEqual(alias_post["added_count"], 1)
        self.assertEqual(alias_post["hidden_room_ids"], ["task:7", f"task:{done}"])
        self.assertEqual(alias_post["auto_hide_completed"], True)

        code, api_post = self._req(
            "POST",
            "/api/rooms/hide-completed",
            body=None,
            raw_body=None,
            content_type=None,
        )
        self.assertEqual(code, 200, api_post)
        self.assertEqual(api_post["added_count"], 0)


if __name__ == "__main__":
    unittest.main()
