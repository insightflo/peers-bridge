# LiveKit Real-Time Voice Worker (STT Dictation + Full-Duplex Bot Voice Calls)

Real-time Korean/multilingual voice worker for **peers-bridge** (Web Dashboard + Native Android Mobile App) powered by **LiveKit WebRTC** (`deepgram/nova-3` via LiveKit Inference) and **per-bot ElevenLabs / Cloud TTS**.

## Two Modes (Single Worker)

1. **Confirm-Before-Send Dictation (`mode="stt"`, `POST /api/voice/token`)**
   - Streams microphone audio through LiveKit Inference (`deepgram/nova-3`) and sends interim/final captions back over `topic="stt.transcript"` straight into the chat composer.
2. **Full-Duplex Bot Voice Calls (`mode="call"`, `POST /api/voice/call/token`)**
   - Tap **📞 Call** inside any 1:1 bot chat room (`direct:<peer_id>`) on Web or Mobile.
   - Speaks to **any** connected bot (OpenBot, Herdr CLI, Claude Code, Grok, Muse, Pickle, Hermes) — your spoken turns are posted directly into that bot's 1:1 chat so full conversation history & bot memory are preserved.
   - Replies are synthesized via the hub's `POST /api/voice/tts` (`format="pcm"`, 24 kHz s16le mono — zero `ffmpeg` required) using **each bot's own ElevenLabs/Cloud voice**, streamed over a `bot-voice` WebRTC audio track with instant (~20 ms) **barge-in** interruption.

## Quick Setup

1. Configure LiveKit + TTS (e.g. ElevenLabs) in the hub's **Voice Settings** UI (or environment file):
   ```env
   LIVEKIT_URL=wss://your-project.livekit.cloud
   LIVEKIT_API_KEY=APIxxxxxxxxxxxx
   LIVEKIT_API_SECRET=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
   LIVEKIT_STT_AGENT_NAME=peers-stt
   LIVEKIT_STT_MODEL=deepgram/nova-3
   LIVEKIT_STT_LANGUAGE=ko
   CLAUDE_PEERS_BROKER_URL=http://127.0.0.1:7899
   CLAUDE_PEERS_BROKER_AUTH=<hub-token>
   ```
   (Set ElevenLabs API Key in **Voice Settings → TTS** or `PEERS_TTS_PROVIDER=elevenlabs` + `ELEVENLABS_API_KEY=...`.)

2. Install & run the worker:
   ```bash
   python3 -m venv .venv
   .venv/bin/pip install -r requirements.txt
   .venv/bin/python worker.py start
   ```
   Or install as a systemd service using `peers-stt-worker.service`.

3. Open any 1:1 bot chat in the Web Dashboard or Android app and tap **📞 Call** (assign distinct voices per bot under **Edit Peer → Voice**).
