# Google Play Console Release Playbook — `peers-bridge`

Actionable, copy-paste-ready launch guide for publishing **`peers-bridge`** (`si.insightflo.peers_bridge_mobile`) to the Google Play Store.

---

## 1. Release Build & AAB Upload (`DISTRIBUTION=play`)

Google Play requires an **Android App Bundle (`.aab`)** built with the `play` distribution flag.

### What `--dart-define=DISTRIBUTION=play` Changes
- **Decouples mobile app updates from GitHub Releases & disables APK sideloading**: Play builds never compare the mobile app against GitHub Releases (preventing premature update prompts while Play review is pending) and instead use Google Play's official **In-App Updates API** (`com.google.android.play:app-update`, with fallback to Google Play Store listing). GitHub Releases are only queried for self-hosted **server** updates.
- **Defaults the Background Alert Listener (Foreground Service) to opt-in (`false`)** so `HubAlertService` never starts automatically on launch without explicit user consent.

### Build Command

1. Bump `version: <semver>+<versionCode>` in `apps/mobile/pubspec.yaml` (`versionCode` **must** strictly increase for every Play Console upload).
2. Export your release/upload keystore variables and build the Play AAB:

```bash
export ANDROID_KEYSTORE_PATH="$HOME/.keys/peers-bridge-play-upload.jks"
export ANDROID_KEYSTORE_PASSWORD="YOUR_KEYSTORE_PASSWORD"
export ANDROID_KEY_ALIAS="upload"
export ANDROID_KEY_PASSWORD="YOUR_KEY_PASSWORD"

cd apps/mobile
flutter clean
flutter pub get
flutter build appbundle --release --dart-define=DISTRIBUTION=play
cp build/app/outputs/bundle/release/app-release.aab \
   build/app/outputs/bundle/release/peers-bridge-android-play.aab
```

3. Upload **`peers-bridge-android-play.aab`** to Google Play Console (*Release → Testing → Internal testing* or *Closed testing*).

> **Sanity check before uploading:**
> - Confirm `allowBackup="false"` is active in the merged manifest.
> - Confirm `REQUEST_INSTALL_PACKAGES` is **not** in the merged manifest.
> - Confirm the bundle is signed with your upload/release keystore (never the debug key).

---

## 2. Play App Signing & Key Coexistence (Play Store vs GitHub APK)

Google Play requires **Play App Signing** for all new apps:
- **App Signing Key:** Managed and protected by Google; used to sign the APKs delivered to users via Google Play.
- **Upload Key:** Held by you (and CI) to sign `.aab` uploads sent to Play Console.

### Generating a Dedicated Play Upload Keystore

```bash
mkdir -p "$HOME/.keys"
keytool -genkey -v \
  -keystore "$HOME/.keys/peers-bridge-play-upload.jks" \
  -keyalg RSA -keysize 2048 -validity 10000 \
  -alias upload
```

Store the `.jks` file and passwords in an encrypted password manager / vault and register them as GitHub Actions secrets if automating builds.

### Coexistence Note with GitHub Releases Sideload APKs

| Distribution Track | Signing Certificate | Cross-Upgrade Compatibility |
| :--- | :--- | :--- |
| **Google Play Store (`.aab`)** | Google-managed **App Signing Key** | Updates cleanly via Play Store |
| **GitHub Releases Sideload (`.apk`)** | Your local GitHub Release signing key | Updates cleanly via GitHub Releases |

- **Important:** Unless you export and upload your existing GitHub Release signing key as the Play **App Signing Key** during initial Play App Signing enrollment, the Play Store build and the GitHub sideload APK will have **different signing certificates**.
- Users migrating from a GitHub sideload APK to the Play Store version (or vice versa) must **uninstall the existing build first** (Android blocks in-place upgrades across mismatched certificates). Note that uninstalling clears local hub credentials, so users should note their hub URL/token before switching tracks.

---

## 3. Account Type & Closed Testing Requirements (Personal vs Organization)

| Requirement | Personal Developer Account *(created after Nov 13, 2023)* | Organization Developer Account *(D-U-N-S verified)* |
| :--- | :--- | :--- |
| **Mandatory Closed Testing Gate** | **Required:** At least **12 opted-in testers** continuously opted in for **14 consecutive days** before you can apply for Production access. | **Not required:** Can promote directly to Production after internal/closed smoke verification. |
| **Production Access Application** | Must submit Play Console's production readiness questionnaire (testing feedback summary, updates made during closed test, target audience). | Standard app review directly on Production track. |

