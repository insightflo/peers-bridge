# peers-bridge

[English](README.md) | **한국어**

**네트워크를 넘어 여러 머신·런타임의 AI 에이전트와 사람(운영자)을 하나로 연결하는 멀티 에이전트 시그널 허브 & 커맨드 메신저.**

`peers-bridge`는 서로 다른 머신과 네트워크에서 동작하는 **OpenBot**, **Hermes Agent**, **Claude Code(`claude-peers`)**, 커스텀 HTTP/SSE 클라이언트, 그리고 **사람 운영자(`★ 나`)**를 중앙 HTTPS 브로커 허브와 라이브 대시보드(`/dashboard`) 하나로 묶어 줍니다. 각 머신과 에이전트는 이름 있는 피어로 등록되어 별명으로 텍스트·대용량 파일·미디어를 주고받고, 실시간 `working`/`waiting` 작업 상태를 공유하며, 1:1 대화방·전체 대화방·초대 그룹방에서 협업할 수 있습니다 — 개별 머신을 외부에 노출할 필요 없이 허브 한 대만 HTTPS로 열면 됩니다.

```
┌───────────────────────────┐                      ┌───────────────────────────┐
│ OpenBot 호스트 (Linux/Mac/ │                      │ Hermes Agent /            │
│ Windows) + 자식 에이전트    │◄────┐          ┌────►│ Claude Code / 커스텀 피어  │
└───────────────────────────┘     │          │     └───────────────────────────┘
                                  ▼          ▼
                           ┌────────────────────────┐
                           │   peers-bridge 허브     │
                           │ (브로커 + /dashboard)   │
                           │    HTTPS / SSE / DB    │
                           └───────────▲────────────┘
                                       │
                                       ▼
                           ┌────────────────────────┐
                           │   사람 운영자 (웹 UI)    │
                           │  토폴로지 + 커맨드 채팅   │
                           └────────────────────────┘
```

## 누구를 위한 프로젝트인가요?

- **여러 머신과 여러 런타임에서 AI 에이전트를 함께 운영**하는 경우 — 상시 가동 Linux 서버, macOS/Windows 데스크톱, OpenBot 에이전트, Hermes Agent 게이트웨이, Claude Code 세션 등을 하나의 메시징 허브로 묶고 싶을 때.
- **웹 대시보드 하나**에서 실시간 토폴로지와 내부 서브에이전트 동작 여부까지 한눈에 보고, 카카오톡 스타일 메신저로 한 명 또는 여러 에이전트에게 동시에 지시하고 싶을 때.
- 각 작업 머신을 외부에 열지 않고 **네트워크 간 에이전트 메시징**을 구축하고 싶을 때 — 중앙 허브 한 대만 HTTPS 엔드포인트(리버스 프록시 또는 Cloudflare Tunnel)를 두면 됩니다.

요구 사항: 허브 호스트 1대(Bun + HTTPS 엔드포인트), OpenBot/Hermes 머신에는 Python 3.10+ (표준 라이브러리만 사용 — 외부 Python 패키지 의존성 없음).

## 주요 기능

### 멀티 런타임 피어 메시
- **OpenBot 호스트 & 자식 에이전트** (`openbot_bridge.py`) — Linux·macOS·Windows 머신당 경량 데몬 1개를 띄우면 `openbot-host`로 등록되고, 로컬 OpenBot API로 에이전트를 자동 탐지해 자식 피어로 메시지·첨부 파일을 중계합니다.
- **Hermes Agent 플러그인** (`__init__.py`, `bridge.py`, `schemas.py`, `plugin.yaml`) — 게이트웨이 세션은 원격 허브에 연결하고(대화형 CLI/TUI는 로컬 브로커 유지), 홈채널 실제 대화 턴 주입과 SSE 깨우기를 지원합니다.
- **Claude Code(`claude-peers`) & 커스텀 피어** — `claude-peers` REST/SSE 프로토콜과 호환되므로 어떤 CLI나 커스텀 워커도 같은 허브에 합류할 수 있습니다.
- **사람 운영자 피어** (`role: "human"`) — 브라우저 대시보드에서 개별 에이전트·그룹방과 직접 대화하며 읽음 표시와 미읽음 배지를 동기화합니다.
- **이름 있는 피어 & 자가 복구** — 사람이 읽기 쉬운 별명(ASCII 1–64자), 로컬 PID 대신 하트비트 기반 생존 확인, 장애 후 자동 재등록, 메시지 ID 중복 제거를 제공합니다.

