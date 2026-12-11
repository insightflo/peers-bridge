# `get-bb/bb` (MIT) 패턴 도입 아키텍처 로드맵

> **Status**: Living Architecture Roadmap (Baseline: `v0.8.9`, commit `95f60e3`)
> **Attribution**: 본 로드맵의 프로토콜·상태 머신·UX 패턴 일부는 [`get-bb/bb`](https://github.com/get-bb/bb) 프로젝트의 공개 설계를 참고하여 `peers-bridge`의 Go + Bun 아키텍처에 맞게 재해석·포팅합니다.
>
> **MIT License Notice (`get-bb/bb`)**:
> `Copyright (c) 2026 Michael Yong` — Licensed under the MIT License.
> 본 저장소는 업스트림 바이너리나 Node 패키지를 직접 번들하지 않고, MIT 라이선스 고지를 유지한 상태에서 Go/TypeScript 네이티브 구현으로 패턴을 도입합니다.

---

## 1. License & Reuse Matrix (직접 참고·포팅 vs 비채택)

`peers-bridge`는 **단일 크로스컴파일 Go 바이너리(`peers`) + Bun 단일 허브(`broker.remote-hub.ts`) + 모바일 우선 멀티봇 채팅(PWA/Flutter)** 구조를 핵심 정체성으로 유지합니다. 따라서 `get-bb/bb`에서 검증된 프로토콜·턴 제어·UX 패턴만 선별 포팅하고, 데스크톱·Node 런타임 결합 계층은 채택하지 않습니다.

| 영역 | `get-bb/bb` 출처 / 패턴 | 결정 | `peers-bridge` 적용 방식 및 근거 |
| --- | --- | --- | --- |
| ACP 브리지 | `packages/provider-bridge-acp` | **포팅** | `internal/connect`에 순수 Go JSON-RPC 2.0 line-delimited stdio 어댑터(`peers connect --acp`) 구현 |
| 턴 상태 머신 | `packages/domain/src/thread-lifecycle.ts` (`THREAD_LIFECYCLE`) | **포팅** | `pending → starting → active → held → stopping → idle/error` 명시적 턴 전이 모델 도입 |
| 취소·델타·조향 | `provider-bridge-protocol` (`notifications/cancelled`, `thread/delta`, `Held Turn` + `steer`) | **포팅** | 승인 취소 시 미응답 자동 정리, 50ms 텍스트 델타 배칭, 실행/보류 턴 실시간 조향(`steer`) |
| 프로바이더 탐지 | 30s cached CLI status probe | **포팅** | 로컬 CLI/에이전트 상태 프로브 결과를 30초 TTL 캐시해 반복 `exec` 부하 제거 |
| 대화 제어 UX | `side-chat`, `bulk-reply`, `scheduled-send` | **참고 구현** | 외부 플러그인 없이 웹/모바일 코어 UX(스레드 분기, 다중 방 일괄 응답, 예약 전송)로 내재화 |
| 데스크톱 셸 | Electron shell | **비채택** | 모바일 우선 멀티봇 채팅(Flutter/PWA) 및 경량 웹 대시보드(`dashboard.html`) 아키텍처 유지 |
| Node 호스트 데몬 | `node-pty`, `better-sqlite3` | **비채택** | 단일 Go 바이너리(`cmd/peers`) + Bun 내장 `bun:sqlite`로 네이티브 의존성·배포 복잡도 최소화 |
| 플러그인 마켓플레이스 | 서드파티 런타임 플러그인 로더 | **비채택** | 공급망 리스크와 단일 바이너리 배포 단순성 보호를 위해 검증된 기능만 코어에 선별 통합 |

---

## 2. Phase 0 — Shipped in `v0.8.9` (Baseline)

`v0.8.9`(`main`)에 이미 반영된 **Universal Common Core** 계층이 이후 모든 `bb` 패턴 도입의 공통 기반입니다. 기존 `connect.Handler`와 `Daemon` 계약을 깨지 않고 OpenBot, GrokBot, Hermes, Herdr, CLI 어댑터가 아래 4개 컴포넌트를 공유합니다.

| 컴포넌트 | 구현 위치 | 역할 및 핵심 불변식 |
| --- | --- | --- |
| `RoomContextTracker` | `internal/connect/roomctx.go` | 방 스코프(`direct:`, `grp:`, `task:`, `peer:`, `all`) 분류, `room_goal` 추출 및 방 전환 컨텍스트 헤더 가드 |
| `ActivityStreamer` | `internal/connect/activity_stream.go` | 25초 주기 Lease 기반 `working`/`idle` 송출(`waiting` 금지), `ChildActivityBatchSender` 단일 `POST /activity` 배치 전송 |
| `AsyncDispatcher` | `internal/connect/async_dispatch.go` | 방별 FIFO 큐, 교차 방 동시성 상한(`DefaultAsyncMaxConcurrentRooms = 6`), 즉시 확인(`DefaultAsyncAckDelay = 2500ms`), 비차단 수신 및 `task:#N` 자동 분리 |
| `WrapHandlerWithCommonCore` | `internal/connect/core_middleware.go` | 위 3개 계층을 `CoreMiddleware`로 합성해 어댑터 구현체 수정 없이 일괄 주입 |

- **진입점 배선 (`cmd/peers/main.go`)**: `wrapConnectHandler`와 `connectHostHooksWithCore`가 모든 어댑터 핸들러에 공통 미들웨어를 연결합니다.
- **안전한 기본값**: `AsyncReceptionConfigFromEnv()`는 `PEERS_ASYNC_RECEPTION`과 `PEERS_AUTO_SPLIT_TASK`의 기본값을 `false`로 유지해 기존 동기 동작과 100% 호환됩니다.

---

## 3. Phase 1 — Planned / Active Parallel Tracks (Target `v0.8.10`)

> **진행 상태 안내**: 아래 Track A·Track B는 **`v0.8.10` 목표의 계획/진행 중인 병렬 트랙(Planned / In-Progress Sibling Tracks)**이며, **본 문서 커밋(`feat/bb-roadmap-doc`) 시점에는 아직 `main`에 머지되지 않았습니다.**

| 트랙 | 대상 계층 | 핵심 프로토콜 / API | 상태 (현 커밋 기준) |
| --- | --- | --- | --- |
| **Track A** | Hub (`broker.remote-hub.ts`) + Web/Mobile | `status='cancelled'`, `POST /approvals/:id/cancel`, `POST /api/approvals/:id/cancel`, SSE | Planned / In-Progress (미머지) |
| **Track B** | Go CLI (`cmd/peers`, `internal/connect`) | `peers connect --acp`, JSON-RPC 2.0 stdio (`initialize`, `session/*`), `WrapHandlerWithCommonCore` | Planned / In-Progress (미머지) |

### Track A — Approval & Unanswered Auto-Cancellation
- **참고 패턴**: `bb` `provider-bridge-protocol`의 `notifications/cancelled` 취소 전파 모델.
- **허브 API 및 상태 확장** (`broker.remote-hub.ts`):
  - `human_approvals.status`에 `cancelled` 상태 추가(기존 `pending` / `approved` / `rejected` 유지).
  - `POST /approvals/:id/cancel` 및 `POST /api/approvals/:id/cancel` 엔드포인트 신설, 성공 시 SSE 브로드캐스트로 웹/모바일 승인 카드 즉시 갱신.
  - 승인 취소, TTL 만료, 또는 요청 봇 연결 해제 시 연계된 미응답(unanswered) 추적 항목과 대기 배지를 자동 정리해 orphan 카드 누적 차단.
- **어댑터 연동**: 대기 중이던 봇이 취소 이벤트를 수신하면 현재 승인 대기 컨텍스트를 해제하고 방 큐를 정상 복귀시킵니다.

### Track B — Standard ACP Go Adapter (`peers connect --acp`)
- **참고 패턴**: `get-bb/bb`의 `packages/provider-bridge-acp` 표준 ACP 클라이언트 구조.
- **전송 계층 및 메서드**:
  - 순수 Go JSON-RPC 2.0 line-delimited stdio 클라이언트: `initialize`, `session/new`, `session/prompt`, `session/update`, `session/cancel`.
  - 외부 Node 런타임 없이 단일 `peers` 바이너리 서브커맨드(`peers connect --acp`)로 ACP 호환 에이전트를 직접 구동합니다.
- **세션 격리 및 코어 통합**:
  - `room_id` 단위 ACP 세션 격리 매핑(`session/new` per room)으로 방 간 문맥 혼선 차단.
  - `WrapHandlerWithCommonCore` 미들웨어에 직결해 `RoomContextTracker`, `ActivityStreamer`, `AsyncDispatcher`를 즉시 재사용합니다.

---

## 4. Phase 2 — Held Turn & Live Steering

`AsyncDispatcher`의 방별 FIFO 직렬화만으로는 긴 작업 중 사용자의 중간 방향 수정이나 승인 대기 상태를 유연하게 처리하기 어렵습니다. Phase 2에서는 `bb`의 `THREAD_LIFECYCLE`과 `Held Turn + steer` 모델을 브로커·어댑터 턴 수명주기에 도입합니다.

```mermaid
stateDiagram-v2
    [*] --> pending: enqueue message
    pending --> starting: acquire room slot
    starting --> active: turn started
    starting --> error: init failed
    active --> held: wait approval or input
    held: held (mainRun=idle)
    active --> active: steer injected
    held --> active: steer or approval resumed
    active --> stopping: cancel or timeout
    held --> stopping: cancel or expiry
    active --> idle: turn completed
    stopping --> idle: cleanup done
    stopping --> error: stop failed
    idle --> [*]
    error --> [*]
```

### `bb` 패턴 → `peers-bridge` 매핑
| 개념 | `bb` 기준 원형 | `peers-bridge` 적용 설계 |
| --- | --- | --- |
| **Held Turn** | `held` (`mainRun=idle`) | 승인(`human_approvals`) 또는 후속 입력 대기 시 실행 슬롯(`MaxConcurrentRooms`)을 해제해 교차 방 고갈을 막고, 응답 도착 시 동일 턴 컨텍스트로 즉시 재개 |
| **Live Steering** | `steer` inline routing | `active`·`held` 턴에 새 인간 지시가 도착하면 FIFO 대기열 뒤에서 블로킹하지 않고 진행 중인 턴으로 라우팅(ACP: `session/cancel` 후 문맥 유지 재프롬프트, 네이티브 백엔드: 인라인 주입) |
| **50ms Text Batching** | `thread/delta` coalescing | `thread/delta` / ACP `session/update` 토큰 조각을 **50ms 윈도우로 병합**해 전송하여 SSE 프레임 폭주와 모바일 리렌더 부하 억제 |

### 전이 안전장치
- **단일 소유권**: 방(`room_id`)당 동시에 `active` 상태인 메인 턴은 최대 1개로 제한하며, `held` 전환 시에만 교차 방 세마포어를 반환합니다.
- **종료 보장**: `stopping` 상태에서 유예 시간 초과 시 강제 정리 후 `error`로 전이하고, `ActivityStreamer` Lease를 반드시 `idle`로 회수합니다.
- **배칭 플러시**: 50ms 타이머 만료뿐 아니라 턴 완료(`idle`), `held` 진입, `stopping` 전이 직전에도 잔여 텍스트 버퍼를 즉시 플러시해 출력 유실을 방지합니다.

---

## 5. Phase 3 — UX & Multi-route Failover

### 5.1 Multi-route Failover (30s Session-Preserving Probe)
모바일·원격 클라이언트가 단일 네트워크 경로 장애 시에도 대화를 끊지 않도록 아래 우선순위로 **30초 주기 세션 보존 프로브(30s session-preserving probe)**를 수행합니다.

| 우선순위 | 경로 | 용도 및 절체 규칙 |
| --- | --- | --- |
| 1 | **Tunnel** (Cloudflare Tunnel / 원격 HTTPS) | 외부 망 기본 진입점; 연속 헬스 실패 시 하위 경로로 자동 폴백 |
| 2 | **Tailscale Serve** | 동일 Tailnet 내 암호화 직결; 저지연·안정성 우선 승격 |
| 3 | **LAN** (로컬 네트워크 직결) | 동일 Wi-Fi/사내망 최소 지연 경로; 가용 시 무중단 승격 |

- 경로 전환 시 `peer_id`, 커서(`last_event_id`), SSE 구독 상태를 유지해 메시지 유실이나 중복 수신 없이 세션을 이어갑니다.
- 프로브 실패·복구 시 짧은 히스테리시스(연속 성공/실패 기준)를 적용해 경계 네트워크 환경에서의 경로 플래핑(flapping)을 방지합니다.

### 5.2 Chat Control UX (`bb` 플러그인 패턴의 코어 내재화)
- **`side-chat` (Thread Fork)**: 원본 방의 흐름을 오염시키지 않고 특정 메시지에서 분기 스레드를 열어 탐색·검증한 뒤, 확정된 요약만 원 방으로 환류합니다.
- **`bulk-reply` (Multi-room Dispatch)**: 여러 방 또는 다수 봇에 동일 지시·응답을 일괄 송출하고 각 대상의 처리 상태를 단일 뷰에서 집계합니다.
- **`scheduled-send`**: 지정 시각 또는 조건에 맞춘 예약 전송 기능으로, 기존 브로커 루틴/잡 파이프라인과 자연스럽게 통합합니다.

### 5.3 30s Cached CLI / Provider Status Probe
- 로컬 CLI·프로바이더 바이너리의 설치 여부, 버전, 인증 상태를 **30초 TTL 메모리 캐시**로 유지합니다.
- 대시보드·모바일 상태 폴링이나 `peers connect` 진단 요청이 집중되어도 반복 서브프로세스 스폰을 차단해 CPU 스파이크와 지연 편차를 방지합니다.
- 사용자가 명시적으로 새로고침(manual refresh)을 요청하거나 어댑터 프로세스가 비정상 종료된 경우에만 캐시를 즉시 무효화해 재탐지합니다.

---

## 6. DB & Core Zero-Breakage Invariants

Phase 1~3의 모든 변경은 아래 불변식과 검증 기준을 통과해야 `main`에 머지할 수 있습니다.

1. **Additive-Only SQLite & API**: `broker.remote-hub.ts`의 기존 테이블(`human_approvals`, `tasks`, `messages`, `peers`)에 대한 파괴적 마이그레이션(컬럼 삭제·타입 변경·`NOT NULL` 제약 강화)을 금지합니다. 신규 상태값(`cancelled`), 옵션 필드, 신규 엔드포인트(`/approvals/:id/cancel`)만 하위 호환 방식으로 추가합니다.
2. **`0.8.x` 클라이언트 하위 호환성**: 기존 OpenBot, GrokBot, Hermes, Herdr 어댑터와 `v0.8.x` 웹/모바일 클라이언트는 신규 JSON 필드나 SSE 이벤트 타입을 무시하고 무중단 동작해야 합니다(`AsyncReceptionConfig.Enabled` 기본값 `false` 등 opt-in 가드 유지).
3. **Common Core 계약 보존**: `connect.Handler` 및 `Daemon` 시그니처를 변경하지 않고 `WrapHandlerWithCommonCore`로 기능을 확장하며, `ActivityStreamer`는 브로커 규약에 따라 `working`/`idle` 상태만 송출합니다(`waiting` 송출 금지 — 2분 만료 및 태스크 리뷰 오전이 방지).
4. **런타임 경계 및 라이선스 준수**: 단일 Go 바이너리(`cmd/peers`) + Bun 허브(`broker.remote-hub.ts`)의 무의존성 배포 경계를 유지하고, `get-bb/bb` 패턴 도입 파일·문서에 MIT 출처 고지(`Copyright (c) 2026 Michael Yong`)를 일관되게 표기합니다.
5. **머지 전 최소 검증 게이트**:
   - Hub 변경 시: 기존 `v0.8.9` SQLite DB 파일 무마이그레이션 부팅 + 승인·미응답 회귀 테스트 통과.
   - Go 어댑터 변경 시: `go test ./internal/connect/... ./cmd/peers/...` 및 기존 어댑터 패리티 회귀 통과.