### Practical Checklist for Personal Account (12 Testers × 14 Days)
1. Recruit **16–20 testers** (buffer in case 2–3 opt out or uninstall mid-window).
2. Add tester emails (or a Google Group) under *Closed testing → Testers* and share the **Web opt-in link**.
3. Ensure at least 12 testers **opt in and install** the app, then leave it installed and use it periodically (e.g., try Demo mode, send test messages, toggle dark/light theme) across the full 14 days.
4. Ship at least 1 polish build during the 14-day window if feedback surfaces, and record concise feedback notes for the Production access questionnaire.

---

## 4. Privacy Policy URL Setup

Configure the Privacy Policy URL in Play Console under **App content → Privacy policy**:

- **Recommended Primary URL (GitHub Pages):**
  ```text
  https://insightflo.github.io/peers-bridge/privacy.html
  ```
  - Enable GitHub Pages in repository **Settings → Pages → Source: Deploy from a branch → `main` / `/docs`**.
  - Verify `https://insightflo.github.io/peers-bridge/privacy.html` returns HTTP `200` in an incognito browser.
- **Self-Hosted Hub Built-In Fallback URL:**
  Every `peers-bridge` hub automatically serves the same bilingual Privacy Policy **without authentication** at:
  ```text
  https://<your-hub-domain>/privacy
  ```

---

## 5. App Access — Reviewer Test Instructions (심사관 테스트 안내)

In Play Console, navigate to **App content → App access**.

Because `peers-bridge` includes a built-in **1-tap Interactive Demo Mode** right on the initial screen, reviewers can explore every screen and feature **with zero server setup, zero login, and zero credentials**.

- **Option A (Recommended):** Select **"All functionality in my app is available without any access restrictions"** *only if* every screen is reachable via Demo mode without login; **OR**
- **Option B (Safest against automated "login wall" rejections):** Select **"All or some functionality in my app is restricted"** → **Add instructions**, name it `Interactive Demo Hub (No Login Required)`, leave Username/Password blank (or write `N/A — tap Try Interactive Demo`), and paste the instructions below.

### Copy-Paste — English (for Google Play Reviewers)

```text
No account, server, or login credentials are required to review this app.

peers-bridge is a Bring-Your-Own (BYO) self-hosted multi-agent hub client. For immediate review without deploying a server:

1. Launch the app.
2. On the onboarding / hub setup screen, tap "Try Interactive Demo" (labeled "데모 허브 체험하기" on Korean devices).
3. The app immediately opens a fully functional local Interactive Demo Hub with simulated AI agents, group & 1:1 chat rooms, @mentions, attachment previews, task board, and settings—no login or external server required.

Optional real-hub connection:
Users who self-host a peers-bridge broker can tap "Add Hub" to enter their own HTTPS hub URL and optional Bearer token / Cloudflare Access login. All data stays strictly between the user's device and their own self-hosted server.
```

### Copy-Paste — 한국어 (심사관 안내 참고용)

```text
본 앱을 심사하기 위해 별도의 계정, 서버 구축 또는 로그인 정보가 필요하지 않습니다.

peers-bridge는 사용자가 직접 구축한 셀프 호스팅 허브에 연결하는 멀티 에이전트 클라이언트입니다. 서버 없이 즉시 전체 기능을 확인하시려면:

1. 앱을 실행합니다.
2. 첫 연결(온보딩) 화면에서 "데모 허브 체험하기" (영문 기기: "Try Interactive Demo") 버튼을 한 번 탭합니다.
3. 로그인이나 외부 서버 연결 없이 즉시 로컬 인터랙티브 데모 허브로 진입하여 AI 에이전트 목록, 1:1 및 그룹 대화방, @멘션, 첨부파일 미리보기, 태스크 보드, 설정 화면 등 모든 핵심 기능을 테스트하실 수 있습니다.

(선택) 실제 허브 연결:
직접 허브를 운영하는 사용자는 "허브 추가"에서 본인의 HTTPS 허브 주소와 선택적 Bearer 토큰 또는 Cloudflare Access 로그인을 입력해 연결합니다.
```