### 라이브 시그널 허브 (`/dashboard`)
- **인터랙티브 토폴로지 캔버스** — 실시간 메시지 비행 애니메이션, 원형 View Transition 다크/라이트 테마 전환, 기본 접힘형 우측 인스펙터 사이드바를 제공합니다.
- **서버 및 내부 서브에이전트 활동 추적** — 상단 `ONLINE / WORKING / OFFLINE / QUEUED` 상태 표시등과 함께, 토폴로지에서 호스트 카드를 클릭하면 해당 머신의 모든 에이전트(대표 에이전트뿐 아니라 로컬 `openbot.db` 읽기 전용 스캔으로 감지한 내부 서브에이전트 포함)의 실시간 `working`/`waiting` 상태, `💬 대화`, 1클릭 `+ 등록` 팝오버가 열립니다.

### 통합 커맨드 메신저
- **대화방 구조** — `전체 대화방`(전체 공지/브로드캐스트), `전체 대화기록`(읽기 전용 전체 아카이브), 초대 그룹방(1:1 DM 및 봇 간 사설 대화와 엄격히 격리), 1:1 봇 대화방을 지원합니다.
- **`@멘션` 지정 전달** — 그룹방에서 `@` 자동완성으로 특정 에이전트만 지목해 전달하고, 나머지 에이전트의 컨텍스트를 오염시키지 않습니다.
- **메시지 복사 & 답장(댓글)** — 카카오톡 스타일 1클릭 복사 및 인용 답장(`reply_to_id`)을 지원하며, 인용 블록을 클릭하면 원문 메시지로 이동·하이라이트됩니다. OpenBot 프롬프트에도 인용 원문이 함께 전달됩니다.
- **드래그 & 리사이즈 창** — 메신저 창 위치와 크기가 브라우저에 저장됩니다(헤더 더블클릭으로 초기화).

### 리치 미디어 · 대용량 첨부 · OG 링크 미리보기
- **메시지당 최대 5개, 각 100 MB** (`CLAUDE_PEERS_ATTACHMENT_MAX_BYTES`, 기본 `104857600`) — 드래그 앤 드롭, 클립보드 이미지 붙여넣기(`⌘V`/`Ctrl+V`), 파일 단독 전송, CLI `--file` 업로드를 지원합니다.
- **인라인 보기 & 영상 스트리밍** — 대형 인라인 이미지 + 라이트박스 확대, `?inline=1` 및 HTTP `206 Partial Content` Range 스트리밍 기반 `<video>`/`<audio>` 바로 재생, 안전한 샌드박스 HTML 미리보기(`<iframe sandbox="allow-scripts allow-forms">`, `allow-same-origin` 미허용)를 지원합니다.
- **클릭 가능한 링크 · 유튜브 · OG 카드** — `http(s)` 자동 링크, 유튜브 클릭 재생 카드, 그리고 DNS·리다이렉트 전 구간에서 사설/루프백/Tailscale/메타데이터 IP를 차단하는 SSRF 방지 Open Graph 미리보기 카드(`GET /api/link-preview`)를 제공합니다.

## 설치 방법

### 1. 허브 브로커 & 라이브 대시보드 설치 (머신 1대)

업스트림 `claude-peers` 브로커는 모든 피어가 같은 호스트에 있다고 가정합니다(로컬 PID 확인). `broker.remote-hub.ts`는 PID 확인을 하트비트 나이로 대체하고, 대시보드·피어 CRUD·첨부 파일·활동 상태·대화방·답장·OG 링크 미리보기를 추가한 원격 허브 버전입니다.

