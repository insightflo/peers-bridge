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
      "name": "instabox-openbot01",
      "peer_id": "fjylcxmj",
      "peer_alias": "OpenBot-Instabox",
      "wake_method": "ssh",
      "ssh_host": "instabox-openbot01",
      "service_user": "openbot",
      "service_uid": 990,
      "service_name": "peers-openbot-bridge.service"
    }
  ]
}
```

- `wake_method: "ssh"` — `ssh_host`는 argv로만 전달되고 `-`로 시작하면 거부합니다.
  `service_name`이 있으면 `service_user`/`service_uid`/`service_name`을 엄격한
  정규식으로 검증한 뒤 `systemctl --user is-active|restart`를 실행하고, 생략 시
  어떤 SSH VM에서도 동작하는 `printf WAKE_OK` 프로브만 실행합니다(Codespaces/
  auto-stop VM처럼 부팅 시 서비스가 자동 시작되는 대상용).
- `wake_method: "http"` — 기본은 `https://`만 허용합니다(`file://` 항상 거부,
  `http://`는 `--allow-insecure-http` opt-in). `2xx` → `woken`, `429`/`503` +
  `Retry-After`/본문 쿨다운 → `cooldown_detected`, 그 외 오류는
  `60s → 120s → 240s → 480s → 600s` 상한 지수 백오프.
- 허브 인증은 `CLAUDE_PEERS_BROKER_URL`/`CLAUDE_PEERS_BROKER_AUTH`(`--env-file`)에서
  읽고, 토큰은 stdout/JSON/state 어디에도 남기지 않습니다.

## 빠른 명령

```bash
python3 scripts/vm_wake_watchdog.py --init-config ~/.config/peers-bridge/vm-wake-targets.json
python3 scripts/vm_wake_watchdog.py --once --json       # 1회 실행
python3 scripts/vm_wake_watchdog.py --once --dry-run --json   # 판단만 확인
python3 scripts/vm_wake_watchdog.py --status --json     # 저장 상태 확인
```

종료 코드: 정상 `0`, `--strict-exit` 시 wake 오류 `1`, 설정 오류 `2`.

## macOS launchd (60초 주기)

`~/Library/LaunchAgents/com.peers.vm-wake-watchdog.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.peers.vm-wake-watchdog</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/env</string><string>python3</string>
    <string>/Users/me/Projects/peers_bridge/scripts/vm_wake_watchdog.py</string>
    <string>--once</string><string>--json</string>
  </array>
  <key>StartInterval</key><integer>60</integer><key>RunAtLoad</key><true/>
</dict></plist>
```

`launchctl unload` 후 `launchctl load ~/Library/LaunchAgents/com.peers.vm-wake-watchdog.plist`.

## Linux systemd timer (60초 주기)

`~/.config/systemd/user/vm-wake-watchdog.service`:

```ini
[Unit]
Description=peers-bridge VM wake watchdog
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 %h/Projects/peers_bridge/scripts/vm_wake_watchdog.py --once --json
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

## 문제 해결

`action=invalid_config`는 검증 실패이니 `--status --json`으로 타깃 요약을 확인하고,
`cooldown_wait`/`backoff_wait`는 `remaining_seconds`만큼 기다리면 됩니다.