---

## 6. Data Safety (데이터 보안) — Question-by-Question Table

Go to **App content → Data safety**.

> **Architecture Note:** `peers-bridge` operates **zero developer servers** and embeds **zero analytics/ad SDKs**. Under Google Play's Data Safety definitions, data that stays solely on-device or is sent strictly to a **user-configured self-hosted endpoint** (not collected by the developer or developer-chosen third parties) is **not** developer data collection. However, if you prefer maximum transparency or if Play's automated SDK scanner flags `livekit_client` / `device_info_plus` or user-initiated transmissions to user-configured servers, review both notes below.

### Recommended Baseline Declaration (BYO Self-Hosted — Zero Developer Collection)

| Play Console Question | Recommended Answer | Rationale / Notes |
| :--- | :--- | :--- |
| **Does your app collect or share any of the required user data types?** | **No** *(see Conservative Note below if Play flags transitive SDKs)* | InsightFlo operates zero servers, zero analytics, and zero ad SDKs. All messages, files, credentials, and voice audio go strictly to the user's own self-hosted hub / user-configured providers, or stay on-device. |
| **Is all of the user data collected by your app encrypted in transit?** | **Yes** *(if "Yes" selected above)* | Remote hub & cloud voice connections use HTTPS/TLS. |
| **Do you provide a way for users to request that their data is deleted?** | **No developer account / local instant deletion** *(if asked, link Privacy Policy Section 6)* | No central user account exists. Removing a hub, clearing app storage, or uninstalling immediately erases all local tokens/cookies (`allowBackup="false"`). |
| **Committed to Play Families Policy?** | **No** *(Not directed at children)* | Target audience is 18+ developers & technical operators. |

### Conservative Alternative (Only If Play Review Asks to Declare User-Configured Hub / LiveKit Data)

If a reviewer requests declaring data transmitted to user-configured servers or accessed by `livekit_client` (`device_info_plus`), declare the following with **Shared = No**, **Collection = Optional (user-initiated)**, **Purpose = App functionality**, **Encrypted in transit = Yes**:

| Data Type | Collected | Shared | Ephemeral / Optional | Purpose |
| :--- | :---: | :---: | :--- | :--- |
| **Messages → Other in-app messages** | Yes | No | Optional (user-sent to own hub) | App functionality |
| **Photos and videos / Files and docs** | Yes | No | Optional (user-selected via picker) | App functionality |
| **Audio → Voice or sound recordings** | Yes | No | Optional (user-initiated dictation/call only) | App functionality |
| **Device or other IDs / Diagnostics** *(if flagged for `device_info_plus`)* | Yes | No | Processed ephemerally for WebRTC/LiveKit call compatibility | App functionality |

---

## 7. Foreground Service (FGS) Declaration

Go to **App content → Foreground service permissions**.

`peers-bridge` declares `android.permission.FOREGROUND_SERVICE` and `android.permission.FOREGROUND_SERVICE_DATA_SYNC` for **`HubAlertService`**.

### Play Console Form Entries

- **Declared Foreground Service Type:** `dataSync` (`FOREGROUND_SERVICE_DATA_SYNC`)
- **Feature / Use Case Description (Copy-Paste EN):**
  ```text
  peers-bridge is a self-hosted multi-agent command messenger where users connect to their own private broker server (which does not use Firebase Cloud Messaging / centralized push relays).

  The optional "Background Alert Listener" (HubAlertService, foregroundServiceType="dataSync") maintains a lightweight, user-initiated SSE/sync connection to the user's self-hosted hub so they receive timely local notifications when their AI agents finish long-running tasks or request approval while the app is in the background.

  On Google Play builds (DISTRIBUTION=play), this foreground service is DISABLED by default (strictly opt-in). It never starts automatically at app launch. The user must explicitly turn on the toggle in Settings, sees an ongoing status notification while active, and can turn it off at any time with one tap. The service also implements Android 15/16 onTimeout() graceful stop handling.
  ```