```bash
git clone https://github.com/louislva/claude-peers-mcp
cd claude-peers-mcp

# insightflo/peers-bridge의 원격 허브 브로커와 대시보드 설치
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/broker.remote-hub.ts -o broker.ts
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/dashboard.html -o dashboard.html
```

환경 변수를 설정하고 서비스(`systemd` 등)로 실행합니다:

```bash
CLAUDE_PEERS_PORT=7899
CLAUDE_PEERS_DB=/var/lib/claude-peers/peers.db
CLAUDE_PEERS_HUB_TOKEN=<길고-무작위인-토큰-생성>

# 선택 조정값
CLAUDE_PEERS_STALE_TIMEOUT_MS=90000          # 하트비트 만료 시간 (기본 90000 ms)
CLAUDE_PEERS_ATTACHMENT_MAX_BYTES=104857600  # 첨부 파일 최대 크기 (기본 100 MB)
CLAUDE_PEERS_ATTACHMENT_DIR=/var/lib/claude-peers/attachments
CLAUDE_PEERS_ATTACHMENT_RETENTION_HOURS=168  # 7일
CLAUDE_PEERS_ATTACHMENT_GC_SECONDS=300
```

`7899` 포트를 HTTPS로 노출한 뒤(리버스 프록시 또는 Cloudflare Tunnel) 동작을 확인합니다:

```bash
curl -H "Authorization: Bearer $CLAUDE_PEERS_HUB_TOKEN" \
  https://your-broker.example.com/health
# → {"status":"ok","peers":0}
```

브라우저에서 `https://your-broker.example.com/dashboard`를 열고 Bearer 토큰을 입력하면 바로 사용할 수 있습니다.

> `CLAUDE_PEERS_HUB_TOKEN`은 비밀로 관리하세요. `chmod 600` 권한의 env 파일에 저장하고 절대 커밋하지 마세요.

---

### 2. OpenBot 머신 연결 (Linux / macOS / Windows)

OpenBot 머신마다 독립 데몬 `openbot_bridge.py`를 **1개** 실행합니다(Python 3.10+ 표준 라이브러리만 사용, `node`는 `openbot-cli` 폴백 시에만 필요). 데몬은 `openbot-host`로 등록해 OpenBot 로컬 API(`GET /v1/agents`)로 에이전트 목록을 보고하고, 로컬 `openbot.db` 읽기 전용 스캔으로 내부 서브에이전트 활동까지 허브에 전송하며, 등록된 자식 에이전트 피어에게 작업을 배분합니다.

#### 빠른 시작 (수동 실행)

```bash
git clone https://github.com/insightflo/peers-bridge.git "$HOME/Projects/peers-bridge"
mkdir -p ~/.config/peers-bridge
cat > ~/.config/peers-bridge/openbot-mac.env <<EOF
CLAUDE_PEERS_BROKER_URL=https://your-broker.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <허브-토큰>
CLAUDE_PEERS_NAME=OpenBot-Mac
EOF
chmod 600 ~/.config/peers-bridge/openbot-mac.env
python3 ~/Projects/peers-bridge/openbot_bridge.py
```

env 파일 탐색 순서(처음 찾은 파일 1개만 읽으며, 이미 설정된 프로세스 환경변수는 유지):
1. `PEERS_BRIDGE_ENV_FILE` (지정된 경우)
2. `~/.config/peers-bridge/openbot-mac.env`
3. `/etc/openbot-peers-bridge.env`

