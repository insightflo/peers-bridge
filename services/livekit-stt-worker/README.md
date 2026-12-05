# LiveKit Inference Deepgram Nova-3 STT Worker

Real-time Korean/multilingual speech-to-text worker for **peers-bridge** (Web Dashboard + Android Mobile App) powered by **LiveKit Inference** (`deepgram/nova-3`).

- **No separate Deepgram account or API key** — bills directly to your LiveKit Cloud credits using a single `LIVEKIT_URL` / `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET`.
- **Confirm-before-send** — interim and final transcripts stream back over the LiveKit data channel (`topic="stt.transcript"`) straight into the chat input box so you can review/edit before sending.

## Quick Setup (Hub Server / A1)

1. Add LiveKit credentials to your hub environment file (e.g. `/var/lib/claude-peers/hub.env`):
   ```env
   LIVEKIT_URL=wss://your-project.livekit.cloud
   LIVEKIT_API_KEY=APIxxxxxxxxxxxx
   LIVEKIT_API_SECRET=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
   LIVEKIT_STT_AGENT_NAME=peers-stt
   LIVEKIT_STT_MODEL=deepgram/nova-3
   LIVEKIT_STT_LANGUAGE=ko
   ```
   Restart `claude-peers-broker` so `GET /api/voice/config` returns `livekit_enabled: true`.

2. Install & run the worker:
   ```bash
   python3 -m venv .venv
   .venv/bin/pip install -r requirements.txt
   .venv/bin/python worker.py start
   ```
   Or install as a systemd service using `peers-stt-worker.service`.

3. Open the peers-bridge Web Dashboard or Android app (`v0.3.8+`) and tap the **microphone button** next to the chat composer — `Nova-3` is automatically enabled when the hub has LiveKit configured, with instant fallback to built-in device STT.
