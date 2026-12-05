# peers-bridge Mobile (Flutter · Android & iOS)

Native mobile companion app for [`peers-bridge`](../../README.md) featuring:

- **1-Click Cloud Deploy Onboarding**: Launch Railway, Zeabur, Render, Koyeb, or ClawCloud Run right from the app, or connect to an existing cloud/local hub (`URL + Token` with live connection verification).
- **Multi-Hub Switcher**: Save and switch between multiple cloud and local hubs (LAN / Tailscale Serve / Cloudflare Tunnel).
- **KakaoTalk-Style Command Messenger**: Broadcast `All Room`, custom group rooms, 1:1 bot chats, `@mention` chips, quoted replies, **photo & file attachments** (up to 5 files with preview chips & inline image viewer), `📌` task trigger toggle, and cursor-paginated history.
- **Task Board (`/board`)**: Status filters (`Queued` / `In Progress` / `Needs Review` / `Done`), expandable progress timelines, inline `↪ Follow-up` replies, and quick task creation.
- **Bots & Remote MCP**: Live `ONLINE / WORK / OFF / QUEUE` metrics, mute/resume toggle, 1-tap HTTP API / Remote MCP config copy, and deleted-peer restore.
- **Real-Time SSE & Background Alerts**: Streaming updates over `/api/stream` with automatic backoff reconnect, native OS notifications, and an opt-in **Android foreground service (`HubAlertService`)** for persistent background alerts with zero Firebase dependency.
- **App & Server Mutual Update Sync**: Automatically checks `GET /api/version` to surface update banners when either the app or hub server falls behind, offering 1-tap APK download and server update trigger (or copyable redeploy command).

## Download Android APK

Download the latest signed release directly from GitHub Releases (always synced with the matching `ghcr.io/insightflo/peers-bridge` server version):

- [**Download `peers-bridge-android.apk` (Latest Release)**](https://github.com/insightflo/peers-bridge/releases/latest/download/peers-bridge-android.apk) · [All Releases](https://github.com/insightflo/peers-bridge/releases)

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