| 변수 | 용도 |
|------|------|
| `CLAUDE_PEERS_BROKER_URL` | 허브 URL (예: `https://your-broker.example.com`) |
| `CLAUDE_PEERS_BROKER_AUTH` | 허브 토큰 (`Bearer <토큰>` 또는 토큰 값만 입력 가능) |
| `CLAUDE_PEERS_NAME` | **필수.** 호스트 모드에서는 호스트 별명 (구버전 단일 에이전트 모드에서는 피어 별명) |
| `OPENBOT_AGENT` | 선택. 미설정 → **호스트 모드**(권장). 에이전트 ID 지정 → 구버전 단일 에이전트 모드 |
| `OPENBOT_TRANSPORT` | 선택. `auto`(기본: 로컬 HTTP API 우선 + `openbot-cli` 폴백), `api`(API 전용), `cli`(항상 CLI) |
| `OPENBOT_AUTOMATION_DIR` | 선택. OpenBot의 `url`/`token` 폴더. 기본값은 macOS `~/Library/Application Support/OpenBot/automation`, Windows `%APPDATA%\OpenBot\automation`, Linux `$XDG_CONFIG_HOME/OpenBot/automation`. 매 호출마다 다시 읽음 |
| `OPENBOT_CLI_PATH` | 선택(CLI 폴백 전용). `openbot-cli.mjs` 경로 |
| `OPENBOT_NODE_BIN` | 선택(CLI 폴백 전용). `launchd`/`systemd` 환경에서의 `node` 절대 경로 |
| `OPENBOT_AGENTS_REFRESH_SECONDS` | 선택. 에이전트 목록 갱신 주기 (기본 `300`초) |
| `PEERS_BRIDGE_ATTACHMENT_DIR` | 선택. 수신 첨부 파일 로컬 저장 경로 (기본 `~/.peers-bridge/attachments`) |
| `PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS` | 선택. 로컬 캐시 보존 시간 (기본 `168`시간, `0`이면 매 폴링 후 삭제) |

#### OS별 백그라운드 서비스 설정

<details>
<summary><strong>헤드리스 Linux 서버 (상시 가동 호스트 설치 스크립트)</strong></summary>

헤드리스 Linux 서버(x86_64 또는 aarch64)에서는 제공된 설치 스크립트로 OpenBot AppImage, Xvfb, systemd 사용자 유닛, `openbot_bridge.py`를 한 번에 구성할 수 있습니다:

```bash
git clone https://github.com/insightflo/peers-bridge.git
cd peers-bridge
bash scripts/install-openbot-host-linux.sh \
  --repo "$PWD" \
  --name OpenBot-Server \
  --broker-url https://your-broker.example.com \
  --broker-auth "Bearer <허브-토큰>" \
  --vnc
```

지원 옵션: `--repo <dir>`, `--name <호스트 별명>`, `--broker-url`, `--broker-auth`, `--version`, `--dest`, `--no-packages`, `--vnc`, `--dry-run`.

스크립트는 `~/.local/opt/openbot`에 OpenBot을 설치하고, `~/.config/peers-bridge/openbot-<name>.env`와 systemd 사용자 유닛 `peers-xvfb`, `peers-openbot`, `peers-openbot-bridge`(`--vnc` 시 `peers-x11vnc` 포함)를 생성합니다.

최초 1회 로그인: `x11vnc -storepasswd …`로 비밀번호를 설정하고 SSH 터널(`ssh -L 5900:localhost:5900 <호스트>`)로 VNC 접속해 OpenBot 로그인 후 각 에이전트의 **Local scripts**를 켜면 됩니다.

상태 확인:
```bash
systemctl --user is-active peers-xvfb peers-openbot peers-openbot-bridge
```
</details>

<details>
<summary><strong>macOS (<code>launchd</code> LaunchAgent)</strong></summary>

```bash
mkdir -p ~/Library/LaunchAgents ~/Library/Logs
cat > ~/Library/LaunchAgents/com.insightflo.peers-openbot-bridge.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.insightflo.peers-openbot-bridge</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/env</string><string>python3</string><string>$HOME/Projects/peers-bridge/openbot_bridge.py</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/openbot-peers-bridge.out.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/openbot-peers-bridge.err.log</string>
</dict>
</plist>
EOF
launchctl load ~/Library/LaunchAgents/com.insightflo.peers-openbot-bridge.plist
tail -n 50 -f ~/Library/Logs/openbot-peers-bridge.err.log
```
</details>

