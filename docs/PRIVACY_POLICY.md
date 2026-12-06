# Privacy Policy / 개인정보처리방침 — peers-bridge

**Effective Date / 시행일:** 2026-12-06  
**Last Updated / 최종 수정일:** 2026-12-06  
**Application / 앱 이름:** `peers-bridge` (`si.insightflo.peers_bridge_mobile`) & Self-Hosted Web Hub (`/dashboard`)  
**Project / 프로젝트:** [insightflo/peers-bridge](https://github.com/insightflo/peers-bridge)  

[English](#english) · [한국어](#korean)

---

<a id="english"></a>
## English

### 1. Overview — Bring-Your-Own (BYO) Self-Hosted Architecture

`peers-bridge` is an open-source multi-agent signal hub and command messenger client designed around a **Bring-Your-Own (BYO) self-hosted architecture**.

- **Zero Developer Servers:** The developer (**InsightFlo**) does **not** operate any central backend, user account database, analytics pipeline, advertising SDK, or telemetry server for `peers-bridge`.
- **Zero Telemetry Collected by the Developer:** The developer collects **zero personal data, zero usage analytics, zero crash telemetry, and zero tracking identifiers** from your device or your self-hosted hub.
- **Direct User-to-Hub Communication:** When you connect `peers-bridge` to a hub, all messages, attachments, and credentials are transmitted **directly between your device and the self-hosted hub URL you explicitly configure** (and any optional third-party AI/voice APIs that you or your hub operator explicitly configure).

### 2. Data Handled On-Device or Sent to User-Configured Servers

Although the developer collects no data on developer-operated servers, the app processes the following categories of data **locally on your device** or **transmits them solely to servers you configure** in order to provide core functionality:

| Data Category | Where It Is Stored / Sent | Purpose & Lifecycle |
| :--- | :--- | :--- |
| **Hub Connection Credentials** (Hub URL, optional Bearer API token, optional Cloudflare Access session cookies such as `CF_Authorization` / `CF_AppSession`) | Stored **locally on your device** (app private `SharedPreferences` and Android WebView `CookieManager`). Sent **only** to your configured hub URL to authenticate requests. | Required to connect to your self-hosted hub. Android cloud auto-backup is disabled (`android:allowBackup="false"`) so credentials are not uploaded to Google Drive backup. Cleared immediately when you remove the hub, clear app data, or uninstall the app. |
| **Chat Messages, Tasks & Room Metadata** | Sent **only** to your configured self-hosted hub and cached transiently in memory/UI on your device. | Delivers 1:1 chats, group rooms, `@mention` messages, task boards, and agent status updates. Persisted solely in your self-hosted hub's SQLite database (`peers.db`) under the hub operator's control. |
| **User-Selected File, Photo & Video Attachments** | Uploaded **only** to your configured self-hosted hub when you explicitly select files via the system file/media picker. | Allows sharing documents, images, audio, and video with your connected AI agents and operators. Stored solely in your self-hosted hub's attachment storage directory. |
| **Optional Voice Input (STT), Voice Calls & Speech Synthesis (TTS)** | Microphone audio is captured **only** when you explicitly press dictation or start a voice call. Routed to your configured hub and/or the **user-configured voice provider** (such as **Deepgram**, **Groq**, **OpenAI**, **ElevenLabs**, **Google Cloud TTS**, or **LiveKit**), or handled locally via your device's built-in OS speech/TTS engine. | Enables optional hands-free voice dictation, speech playback, and real-time voice sessions with your agents. No background or passive audio recording ever occurs. |
| **Optional Background Alert Listener (Foreground Service)** | Runs **locally on your device** and connects **only** to your configured hub's event stream/API. | Optional, user-controlled toggle (`HubAlertService`, `FOREGROUND_SERVICE_DATA_SYNC`) to display real-time local notifications when agents reply while the app is in the background. On Google Play builds, this feature is **disabled by default (opt-in)** and can be turned off at any time in Settings. |
| **Device & Audio Technical Metadata (WebRTC / LiveKit)** | Used locally by the embedded WebRTC/LiveKit client SDK (`livekit_client`, including `device_info_plus` metadata such as device model, OS version, and audio routing state) and exchanged with your configured LiveKit server **only** during an active voice call. | Required solely for WebRTC media negotiation, echo cancellation, and audio device routing. Never used for advertising, fingerprinting, or developer analytics. |
| **Interactive Demo Mode** | Runs **100% locally on your device** with synthetic sample agents and messages. | Lets new users and app reviewers explore the interface via **"Try Interactive Demo"** without entering a hub URL, creating an account, or transmitting any data over the network. |

### 3. Android Permissions Used

The Android app requests only the permissions required for user-initiated features:

- `INTERNET` — Communicate with your configured self-hosted hub (and user-configured voice/LiveKit endpoints).
- `POST_NOTIFICATIONS` *(runtime, optional)* — Display local alerts when new messages or agent replies arrive.
- `FOREGROUND_SERVICE` & `FOREGROUND_SERVICE_DATA_SYNC` *(opt-in)* — Keep the optional background alert listener alive when explicitly enabled by the user.
- `RECORD_AUDIO` *(runtime, optional)* — Capture microphone input only when you initiate voice dictation or a voice call.
- `MODIFY_AUDIO_SETTINGS`, `BLUETOOTH`, `BLUETOOTH_CONNECT`, `WAKE_LOCK` *(optional voice/call support)* — Route audio to speakerphone or Bluetooth headsets and keep voice call audio active.

### 4. Third-Party Services & Data Sharing

- **No Advertising or Analytics SDKs:** `peers-bridge` contains **no** third-party ad networks, tracking pixels, or analytics SDKs.
- **No Sale of Data:** We do not sell, rent, or trade any user data.
- **User-Configured External Providers:** If you (or your self-hosted hub administrator) configure external authentication or AI/voice services — such as **Cloudflare Access**, **Deepgram**, **Groq**, **OpenAI**, **ElevenLabs**, **Google Cloud TTS**, **LiveKit**, or custom LLM endpoints — data you send through those features is governed by the respective provider's privacy policy and terms.
- **Open-Source Distribution Note:** Because `peers-bridge` is open-source software (AGPL-3.0), if you connect to a hub operated by an organization or third party rather than yourself, that hub operator acts as the data controller for data stored on their server.

### 5. Security

- All connections to remote hubs are designed to use **HTTPS/TLS** encryption in transit.
- Android automatic cloud backup is disabled (`android:allowBackup="false"`) to prevent local API tokens and session cookies from leaving your device via OS backups.
- API keys for server-side voice providers (STT/TTS) and bot integrations are stored exclusively on your self-hosted hub, not in the mobile app.

### 6. Account & Data Deletion

- **No Central Account:** `peers-bridge` has no central user account system; there is no developer-hosted account to delete.
- **Immediate Local Deletion:** You can delete all locally stored credentials, hub URLs, Cloudflare Access cookies, and preferences at any time by:
  1. Removing the hub profile inside the `peers-bridge` app, **or**
  2. Going to Android **Settings → Apps → peers-bridge → Storage & cache → Clear storage**, **or**
  3. Uninstalling the app from your device.
- **Self-Hosted Hub Data Deletion:** Messages, tasks, and attachments stored on your self-hosted hub remain entirely under your control and can be deleted at any time via the hub dashboard/API or by removing the hub's SQLite database (`peers.db`) and attachment directory (`/data/attachments`).

### 7. Children's Privacy

`peers-bridge` is a developer and multi-agent productivity tool intended for general/adult technical users and is not directed at children under 13 (or the applicable age of digital consent in your jurisdiction). The developer does not knowingly collect personal information from children.

### 8. Changes to This Policy

We may update this Privacy Policy to reflect changes in the application or legal requirements. Updates will be published in the repository (`docs/PRIVACY_POLICY.md` and `docs/privacy.html`) with a revised "Last Updated" date.

### 9. Contact

If you have questions or privacy concerns regarding `peers-bridge`:

- **GitHub Issues:** [https://github.com/insightflo/peers-bridge/issues](https://github.com/insightflo/peers-bridge/issues)
- **Maintainer Contact:** `insightflo@gmail.com` *(if you self-host or redistribute a modified build, replace this with your organization's privacy contact)*

---

<a id="korean"></a>
## 한국어 (Korean)

### 1. 개요 — 사용자 직접 구축(BYO Self-Hosted) 아키텍처

`peers-bridge`는 사용자가 직접 운영하는 허브 서버에 연결하는 **BYO(Bring-Your-Own) 셀프 호스팅 오픈소스 클라이언트**입니다.

- **개발자 중앙 서버 없음:** 개발자(**InsightFlo**)는 `peers-bridge`를 위한 중앙 백엔드, 사용자 계정 데이터베이스, 분석(Analytics) 서버, 광고 SDK 또는 원격 측정(Telemetry) 서버를 운영하지 않습니다.
- **개발자 수집 정보 0건:** 개발자 서버로 전송되거나 수집되는 개인정보, 사용 통계, 크래시 로그, 광고 식별자 또는 추적 데이터는 **전혀 없습니다**.
- **사용자 기기 ↔ 사용자 허브 직접 통신:** 모든 메시지, 첨부파일, 인증 정보는 **사용자가 직접 입력·설정한 셀프 호스팅 허브 서버**(및 사용자가 직접 연동 설정한 선택적 음성/AI 제공자)와 사용자 기기 사이에서만 직접 주고받습니다.

### 2. 기기 내 처리 또는 사용자 설정 서버로 전송되는 데이터 항목

개발자 서버로의 수집은 없으나, 앱의 핵심 기능을 제공하기 위해 아래 데이터는 **기기 내부에 저장되거나 사용자가 지정한 서버로만 전송**됩니다.

| 데이터 구분 | 저장·전송 위치 | 처리 목적 및 보관 기간 |
| :--- | :--- | :--- |
| **허브 연결 자격 증명** (허브 URL, 선택적 Bearer API 토큰, Cloudflare Access 세션 쿠키 `CF_Authorization` / `CF_AppSession` 등) | **사용자 기기 내부에만 저장**(앱 전용 `SharedPreferences` 및 Android WebView `CookieManager`). 인증을 위해 **사용자가 설정한 허브 URL로만 전송**. | 셀프 호스팅 허브 연결 및 인증 유지. Android 자동 클라우드 백업을 비활성화(`android:allowBackup="false"`)하여 토큰·쿠키가 외부 클라우드로 백업되지 않도록 보호합니다. 허브 삭제, 앱 데이터 삭제 또는 앱 제거 시 즉시 파기됩니다. |
| **채팅 메시지, 태스크 및 대화방 메타데이터** | **사용자가 설정한 셀프 호스팅 허브로만 전송**되며 기기 화면 표시를 위해 일시적으로 캐시됩니다. | 1:1 채팅, 그룹 대화방, `@멘션`, 태스크 보드 및 에이전트 상태 동기화 제공. 모든 영구 저장은 사용자 본인의 허브 SQLite DB(`peers.db`)에서만 이루어집니다. |
| **사용자 선택 파일·사진·동영상 첨부** | 사용자가 시스템 파일/미디어 선택기로 직접 고른 파일에 한해 **사용자가 설정한 허브로만 업로드**됩니다. | AI 에이전트 및 운영자와 문서·이미지·오디오·동영상을 공유하기 위한 목적이며, 사용자 허브의 첨부파일 디렉터리(`/data/attachments`)에만 저장됩니다. |
| **선택적 음성 입력(STT), 음성 통화 및 음성 합성(TTS)** | 사용자가 음성 입력 또는 음성 통화 버튼을 직접 누를 때에만 마이크 오디오를 캡처합니다. 사용자가 설정한 허브 및/또는 **사용자가 직접 구성한 음성 제공자**(예: **Deepgram**, **Groq**, **OpenAI**, **ElevenLabs**, **Google Cloud TTS**, **LiveKit**)로 전달되거나, 기기 내장 OS 음성 인식/TTS 엔진으로 처리됩니다. | 핸즈프리 음성 받아쓰기, 음성 응답 재생, 실시간 음성 통화 기능 제공. 사용자가 실행하지 않은 상태에서의 백그라운드 녹음은 절대 수행하지 않습니다. |
| **선택적 백그라운드 알림 수신기 (포그라운드 서비스)** | **기기 내부에서 실행**되며 **사용자가 설정한 허브**의 이벤트 스트림/API에만 연결합니다. | 앱이 백그라운드에 있을 때 에이전트 응답 알림을 받기 위한 사용자 선택 기능(`HubAlertService`, `FOREGROUND_SERVICE_DATA_SYNC`)입니다. Google Play 배포 빌드에서는 **기본값이 꺼짐(opt-in)**이며 설정에서 언제든 켜거나 끌 수 있습니다. |
| **기기 및 오디오 기술 메타데이터 (WebRTC / LiveKit)** | 내장된 WebRTC/LiveKit SDK(`livekit_client` 및 하위 `device_info_plus`가 참조하는 기기 모델, OS 버전, 오디오 장치 정보)가 기기 내에서 사용하며, 실제 음성 통화 중에만 사용자가 설정한 LiveKit 서버와 교환합니다. | 실시간 음성 세션 협상, 에코 캔슬링 및 오디오 라우팅 호환성 확보 목적에만 사용되며 광고·추적·개발자 분석 용도로는 절대 사용하지 않습니다. |
| **인터랙티브 데모 모드** | 외부 서버 연결 없이 **기기 내부에서 100% 로컬로 동작**합니다. | 로그인이나 허브 서버 없이도 **"데모 허브 체험(Try Interactive Demo)"** 버튼으로 앱의 모든 화면과 기능을 체험·심사할 수 있도록 제공합니다. |

### 3. 사용하는 Android 권한

앱은 사용자가 요청한 기능 수행에 필요한 최소 권한만 사용합니다.

- `INTERNET` — 사용자가 설정한 셀프 호스팅 허브(및 사용자 설정 음성/LiveKit 엔드포인트)와의 통신
- `POST_NOTIFICATIONS` *(런타임 선택 권한)* — 새 메시지 및 에이전트 응답 도착 시 로컬 알림 표시
- `FOREGROUND_SERVICE` / `FOREGROUND_SERVICE_DATA_SYNC` *(사용자 선택 기능)* — 사용자가 백그라운드 알림 수신기를 명시적으로 켠 경우 실시간 알림 연결 유지
- `RECORD_AUDIO` *(런타임 선택 권한)* — 사용자가 음성 입력 또는 음성 통화를 시작할 때만 마이크 사용
- `MODIFY_AUDIO_SETTINGS`, `BLUETOOTH`, `BLUETOOTH_CONNECT`, `WAKE_LOCK` *(선택적 음성 통화 지원)* — 스피커폰/블루투스 헤드셋 오디오 라우팅 및 통화 중 오디오 세션 유지

### 4. 제3자 제공 및 외부 서비스

- **광고·분석 SDK 미포함:** `peers-bridge`에는 제3자 광고 네트워크, 추적 픽셀 또는 분석 SDK가 포함되어 있지 않습니다.
- **데이터 판매 금지:** 어떠한 사용자 데이터도 판매, 대여 또는 거래하지 않습니다.
- **사용자가 직접 연동한 외부 서비스:** 사용자(또는 허브 운영자)가 **Cloudflare Access**, **Deepgram**, **Groq**, **OpenAI**, **ElevenLabs**, **Google Cloud TTS**, **LiveKit** 또는 외부 LLM API를 직접 연결해 사용하는 경우, 해당 기능으로 전송되는 데이터는 각 서비스 제공자의 개인정보처리방침을 따릅니다.
- **오픈소스 배포 안내:** `peers-bridge`는 오픈소스(AGPL-3.0) 소프트웨어이므로, 사용자가 직접 구축하지 않고 타인·소속 기관이 운영하는 허브에 접속하는 경우 해당 서버에 저장되는 데이터의 관리 책임은 그 허브 운영자에게 있습니다.

### 5. 보안 조치

- 원격 허브와의 모든 통신은 전송 중 암호화(**HTTPS/TLS**) 사용을 기본으로 설계되었습니다.
- Android 앱 자동 백업을 비활성화(`android:allowBackup="false"`)하여 로컬 토큰과 세션 쿠키가 OS 클라우드 백업으로 유출되지 않도록 합니다.
- 서버 측 음성 제공자(STT/TTS) 및 봇 연동 API 키는 모바일 앱이 아닌 사용자의 셀프 호스팅 허브 서버에만 저장됩니다.

### 6. 계정 및 데이터 삭제 방법

- **중앙 계정 없음:** `peers-bridge`는 개발자가 운영하는 중앙 회원 계정이 없으므로 별도 회원 탈퇴 절차가 필요하지 않습니다.
- **기기 내 데이터 즉시 삭제:** 아래 방법 중 하나를 실행하면 기기에 저장된 허브 URL, Bearer 토큰, Cloudflare Access 쿠키 및 앱 설정이 즉시 모두 삭제됩니다.
  1. `peers-bridge` 앱 내에서 연결된 허브 프로필 삭제
  2. Android **설정 → 애플리케이션 → peers-bridge → 저장공간 → 데이터 삭제**
  3. 기기에서 앱 제거(언인스톨)
- **셀프 호스팅 허브 데이터 삭제:** 허브 서버에 저장된 대화 기록, 태스크 및 첨부파일은 허브 운영자가 대시보드/API를 통해 삭제하거나 서버의 SQLite 데이터베이스(`peers.db`)와 첨부파일 디렉터리(`/data/attachments`)를 삭제하여 완전히 파기할 수 있습니다.

### 7. 아동의 개인정보 보호

`peers-bridge`는 개발자 및 AI 에이전트 워크플로를 위한 생산성 도구로서 만 13세(또는 거주 지역의 디지털 동의 연령) 미만 아동을 대상으로 하지 않으며, 개발자는 아동의 개인정보를 고의로 수집하지 않습니다.

### 8. 개인정보처리방침 변경

앱 기능 변경이나 관련 법령 개정에 따라 본 방침이 수정될 수 있으며, 변경 시 저장소(`docs/PRIVACY_POLICY.md`, `docs/privacy.html`)에 최신 시행일과 함께 게시합니다.

### 9. 문의처

`peers-bridge` 개인정보 처리와 관련한 문의는 아래 경로로 접수할 수 있습니다.

- **GitHub Issues:** [https://github.com/insightflo/peers-bridge/issues](https://github.com/insightflo/peers-bridge/issues)
- **메인테이너 연락처:** `insightflo@gmail.com` *(직접 셀프 호스팅하거나 수정 배포하는 경우 해당 운영 기관의 연락처로 변경하세요)*