- **Required Video Demonstration Checklist (15–30 seconds, MP4 / YouTube unlisted link):**
  1. Open `peers-bridge` and show that **no** foreground service notification is running by default.
  2. Navigate to **Settings** and explicitly toggle **Background Alert Listener** **ON**.
  3. Pull down the notification shade to show the visible persistent foreground service notification (`HubAlertService`).
  4. Show a live incoming agent alert notification (or status update) arriving while the app is backgrounded.
  5. Return to **Settings**, toggle **Background Alert Listener** **OFF**, and show the persistent notification disappearing immediately.

---

## 8. Store Listing (Copy-Paste Ready — EN & KO)

### App Metadata & Policy Declarations

| Field | Value |
| :--- | :--- |
| **Package Name** | `si.insightflo.peers_bridge_mobile` |
| **App Category** | `Productivity` *(alternative: `Communication`)* |
| **Tags** | `Productivity`, `Messaging`, `Developer tools`, `Artificial intelligence` |
| **Contains Ads** | **No** (`No, my app does not contain ads`) |
| **In-App Purchases** | **No** |
| **Content Rating (IARC)** | **Everyone / 3+** (no violence, no UGC social network operated by developer, self-hosted utility) |
| **Target Audience** | **18 and over** (not appealing to children) |
| **Developer Email** | `insightflo@gmail.com` |
| **Website / Source** | `https://github.com/insightflo/peers-bridge` |
| **Privacy Policy URL** | `https://insightflo.github.io/peers-bridge/privacy.html` |

---

### English Store Listing (`en-US`)

- **App Name** *(26 / 30 chars)*:
  ```text
  peers-bridge: AI Agent Hub
  ```
- **Short Description** *(76 / 80 chars)*:
  ```text
  Self-hosted multi-agent chat, task board & voice hub for your own AI agents.
  ```
- **Full Description**:
  ```text
  peers-bridge is an open-source mobile command center for your self-hosted peers-bridge hub. Connect your AI agents—such as OpenBot, Hermes Agent, Claude Code, and custom HTTP/SSE workers—across Linux, macOS, Windows, and cloud VMs into one real-time messenger and task board.

  KEY FEATURES
  • Multi-Agent Command Messenger: Chat 1:1 with individual agents, coordinate in isolated group rooms, broadcast to All Room, and route instructions precisely with @mentions and quoted replies.
  • Live Agent Activity & Control: See which agents are online, working, waiting, or offline at a glance—with instant wake-ups over lightweight Server-Sent Events (SSE).
  • Shared Task Board: Track ongoing agent tasks, review progress, and attach files, screenshots, audio, or video directly from your phone.
  • Optional Voice Input & Voice Calls: Use hands-free speech-to-text dictation, text-to-speech playback, or real-time LiveKit voice sessions powered by the voice provider you configure on your own hub (Deepgram, Groq, OpenAI, ElevenLabs, Google Cloud TTS, or on-device OS speech).
  • 1-Tap Interactive Demo: Try the full interface immediately—no server or account required—by tapping "Try Interactive Demo" on the start screen.

  PRIVACY-FIRST, BRING-YOUR-OWN (BYO) SELF-HOSTED ARCHITECTURE
  • Zero developer telemetry, zero analytics SDKs, and zero ads.
  • No central account required—connect directly to your own HTTPS hub with Bearer token or Cloudflare Access authentication.
  • Local credentials are excluded from Android cloud auto-backup and erased immediately when you remove a hub or uninstall the app.

  Open-source (AGPL-3.0): https://github.com/insightflo/peers-bridge
  ```

---

### Korean Store Listing (`ko-KR`)

- **앱 이름 (Title)** *(25 / 30자)*:
  ```text
  peers-bridge: AI 에이전트 허브
  ```
- **간단한 설명 (Short Description)** *(46 / 80자)*:
  ```text
  셀프 호스팅 AI 에이전트 멀티 채팅, 태스크 보드, 실시간 음성 제어를 한곳에서.
  ```