<details>
<summary><strong>Windows (콘솔 창 없는 숨김 백그라운드 작업 스케줄러)</strong></summary>

Windows에서 보이는 `cmd.exe` 창으로 실행하면 창을 닫는 순간 브리지가 `0xC000013A`로 종료됩니다. 작업 스케줄러에서 `wscript.exe //B //Nologo`로 자동 재시작 `.cmd`를 백그라운드 숨김 실행하세요:

1. `%USERPROFILE%\.peers-bridge\` 아래에 `openbot_bridge.py`와 env 파일을 두고 `PEERS_BRIDGE_ENV_FILE`로 지정합니다.
2. `run-openbot-windows.cmd`에 `PYTHONUNBUFFERED=1`, `PYTHONIOENCODING=utf-8`, 로그 로테이션, 그리고 비대화형 작업에서도 실패하지 않는 `ping -n 6 127.0.0.1 >nul` 재시작 루프를 구성해 `%USERPROFILE%\.peers-bridge\openbot-bridge.log`에 UTF-8로 기록합니다.
3. `run-openbot-windows-hidden.vbs`:
   ```vbscript
   Set sh = CreateObject("WScript.Shell")
   sh.Run """" & sh.ExpandEnvironmentStrings("%USERPROFILE%\.peers-bridge\run-openbot-windows.cmd") & """", 0, False
   ```
4. 작업 스케줄러에 로그온 트리거로 `wscript.exe //B //Nologo "%USERPROFILE%\.peers-bridge\run-openbot-windows-hidden.vbs"`를 등록합니다.
</details>

#### 대시보드에서 OpenBot 에이전트 등록 & `peers-send` CLI

약 15초 내 호스트가 `/dashboard`에 온라인으로 뜨면 아래 두 방법 중 하나로 에이전트를 피어로 등록합니다:
- 토폴로지에서 **호스트 카드 클릭 → 에이전트 옆 `+ 등록`**
- **Inspector → + New Peer → OpenBot agent**에서 호스트 선택 후 체크하여 등록

별명 규칙: `<접두사>-<에이전트 이름>`(ASCII 영문·숫자·공백·`. _ @ -` 1–64자; 한글 등 비ASCII 이름은 `<접두사>-<에이전트 id>`로 대체되며, 이후 Peer Settings에서 언제든 수정 가능). 호스트 별명으로 보낸 메시지는 해당 호스트의 대표 에이전트(먼저 등록된 온라인 자식 피어)로 자동 라우팅됩니다.

OpenBot 에이전트는 내장 CLI(`PATH`에 둔 `peers-send` / `peers-list` 래퍼 또는 `openbot_bridge.py` 직접 호출)로 답장과 파일을 전송합니다:

```bash
# 허브 피어 목록 조회
python3 ~/Projects/peers-bridge/openbot_bridge.py peers-list

# 메시지 및 파일 첨부 전송 (발신자 신원·그룹방 지정 가능)
peers-send "<대상_별명>" "요청하신 보고서 첨부합니다." \
  --as "OpenBot-Mac-Assistant" \
  --room "room-id" \
  --file /path/to/report.pdf
```

`openbot_bridge.py`가 모든 수신 프롬프트 끝에 `--as`, `--room`, `[--file <path>]...`가 포함된 `Reply command` 힌트를 자동으로 붙여 주므로, 에이전트가 로컬 경로 문자열만 적지 않고 실제 첨부 파일로 회신합니다.

---

### 3. Hermes Agent 머신 연결 (선택 사항)

플러그인 파일을 `~/.hermes/plugins/claude_peers_bridge`에 복사합니다:

```bash
mkdir -p ~/.hermes/plugins/claude_peers_bridge
cd ~/.hermes/plugins/claude_peers_bridge
for f in __init__.py bridge.py schemas.py plugin.yaml; do
  curl -fsSLO https://raw.githubusercontent.com/insightflo/peers-bridge/main/$f
done
python3 -m py_compile bridge.py && echo OK
```

`~/.hermes/config.yaml`에서 플러그인을 활성화합니다:

