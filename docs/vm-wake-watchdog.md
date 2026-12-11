# VM Wake Watchdog (다중 클라우드 VM 절전 자동 기상)

`scripts/vm_wake_watchdog.py`는 **하나의 설정 파일로 여러 클라우드 VM/샌드박스**의
절전(sleep)·자동 중지(auto-stop)·쿨다운(cooldown)을 감시하다가 필요할 때만 안전하게
깨우는 운영용 워치독입니다. Instabox, Fly.io auto-stop, GitHub Codespaces,
Render/Modal/E2B, 직접 운영하는 절전 VM처럼 "SSH로 접근 가능하고 준비까지 시간이
걸리는" 대상이면 무엇이든 붙일 수 있습니다. 기존 `scripts/instabox_wake_watchdog.py`는 그대로 유지되며, 이
스크립트는 같은 패턴을 provider-agnostic + 멀티 타깃으로 일반화한 추가 도구입니다
(Python 3.9+ 표준 라이브러리만 사용).

## 핵심 정책: 제로 바이패스(Zero Bypass)

한 tick에서 wake probe는 아래 조건을 모두 만족할 때만 나갑니다.

1. 허브에서 `status == "online"` 이고 `backend_status != "degraded"`
   → `already_online`, **probe 0회**, 저장된 쿨다운/백오프 즉시 해제.
2. `now < cooldown_until` → `cooldown_wait`, **probe 0회**.
   제공자가 준 쿨다운을 앞당겨 우회하지 않습니다.
3. `now < next_retry_at`(에러 백오프 / wake 후 grace) → `backoff_wait`, **probe 0회**.
4. 위 셋에 걸리지 않을 때만 SSH 또는 HTTP wake를 수행합니다.

쿨다운 파싱은 아래 표기를 모두 인식하고, 파싱된 만료 시각에 타깃별
`wake_buffer_seconds`(기본 20초)를 더해 여유를 둡니다.

- 절대 ISO-8601: `can wake again at`, `available at`, `retry after`, `cooldown until`,
  `resumes at`, `unlocks at` (+ `Z`, 소수점 초, `±HH:MM`/`±HHMM`)
- 상대 시간: `retry in 15 minutes`, `cooling down for 300s`, `try again in 2h`
- HTTP `Retry-After`: 초 단위 또는 RFC-7231 HTTP-date

허브 조회는 tick당 **정확히 1회**입니다(`POST <hub>/list-peers`, 404/405일 때만
`GET /api/snapshot` 폴백). 타깃 A가 쿨다운/에러여도 B의 기상을 막지 않으며, 상태는
`targets[name]` 하위에 격리 저장됩니다.

## 설정 파일

설정은 `~/.config/peers-bridge/vm-wake-targets.json`, 상태는
`~/.peers-bridge/vm-wake-watchdog-state.json`(원자적 `0600` 쓰기, `<state>.lock` 비차단
`flock`, 경합 시 `locked_skip`)입니다.

```json
{
  "defaults": {
    "wake_buffer_seconds": 20, "post_wake_grace_seconds": 45,
    "ssh_timeout_seconds": 12, "http_timeout_seconds": 15
  },
  "targets": [
    {
      "name": "my-linux-box",
      "peer_alias": "My-Linux-Box",
      "wake_method": "ssh",
      "ssh_host": "my-linux-box",
      "service_manager": "systemd",
      "service_user": "peers",
      "service_uid": 1000,
      "service_name": "peers-bridge.service"
    },
    {
      "name": "my-windows-pc",
      "peer_alias": "My-Windows-PC",
      "wake_method": "ssh",
      "ssh_host": "my-windows-pc",
      "service_manager": "windows_task",
      "windows_task_name": "OpenBotPeersBridge"
    },
    {
      "name": "my-mac-mini",
      "peer_alias": "My-Mac-Mini",
      "wake_method": "ssh",
      "ssh_host": "my-mac-mini",
      "service_manager": "launchd",
      "service_name": "com.example.openbot-peers-bridge"
    },
    {
      "name": "http-webhook",
      "wake_method": "http",
      "wake_url": "https://hub.example.com/api/wake",
      "wake_http_method": "POST"
    }
  ]
}
```

`python3 scripts/vm_wake_watchdog.py --init-config <path>`는 위와 동일한 4가지
패턴(전부 `"enabled": false`)의 공용 시작 템플릿을 씁니다. 실제 호스트명·피어
ID·사용자명은 들어 있지 않으니 그대로 복사해 값을 바꿔 쓰면 됩니다.

- `wake_method: "ssh"` — `ssh_host`는 argv로만 전달되고 `-`로 시작하면 거부합니다.
  `service_manager`가 복구 방식을 결정합니다(생략 시 `service_name`이 있으면
  `systemd`, 없으면 `none`).
- `wake_method: "http"` — 기본은 `https://`만 허용합니다(`file://` 항상 거부,
  `http://`는 `--allow-insecure-http` opt-in). `2xx` → `woken`, `429`/`503` +
  `Retry-After`/본문 쿨다운 → `cooldown_detected`, 그 외 오류는
  `60s → 120s → 240s → 480s → 600s` 상한 지수 백오프.
