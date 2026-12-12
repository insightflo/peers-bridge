"""HubBot AI-mode voice call gating and spoken-response prompt tests.

Covers the virtual HubBot target in ``POST /api/voice/call/token``: Stage-1
hubs must reject cleanly with HTTP 409, while AI-brain hubs get the same
turn/LiveKit token as any regular peer. Also verifies that ``voice_call: true``
injects the spoken-Korean, no-Markdown directive into the autonomous prompt
without affecting plain text turns.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tests import test_hubbot_broker as hub_broker  # noqa: E402

# Upgraded (natural voice-call) prompt: spoken-Korean answer first, and an explicit
# ban on structured chat affordances that a voice call cannot render.
SPOKEN_KO_DIRECTIVE = "지금은 음성 통화 중입니다. 핵심 답을 먼저 1~3문장의 자연스러운 한국어 구어체로 말하세요."
SPOKEN_KO_STYLE = "1~3문장의 자연스러운 한국어 구어체"
SPOKEN_KO_STRUCTURE_BAN = (
    "음성 통화 중에는 ```hubbot-card 코드블록, '[선택지]' 메뉴, 마크다운 표, 굵게(**), 제목(#), "
    "코드펜스(```)를 절대 쓰지 마세요. 장식용 이모지도 쓰지 마세요."
)
SPOKEN_KO_DELEGATION = "오래 걸리는 작업은 적합한 봇이나 미션에 바로 위임한 뒤 구두로 간결히 안내하세요."
# Non-voice turns keep the structured-card guidance instead.
CARD_GUIDANCE_MARKER = "```hubbot-card 코드블록에 title·subtitle·items·callout·actions JSON으로 담아 보내고"

# Force turn mode deterministically even if the developer shell exports LiveKit env.
VOICE_ENV_OVERRIDES = {
    "LIVEKIT_URL": "",
    "LIVEKIT_API_KEY": "",
    "LIVEKIT_API_SECRET": "",
}


def _openai_text(text: str) -> dict[str, Any]:
    return {"choices": [{"message": {"role": "assistant", "content": text}}]}


class HubBotVoiceCallTests(hub_broker.HubBotBrokerTestCase):
    env_overrides = VOICE_ENV_OVERRIDES

    def test_stage1_voice_call_token_rejects_with_not_autonomous(self) -> None:
        status, payload = self.request(
            "POST",
            "/api/voice/call/token",
            {"peer_id": "hubbot"},
        )
        self.assertEqual(status, 409, payload)
        self.assertFalse(payload.get("ok", False))
        self.assertEqual(payload.get("error"), "hubbot_not_autonomous")
        self.assertIn("AI 두뇌", payload.get("message", ""))

        # Aliases and room-style addresses hit the same clean gate (never 404/500).
        for address in ("허브봇", "hub_bot", "direct:hubbot"):
            with self.subTest(peer_id=address):
                status, payload = self.request(
                    "POST",
                    "/api/voice/call/token",
                    {"peer_id": address},
                )
                self.assertEqual(status, 409, payload)
                self.assertEqual(payload.get("error"), "hubbot_not_autonomous")

    def test_autonomous_voice_call_token_returns_direct_hubbot_room(self) -> None:
        status, configured = self.put_config(
            {
                "provider": "zai",
                "auth_type": "api_key",
                "api_key": "sk-test-hubbot-voice-call-123456",
            }
        )
        self.assertEqual(status, 200, configured)
        self.assertEqual(configured["config"]["mode"], "autonomous")

        status, payload = self.request(
            "POST",
            "/api/voice/call/token",
            {"peer_id": "hubbot"},
        )
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload.get("ok"))
        self.assertEqual(payload.get("peer_id"), "hubbot")
        self.assertEqual(payload.get("peer_label"), "허브봇")
        self.assertEqual(payload.get("chat_room_id"), "direct:hubbot")
        # LiveKit unconfigured in this test env -> graceful turn mode, never 404/500.
        self.assertEqual(payload.get("mode"), "turn")
        self.assertIn("call_mode", payload)
        self.assertIn("voice_id", payload)

    def test_voice_call_flag_injects_spoken_korean_prompt_only_when_true(self) -> None:
        human = self.create_peer("Owner", "human")
        mock = self.start_mock(
            "openai",
            responses=[
                _openai_text("네, 바로 확인하겠습니다."),
                _openai_text("봇 현황을 확인했습니다."),
            ],
        )
        status, configured = self.put_config(
            {
                "provider": "openai-compat",
                "base_url": f"{mock.base_url}/v1",
                "model": "mock-model",
                "api_key": "sk-local-voice-call-test-123456",
                "confirm_before_action": False,
            }
        )
        self.assertEqual(status, 200, configured)
        self.assertEqual(configured["config"]["mode"], "autonomous")

        status, sent = self.request(
            "POST",
            "/api/messages",
            {
                "from_id": human,
                "to_id": "hubbot",
                "room_id": "direct:hubbot",
                "text": "지금 음성으로 짧게 알려줘",
                "voice_call": True,
            },
        )
        self.assertEqual(status, 201, sent)
        self.wait_hub_reply(int(sent["id"]))

        status, sent_plain = self.request(
            "POST",
            "/api/messages",
            {
                "from_id": human,
                "to_id": "hubbot",
                "room_id": "direct:hubbot",
                "text": "봇 현황 보여줘",
            },
        )
        self.assertEqual(status, 201, sent_plain)
        self.wait_hub_reply(int(sent_plain["id"]))

        self.assertEqual(len(mock.requests), 2)
        voice_system = mock.requests[0]["body"]["messages"][0]["content"]
        plain_system = mock.requests[1]["body"]["messages"][0]["content"]
        self.assertEqual(mock.requests[0]["body"]["messages"][0]["role"], "system")
        self.assertEqual(mock.requests[1]["body"]["messages"][0]["role"], "system")
        # Voice-call turns carry the upgraded spoken prompt: natural spoken Korean,
        # no ``hubbot-card`` / ``[선택지]`` / Markdown / emoji during a call.
        self.assertIn(SPOKEN_KO_DIRECTIVE, voice_system)
        self.assertIn(SPOKEN_KO_STYLE, voice_system)
        self.assertIn(SPOKEN_KO_STRUCTURE_BAN, voice_system)
        self.assertIn("이모지", voice_system)
        self.assertIn(SPOKEN_KO_DELEGATION, voice_system)
        self.assertNotIn(CARD_GUIDANCE_MARKER, voice_system)

        # Plain turns get the opposite: no spoken-call directive, structured cards kept.
        self.assertNotIn(SPOKEN_KO_DIRECTIVE, plain_system)
        self.assertNotIn(SPOKEN_KO_STRUCTURE_BAN, plain_system)
        self.assertNotIn(SPOKEN_KO_DELEGATION, plain_system)
        self.assertIn(CARD_GUIDANCE_MARKER, plain_system)
        self.assertIn("허브봇", plain_system)

        # The voice marker is internal only: it never adds a key to the snapshot contract.
        hubbot_snapshot = self.snapshot()["hubbot"]
        self.assertNotIn("voice_call", hubbot_snapshot)
        self.assertNotIn("hubBotVoiceCallUntil", hubbot_snapshot)


if __name__ == "__main__":
    unittest.main()