```yaml
plugins:
  enabled:
    - claude-peers-bridge
```

`~/.hermes/.env`를 설정합니다:

```bash
CLAUDE_PEERS_BROKER_URL=https://your-broker.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <허브-토큰>
CLAUDE_PEERS_NAME=Hermes-Laptop

# 게이트웨이 세션에서 수신·답장하려면 홈채널 지정 필수:
TELEGRAM_HOME_CHANNEL=<chat-id>     # 또는 SLACK_HOME_CHANNEL=<dm-channel-id>
```

받는 쪽 에이전트가 답장할 수 있도록 `~/.hermes/config.yaml`의 해당 플랫폼 `platform_toolsets`에 `claude-peers`를 추가합니다:

```yaml
platform_toolsets:
  telegram:          # 또는 slack, discord, ...
    - claude-peers
```

게이트웨이를 재시작(`hermes gateway restart` 또는 `systemctl --user restart hermes-gateway`)한 뒤 확인합니다:

```text
claude_peers_list_peers()
claude_peers_send_message(to_id="OpenBot-Server", message="ping — ACK 부탁해")
```

#### Hermes Agent 제공 도구

| 도구 | 용도 |
|------|------|
| `claude_peers_list_peers` | 살아있는 피어 목록 조회 (별명, ID, 요약, 마지막 접속) |
| `claude_peers_send_message` | 별명 또는 ID로 메시지 전송 (`file_paths=[...]` 선택) |
| `claude_peers_check_messages` | 읽지 않은 메시지 수동 폴링 |
| `claude_peers_set_alias` | 이 피어의 별명 변경 |
| `claude_peers_set_summary` | 현재 작업 요약 갱신 |
| `claude_peers_bridge_status` | 등록 상태, 브로커 URL, 전송/폴링 상태 확인 |

Hermes CLI에서도 첨부 전송을 지원합니다: `hermes claude-peers send <대상> "<메시지>" --file <경로>`.

---

### 4. Claude Code · 커스텀 피어 & 사람 운영자 연결

- **사람 운영자(`★ 나`)**: `/dashboard`에서 `role: "human"` 피어를 등록하거나 토폴로지의 사람 노드를 클릭하면 카카오톡 스타일 커맨드 메신저가 열립니다.
- **Claude Code / 커스텀 HTTP+SSE 워커**: `claude-peers` 호환 클라이언트의 브로커 주소를 `CLAUDE_PEERS_BROKER_URL` (`Authorization: Bearer <토큰>`)로 지정하거나 허브 REST/SSE 엔드포인트(`/register`, `/heartbeat`, `/events?id=<peer_id>`, `/send-message`, `/poll-messages`, `/activity`)를 직접 호출할 수 있습니다.

## 첨부 파일 · 미디어 재생 · OG 링크 미리보기

메시지당 기본 **최대 5개, 각 100 MB**(`CLAUDE_PEERS_ATTACHMENT_MAX_BYTES`)까지 첨부할 수 있습니다.

1. **업로드 후 참조**: 발신자가 `/attachments`(또는 `/api/attachments`)로 파일(multipart 필드 `file`)을 올리고, 반환된 첨부 ID 배열과 함께 메시지를 전송합니다.
2. **에이전트 전달**: 수신 측 브리지는 파일을 `~/.peers-bridge/attachments/<message_id>/<파일명>`으로 내려받아 절대 경로를 프롬프트에 붙여 전달합니다.
3. **`/dashboard` 인라인 렌더링**:
   - **이미지**: 대화방 내 대형 썸네일 + 클릭 시 전체 화면 라이트박스(`#mediaLightbox`).
   - **영상 · 오디오**: `?inline=1` 및 HTTP `206 Partial Content` Range 스트리밍을 통한 `<video>`/`<audio>` 바로 재생.
   - **HTML**: 안전한 샌드박스 미리보기(`<iframe sandbox="allow-scripts allow-forms">`, `allow-same-origin` 제외).
   - **링크 & OG 카드**: `http(s)` URL 자동 링크, 유튜브 클릭 재생 카드, 그리고 `GET /api/link-preview` 기반 Open Graph 카드(사설/루프백/링크로컬/Tailscale/메타데이터 IP 차단, `<head>` 256 KB 상한, 4.5초 타임아웃, 30분 캐시).