- 허브 인증은 `CLAUDE_PEERS_BROKER_URL`/`CLAUDE_PEERS_BROKER_AUTH`(`--env-file`)에서
  읽고, 토큰은 stdout/JSON/state 어디에도 남기지 않습니다.

## 크로스 OS 서비스 복구 (`service_manager`)

허브에서 피어가 **offline**인데 머신 자체는 켜져 있고 **봇 브리지 서비스만 죽은**
경우를 OS별로 자동 복구합니다. 모든 값은 엄격한 allow-list 정규식으로 검증하고
(따옴표·`;`·백틱·`$`·`|`·`&`·`<`·`>`·개행·`..` 거부), Windows는 PowerShell
`-EncodedCommand`(UTF-16LE Base64)로만 실행하므로 `cmd.exe` 메타문자 주입이
원천적으로 불가능합니다.

| `service_manager` | 대상 | 사용하는 필드 | 복구 동작 |
| --- | --- | --- | --- |
| `systemd` | Linux | `service_name`, 선택 `service_user`/`service_uid` | `systemctl --user is-active` 확인 후 `restart` |
| `windows_task` | Windows PC/Server | `windows_task_name` (또는 `service_name` 별칭) | 예약 작업 상태 + `peers` 프로세스 확인 후 `Start-ScheduledTask` |
| `launchd` | macOS | `service_name`(라벨), 선택 `service_uid` | `launchctl print` 확인 후 `launchctl kickstart -k` |
| `none` | 모든 OS | — | 부팅 시 자동 시작되는 대상용 `printf WAKE_OK` 프로브 |

### Linux — `systemd --user`

```json
{"service_manager": "systemd", "service_name": "peers-bridge.service"}
```

`service_user`/`service_uid`를 생략하면 SSH 접속 사용자 그대로 `systemctl --user`를
실행합니다(`sudo`·sudoers 설정 불필요, `XDG_RUNTIME_DIR`은 `/run/user/$(id -u)`
기본값 사용). 다른 사용자의 유닛을 깨워야 할 때만 `service_user`+`service_uid`를
지정하며, 이때는 `sudo -n -u ... env XDG_RUNTIME_DIR=/run/user/<uid>`를 씁니다.

### Windows — 예약 작업(Scheduled Task)

```json
{
  "service_manager": "windows_task",
  "ssh_host": "my-windows-pc",
  "windows_task_name": "OpenBotPeersBridge"
}
```

Windows OpenSSH 서버가 켜져 있고 `ssh my-windows-pc`가 키 인증으로 붙는다고 가정합니다.
작업은 사용자 로그온 시 자동 시작하도록 만들고, 실패 시 자동 재시작 횟수를 지정합니다
(관리자 PowerShell):

```powershell
$action  = New-ScheduledTaskAction -Execute 'C:\Tools\peers\peers.exe' `
           -Argument 'bridge --hub https://hub.example.com'
$trigger = New-ScheduledTaskTrigger -AtLogOn
$set     = New-ScheduledTaskSettingsSet -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName 'OpenBotPeersBridge' -Action $action `
  -Trigger $trigger -Settings $set -RunLevel Limited -Force
Start-ScheduledTask -TaskName 'OpenBotPeersBridge'
```

### macOS — LaunchAgent(`launchd`)

```json
{
  "service_manager": "launchd",
  "ssh_host": "my-mac-mini",
  "service_name": "com.example.openbot-peers-bridge"
}
```

`~/Library/LaunchAgents/com.example.openbot-peers-bridge.plist`의 `Label`과
`service_name`이 같아야 하며, `KeepAlive`로 죽으면 바로 재시작되게 둡니다.
`service_uid`를 생략하면 접속 사용자의 `$(id -u)` GUI 도메인을 사용합니다.

```xml
<key>Label</key><string>com.example.openbot-peers-bridge</string>
<key>ProgramArguments</key><array>
  <string>/usr/local/bin/peers</string>
  <string>bridge</string><string>--hub</string><string>https://hub.example.com</string>
</array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
```

### 단일 타깃 CLI 편의 모드

```bash
# Windows: 작업 이름은 --service-name 별칭 또는 --windows-task-name
python3 scripts/vm_wake_watchdog.py --once --json \
  --ssh-host my-windows-pc --service-manager windows_task \
  --windows-task-name OpenBotPeersBridge

# macOS
python3 scripts/vm_wake_watchdog.py --once --json \
  --ssh-host my-mac-mini --service-manager launchd \
  --service-name com.example.openbot-peers-bridge

# Linux 단일 사용자(no sudo)
python3 scripts/vm_wake_watchdog.py --once --json \
  --ssh-host my-linux-box --service-manager systemd --service-name peers-bridge.service
```

### English quick reference

`vm_wake_watchdog.py` recovers a peers-bridge service that stopped while the
host is still up. Pick `service_manager` per target:

- `systemd` (Linux): set `service_name` (e.g. `peers-bridge.service`). Omit
  `service_user`/`service_uid` to run `systemctl --user` as the SSH user with
  no sudo; set them only to wake another user's unit.
