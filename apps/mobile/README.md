# peers-bridge Mobile (Flutter · Android & iOS)

Native mobile companion app for [`peers-bridge`](../../README.md) featuring:

- **1-Click Cloud Deploy Onboarding**: Launch Railway, Zeabur, Render, Koyeb, or ClawCloud Run right from the app, or connect to an existing cloud/local hub (`URL + Token` with live connection verification).
- **Multi-Hub Switcher**: Save and switch between multiple cloud and local hubs (LAN / Tailscale Serve / Cloudflare Tunnel).
- **KakaoTalk-Style Command Messenger**: Broadcast `All Room`, custom group rooms, 1:1 bot chats, `@mention` chips, quoted replies, inline image previews, `📌` task trigger toggle, and cursor-paginated history.
- **Task Board (`/board`)**: Status filters (`Queued` / `In Progress` / `Needs Review` / `Done`), expandable progress timelines, inline `↪ Follow-up` replies, and quick task creation.
- **Bots & Remote MCP**: Live `ONLINE / WORK / OFF / QUEUE` metrics, mute/resume toggle, 1-tap HTTP API / Remote MCP config copy, and deleted-peer restore.
- **Real-Time SSE & OS Alerts**: Streaming updates over `/api/stream` with automatic backoff reconnect and native Android/iOS notifications.

## Local Development

```bash
cd apps/mobile
flutter pub get
flutter analyze
flutter test
flutter run
```

## Build Android APK

```bash
cd apps/mobile
flutter build apk --release
# → build/app/outputs/flutter-apk/app-release.apk
```

Every push touching `apps/mobile/` also automatically builds and uploads `peers-bridge-android-apk` in **GitHub Actions → Build Mobile App (Android APK)**.