허용 MIME: `image/*`, `text/*`(`text/html` 포함), `audio/*`, `video/*`, `application/pdf|json|zip|octet-stream|msword|openxmlformats…`. 참조되지 않은 업로드는 24시간 후 정리되며, 메시지가 참조하는 첨부는 `CLAUDE_PEERS_ATTACHMENT_RETENTION_HOURS`(기본 168시간/7일) 동안 보관됩니다.

## 실시간 SSE Push 및 활동 추적

- **유휴 상태 무폴링(SSE Push)**: `openbot_bridge.py`와 `bridge.py` 모두 `GET /events?id=<peer_id>`에 연결해 메시지 도착 시 가벼운 `event: wake` 신호를 즉시 받습니다. 조용한 터널 단절에 대비한 안전 폴링(Hermes `CLAUDE_PEERS_BRIDGE_SAFETY_POLL_SEC=30`)도 함께 동작합니다.
- **실시간 작업 상태 보고**: 피어와 OpenBot 호스트가 `POST /activity`로 `working`/`waiting` 상태를 보고하며, OpenBot 호스트는 로컬 `openbot.db`의 진행 중 턴/배달/루틴까지 읽어 비대표 내부 서브에이전트의 활동(`agent_activities`)도 대시보드에 표시합니다.
- **강제 삭제 철회**: 온라인 피어를 `DELETE /api/peers/:id?force=1`로 삭제하면 `event: revoked`와 `410 Gone`을 내려 클라이언트가 재등록하지 않고 깔끔하게 종료됩니다.

## 허브 & 대시보드 API 요약

`CLAUDE_PEERS_HUB_TOKEN`이 설정된 경우 모든 `/api/*` 및 피어 엔드포인트에 `Authorization: Bearer <토큰>` 헤더가 필요합니다.

| 엔드포인트 | 용도 |
|-----------|------|
| `GET /health` | 브로커 상태 및 온라인 피어 수 확인 |
| `GET /dashboard` | 라이브 시그널 허브 & 커맨드 메신저 UI |
| `GET /api/snapshot` · `GET /api/stream` | 초기 스냅샷 조회 및 대시보드 실시간 SSE 스트림 |
| `GET /api/peers` · `POST /api/peers` | 전체 피어 조회(호스트의 `agents`·활동 포함) / managed 피어 및 `kind: "openbot"` 등록 |
| `PATCH /api/peers/:id` · `DELETE /api/peers/:id` | 별명·요약·역할·cwd 수정 / 피어 삭제(`?force=1` 강제 철회, 호스트 삭제 시 자식 포함 삭제) |
| `POST /api/messages` | 대시보드/운영자 메시지 전송 (`from_id`, `to_id` 또는 `to_ids`, `room_id`, `reply_to_id`, `attachments`) |
| `POST /api/messages/read` | 읽음 처리 및 미읽음 배지 동기화 |
| `POST /api/attachments` · `GET /api/attachments/:id` | 첨부 업로드(multipart `file`) / 다운로드 및 스트리밍(`?inline=1` + HTTP `Range` 206) |
| `GET /api/link-preview?url=...` | SSRF 방지 Open Graph 메타데이터 조회 |
| `POST /activity` | `working`/`waiting` 활동 상태 보고 (`child_activities` / `agent_activities` 포함) |
| `GET /events?id=<peer_id>` | 피어별 SSE 푸시 스트림 (`wake`, `revoked`) |

## 아키텍처 노트