- `windows_task` (Windows): set `windows_task_name` (or the `service_name`
  alias) to the Scheduled Task name, e.g. `OpenBotPeersBridge`. The watchdog
  checks the task state plus the `peers` process, then calls
  `Start-ScheduledTask` inside a Base64 UTF-16LE PowerShell
  `-EncodedCommand`, so no shell metacharacter from config is ever parsed.
- `launchd` (macOS): set `service_name` to the LaunchAgent label, e.g.
  `com.example.openbot-peers-bridge`. It checks `launchctl print` and calls
  `launchctl kickstart -k`; `service_uid` defaults to `$(id -u)`.
- `none`: bare `printf WAKE_OK` probe for hosts that start the bridge at boot
  (cloud auto-stop VMs, Codespaces, sleeping sandboxes).

CLI equivalents:

```bash
python3 scripts/vm_wake_watchdog.py --once --json --ssh-host <host> \
  --service-manager windows_task --windows-task-name <task>
python3 scripts/vm_wake_watchdog.py --once --json --ssh-host <host> \
  --service-manager launchd --service-name <label>
python3 scripts/vm_wake_watchdog.py --once --json --ssh-host <host> \
  --service-manager systemd --service-name <unit>
```

Everything is stdlib-only Python 3.9+. Install the watchdog itself as a
macOS LaunchAgent, a Linux `systemd --user` timer, or a Windows Scheduled
Task repeating every 1–5 minutes (see below).

## 빠른 명령

```bash
python3 scripts/vm_wake_watchdog.py --init-config ~/.config/peers-bridge/vm-wake-targets.json
python3 scripts/vm_wake_watchdog.py --once --json       # 1회 실행
python3 scripts/vm_wake_watchdog.py --once --dry-run --json   # 판단만 확인
python3 scripts/vm_wake_watchdog.py --status --json     # 저장 상태 확인
python3 scripts/vm_wake_watchdog.py --once --json --ssh-host my-windows-pc \
  --service-manager windows_task --windows-task-name OpenBotPeersBridge
```

종료 코드: 정상 `0`, `--strict-exit` 시 wake 오류 `1`, 설정 오류 `2`.

## 워치독 자체 설치 (macOS launchd, 60초 주기)

`~/Library/LaunchAgents/com.peers.vm-wake-watchdog.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.peers.vm-wake-watchdog</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/env</string><string>python3</string>
    <string>/Users/yourname/peers-bridge/scripts/vm_wake_watchdog.py</string>
    <string>--once</string><string>--json</string>
  </array>
  <key>StartInterval</key><integer>60</integer><key>RunAtLoad</key><true/>
</dict></plist>
```

`launchctl unload` 후 `launchctl load ~/Library/LaunchAgents/com.peers.vm-wake-watchdog.plist`.

## 워치독 자체 설치 (Linux systemd timer, 60초 주기)

`~/.config/systemd/user/vm-wake-watchdog.service`:

```ini
[Unit]
Description=peers-bridge VM wake watchdog
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 %h/peers-bridge/scripts/vm_wake_watchdog.py --once --json
```
`~/.config/systemd/user/vm-wake-watchdog.timer`:

```ini
[Unit]
Description=Run peers-bridge VM wake watchdog every 60s
[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
[Install]
WantedBy=timers.target
```

```bash
systemctl --user daemon-reload
systemctl --user enable --now vm-wake-watchdog.timer
loginctl enable-linger "$USER"   # 로그인 세션 없이도 계속 실행
```

데몬 모드(`--daemon --interval 60`)도 같은 로직을 루프로 돌리며 `SIGINT`/`SIGTERM`에
안전하게 종료합니다. 타이머와 데몬을 동시에 돌려도 `flock` 덕분에 중복 tick은
`locked_skip`으로 건너뜁니다.

## 워치독 자체 설치 (Windows Scheduled Task, 1–5분 주기)

관리자 PowerShell에서 1분마다 `--once`를 도는 작업을 등록합니다.

```powershell
$py = 'C:\Python312\python.exe'
$script = 'C:\Tools\peers-bridge\scripts\vm_wake_watchdog.py'
$action  = New-ScheduledTaskAction -Execute $py -Argument "`"$script`" --once --json"
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
           -RepetitionInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName 'PeersVmWakeWatchdog' -Action $action `
  -Trigger $trigger -RunLevel Limited -Force
```

`--once` + `flock` 조합이므로 타이머·데몬·작업이 겹쳐도 중복 tick은 안전하게
건너뜁니다. 허브 URL/토큰은 사용자 환경 변수(`CLAUDE_PEERS_BROKER_URL`,
`CLAUDE_PEERS_BROKER_AUTH`)나 `--env-file`로 넣고, 토큰은 로그에 남지 않습니다.

## 문제 해결

`action=invalid_config`는 검증 실패이니 `--status --json`으로 타깃 요약을 확인하고,
`cooldown_wait`/`backoff_wait`는 `remaining_seconds`만큼 기다리면 됩니다.