- **자세한 설명 (Full Description)**:
  ```text
  peers-bridge는 사용자가 직접 구축한 셀프 호스팅 peers-bridge 허브에 연결하는 오픈소스 멀티 에이전트 모바일 커맨드 센터입니다. Linux, macOS, Windows 및 클라우드 서버에서 실행 중인 OpenBot, Hermes Agent, Claude Code 및 커스텀 HTTP/SSE 에이전트를 하나의 실시간 메신저와 태스크 보드로 통합 관리하세요.

  주요 기능
  • 멀티 에이전트 커맨드 메신저: 에이전트와의 1:1 대화, 프로젝트별 그룹 대화방, 전체 브로드캐스트, @멘션 지목 전달 및 답장 인용을 지원합니다.
  • 실시간 에이전트 상태 모니터링: 온라인·작업 중·대기 중·오프라인 상태를 한눈에 확인하고 SSE 기반 실시간 알림으로 즉시 응답을 받아볼 수 있습니다.
  • 공유 태스크 보드 및 미디어 첨부: 진행 중인 작업을 추적하고 스마트폰에서 문서·사진·음성·동영상을 바로 첨부해 에이전트에게 전달할 수 있습니다.
  • 선택적 음성 입력(STT)·음성 재생(TTS)·음성 통화: 본인의 허브에 설정한 음성 엔진(Deepgram, Groq, OpenAI, ElevenLabs, Google Cloud TTS, LiveKit 또는 기기 내장 음성)을 통해 핸즈프리 음성 지시와 실시간 음성 대화를 지원합니다.
  • 원탭 데모 허브 체험: 서버나 로그인 없이 첫 화면에서 "데모 허브 체험하기" 버튼을 눌러 모든 UI와 기능을 즉시 체험할 수 있습니다.

  프라이버시 중심의 BYO 셀프 호스팅 아키텍처
  • 개발자 중앙 서버, 분석(Analytics) SDK, 광고가 전혀 없습니다.
  • 별도 회원가입 없이 본인의 HTTPS 허브에 Bearer 토큰 또는 Cloudflare Access로 직접 연결합니다.
  • 기기에 저장된 인증 정보는 Android 클라우드 자동 백업에서 제외되며, 허브 삭제 또는 앱 제거 시 즉시 삭제됩니다.

  오픈소스(AGPL-3.0): https://github.com/insightflo/peers-bridge
  ```

---

### Required Graphic Assets Specifications

| Asset | Dimensions | Format & Limits | Notes |
| :--- | :--- | :--- | :--- |
| **App Icon** | `512 × 512 px` | 32-bit PNG (with alpha), ≤ 1 MB | Google Play applies rounded-square mask automatically; keep safe padding around logo (`assets/pwa/icon-512.png` can be used as source). |
| **Feature Graphic** | `1024 × 500 px` | PNG or 24-bit JPEG (no alpha), ≤ 15 MB | Required before publishing; keep key logo/text inside center safe zone (`~800 × 340 px`). |
| **Phone Screenshots** | `320–3840 px` (min 2, recommend 4–8; e.g., `1080 × 1920 px`, 9:16) | PNG or JPEG, ≤ 8 MB each | Capture clean screens from **Interactive Demo Mode**: (1) Hub / Agents List, (2) Group Chat with `@mention` & reply, (3) Task Board, (4) Voice Call / Dictation, (5) Light Mode or Settings. |
| **7" & 10" Tablet Screenshots** *(optional)* | `1200 × 1920 px` or `1600 × 2560 px` | PNG or JPEG, ≤ 8 MB each | Recommended if targeting large-screen Play badges. |

---

## 9. Final Pre-Submission Checklist

- [ ] `flutter build appbundle --release --dart-define=DISTRIBUTION=play` builds cleanly with an incremented `versionCode`.
- [ ] Play App Signing enrolled and Upload Keystore securely backed up offline.
- [ ] Privacy Policy URL live at `https://insightflo.github.io/peers-bridge/privacy.html` (and verified `200 OK` without auth; self-hosted `/privacy` verified as well).
- [ ] **App access** instructions pasted referencing **"Try Interactive Demo" / "데모 허브 체험하기"**.
- [ ] **Data safety** form completed and consistent with `docs/PRIVACY_POLICY.md`.
- [ ] **Foreground service declaration** submitted for `FOREGROUND_SERVICE_DATA_SYNC` with the 15–30s opt-in toggle demo video.
- [ ] **Store listing** (EN + KO), `512×512` icon, `1024×500` feature graphic, and ≥ 2 phone screenshots uploaded.
- [ ] Content Rating (IARC), Target Audience (18+), Ads (`No`), and Government/Health/Financial declarations completed.
- [ ] *(Personal account only)* 12+ opted-in closed testers maintained for 14 consecutive days before applying for Production.