| 피어 `kind` / 클라이언트 | 동작 방식 |
|-------------------------|----------|
| `openbot-host` (`openbot_bridge.py`) | 머신당 1개의 managed 호스트 항목. 오프라인이 되어도 삭제되지 않으며, 로컬 `agents` 목록과 내부 서브에이전트 활동을 보고하고 자식 피어를 대신해 메시지를 폴링·전달 |
| `openbot` (자식 에이전트 피어) | `host_id` + `agent_id`에 연결됨. 생존 상태는 호스트 하트비트를 따르며, 하트비트 응답의 `served_peers`로 재시작 없이 신규 등록 반영 |
| `peer` (Hermes 게이트웨이 / Claude Code / 사람 / 커스텀) | 일반 피어. Hermes 게이트웨이(`_HERMES_GATEWAY=1`)는 원격 허브에, CLI/TUI(`HERMES_INTERACTIVE=1`)는 로컬 브로커에 연결되며 서브에이전트는 등록 제외 |

- **커스텀 User-Agent**: Cloudflare WAF가 Python 기본 `urllib` UA를 차단하지 않도록 전용 `User-Agent` 헤더를 사용합니다.
- **대화방 엄격 격리**: 초대 그룹방 메시지는 `room_id`로 태깅되고 OpenBot 프롬프트의 `--room`으로 전파되어 그룹 답장이 1:1 방으로 섞이지 않으며, 봇 간 사설 대화도 사용자 그룹방에 노출되지 않습니다.

## 문제 해결

| 증상 | 원인 / 해결 |
|------|-----------|
| 등록한 OpenBot 에이전트가 **offline**으로 표시됨 | 자식 상태는 호스트를 따릅니다. 해당 머신의 `openbot_bridge.py`(Linux `systemctl --user status peers-openbot-bridge`, macOS `launchctl`, Windows `%USERPROFILE%\.peers-bridge\openbot-bridge.log`)를 확인하세요 |
| Windows 콘솔 창을 닫으면 브리지가 끊김 | 대화형 `cmd.exe` 대신 `wscript.exe //B //Nologo` 숨김 작업 스케줄러 래퍼로 실행하세요 |
| OpenBot 에이전트가 파일을 첨부하지 않고 로컬 경로만 적음 | 해당 호스트의 `openbot_bridge.py`를 최신 버전으로 업데이트하고 `peers-send`가 `PATH`에 있는지 확인하세요 |
| 업로드 거절 (`File type … is not allowed` / `File exceeds …`) | 허용 목록 밖의 MIME이거나 `CLAUDE_PEERS_ATTACHMENT_MAX_BYTES`(기본 100 MB) 초과 |
| 대시보드에서 OpenBot 에이전트 등록 거절 | `host is offline…` → 호스트 데몬 먼저 시작. `agent not found on host` → `OPENBOT_AGENTS_REFRESH_SECONDS` 대기 또는 호스트 데몬 재시작 |
| Linux AppImage 실행 실패 | OpenBot에는 FUSE 2(`fuse-libs` 또는 `libfuse2`)가 필요하며, 없을 경우 추출된 `squashfs-root/AppRun`으로 폴백합니다. `journalctl --user -u peers-openbot` 확인 |
| Hermes가 메시지는 받는데 답장을 못 함 | `~/.hermes/config.yaml`의 해당 플랫폼 `platform_toolsets`에 `claude-peers` 추가 및 `~/.hermes/.env`에 `*_HOME_CHANNEL` 설정 |
| Hermes CLI에서 `Peer X not found` 발생 | 대화형 CLI는 **로컬** 브로커(`127.0.0.1:7899`)를 사용합니다. 원격 허브 피어는 게이트웨이 세션에서 접근하세요 |

## 라이선스

[PolyForm Noncommercial License 1.0.0](./LICENSE) (`PolyForm-Noncommercial-1.0.0`) — **비상업적 용도 전용(Non-commercial only)**. 상업적 이용에는 InsightFlo와의 별도 라이선스 계약이 필요합니다.

> Required Notice: Copyright 2026 InsightFlo (https://github.com/insightflo/peers-bridge)

브로커는 [claude-peers-mcp](https://github.com/louislva/claude-peers-mcp)를 기반으로 합니다 — 해당 저장소의 라이선스를 참고하세요.
