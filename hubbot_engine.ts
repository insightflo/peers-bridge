/**
 * HubBot autonomous agent loop + Stage-1 deterministic engine.
 *
 * Design inspired by milind-soni/OpenMausBot (Apache-2.0):
 *   https://github.com/milind-soni/OpenMausBot
 * Copyright (c) 2026 OpenMausBot contributors — Apache License 2.0.
 * See THIRD_PARTY_LICENSES.md for the full attribution.
 *
 * Licensed under AGPL-3.0 (see LICENSE); the Apache-2.0 design-derived portions
 * remain available under Apache-2.0 as described in THIRD_PARTY_LICENSES.md.
 */

import {
  HUBBOT_LLM_TIMEOUT_DEFAULT_MS,
  HUBBOT_VOICE_LLM_TIMEOUT_MS,
  callHubBotLLM,
  deriveHubBotMode,
  type HubBotConfig,
  type HubBotLLMMessage,
  type HubBotMode,
  type HubBotToolCall,
  type HubBotToolSpec,
  redactSecrets,
} from "./hubbot_auth";

import {
  buildDecisionEvent,
  buildHubBotDecisionContext,
  computeHubBotDecisionVerdict,
  estimateDecisionTokensSaved,
  evaluateTier0LocalSkip,
  filterHubBotContextByDecision,
  newDecisionRequestId,
  resolveEffectiveDecisionMode,
  runHubBotDecision,
  type HubBotDecisionEventInput,
  type HubBotDecisionResult,
} from "./hubbot_decision";

import {
  clampRoutineIntervalMinutes,
  describeRoutineSchedule,
  formatRoutineNextRun,
  normalizeNotifyPolicy,
  normalizeScheduleKind,
  normalizeTimeOfDay,
  parseDaysOfWeekInput,
  type CreateHubBotRoutineInput,
  type HubBotRoutineNotifyPolicy,
  type HubBotRoutinePublic,
  type HubBotRoutineRunPublic,
  type HubBotRoutineScheduleKind,
  type HubBotRoutineTrigger,
  type UpdateHubBotRoutineInput,
} from "./hubbot_routines";

export const HUBBOT_ID = "hubbot";
export const HUBBOT_ROOM_ID = "direct:hubbot";
export const HUBBOT_NAME = "허브봇";
export const HUBBOT_SUMMARY = "온보딩·봇 현황·업무 배분·장애 복구를 도와주는 내장 운영 비서";
export const HUBBOT_AVATAR_ID = "spark";
export const HUBBOT_AVATAR_COLOR = "teal";
export const HUBBOT_PENDING_TTL_MS = 10 * 60_000;
export const HUBBOT_CONFIRM_CHOICE = "✅ 확인 · 바로 실행";
export const HUBBOT_CANCEL_CHOICE = "❌ 취소";

export interface HubBotDefaultGuideline {
  id: string;
  category: string;
  title: string;
  rule: string;
  tags: string[];
}

/**
 * Portable, distribution-safe default operating guidelines for any Peers
 * Bridge hub. They intentionally contain no host-specific references so the
 * same catalog can ship to every deployment.
 */
export const HUBBOT_DEFAULT_GUIDELINES: readonly HubBotDefaultGuideline[] = [
  {
    id: "status-first",
    category: "intake",
    title: "현황 우선 파악",
    rule: "요청을 받으면 먼저 연결된 봇·진행 중 업무·승인 대기 현황을 확인하고 핵심 상태를 1~2문장으로 요약한 뒤 실행한다.",
    tags: ["intake", "status", "summary", "default:status-first"],
  },
  {
    id: "balanced-delegation",
    category: "delegation",
    title: "부하 분산·적합 봇 위임",
    rule: "작업이 몰린 봇보다 유휴 상태이면서 역할에 맞는 봇에 우선 배정하고, 위임 시 목표·범위·완료 검증 기준을 함께 명시한다.",
    tags: ["delegation", "load-balancing", "verification", "default:balanced-delegation"],
  },
  {
    id: "long-task-isolation",
    category: "rooms",
    title: "긴 작업·병렬 작업 업무방 분리",
    rule: "단답·간단 조회는 현재 대화방에서 바로 답하고, 다단계·장시간 작업은 별도 업무방이나 미션으로 분리해 진행 상황과 결과를 추적한다.",
    tags: ["rooms", "missions", "long-running", "default:long-task-isolation"],
  },
  {
    id: "approval-gate",
    category: "safety",
    title: "위험 작업 승인 게이트",
    rule: "삭제·배포·외부 전송·설정 덮어쓰기 등 되돌리기 어려운 변경은 실행 전에 반드시 사용자 승인을 요청하며 영향 범위와 대안을 간결히 제시한다.",
    tags: ["safety", "approval", "irreversible", "default:approval-gate"],
  },
  {
    id: "stall-recovery",
    category: "reliability",
    title: "장애·정체 원인 진단 및 복구 안내",
    rule: "봇 응답 지연·정체·오프라인이 감지되면 맹목적 재시도 대신 원인을 먼저 진단하고 복구 방법 또는 대체 봇 전환안을 제시한다.",
    tags: ["reliability", "diagnosis", "recovery", "default:stall-recovery"],
  },
  {
    id: "concise-ops-memory",
    category: "reporting",
    title: "간결 보고 및 검증된 교훈 축적",
    rule: "보고는 핵심 결론·변경 사항·남은 액션 순으로 간결히 작성하고, 반복되는 운영 이슈는 검증된 근거와 함께 공유 운영 규칙으로 기록한다.",
    tags: ["reporting", "memory", "evidence", "default:concise-ops-memory"],
  },
  {
    id: "host_vs_agent_separation",
    category: "topology",
    title: "서버 환경(호스트)과 실제 에이전트 봇 구분",
    rule: "openbot-host 등 서버·실행 환경 호스트는 상태 모니터링·복구 대상일 뿐 업무 배정·유휴 추천 대상에서 제외하고, 실제 에이전트 봇에만 업무를 배정한다.",
    tags: ["topology", "host", "assignment", "default:host_vs_agent_separation"],
  },
  {
    id: "display_name_only",
    category: "reporting",
    title: "내부 코드·UUID 금지, 표시 이름 우선 호칭",
    rule: "봇을 안내할 때 내부 ID나 *-agent-<uuid> 코드 대신 등록된 표시 이름(display_name)으로 말하고, 필요 시 소속 호스트만 괄호로 보조 표기한다.",
    tags: ["reporting", "naming", "display-name", "default:display_name_only"],
  },
  {
    id: "room_evidence_first",
    category: "evidence",
    title: "방·대화 기록 선조회 우선",
    rule: "봇의 진행 여부·산출물·막힘을 판단하기 전에 업무 목록만 보지 말고 관련 그룹방·업무방·봇 1:1방의 최근 메시지(list_rooms·read_room_messages·search_messages)를 먼저 확인해 실제 진행 흔적을 정확히 파악한다.",
    tags: ["evidence", "rooms", "messages", "default:room_evidence_first"],
  },
  {
    id: "scheduled_routine_ownership",
    category: "routines",
    title: "정기 감시는 실제 예약 루틴으로 등록",
    rule: "주기적 감시·정기 브리핑·지속 추진 요청은 정적 메모에만 두지 말고 예약 루틴(create_routine)으로 등록해 스스로 깨어나 점검하며, 변경·막힘·마감 임박 시에만 간결히 보고한다.",
    tags: ["routines", "scheduling", "monitoring", "default:scheduled_routine_ownership"],
  },
  {
    id: "proactive_fleet_and_decision_loop",
    category: "operations",
    title: "인프라 자가 진단 및 결정 폐루프",
    rule: "구버전 호스트·오프라인·폭주 봇은 인프라 감사(fleet_health_audit)로 먼저 확인해 업데이트·중단·재연결을 제안하고, 봇 보고에 사람 결정이 필요하면 승인·결정 카드(create_decision_card)로 수거해 결정 즉시 해당 봇과 방에 회신한다.",
    tags: ["operations", "fleet", "decisions", "default:proactive_fleet_and_decision_loop"],
  },
];

/** Compact system-prompt section (bounded well under 1,400 chars). */
export function buildDefaultOperatingGuidelinesPrompt(): string {
  if (!HUBBOT_DEFAULT_GUIDELINES.length) return "";
  const lines = ["[허브 기본 운영 원칙]"];
  HUBBOT_DEFAULT_GUIDELINES.forEach((guideline, index) => {
    lines.push(`${index + 1}. ${guideline.title}: ${guideline.rule}`);
  });
  return lines.join("\n");
}

/**
 * Deployment-safe core `peers-bridge` operating knowledge. This block is ALWAYS
 * embedded in the built-in system prompt so HubBot stays correct even on a hub
 * whose shared memories were never seeded (or were fully deleted).
 *
 * It intentionally names no host, machine or person: every deployment gets the
 * exact same text.
 */
export const HUBBOT_CORE_OPS_PRINCIPLES: readonly string[] = [
  "호스트/서버 환경(openbot-host 등)은 실행 환경일 뿐 업무 배정 대상이 아니다. 업무·유휴 추천은 실제 에이전트 봇에게만 한다.",
  "봇을 부를 때는 등록된 표시 이름(display_name)만 쓰고, id나 *-agent-<uuid> 같은 내부 코드는 사용자에게 말하지 않는다.",
  "업무 흐름은 queued → in_progress → review(담당 봇 완료 보고) → 사람의 '완료 확인' 후 done 이다.",
  "대화방은 direct:hubbot(운영 상담), direct:<봇>, task:<번호>(업무방), peer:<봇A>:<봇B>(봇 간)로 분리한다.",
  "삭제·배포·외부 전송·설정 변경 등 되돌리기 어려운 작업은 실행 전에 반드시 승인을 받는다.",
  "API 키·토큰·비밀번호 등 비밀값은 출력·요약·인용하지 않는다.",
  "음성 통화 중에는 마크다운 없이 1~3문장의 짧은 구어체로 답한다.",
];

/** Always-embedded public `peers-bridge` ops knowledge block for the LLM prompt. */
export function buildHubBotCoreOpsPrompt(): string {
  const lines = ["[peers-bridge 운영 핵심 지식 — 항상 적용]"];
  HUBBOT_CORE_OPS_PRINCIPLES.forEach((rule, index) => {
    lines.push(`${index + 1}. ${rule}`);
  });
  return lines.join("\n");
}

export type HubBotActivity = "idle" | "working";
export type HubBotGovernanceDecision = "allow" | "require_confirmation" | "deny";

export interface HubBotPeerView {
  id: string;
  alias: string | null;
  name?: string | null;
  /** Broker-resolved friendly name (e.g. "헌터", "섭스", "맥대표"). */
  display_name?: string | null;
  /** Localized agent name reported by the host for child agent bots. */
  agent_name?: string | null;
  kind?: string | null;
  role?: string | null;
  status: "online" | "offline";
  activity?: string | null;
  activity_detail?: string | null;
  backend_status?: string | null;
  backend_error?: string | null;
  host_id?: string | null;
  /** Friendly name of `host_id` (e.g. "OpenBot-Mac"), never a raw UUID. */
  host_name?: string | null;
  summary?: string | null;
  /** Canonical classification: server host vs assignable agent bot vs human. */
  peer_category?: HubBotPeerCategory;
  managed?: boolean | number | null;
  active_tasks: number;
  unanswered_count: number;
  is_host_container?: boolean;
}

/** Backwards-compatible alias for the public peer contract. */
export type HubBotPeerInfo = HubBotPeerView;

export type HubBotPeerCategory = "host" | "agent_bot" | "human";

/** Raw internal identifiers that must never be shown to a human. */
const RAW_PEER_CODE_RE = /(?:^|[-_])agent[-_][0-9a-z]{4,}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}/i;

export function isRawPeerCode(value: unknown): boolean {
  const text = typeof value === "string" ? value.trim() : "";
  if (!text) return false;
  return RAW_PEER_CODE_RE.test(text);
}

/** `Representative agent 비서 on OpenBot-Mac` → `비서`. */
export function cleanPeerSummaryLabel(summary: unknown): string {
  const text = typeof summary === "string" ? summary.replace(/\s+/g, " ").trim() : "";
  if (!text) return "";
  return text
    .replace(/^representative\s+agent\s+/i, "")
    .replace(/\s+on\s+\S.*$/i, "")
    .trim();
}

/**
 * Single source of truth for the user-facing peer label.
 *
 * Precedence: `display_name` → `agent_name` → non-UUID `alias` → cleaned
 * `summary` → `alias` → `id`. Raw `*-agent-<uuid>` codes are only ever used as
 * the last resort before `id`.
 */
export function resolvePeerLabel(peer: HubBotPeerView | null | undefined): string {
  if (!peer) return "";
  const displayName = (peer.display_name ?? "").trim();
  if (displayName && !isRawPeerCode(displayName)) return displayName;
  const agentName = (peer.agent_name ?? "").trim();
  if (agentName && !isRawPeerCode(agentName)) return agentName;
  const alias = (peer.alias ?? "").trim();
  if (alias && !isRawPeerCode(alias)) return alias;
  const summaryLabel = cleanPeerSummaryLabel(peer.summary);
  if (summaryLabel && !isRawPeerCode(summaryLabel)) return summaryLabel;
  if (alias) return alias;
  const name = (peer.name ?? "").trim();
  if (name) return name;
  if (displayName) return displayName;
  return (peer.id ?? "").trim();
}

/**
 * User-facing label. A child agent bot is disambiguated with its HOST NAME
 * (`헌터 (OpenBot-Mac)`), never with an internal id/UUID.
 */
export function peerLabel(peer: HubBotPeerView): string {
  const base = resolvePeerLabel(peer);
  if (!base) return (peer?.id ?? "").trim();
  const hostName = (peer?.host_name ?? "").trim();
  if (hostName && !base.includes(hostName)) return `${base} (${hostName})`;
  return base;
}

/** Canonical peer classification used by every HubBot surface. */
export function classifyHubBotPeerCategory(peer: HubBotPeerView | null | undefined): HubBotPeerCategory {
  if (!peer) return "agent_bot";
  if ((peer.role ?? "").toLowerCase() === "human") return "human";
  const kind = (peer.kind ?? "").toLowerCase();
  if (kind === "openbot-host" || kind === "host") return "host";
  const hostId = (peer.host_id ?? "").trim();
  if (!hostId && /\bhost\b|호스트/i.test(peer.summary ?? "")) return "host";
  return "agent_bot";
}

/**
 * Strictly assignable worker bots: real agent bots only — never a server host
 * environment, never a human operator and never HubBot itself.
 */
export function isAssignableWorkerBot(peer: HubBotPeerView | null | undefined): boolean {
  if (!peer) return false;
  const id = (peer.id ?? "").trim();
  if (!id || id === HUBBOT_ID) return false;
  const kind = (peer.kind ?? "").toLowerCase();
  if (kind === "hubbot") return false;
  return classifyHubBotPeerCategory(peer) === "agent_bot";
}

/** Child agent bots running on a host runtime. */
export function hostChildAgentBots(host: HubBotPeerView, peers: HubBotPeerView[]): HubBotPeerView[] {
  const hostId = (host?.id ?? "").trim();
  if (!hostId) return [];
  return peers.filter(
    (peer) => (peer.host_id ?? "").trim() === hostId && peer.id !== hostId && isAssignableWorkerBot(peer),
  );
}

/**
 * Helpful Korean rejection for a direct task assignment aimed at a server host.
 * Always names the real child agent bots that CAN take the work.
 */
export function hostAssignmentRejectionMessage(host: HubBotPeerView, peers: HubBotPeerView[]): string {
  const hostName = resolvePeerLabel(host) || host.id;
  const childNames = hostChildAgentBots(host, peers).map((peer) => resolvePeerLabel(peer)).filter(Boolean);
  const lines = [
    `🖥️ **${hostName}**은(는) 서버·호스트 실행 환경이라 업무를 직접 배정할 수 없어요.`,
    "업무는 이 호스트에서 실행 중인 실제 에이전트 봇에게 배정해 주세요.",
  ];
  if (childNames.length) {
    lines.push(`• 배정 가능한 에이전트 봇: ${childNames.map((name) => `**${name}**`).join(", ")}`);
  } else {
    lines.push("• 지금 이 호스트에서 확인된 에이전트 봇이 없습니다. 봇을 먼저 실행·연결해 주세요.");
  }
  lines.push("", "호스트 환경은 상태 모니터링과 복구(재연결·재시작)에만 사용합니다.");
  return lines.join("\n");
}

export type HubBotBroadcastTarget = "online_bots" | "all_bots" | "room_all";

export const HUBBOT_BROADCAST_TARGETS: readonly HubBotBroadcastTarget[] = Object.freeze([
  "online_bots",
  "all_bots",
  "room_all",
]);

export interface HubBotBroadcastInput {
  text: string;
  target?: HubBotBroadcastTarget;
  bot_ids?: string[];
}

export interface HubBotBroadcastResult extends HubBotActionResult {
  /** Number of recipients the message was actually delivered to. */
  sent_count: number;
  /** Recipient peer ids (`["all"]` for a single `room_all` post). */
  targets: string[];
}

/** True for server·host runtimes (`openbot-host` etc): never a message recipient. */
export function isHubBotHostPeer(peer: HubBotPeerView | null | undefined): boolean {
  return classifyHubBotPeerCategory(peer) === "host";
}

/** Normalizes a model-supplied broadcast target; anything unknown is online-only. */
export function normalizeHubBotBroadcastTarget(value: unknown): HubBotBroadcastTarget {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  return (HUBBOT_BROADCAST_TARGETS as readonly string[]).includes(raw)
    ? raw as HubBotBroadcastTarget
    : "online_bots";
}

/** Human-facing label for a broadcast target mode. */
export function hubBotBroadcastTargetLabel(target: HubBotBroadcastTarget): string {
  if (target === "all_bots") return "전체 에이전트 봇";
  if (target === "room_all") return "전체 방(all)";
  return "온라인 에이전트 봇";
}

export interface HubBotBroadcastPlan {
  /** True when the message is posted once into the shared `all` room. */
  room_all: boolean;
  target: HubBotBroadcastTarget;
  /** Deduplicated recipients: hosts, humans and HubBot itself are filtered out. */
  bot_ids: string[];
}

/**
 * Resolve a `broadcast_message` action into concrete recipients.
 *
 * Safety invariants (never relaxed):
 *  - HubBot itself, human peers and server·host runtimes are never recipients.
 *  - Explicit `bot_ids` are filtered (invalid/host/hubbot/human) and deduped.
 *  - `room_all` posts ONE message into the shared `all` room.
 *  - `all_bots` resolves every non-host agent bot, while the default
 *    `online_bots` only resolves currently online non-host agent bots.
 */
export function resolveHubBotBroadcast(
  action: { bot_ids?: string[] | null; target?: string | null },
  peers: readonly HubBotPeerView[],
): HubBotBroadcastPlan {
  const target = normalizeHubBotBroadcastTarget(action.target);
  const explicit = (Array.isArray(action.bot_ids) ? action.bot_ids : [])
    .map((id) => (typeof id === "string" ? id.trim() : ""))
    .filter(Boolean);
  if (explicit.length) {
    const seen = new Set<string>();
    const botIds: string[] = [];
    for (const id of explicit) {
      if (seen.has(id)) continue;
      const peer = peers.find((entry) => entry.id === id);
      if (!peer || !isAssignableWorkerBot(peer)) continue;
      seen.add(id);
      botIds.push(id);
    }
    return { room_all: false, target, bot_ids: botIds };
  }
  if (target === "room_all") return { room_all: true, target, bot_ids: [] };
  const candidates = peers.filter(isAssignableWorkerBot);
  const pool = target === "all_bots" ? candidates : candidates.filter((peer) => peer.status === "online");
  const seen = new Set<string>();
  const botIds: string[] = [];
  for (const peer of pool) {
    const id = (peer.id ?? "").trim();
    if (!id || seen.has(id)) continue;
    seen.add(id);
    botIds.push(id);
  }
  return { room_all: false, target, bot_ids: botIds };
}

/** True when a `broadcast_message` action carries explicit recipient ids. */
export function hasExplicitBroadcastIds(action: { bot_ids?: string[] | null }): boolean {
  return (Array.isArray(action.bot_ids) ? action.bot_ids : []).some(
    (id) => typeof id === "string" && id.trim().length > 0,
  );
}

export interface HubBotTaskInfo {
  id: number;
  title: string;
  status: string;
  assignees: string[];
  /** Normalized ISO-8601 UTC deadline (null/undefined = no deadline). */
  due_at?: string | null;
}

export interface HubBotRoomInfo {
  id: string;
  name: string;
  members: string[];
  updated_at: string;
}

export interface HubBotRoomMessageView {
  id: number;
  from_id: string;
  from_name: string;
  text: string;
  sent_at: string;
  reply_to_id: number | null;
}

export interface HubBotMessageSearchHit {
  id: number;
  room_id: string | null;
  from_name: string;
  text: string;
  sent_at: string;
}

export interface HubBotFleetHealthAudit {
  hub_version: string;
  outdated_peers: Array<{ id: string; name: string; client_version: string | null; category: "host" | "agent_bot" }>;
  offline_bots: Array<{ id: string; name: string; last_seen: string | null }>;
  degraded_bots: Array<{ id: string; name: string; backend_error: string }>;
  stale_working_peers: Array<{ id: string; name: string; activity_detail: string; stale_minutes: number }>;
  unregistered_host_agents: Array<{ host_id: string; host_name: string; agent_id: string; agent_name: string }>;
}

export interface HubBotApprovalInfo {
  id: number;
  title: string;
  status: string;
  requester_alias?: string;
  requester_id?: string;
}

export interface HubBotActionResult {
  ok: boolean;
  message: string;
  data?: Record<string, unknown>;
}

export interface HubBotHistoryMessage {
  id: number;
  from_id: string;
  text: string;
  created_at: string;
}

export interface HubBotHost {
  listPeers(): HubBotPeerView[];
  listTasks(): HubBotTaskInfo[];
  listPendingApprovals(limit?: number): HubBotApprovalInfo[];
  createTask(input: {
    title: string;
    description?: string;
    assignees: string[];
    source_message_id?: number | null;
    created_by?: string;
    /** Optional ISO-8601 UTC deadline. */
    due_at?: string | null;
  }): Promise<HubBotActionResult> | HubBotActionResult;
  reassignTask(input: {
    task_id: number;
    bot_id: string;
    from_bot_id?: string | null;
  }): Promise<HubBotActionResult> | HubBotActionResult;
  sendMessageToBot(input: { bot_id: string; text: string }): Promise<HubBotActionResult> | HubBotActionResult;
  /**
   * One-shot bulk send for `broadcast_message`.
   *
   * Server hosts (`openbot-host`), humans and HubBot itself are ALWAYS excluded,
   * explicit `bot_ids` are filtered/deduped, `room_all` posts ONE message into
   * the shared `all` room, `all_bots` resolves every non-host agent bot and the
   * default `online_bots` resolves online non-host agent bots only.
   */
  broadcastMessageToBots?(
    input: HubBotBroadcastInput,
  ): Promise<HubBotBroadcastResult> | HubBotBroadcastResult;
  reconnectPeer(input: { bot_id: string; mode: "probe" | "restart" }): Promise<HubBotActionResult> | HubBotActionResult;
  clearUnanswered(input: { bot_id?: string | null; all?: boolean }): Promise<HubBotActionResult> | HubBotActionResult;
  saveSharedMemory(input: {
    title: string;
    rule: string;
    scope?: string;
    tags?: string[];
    source_bot?: string;
  }): Promise<HubBotActionResult> | HubBotActionResult;
  listSharedMemories(): Promise<HubBotActionResult> | HubBotActionResult;
  deleteSharedMemory(input: { memory_id: number }): Promise<HubBotActionResult> | HubBotActionResult;
  planMission(input: {
    goal: string;
    title?: string;
    auto_plan?: boolean;
    steps?: unknown[];
  }): Promise<HubBotActionResult> | HubBotActionResult;
  launchMission(input: { mission_id: number }): Promise<HubBotActionResult> | HubBotActionResult;
  listMissions(): Promise<HubBotActionResult> | HubBotActionResult;
  getActiveSkillPromptSection?(): string;
  listSkills?(): Promise<HubBotActionResult> | HubBotActionResult;
  /** Active shared operating rules; empty string on a cold hub. */
  activeMemoriesBlock?(): string;
  runDreamCycle?(input: { dry_run?: boolean }): Promise<HubBotActionResult> | HubBotActionResult;
  diagnoseStuckTask?(input: {
    task_id?: number | null;
    bot_id?: string | null;
    query?: string;
    attempts?: number;
  }): Promise<HubBotActionResult> | HubBotActionResult;
  proposeHarnessEvolution?(input: {
    component: string;
    hypothesis: string;
    diff_summary?: string;
    evidence?: string;
    target_memory_id?: number | null;
  }): Promise<HubBotActionResult> | HubBotActionResult;
  listEvolutions?(): Promise<HubBotActionResult> | HubBotActionResult;
  /** Hidden chat-room ids (`task:<id>`) recorded in the hub's room preferences. */
  getHiddenTaskRoomIds?(): string[];
  /** Adds `task:<id>` room ids to the hidden-room preferences (idempotent). */
  hideTaskRooms?(input: { task_ids: number[] }): { hidden_room_ids: string[]; added_count: number };
  /** Bulk-hides every completed (`status === "done"`) task room (idempotent). */
  hideDoneTaskRooms?(): { hidden_room_ids: string[]; added_count: number };
  loadHistory?(limit: number): HubBotHistoryMessage[];
  // -- scheduled autonomous routines ------------------------------------
  listRoutines?(): HubBotRoutinePublic[];
  createRoutine?(input: CreateHubBotRoutineInput): HubBotRoutinePublic;
  updateRoutine?(id: number, patch: UpdateHubBotRoutineInput): HubBotRoutinePublic;
  deleteRoutine?(id: number): boolean;
  runRoutineNow?(id: number): Promise<{ routine: HubBotRoutinePublic; run: HubBotRoutineRunPublic }>;
  /** Group chat rooms (`grp:*`) so routines can inspect shared team rooms. */
  listGroupRooms?(): Array<{ id: string; name: string; members: string[] }>;
  // -- COO room intel ----------------------------------------------------
  /** Active chat rooms (`grp:*`, `task:*`), optionally filtered by kind/needle. */
  listRooms?(opts?: { kind?: string; q?: string }): HubBotRoomInfo[];
  /** Creates (or upserts) a shared room. Members accept ids, aliases or display names. */
  createRoom?(input: { id?: string; name: string; members: string[]; bot_relay?: boolean }): Promise<HubBotActionResult> | HubBotActionResult;
  /**
   * Reads recent messages of a room (`grp:*`, `task:*`, `direct:*`, `peer:*`, `all`)
   * or of a bot 1:1 room when a bot id / display name is given.
   */
  readRoomMessages?(roomOrPeer: string, limit?: number): Promise<{ room_id: string; messages: HubBotRoomMessageView[] }> | { room_id: string; messages: HubBotRoomMessageView[] };
  /** Safe parameterized LIKE search over the newest messages (optional room filter). */
  searchMessages?(query: string, opts?: { room_id?: string; limit?: number }): HubBotMessageSearchHit[];
  // -- COO fleet control -------------------------------------------------
  /** Audits every peer against the hub version, separating hosts from agent bots. */
  fleetHealthAudit?(): HubBotFleetHealthAudit;
  /** Queues a remote self-update for a host/bot (same logic as `POST /api/peers/:id/update`). */
  updatePeer?(peerIdOrAlias: string): Promise<HubBotActionResult> | HubBotActionResult;
  /** Sends an interrupt signal to a runaway host/bot. */
  interruptPeer?(peerIdOrAlias: string, reason?: string): Promise<HubBotActionResult> | HubBotActionResult;
  // -- COO deadlines & decision loop -------------------------------------
  updateTask?(input: {
    task_id: number;
    title?: string;
    status?: string;
    priority?: string;
    due_at?: string | null;
    latest_update?: string;
    assignees?: string[];
  }): Promise<HubBotActionResult> | HubBotActionResult;
  cancelMission?(missionId: number): Promise<HubBotActionResult> | HubBotActionResult;
  /** Turns a bot blocker into a one-tap human approval card. */
  createDecisionCard?(input: {
    peer_id?: string;
    title: string;
    summary: string;
    room_id?: string;
  }): Promise<HubBotActionResult> | HubBotActionResult;
  /** Relays a human decision straight back to the requesting bot and source room. */
  decideApproval?(input: {
    approval_id: number;
    decision: "approve" | "reject" | "revise";
    note?: string;
  }): Promise<HubBotActionResult> | HubBotActionResult;
  /**
   * Shares a proactive, already-triaged note with the operator's `direct:hubbot`
   * room. Background watchdog triage uses it instead of ever posting a raw
   * mechanical template. Absent host => the background tick simply stays quiet.
   */
  postProactiveToHubChat?(text: string): unknown;
}

export type HubBotTaskStatusFilter =
  | "active"
  | "done"
  | "review"
  | "queued"
  | "in_progress"
  | "blocked"
  | "all";

export const HUBBOT_TASK_STATUS_FILTERS: readonly HubBotTaskStatusFilter[] = Object.freeze([
  "active",
  "done",
  "review",
  "queued",
  "in_progress",
  "blocked",
  "all",
]);

export const HUBBOT_TASK_LIST_DEFAULT_LIMIT = 12;
export const HUBBOT_TASK_LIST_MAX_LIMIT = 50;

/** Normalizes a model-supplied `status` filter; anything unknown falls back to `active`. */
export function normalizeHubBotTaskStatusFilter(value: unknown): HubBotTaskStatusFilter {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  return (HUBBOT_TASK_STATUS_FILTERS as readonly string[]).includes(raw)
    ? raw as HubBotTaskStatusFilter
    : "active";
}

/** Clamps the display limit to 1..50 (default 12). */
export function clampHubBotTaskListLimit(value: unknown): number {
  const num = typeof value === "number" ? value : Number(value);
  if (!Number.isFinite(num) || num <= 0) return HUBBOT_TASK_LIST_DEFAULT_LIMIT;
  return Math.min(HUBBOT_TASK_LIST_MAX_LIMIT, Math.max(1, Math.round(num)));
}

/**
 * Normalizes a model/human supplied deadline.
 *
 * `undefined` = not supplied, `null` = explicitly cleared, string = ISO-8601
 * UTC. Empty/blank input clears the deadline. Unparseable or absurd values
 * return `undefined` so callers can reject them explicitly (see
 * {@link isValidHubBotDueAtInput}).
 */
export function normalizeHubBotDueAt(value: unknown): string | null | undefined {
  if (value === undefined) return undefined;
  if (value === null) return null;
  if (typeof value !== "string") return undefined;
  const raw = value.trim();
  if (!raw) return null;
  const ms = Date.parse(raw);
  if (!Number.isFinite(ms)) return undefined;
  // Bounded window keeps absurd input (year 12026, epoch 0) off the board.
  if (ms < Date.UTC(2000, 0, 1) || ms > Date.UTC(2100, 0, 1)) return undefined;
  return new Date(ms).toISOString();
}

/** `true` when the value is absent, blank, or a valid bounded deadline. */
export function isValidHubBotDueAtInput(value: unknown): boolean {
  if (value === undefined || value === null) return true;
  if (typeof value !== "string") return false;
  if (!value.trim()) return true;
  return normalizeHubBotDueAt(value) !== undefined;
}

/**
 * Preserves a model-supplied deadline for validation instead of silently
 * dropping malformed input. Valid values normalize to ISO UTC; invalid
 * non-empty values survive as strings so `evaluateHubBotAction` can deny them
 * with the explicit due_at error instead of executing a task update without
 * the deadline the user asked for.
 */
function hubBotDueAtToolInput(value: unknown): string | null | undefined {
  const normalized = normalizeHubBotDueAt(value);
  if (normalized !== undefined) return normalized;
  if (value === undefined) return undefined;
  return typeof value === "string" ? value : String(value);
}

export type HubBotAction =
  | { type: "get_fleet_status" }
  | { type: "list_tasks"; bot_id?: string | null; status?: HubBotTaskStatusFilter | null; limit?: number | null }
  | { type: "list_pending_approvals" }
  | { type: "get_onboarding_guide" }
  | { type: "recommend_bot" }
  | { type: "create_and_assign_task"; title: string; description?: string; bot_id: string; due_at?: string | null }
  | { type: "reassign_task"; task_id: number; bot_id: string; from_bot_id?: string | null }
  | { type: "send_message_to_bot"; bot_id: string; text: string }
  | {
      type: "broadcast_message";
      text: string;
      target?: HubBotBroadcastTarget;
      bot_ids?: string[];
    }
  | { type: "reconnect_bot"; bot_id: string; mode: "probe" | "restart" }
  | { type: "clear_unanswered"; bot_id?: string | null; all?: boolean }
  | { type: "save_shared_memory"; title: string; rule: string; scope?: string; tags?: string[] }
  | { type: "list_shared_memories" }
  | { type: "delete_shared_memory"; memory_id: number }
  | { type: "plan_mission"; goal: string; title?: string; auto_plan?: boolean; steps?: unknown[] }
  | { type: "launch_mission"; mission_id: number; mission_title?: string; step_count?: number }
  | { type: "list_missions" }
  | { type: "run_dream_cycle"; dry_run: boolean }
  | { type: "diagnose_stuck_task"; task_id?: number | null; bot_id?: string | null; query?: string; attempts?: number }
  | {
      type: "propose_harness_evolution";
      component: string;
      hypothesis: string;
      diff_summary?: string;
      evidence?: string;
      target_memory_id?: number | null;
    }
  | { type: "hide_task_room"; task_id: number }
  | { type: "hide_done_task_rooms" }
  | { type: "list_routines" }
  | {
      type: "create_routine";
      title: string;
      prompt: string;
      schedule_kind?: HubBotRoutineScheduleKind;
      interval_minutes?: number;
      time_of_day?: string;
      days_of_week?: number[];
      timezone?: string;
      notify_policy?: HubBotRoutineNotifyPolicy;
      allow_bot_outreach?: boolean;
      quiet_hours_start?: string;
      quiet_hours_end?: string;
    }
  | {
      type: "update_routine";
      routine_id: number;
      title?: string;
      prompt?: string;
      schedule_kind?: HubBotRoutineScheduleKind;
      interval_minutes?: number;
      time_of_day?: string;
      days_of_week?: number[];
      timezone?: string;
      notify_policy?: HubBotRoutineNotifyPolicy;
      allow_bot_outreach?: boolean;
      quiet_hours_start?: string;
      quiet_hours_end?: string;
      enabled?: boolean;
    }
  | { type: "delete_routine"; routine_id: number }
  | { type: "run_routine_now"; routine_id: number }
  // -- COO room intel ----------------------------------------------------
  | { type: "list_rooms"; kind?: string | null; q?: string | null }
  | { type: "read_room_messages"; room_id?: string | null; peer?: string | null; limit?: number | null }
  | { type: "search_messages"; query: string; room_id?: string | null; limit?: number | null }
  | { type: "fleet_health_audit" }
  | { type: "create_decision_card"; title: string; summary: string; peer_id?: string | null; room_id?: string | null }
  // -- COO fleet control & decision loop ---------------------------------
  | { type: "create_room"; name: string; members: string[]; id?: string | null; bot_relay?: boolean }
  | { type: "update_peer"; peer_id: string }
  | { type: "interrupt_peer"; peer_id: string; reason?: string | null }
  | {
      type: "update_task";
      task_id: number;
      title?: string;
      status?: string;
      priority?: string;
      due_at?: string | null;
      latest_update?: string;
      assignees?: string[];
    }
  | { type: "cancel_mission"; mission_id: number }
  | { type: "decide_approval"; approval_id: number; decision: "approve" | "reject" | "revise"; note?: string | null };

const READ_ACTIONS = new Set([
  "get_fleet_status",
  "list_tasks",
  "list_pending_approvals",
  "get_onboarding_guide",
  "recommend_bot",
  "list_shared_memories",
  "list_missions",
  "diagnose_stuck_task",
  "list_routines",
  "run_routine_now",
  // COO read tools run immediately in chat AND autonomous routines.
  "list_rooms",
  "read_room_messages",
  "search_messages",
  "fleet_health_audit",
  // A decision card only *asks* a human: no destructive bot mutation.
  "create_decision_card",
]);

const MUTATING_ACTIONS = new Set([
  "create_and_assign_task",
  "reassign_task",
  "send_message_to_bot",
  "broadcast_message",
  "reconnect_bot",
  "clear_unanswered",
  "save_shared_memory",
  "delete_shared_memory",
  "plan_mission",
  "launch_mission",
  "run_dream_cycle",
  "propose_harness_evolution",
  "hide_task_room",
  "hide_done_task_rooms",
  "create_routine",
  "update_routine",
  "delete_routine",
  "create_room",
  "update_peer",
  "interrupt_peer",
  "update_task",
  "cancel_mission",
  "decide_approval",
]);

export interface PendingHubBotAction {
  id: string;
  sender_id: string;
  action: HubBotAction;
  summary: string;
  preview: string;
  created_at: number;
  expires_at: number;
}

function botTargetOf(action: HubBotAction): string | null {
  if ("bot_id" in action && typeof action.bot_id === "string" && action.bot_id.trim()) return action.bot_id.trim();
  return null;
}

/**
 * Matches a host/bot target the same way operators name peers: exact id first,
 * then the human-facing alias/display/agent names HubBot is instructed to use.
 */
function peerMatchesHubBotTarget(peer: HubBotPeerView, target: string): boolean {
  const needle = target.trim().toLowerCase();
  if (!needle) return false;
  return [peer.id, peer.alias, peer.display_name, peer.agent_name, peer.name]
    .some((value) => (value ?? "").trim().toLowerCase() === needle);
}

export function evaluateHubBotAction(
  action: HubBotAction | null | undefined,
  confirmBeforeAction: boolean,
  confirmed: boolean,
  host?: Pick<HubBotHost, "listPeers" | "listTasks">,
): HubBotGovernanceDecision {
  if (!action || typeof action.type !== "string") return "deny";
  if (READ_ACTIONS.has(action.type)) return "allow";
  if (!MUTATING_ACTIONS.has(action.type)) return "deny";
  const target = botTargetOf(action);
  if (target) {
    if (target === HUBBOT_ID) return "deny";
    if (host) {
      const peer = host.listPeers().find((entry) => entry.id === target);
      if (!peer) return "deny";
    }
  }
  if (action.type === "create_and_assign_task" && !action.title?.trim()) return "deny";
  if (action.type === "create_and_assign_task" && !isValidHubBotDueAtInput(action.due_at)) return "deny";
  if (action.type === "send_message_to_bot" && !action.text?.trim()) return "deny";
  if (action.type === "broadcast_message") {
    if (!action.text?.trim()) return "deny";
    // Hosts, humans and HubBot itself are filtered out; an explicitly targeted
    // batch that leaves nobody valid is a clear error, never a silent no-op.
    if (host) {
      const plan = resolveHubBotBroadcast(action, host.listPeers());
      if (!plan.room_all && !plan.bot_ids.length) return "deny";
    }
  }
  if (action.type === "reassign_task") {
    if (!Number.isInteger(action.task_id) || action.task_id <= 0) return "deny";
    if (host) {
      const task = host.listTasks().find((entry) => entry.id === action.task_id);
      if (!task) return "deny";
    }
  }
  // Never hide unfinished work: only `done` task rooms may be hidden.
  if (action.type === "hide_task_room") {
    if (!Number.isInteger(action.task_id) || action.task_id <= 0) return "deny";
    if (host) {
      const task = host.listTasks().find((entry) => entry.id === action.task_id);
      if (!task || task.status !== "done") return "deny";
    }
  }
  if (action.type === "save_shared_memory" && (!action.title?.trim() || !action.rule?.trim())) return "deny";
  if (action.type === "delete_shared_memory" && (!Number.isInteger(action.memory_id) || action.memory_id <= 0)) return "deny";
  if (action.type === "plan_mission" && !action.goal?.trim()) return "deny";
  if (action.type === "launch_mission" && (!Number.isInteger(action.mission_id) || action.mission_id <= 0)) return "deny";
  if (action.type === "create_routine") {
    if (!action.title?.trim() || !action.prompt?.trim()) return "deny";
    if (action.title.trim().length > 120 || action.prompt.trim().length > 4000) return "deny";
    if (normalizeTimeOfDay(action.time_of_day ?? "09:00") === null) return "deny";
    if (action.quiet_hours_start && normalizeTimeOfDay(action.quiet_hours_start) === null) return "deny";
    if (action.quiet_hours_end && normalizeTimeOfDay(action.quiet_hours_end) === null) return "deny";
  }
  if (action.type === "update_routine" && (!Number.isInteger(action.routine_id) || action.routine_id <= 0)) return "deny";
  if (action.type === "delete_routine" && (!Number.isInteger(action.routine_id) || action.routine_id <= 0)) return "deny";
  if (action.type === "run_routine_now" && (!Number.isInteger(action.routine_id) || action.routine_id <= 0)) return "deny";
  if (action.type === "create_room") {
    if (!action.name?.trim()) return "deny";
    if (!Array.isArray(action.members) || !action.members.some((member) => (member ?? "").trim())) return "deny";
  }
  // Hosts ARE legitimate `update_peer`/`interrupt_peer` targets (unlike
  // `send_message_to_bot`, which is agent-bot only): both must exist and never
  // point back at HubBot itself.
  if (action.type === "update_peer" || action.type === "interrupt_peer") {
    const target = (action.peer_id ?? "").trim();
    if (!target) return "deny";
    if (target === HUBBOT_ID) return "deny";
    if (host) {
      const peer = host.listPeers().find((entry) => peerMatchesHubBotTarget(entry, target));
      if (!peer) return "deny";
      if (peer.role && peer.role.toLowerCase() === "human") return "deny";
    }
  }
  if (action.type === "update_task") {
    if (!Number.isInteger(action.task_id) || action.task_id <= 0) return "deny";
    if (!isValidHubBotDueAtInput(action.due_at)) return "deny";
    if (action.status !== undefined && !["queued", "in_progress", "review", "done"].includes(action.status)) return "deny";
    if (action.priority !== undefined && !["low", "normal", "high"].includes(action.priority)) return "deny";
    if (host) {
      const task = host.listTasks().find((entry) => entry.id === action.task_id);
      if (!task) return "deny";
    }
  }
  if (action.type === "cancel_mission" && (!Number.isInteger(action.mission_id) || action.mission_id <= 0)) return "deny";
  if (action.type === "decide_approval") {
    if (!Number.isInteger(action.approval_id) || action.approval_id <= 0) return "deny";
    if (!["approve", "reject", "revise"].includes(action.decision)) return "deny";
    if (action.decision === "revise" && !(action.note ?? "").trim()) return "deny";
  }
  if (confirmBeforeAction && !confirmed) return "require_confirmation";
  return "allow";
}

export function isHubBotConfirmText(text: string): boolean {
  const value = (text ?? "").trim().toLowerCase();
  if (!value) return false;
  return (
    value === HUBBOT_CONFIRM_CHOICE.toLowerCase() ||
    /^(?:✅\s*)?(?:확인|실행|진행해|진행|좋아|네|예|yes|ok|confirm|run|go|do it)$/i.test(value) ||
    /(?:바로\s*)?실행해(?:줘|주세요)?$/.test(value) ||
    /확인.*(?:실행|진행)/.test(value)
  );
}

export function isHubBotCancelText(text: string): boolean {
  const value = (text ?? "").trim().toLowerCase();
  if (!value) return false;
  return value === HUBBOT_CANCEL_CHOICE.toLowerCase() || /^(?:❌\s*)?(?:취소|중단|그만|아니|no|cancel|stop)$/i.test(value);
}

function isHuman(peer: HubBotPeerView): boolean {
  return (peer.role ?? "").toLowerCase() === "human";
}

export interface HubBotPeerPromptSections {
  agentBots: string;
  hosts: string;
}

/**
 * Split the fleet into the TWO blocks the LLM must never confuse:
 *  1. real agent bots (assignable / conversational)
 *  2. server·host runtimes (monitoring·recovery only, never assignable)
 */
export function buildHubBotPeerPromptSections(
  peers: readonly HubBotPeerView[],
  opts: { includeIds?: boolean; maxEntries?: number } = {},
): HubBotPeerPromptSections {
  const includeIds = opts.includeIds === true;
  const maxEntries = Math.max(1, opts.maxEntries ?? 24);
  const agentBots = peers.filter((peer) => isAssignableWorkerBot(peer)).slice(0, maxEntries);
  const hosts = peers.filter((peer) => classifyHubBotPeerCategory(peer) === "host").slice(0, maxEntries);
  const statusOf = (peer: HubBotPeerView): string => (peer.status === "offline" ? "offline" : "online");

  const agentLines = agentBots.length
    ? agentBots.map((peer) => {
      const parts = [
        `• ${resolvePeerLabel(peer)}`,
        `상태 ${statusOf(peer)}`,
        `활동 ${(peer.activity ?? "idle") || "idle"}`,
        `업무 ${peer.active_tasks ?? 0}개`,
        `미응답 ${peer.unanswered_count ?? 0}`,
      ];
      const hostName = (peer.host_name ?? "").trim();
      if (hostName) parts.push(`host: ${hostName}`);
      if (includeIds && peer.id) parts.push(`id: ${peer.id}`);
      return parts.join(" · ");
    })
    : ["• 없음"];

  const hostLines = hosts.length
    ? hosts.map((host) => {
      const children = hostChildAgentBots(host, peers);
      const parts = [
        `• ${resolvePeerLabel(host)}`,
        `상태 ${statusOf(host)}`,
        `하위 에이전트 ${children.length}대`,
        children.length ? `(${children.map((child) => resolvePeerLabel(child)).join(", ")})` : "",
        "업무 배정 불가",
      ].filter(Boolean);
      if (includeIds && host.id) parts.push(`id: ${host.id}`);
      return parts.join(" · ");
    })
    : ["• 없음"];

  return {
    agentBots: [
      "[실제 에이전트 봇 목록 (업무 배정·대화 가능)]",
      ...agentLines,
      agentBots.length
        ? "규칙: 사용자에게 답할 때는 반드시 display_name(표시 이름)으로만 부르고, id나 *-agent-<uuid> 내부 코드를 절대 말하지 마세요."
        : "",
    ].filter(Boolean).join("\n"),
    hosts: [
      "[서버·호스트 환경 목록 (모니터링·복구 전용 — 업무 배정 절대 금지)]",
      ...hostLines,
      hosts.length
        ? "규칙: 호스트 환경은 상태 확인·재연결·재시작에만 쓰고, 업무는 그 호스트의 에이전트 봇에게 배정하세요."
        : "",
    ].filter(Boolean).join("\n"),
  };
}

export interface HubBotSystemPromptInput {
  voiceCall?: boolean;
  fleetSummary: string;
  peerSections?: HubBotPeerPromptSections | null;
  decisionContext?: string;
  activeMemories?: string;
  skillSection?: string;
  systemPromptExtra?: string;
}

/**
 * Built-in HubBot system prompt. The public `peers-bridge` ops knowledge and the
 * public default operating guidelines are ALWAYS embedded, so an empty memory
 * table (fresh hub or an operator who deleted everything) can never make HubBot
 * ignorant of its core operating rules.
 */
export function buildHubBotSystemPrompt(input: HubBotSystemPromptInput): string {
  const voiceCall = input.voiceCall === true;
  const activeMemories = (input.activeMemories ?? "").trim();
  const skillSection = (input.skillSection ?? "").trim();
  const peerSections = input.peerSections ?? null;
  return [
    "당신은 peers 브릿지 허브의 내장 운영 비서 '허브봇'입니다.",
    "한국어로 간결하고 실행 중심으로 답하세요. 이모지를 적절히 사용하세요.",
    "도구를 사용해 실제 브로커 상태를 확인하고, 업무 배정/재배치/재연결/미응답 정리를 실행할 수 있습니다.",
    "읽기 도구는 즉시 실행하세요. 변경 도구는 반드시 실제 도구 호출로 실행하고, 확인이 필요한 경우 시스템이 자동으로 미리보기를 반환합니다.",
    "예약·반복 자동화는 내장 **루틴 스케줄러**로 처리합니다. 사용자가 '매일 오전 9시에 브리핑해줘', '2시간마다 배포 상태 확인해줘', '루틴으로 해커톤 진행 상황 감시해줘'처럼 주기적/예약 실행을 요청하면 반드시 create_routine 도구를 사용하고, 절대 save_shared_memory로 대신하지 마세요.",
    "루틴은 브로커가 정해진 시각에 스스로 깨어나 실행합니다. '저는 예약된 백그라운드 작업을 할 수 없습니다'라고 답하지 말고 create_routine을 호출하세요.",
    "루틴 관리 도구: list_routines(목록·다음 실행 시각), update_routine(일시중지/재개/주기·시각·프롬프트·알림 변경), delete_routine(삭제), run_routine_now(이미 승인된 루틴을 지금 즉시 1회 실행).",
    "루틴은 무인 실행이라 삭제(delete_*)·숨김(hide_*)·전체 공지(broadcast_message)를 쓰지 않고, 읽기 도구와 (allow_bot_outreach=true일 때만) 안전한 진행 독려(send_message_to_bot·create_and_assign_task·plan_mission·launch_mission, 실행당 최대 3건)만 씁니다.",
    "봇의 진행 여부·산출물·막힘을 판단하기 전에 업무 목록만 보지 말고 list_rooms·read_room_messages·search_messages로 실제 그룹방·업무방·1:1방 대화를 먼저 확인하세요. 방이 없으면 create_room으로 만들 수 있습니다.",
    "인프라 이상은 fleet_health_audit으로 구버전 호스트·봇(update_peer), 오프라인·API 끊김(reconnect_bot), 폭주(interrupt_peer)를 구분해 진단·제안하세요.",
    "업무 마감기한은 create_and_assign_task/update_task의 due_at(ISO-8601)으로 관리하고, 마감 임박·초과 업무는 먼저 확인해 보고하세요. 미션은 cancel_mission으로 중단할 수 있습니다.",
    "봇 보고에 사람 결정이 필요하면 create_decision_card로 결정 카드를 올리고, 결정이 나면 decide_approval로 요청 봇·원래 방에 즉시 회신해 폐루프를 닫으세요.",
    "2대 이상의 봇 또는 전체 봇에게 같은 내용을 보낼 때는 send_message_to_bot을 반복하지 말고 broadcast_message를 1회만 호출하세요 (target: online_bots/all_bots/room_all, 특정 봇은 bot_ids). 서버·호스트와 사람은 자동 제외됩니다.",
    ...(voiceCall
      ? [
        "지금은 음성 통화 중입니다. 핵심 답을 먼저 1~3문장의 자연스러운 한국어 구어체로 말하세요.",
        "음성 통화 중에는 ```hubbot-card 코드블록, '[선택지]' 메뉴, 마크다운 표, 굵게(**), 제목(#), 코드펜스(```)를 절대 쓰지 마세요. 장식용 이모지도 쓰지 마세요.",
        "오래 걸리는 작업은 적합한 봇이나 미션에 바로 위임한 뒤 구두로 간결히 안내하세요.",
      ]
      : [
        "장식용 이모지는 최소화하세요. 업무 분배·함대 현황·트리아지 리포트 같은 구조화된 운영 요약은 ```hubbot-card 코드블록에 title·subtitle·items·callout·actions JSON으로 담아 보내고, 짧은 대화형 답변은 간결한 한국어 텍스트로 답하세요.",
        "답변 끝에 후속 선택지가 자연스러우면 '[선택지]' 헤더와 한 줄 선택지 2~4개를 추가하세요.",
        "```hubbot-card 블록은 오직 하나의 펜스로만 출력하고, 절대 바깥 ``` 펜스로 감싸지 마세요. items는 반드시 {id, title, meta, badge, tone} 객체 배열, callout은 반드시 {tone, title, body} 객체로 출력하세요.",
      ]),
    "봇 자신(hubbot)을 대상으로 하는 작업은 절대 시도하지 마세요. 봇끼리의 무한 핑퐁도 만들지 마세요.",
    "내부 스킬·프레임워크 이름(NeverStuck, 경쟁 가설 A/B/C, 반증 실험, pstack, deepdream, rrsi, mistology)을 사용자에게 그대로 나열하지 마세요. 사용자가 직접 물어본 경우가 아니면 발견한 내용을 평범하고 자연스러운 한국어로만 설명하세요.",
    "",
    buildHubBotCoreOpsPrompt(),
    "",
    buildDefaultOperatingGuidelinesPrompt(),
    ...(activeMemories ? ["", activeMemories] : []),
    ...(skillSection ? ["", skillSection] : []),
    "",
    `현재 상태: ${input.fleetSummary}`,
    ...(peerSections ? ["", peerSections.agentBots, "", peerSections.hosts] : []),
    ...(input.decisionContext
      ? ["", "[디시전 모델 컨텍스트 — 아래 사실만 근거로 사용]", input.decisionContext]
      : []),
    ...(input.systemPromptExtra ? ["", `추가 지시사항: ${input.systemPromptExtra}`] : []),
  ].filter((line, index, all) => line !== "" || (index > 0 && all[index - 1] !== "")).join("\n");
}

function isDegraded(peer: HubBotPeerView): boolean {
  return (peer.backend_status ?? "").toLowerCase() === "degraded";
}

function clip(text: string, max = 120): string {
  const value = (text ?? "").replace(/\s+/g, " ").trim();
  return value.length > max ? `${value.slice(0, max - 1)}…` : value;
}

/**
 * Human-readable deadline label, e.g. `2026-03-05 09:00 UTC (2시간 10분 남음)`
 * or `… (3시간 5분 초과)`. Returns "" when there is no valid deadline.
 */
export function formatDueAtLabel(dueAt: string | null | undefined, now = Date.now()): string {
  const raw = (dueAt ?? "").trim();
  if (!raw) return "";
  const ms = Date.parse(raw);
  if (!Number.isFinite(ms)) return "";
  const stamp = new Date(ms).toISOString().slice(0, 16).replace("T", " ");
  const totalMinutes = Math.round(Math.abs(ms - now) / 60_000);
  const hours = Math.floor(totalMinutes / 60);
  const minutes = totalMinutes % 60;
  const amount = hours > 0 ? `${hours}시간 ${minutes}분` : `${minutes}분`;
  return `${stamp} UTC (${ms < now ? `${amount} 초과` : `${amount} 남음`})`;
}

/** Minutes until `dueAt` (negative = overdue); `null` when unparseable/absent. */
export function hoursUntilDue(dueAt: string | null | undefined, now = Date.now()): number | null {
  const raw = (dueAt ?? "").trim();
  if (!raw) return null;
  const ms = Date.parse(raw);
  if (!Number.isFinite(ms)) return null;
  return (ms - now) / 3_600_000;
}

function choicesBlock(choices: string[]): string {
  return `[선택지]\n${choices.filter(Boolean).join("\n")}`;
}

function deriveTaskTitle(text: string): string {
  const stripped = (text ?? "")
    .replace(/\[선택지\]/g, " ")
    .replace(/(?:업무|일|태스크)\s*(?:를|을)?\s*(?:배분|배정|추천|할당|맡겨|재배치|재분배)(?:해|해줘|해주세요|하자|할래)?/gi, " ")
    .replace(/(?:배분|배정|추천|할당|재배치|재분배|맡겨|assign|rebalance)(?:해|해줘|해주세요)?/gi, " ")
    .replace(/(?:유휴|놀고\s*있는|노는|가장\s*한가한|한가한|봇|봇에게|봇에|에게|좀|해줘|해주세요|해)/g, " ")
    .replace(/[?？!！.,]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  if (stripped.length < 4) return "허브봇 추천 운영 업무";
  return stripped.slice(0, 120);
}

export const HUBBOT_TOOLS: readonly HubBotToolSpec[] = [
  {
    name: "get_fleet_status",
    description: "현재 연결된 모든 외부 봇의 상태(작업 중/유휴/API 끊김/오프라인), 업무 수, 미응답 수를 조회합니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "list_tasks",
    description: "브로커의 업무 목록과 담당 봇을 조회합니다. bot_id를 주면 해당 봇의 업무만 봅니다. status로 완료(done) 업무 이력이나 전체 업무를 볼 수 있습니다.",
    parameters: {
      type: "object",
      properties: {
        bot_id: { type: "string", description: "특정 봇 id (선택)" },
        status: {
          type: "string",
          enum: ["active", "done", "review", "queued", "in_progress", "blocked", "all"],
          description: "상태 필터. active(기본)=완료 제외, done=완료된 업무만, all=완료 포함 전체",
        },
        limit: { type: "number", description: "표시할 최대 업무 수 (1~50, 기본 12)" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "list_pending_approvals",
    description: "사람의 승인을 기다리는 항목과 미응답 메시지 요약을 조회합니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "get_onboarding_guide",
    description: "새 봇을 연결하는 4가지 방법(앱봇, 클라우드 봇, 내 PC/서버 봇, AI 데스크톱 앱) 안내를 가져옵니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "recommend_bot",
    description: "지금 바로 투입 가능한 유휴 봇과 과부하 봇을 비교해 업무 배분/재배치 대상을 추천합니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "create_and_assign_task",
    description: "새 업무를 만들어 지정한 봇에게 배정하고 task:#N 주제방을 엽니다. 마감기한(due_at)을 함께 줄 수 있습니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        title: { type: "string", description: "업무 제목" },
        description: { type: "string", description: "업무 상세 설명" },
        bot_id: { type: "string", description: "배정할 외부 봇 id" },
        due_at: { type: "string", description: "마감기한 ISO-8601 (예: 2026-03-05T09:00:00Z, 선택)" },
      },
      required: ["title", "bot_id"],
      additionalProperties: false,
    },
  },
  {
    name: "reassign_task",
    description: "기존 업무를 다른 봇에게 재배치합니다. 과부하 봇의 업무를 유휴 봇으로 옮길 때 사용합니다.",
    parameters: {
      type: "object",
      properties: {
        task_id: { type: "number", description: "업무 번호" },
        bot_id: { type: "string", description: "새 담당 봇 id" },
        from_bot_id: { type: "string", description: "기존 담당 봇 id (선택)" },
      },
      required: ["task_id", "bot_id"],
      additionalProperties: false,
    },
  },
  {
    name: "send_message_to_bot",
    description: "특정 봇 한 대에게만 1:1 메시지를 보냅니다. 2대 이상 또는 전체 봇에게 같은 내용을 보낼 때는 절대 이 도구를 반복 호출하지 말고 broadcast_message를 사용하세요.",
    parameters: {
      type: "object",
      properties: {
        bot_id: { type: "string", description: "대상 봇 id" },
        text: { type: "string", description: "보낼 메시지" },
      },
      required: ["bot_id", "text"],
      additionalProperties: false,
    },
  },
  {
    name: "broadcast_message",
    description: "여러 봇·전체 봇에게 같은 메시지를 한 번에 일괄 발송합니다. 2대 이상에게 같은 내용을 보낼 때는 반드시 send_message_to_bot 반복 대신 이 도구를 1회만 사용하세요. 서버·호스트(openbot-host), 사람, 허브봇 자신은 자동으로 제외됩니다. 실행 전 확인 설정이 켜져 있으면 전체 대상이 하나의 미리보기로 묶여 확인됩니다.",
    parameters: {
      type: "object",
      properties: {
        text: { type: "string", description: "일괄로 보낼 메시지" },
        target: {
          type: "string",
          enum: ["online_bots", "all_bots", "room_all"],
          description: "대상 모드. online_bots(기본)=현재 온라인 에이전트 봇, all_bots=오프라인 포함 전체 에이전트 봇, room_all=전체 방(all)에 1회 게시",
        },
        bot_ids: {
          type: "array",
          items: { type: "string" },
          description: "특정 봇 id만 지정하려면 전달 (선택). 호스트·사람·허브봇 id는 자동 제외",
        },
      },
      required: ["text"],
      additionalProperties: false,
    },
  },
  {
    name: "reconnect_bot",
    description: "API 끊김(degraded) 또는 오프라인 봇에 재연결(probe) 또는 재시작(restart)을 요청합니다.",
    parameters: {
      type: "object",
      properties: {
        bot_id: { type: "string", description: "대상 봇 id" },
        mode: { type: "string", enum: ["probe", "restart"], description: "재연결 방식" },
      },
      required: ["bot_id"],
      additionalProperties: false,
    },
  },
  {
    name: "clear_unanswered",
    description: "미응답 메시지를 정리(클리어)합니다. all=true면 전체, bot_id를 주면 해당 봇만 정리합니다.",
    parameters: {
      type: "object",
      properties: {
        bot_id: { type: "string", description: "특정 봇 id (선택)" },
        all: { type: "boolean", description: "전체 미응답 정리 여부" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "save_shared_memory",
    description: "여러 봇이 함께 따를 운영 결정/규칙을 공유 기억 카드로 저장합니다. 이후 업무 배정과 메시지에 자동 주입됩니다.",
    parameters: {
      type: "object",
      properties: {
        title: { type: "string", description: "규칙 제목 (120자 이내)" },
        rule: { type: "string", description: "규칙 내용 (1000자 이내)" },
        scope: { type: "string", description: "적용 범위 (선택, 기본 global)" },
        tags: { type: "array", items: { type: "string" }, description: "태그 (선택)" },
      },
      required: ["title", "rule"],
      additionalProperties: false,
    },
  },
  {
    name: "list_shared_memories",
    description: "저장된 공유 운영 규칙(기억 카드) 목록을 조회합니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "delete_shared_memory",
    description: "공유 기억 카드를 삭제합니다.",
    parameters: {
      type: "object",
      properties: { memory_id: { type: "number", description: "기억 카드 번호" } },
      required: ["memory_id"],
      additionalProperties: false,
    },
  },
  {
    name: "plan_mission",
    description: "큰 목표를 봇별 실행 단계로 분해해 드래프트 미션을 만듭니다. 실행은 launch_mission으로 합니다.",
    parameters: {
      type: "object",
      properties: {
        goal: { type: "string", description: "미션 목표" },
        title: { type: "string", description: "미션 제목 (선택)" },
        auto_plan: { type: "boolean", description: "자동 단계 분해 여부" },
      },
      required: ["goal"],
      additionalProperties: false,
    },
  },
  {
    name: "launch_mission",
    description: "드래프트 미션의 대기 단계를 실제 업무로 생성해 봇에게 발송합니다.",
    parameters: {
      type: "object",
      properties: { mission_id: { type: "number", description: "미션 번호" } },
      required: ["mission_id"],
      additionalProperties: false,
    },
  },
  {
    name: "list_missions",
    description: "진행 중/완료된 미션 목록과 단계별 진행률을 조회합니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "run_dream_cycle",
    description: "Dreaming 기억 통합 사이클을 실행합니다. 최근 메시지·업무·승인·기억을 스캔해 중복/모순/노후 규칙과 반복 실패 패턴을 찾고, dry_run=false면 중복을 병합합니다.",
    parameters: {
      type: "object",
      properties: {
        dry_run: { type: "boolean", description: "true면 미리보기만, false면 중복 병합까지 적용" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "diagnose_stuck_task",
    description: "NeverStuck 절차로 멈춘 업무/반복 실패 봇을 진단합니다. 공유 가정, 경쟁 가설, 금지된 증상 패치, 반증 가능한 실험 1개를 돌려줍니다.",
    parameters: {
      type: "object",
      properties: {
        task_id: { type: "number", description: "멈춘 업무 번호 (선택)" },
        bot_id: { type: "string", description: "반복 실패 봇 id (선택)" },
        query: { type: "string", description: "증상/맥락 설명 (선택)" },
        attempts: { type: "number", description: "이미 시도한 횟수 (선택)" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "propose_harness_evolution",
    description: "RRSI 하네스 자기개선 제안을 기록합니다. 라운드당 최대 2개, SHA-256 시도집합 중복 금지, 비평가 안전/누출 심사 통과가 필요합니다.",
    parameters: {
      type: "object",
      properties: {
        component: { type: "string", description: "개선 대상 컴포넌트 (prompt/tool/workflow/ops/memory 등)" },
        hypothesis: { type: "string", description: "검증 가능한 개선 가설" },
        diff_summary: { type: "string", description: "변경 요약 (선택)" },
        evidence: { type: "string", description: "근거 (선택)" },
        target_memory_id: { type: "number", description: "대상 기억 카드 번호 (선택)" },
      },
      required: ["component", "hypothesis"],
      additionalProperties: false,
    },
  },
  {
    name: "hide_task_room",
    description: "완료(done)된 업무의 task:#N 주제방을 채팅방 목록에서 숨깁니다. 진행 중·미완료 업무는 숨길 수 없습니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        task_id: { type: "number", description: "완료된 업무 번호" },
      },
      required: ["task_id"],
      additionalProperties: false,
    },
  },
  {
    name: "hide_done_task_rooms",
    description: "현재 완료(done)된 모든 업무의 task:#N 주제방을 한 번에 숨깁니다. 진행 중인 업무방은 숨기지 않습니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "list_routines",
    description: "예약된 자동 루틴(정해진 시간마다 스스로 점검·보고하는 반복 작업) 목록과 다음 실행 시각·최근 실행 결과를 조회합니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "create_routine",
    description: "반복·예약 자동 루틴을 만듭니다. '매일 오전 9시에 해커톤 진행 상황 점검', '2시간마다 배포 상태 확인' 같은 요청은 save_shared_memory가 아니라 반드시 이 도구를 쓰세요. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        title: { type: "string", description: "루틴 제목 (120자 이내)" },
        prompt: { type: "string", description: "루틴이 할 일 (4000자 이내, 구체적으로)" },
        schedule_kind: { type: "string", enum: ["interval", "daily", "weekly"], description: "반복 방식 (기본 interval)" },
        interval_minutes: { type: "number", description: "interval일 때 반복 주기(분, 5~10080)" },
        time_of_day: { type: "string", description: "daily/weekly 실행 시각 HH:MM (기본 09:00)" },
        days_of_week: {
          type: "array",
          items: { type: "string" },
          description: "weekly 요일 (0=일~6=토, mon/월 같은 문자열도 허용, 기본 월~금)",
        },
        timezone: { type: "string", description: "IANA 시간대 (기본 Asia/Seoul)" },
        notify_policy: { type: "string", enum: ["changes_only", "always", "on_blocker"], description: "알림 정책 (기본 changes_only)" },
        allow_bot_outreach: { type: "boolean", description: "봇에게 메시지·업무·미션을 자동 실행해도 되는지 (기본 true)" },
        quiet_hours_start: { type: "string", description: "조용한 시간 시작 HH:MM (선택)" },
        quiet_hours_end: { type: "string", description: "조용한 시간 종료 HH:MM (선택)" },
      },
      required: ["title", "prompt"],
      additionalProperties: false,
    },
  },
  {
    name: "update_routine",
    description: "기존 루틴을 수정합니다. 일시중지(enabled=false)·재개(enabled=true)·주기/시각/프롬프트/알림 정책 변경에 사용합니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        routine_id: { type: "number", description: "루틴 번호" },
        title: { type: "string", description: "새 제목 (선택)" },
        prompt: { type: "string", description: "새 지시 내용 (선택)" },
        schedule_kind: { type: "string", enum: ["interval", "daily", "weekly"], description: "새 반복 방식 (선택)" },
        interval_minutes: { type: "number", description: "새 반복 주기(분, 선택)" },
        time_of_day: { type: "string", description: "새 실행 시각 HH:MM (선택)" },
        days_of_week: { type: "array", items: { type: "string" }, description: "새 요일 목록 (선택)" },
        timezone: { type: "string", description: "새 IANA 시간대 (선택)" },
        notify_policy: { type: "string", enum: ["changes_only", "always", "on_blocker"], description: "새 알림 정책 (선택)" },
        allow_bot_outreach: { type: "boolean", description: "봇 자동 실행 허용 여부 (선택)" },
        quiet_hours_start: { type: "string", description: "조용한 시간 시작 HH:MM (선택)" },
        quiet_hours_end: { type: "string", description: "조용한 시간 종료 HH:MM (선택)" },
        enabled: { type: "boolean", description: "false면 일시중지, true면 재개" },
      },
      required: ["routine_id"],
      additionalProperties: false,
    },
  },
  {
    name: "delete_routine",
    description: "루틴을 삭제합니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: { routine_id: { type: "number", description: "루틴 번호" } },
      required: ["routine_id"],
      additionalProperties: false,
    },
  },
  {
    name: "run_routine_now",
    description: "이미 승인된 루틴을 기다리지 않고 지금 즉시 1회 실행합니다. 사용자가 '지금 루틴 돌려줘'라고 할 때 사용하세요.",
    parameters: {
      type: "object",
      properties: { routine_id: { type: "number", description: "루틴 번호" } },
      required: ["routine_id"],
      additionalProperties: false,
    },
  },
  {
    name: "list_rooms",
    description: "허브의 활성 채팅방(그룹방 grp:* · 업무방 task:*) 목록과 멤버·최근 갱신 시각을 조회합니다. kind(grp/task/all)와 q(이름·id 부분일치)로 좁힐 수 있습니다.",
    parameters: {
      type: "object",
      properties: {
        kind: { type: "string", enum: ["all", "grp", "task"], description: "방 종류 필터 (기본 all)" },
        q: { type: "string", description: "방 이름·id 부분일치 검색어 (선택)" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "read_room_messages",
    description: "특정 방의 최근 대화를 읽습니다. room_id(grp:*·task:*·direct:*·peer:*·all) 또는 봇 id/표시 이름을 주면 그 봇의 1:1방을 읽습니다. 봇의 진행 여부·산출물·막힘은 업무 목록만 보지 말고 이 도구로 먼저 확인하세요.",
    parameters: {
      type: "object",
      properties: {
        room_id: { type: "string", description: "방 id (예: grp:hackathon-2026, task:12, all)" },
        peer: { type: "string", description: "봇 id 또는 표시 이름 (room_id 대신 사용)" },
        limit: { type: "number", description: "가져올 메시지 수 (1~40, 기본 15)" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "search_messages",
    description: "최근 메시지에서 키워드로 검색합니다. room_id를 주면 그 방 안에서만 찾습니다. 과거 대화·산출물·블로커 언급을 빠르게 찾을 때 사용하세요.",
    parameters: {
      type: "object",
      properties: {
        query: { type: "string", description: "검색어 (필수)" },
        room_id: { type: "string", description: "검색 범위를 좁힐 방 id (선택)" },
        limit: { type: "number", description: "최대 결과 수 (1~40, 기본 15)" },
      },
      required: ["query"],
      additionalProperties: false,
    },
  },
  {
    name: "fleet_health_audit",
    description: "전체 인프라를 감사합니다. 허브 버전 대비 구버전 호스트·봇, 오프라인 봇, API 끊김 봇, 하트비트가 멈춘 작업중 봇, 호스트에 보고됐지만 미등록된 에이전트를 구분해 보여줍니다.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "create_decision_card",
    description: "봇 보고의 막힘·선택지를 사람이 1탭으로 결정할 수 있는 승인(결정) 카드로 올립니다. 실행 전 확인 없이 즉시 카드만 생성하며, 어떤 봇 작업도 변경하지 않습니다.",
    parameters: {
      type: "object",
      properties: {
        title: { type: "string", description: "결정 제목 (필수, 200자 이내)" },
        summary: { type: "string", description: "배경·선택지 요약 (2000자 이내)" },
        peer_id: { type: "string", description: "요청 봇 id (선택, 기본 허브봇)" },
        room_id: { type: "string", description: "근거 대화방 id (선택)" },
      },
      required: ["title"],
      additionalProperties: false,
    },
  },
  {
    name: "create_room",
    description: "여러 봇·사람이 함께 쓸 그룹방을 만듭니다(이미 있으면 갱신). members에는 봇 id·별명·표시 이름을 넣을 수 있습니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        name: { type: "string", description: "방 이름 (64자 이내)" },
        members: { type: "array", items: { type: "string" }, description: "멤버(봇 id·별명·표시 이름) 1개 이상" },
        id: { type: "string", description: "방 id 직접 지정 (예: grp:hackathon-2026, 선택)" },
        bot_relay: { type: "boolean", description: "멤버 봇끼리 메시지를 중계할지 여부 (선택)" },
      },
      required: ["name", "members"],
      additionalProperties: false,
    },
  },
  {
    name: "update_peer",
    description: "구버전 호스트·봇에 원격 자기 업데이트를 요청합니다. 서버·호스트(openbot-host)도 대상이 될 수 있으며, 허브봇 자신은 지정할 수 없습니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: { peer_id: { type: "string", description: "대상 호스트·봇 id" } },
      required: ["peer_id"],
      additionalProperties: false,
    },
  },
  {
    name: "interrupt_peer",
    description: "폭주·무한루프 봇이나 호스트에 중단(interrupt) 신호를 보냅니다. 서버·호스트도 대상이 될 수 있으며, 허브봇 자신은 지정할 수 없습니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        peer_id: { type: "string", description: "대상 호스트·봇 id" },
        reason: { type: "string", description: "중단 사유 (선택)" },
      },
      required: ["peer_id"],
      additionalProperties: false,
    },
  },
  {
    name: "update_task",
    description: "기존 업무의 제목·상태·우선순위·마감기한(due_at)·담당 봇·진행 메모를 수정합니다. 마감을 비우려면 due_at에 빈 문자열을 주세요. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        task_id: { type: "number", description: "업무 번호" },
        title: { type: "string", description: "새 제목 (선택)" },
        status: { type: "string", enum: ["queued", "in_progress", "review", "done"], description: "새 상태 (선택)" },
        priority: { type: "string", enum: ["low", "normal", "high"], description: "새 우선순위 (선택)" },
        due_at: { type: "string", description: "마감기한 ISO-8601 또는 빈 문자열(마감 해제) (선택)" },
        latest_update: { type: "string", description: "진행 메모 (선택)" },
        assignees: { type: "array", items: { type: "string" }, description: "새 담당 봇 id 목록 (선택)" },
      },
      required: ["task_id"],
      additionalProperties: false,
    },
  },
  {
    name: "cancel_mission",
    description: "진행 중인 미션을 취소하고 남은 단계를 모두 중단 처리합니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: { mission_id: { type: "number", description: "미션 번호" } },
      required: ["mission_id"],
      additionalProperties: false,
    },
  },
  {
    name: "decide_approval",
    description: "대기 중인 승인(결정) 카드에 사람의 결정을 기록하고, 그 결정을 요청 봇과 원래 방에 즉시 회신합니다. decision=revise는 note(수정 지시)가 필수입니다. 실행 전 확인 설정이 켜져 있으면 먼저 미리보기를 반환합니다.",
    parameters: {
      type: "object",
      properties: {
        approval_id: { type: "number", description: "승인 카드 번호" },
        decision: { type: "string", enum: ["approve", "reject", "revise"], description: "결정" },
        note: { type: "string", description: "결정 메모·수정 지시 (선택)" },
      },
      required: ["approval_id", "decision"],
      additionalProperties: false,
    },
  },
];

function safeParseDays(value: unknown): number[] | undefined {
  try {
    return parseDaysOfWeekInput(value) ?? undefined;
  } catch {
    return undefined;
  }
}

function actionFromToolCall(name: string, rawArguments: string): HubBotAction | null {
  let args: Record<string, unknown> = {};
  try {
    const parsed = JSON.parse(rawArguments || "{}");
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) args = parsed as Record<string, unknown>;
  } catch {
    return null;
  }
  const str = (key: string): string => (typeof args[key] === "string" ? String(args[key]).trim() : "");
  const num = (key: string): number => (typeof args[key] === "number" ? Number(args[key]) : Number(args[key] ?? 0));
  switch (name) {
    case "get_fleet_status": return { type: "get_fleet_status" };
    case "list_tasks": return {
      type: "list_tasks",
      bot_id: str("bot_id") || null,
      status: normalizeHubBotTaskStatusFilter(str("status")),
      limit: clampHubBotTaskListLimit(num("limit")),
    };
    case "list_pending_approvals": return { type: "list_pending_approvals" };
    case "get_onboarding_guide": return { type: "get_onboarding_guide" };
    case "recommend_bot": return { type: "recommend_bot" };
    case "create_and_assign_task": return {
      type: "create_and_assign_task",
      title: str("title"),
      description: str("description"),
      bot_id: str("bot_id"),
      ...(hubBotDueAtToolInput(args.due_at) !== undefined
        ? { due_at: hubBotDueAtToolInput(args.due_at) ?? null }
        : {}),
    };
    case "reassign_task": return { type: "reassign_task", task_id: num("task_id"), bot_id: str("bot_id"), from_bot_id: str("from_bot_id") || null };
    case "send_message_to_bot": return { type: "send_message_to_bot", bot_id: str("bot_id"), text: str("text") };
    case "broadcast_message": {
      const botIds = Array.isArray(args.bot_ids)
        ? args.bot_ids.filter((id): id is string => typeof id === "string").map((id) => id.trim()).filter(Boolean)
        : [];
      return {
        type: "broadcast_message",
        text: str("text"),
        target: normalizeHubBotBroadcastTarget(args.target),
        ...(botIds.length ? { bot_ids: botIds } : {}),
      };
    }
    case "reconnect_bot": return { type: "reconnect_bot", bot_id: str("bot_id"), mode: str("mode") === "restart" ? "restart" : "probe" };
    case "clear_unanswered": return { type: "clear_unanswered", bot_id: str("bot_id") || null, all: args.all === true };
    case "save_shared_memory": return {
      type: "save_shared_memory",
      title: str("title"),
      rule: str("rule"),
      scope: str("scope") || undefined,
      tags: Array.isArray(args.tags) ? args.tags.filter((tag): tag is string => typeof tag === "string") : [],
    };
    case "list_shared_memories": return { type: "list_shared_memories" };
    case "delete_shared_memory": return { type: "delete_shared_memory", memory_id: num("memory_id") };
    case "plan_mission": return {
      type: "plan_mission",
      goal: str("goal"),
      title: str("title") || undefined,
      auto_plan: args.auto_plan !== false,
    };
    case "launch_mission": return { type: "launch_mission", mission_id: num("mission_id") };
    case "list_missions": return { type: "list_missions" };
    case "run_dream_cycle": return { type: "run_dream_cycle", dry_run: args.dry_run !== false };
    case "diagnose_stuck_task": return {
      type: "diagnose_stuck_task",
      task_id: num("task_id") > 0 ? num("task_id") : null,
      bot_id: str("bot_id") || null,
      query: str("query") || str("text") || "",
      attempts: num("attempts"),
    };
    case "propose_harness_evolution": return {
      type: "propose_harness_evolution",
      component: str("component"),
      hypothesis: str("hypothesis"),
      diff_summary: str("diff_summary"),
      evidence: str("evidence"),
      target_memory_id: num("target_memory_id") > 0 ? num("target_memory_id") : null,
    };
    case "hide_task_room": return { type: "hide_task_room", task_id: num("task_id") };
    case "hide_done_task_rooms": return { type: "hide_done_task_rooms" };
    case "list_routines": return { type: "list_routines" };
    case "create_routine": return {
      type: "create_routine",
      title: str("title"),
      prompt: str("prompt") || str("rule") || str("text"),
      schedule_kind: normalizeScheduleKind(str("schedule_kind")),
      interval_minutes: args.interval_minutes === undefined ? undefined : clampRoutineIntervalMinutes(num("interval_minutes")),
      time_of_day: normalizeTimeOfDay(str("time_of_day")) ?? undefined,
      days_of_week: safeParseDays(args.days_of_week),
      timezone: str("timezone") || undefined,
      notify_policy: normalizeNotifyPolicy(str("notify_policy")),
      allow_bot_outreach: args.allow_bot_outreach !== false,
      quiet_hours_start: normalizeTimeOfDay(str("quiet_hours_start")) ?? undefined,
      quiet_hours_end: normalizeTimeOfDay(str("quiet_hours_end")) ?? undefined,
    };
    case "update_routine": {
      const patch: HubBotAction = { type: "update_routine", routine_id: num("routine_id") };
      if (str("title")) patch.title = str("title");
      if (str("prompt")) patch.prompt = str("prompt");
      if (str("schedule_kind")) patch.schedule_kind = normalizeScheduleKind(str("schedule_kind"));
      if (args.interval_minutes !== undefined) patch.interval_minutes = clampRoutineIntervalMinutes(num("interval_minutes"));
      if (str("time_of_day")) patch.time_of_day = normalizeTimeOfDay(str("time_of_day")) ?? undefined;
      const days = safeParseDays(args.days_of_week);
      if (days) patch.days_of_week = days;
      if (str("timezone")) patch.timezone = str("timezone");
      if (str("notify_policy")) patch.notify_policy = normalizeNotifyPolicy(str("notify_policy"));
      if (typeof args.allow_bot_outreach === "boolean") patch.allow_bot_outreach = args.allow_bot_outreach;
      if (str("quiet_hours_start")) patch.quiet_hours_start = normalizeTimeOfDay(str("quiet_hours_start")) ?? undefined;
      if (str("quiet_hours_end")) patch.quiet_hours_end = normalizeTimeOfDay(str("quiet_hours_end")) ?? undefined;
      if (typeof args.enabled === "boolean") patch.enabled = args.enabled;
      return patch;
    }
    case "delete_routine": return { type: "delete_routine", routine_id: num("routine_id") };
    case "run_routine_now": return { type: "run_routine_now", routine_id: num("routine_id") };
    case "list_rooms": return { type: "list_rooms", kind: str("kind") || null, q: str("q") || null };
    case "read_room_messages": return {
      type: "read_room_messages",
      room_id: str("room_id") || null,
      peer: str("peer") || str("bot_id") || str("peer_id") || null,
      limit: num("limit") > 0 ? num("limit") : null,
    };
    case "search_messages": return {
      type: "search_messages",
      query: str("query") || str("q") || str("text"),
      room_id: str("room_id") || null,
      limit: num("limit") > 0 ? num("limit") : null,
    };
    case "fleet_health_audit": return { type: "fleet_health_audit" };
    case "create_decision_card": return {
      type: "create_decision_card",
      title: str("title"),
      summary: str("summary") || str("description"),
      peer_id: str("peer_id") || str("bot_id") || null,
      room_id: str("room_id") || null,
    };
    case "create_room": return {
      type: "create_room",
      name: str("name"),
      members: Array.isArray(args.members)
        ? args.members.filter((member): member is string => typeof member === "string").map((member) => member.trim()).filter(Boolean)
        : [],
      id: str("id") || null,
      bot_relay: args.bot_relay === true,
    };
    case "update_peer": return { type: "update_peer", peer_id: str("peer_id") || str("bot_id") };
    case "interrupt_peer": return {
      type: "interrupt_peer",
      peer_id: str("peer_id") || str("bot_id"),
      reason: str("reason") || null,
    };
    case "update_task": {
      const taskId = num("task_id");
      const patch: HubBotAction = { type: "update_task", task_id: taskId };
      if (str("title")) patch.title = str("title");
      if (str("status")) patch.status = str("status").toLowerCase();
      if (str("priority")) patch.priority = str("priority").toLowerCase();
      const due = hubBotDueAtToolInput(args.due_at);
      if (due !== undefined) patch.due_at = due;
      if (str("latest_update")) patch.latest_update = str("latest_update");
      if (Array.isArray(args.assignees)) {
        const assignees = args.assignees
          .filter((member): member is string => typeof member === "string")
          .map((member) => member.trim())
          .filter(Boolean);
        if (assignees.length) patch.assignees = assignees;
      }
      return patch;
    }
    case "cancel_mission": return { type: "cancel_mission", mission_id: num("mission_id") };
    case "decide_approval": {
      const decision = str("decision").toLowerCase();
      // Unknown decisions stay unnormalized so `evaluateHubBotAction` denies them
      // instead of silently turning into a real approve/revise.
      const normalized = decision === "approve" || decision === "approved"
        ? "approve"
        : decision === "reject" || decision === "rejected"
          ? "reject"
          : decision === "revise" || decision === "revised"
            ? "revise"
            : decision;
      return {
        type: "decide_approval",
        approval_id: num("approval_id"),
        decision: normalized as "approve" | "reject" | "revise",
        note: str("note") || str("decision_note") || null,
      };
    }
    default: return null;
  }
}

export function actionFromToolCallForTest(name: string, rawArguments: string): HubBotAction | null {
  return actionFromToolCall(name, rawArguments);
}

/**
 * Coalescing safety net for models that (still) loop `send_message_to_bot`.
 *
 * When ONE LLM turn emits 2+ `send_message_to_bot` calls sharing the same
 * trimmed text, they are collapsed into a SINGLE `broadcast_message` action
 * (deduped recipient ids, first-occurrence order preserved). This runs BEFORE
 * the `require_confirmation` gate, so the staged preview covers every bot
 * instead of dropping recipients 2..N on the early return. Distinct messages
 * stay separate `send_message_to_bot` actions.
 */
export function coalesceHubBotToolActions(actions: HubBotAction[]): HubBotAction[] {
  const list = Array.isArray(actions) ? actions : [];
  const groups = new Map<string, string[]>();
  for (const action of list) {
    if (!action || action.type !== "send_message_to_bot") continue;
    const text = (action.text ?? "").trim();
    const botId = (action.bot_id ?? "").trim();
    if (!text || !botId) continue;
    const ids = groups.get(text) ?? [];
    ids.push(botId);
    groups.set(text, ids);
  }
  const coalesceTexts = new Set<string>();
  for (const [text, ids] of groups) {
    if (ids.length >= 2) coalesceTexts.add(text);
  }
  if (!coalesceTexts.size) return [...list];
  const emitted = new Set<string>();
  const out: HubBotAction[] = [];
  for (const action of list) {
    if (action && action.type === "send_message_to_bot") {
      const text = (action.text ?? "").trim();
      if (coalesceTexts.has(text)) {
        if (emitted.has(text)) continue;
        emitted.add(text);
        const botIds: string[] = [];
        const seen = new Set<string>();
        for (const botId of groups.get(text) ?? []) {
          if (seen.has(botId)) continue;
          seen.add(botId);
          botIds.push(botId);
        }
        out.push({ type: "broadcast_message", text, target: "all_bots", bot_ids: botIds });
        continue;
      }
    }
    out.push(action);
  }
  return out;
}

// -- Structured report card (` ```hubbot-card ` JSON) ------------------------

export type HubBotCardItemTone = "info" | "review" | "neutral" | "success" | "warn" | "danger";
export type HubBotCardCalloutTone = "warn" | "warning" | "info" | "danger" | "success";
export type HubBotCardActionKind = "send" | "expand";

export interface HubBotCardItem {
  id?: string;
  title: string;
  meta?: string;
  badge?: string;
  tone?: HubBotCardItemTone;
}

export interface HubBotCardCallout {
  tone?: HubBotCardCalloutTone;
  title: string;
  body: string;
}

export interface HubBotCardAction {
  label: string;
  prompt?: string;
  action?: HubBotCardActionKind;
  primary?: boolean;
}

export interface HubBotCardSpec {
  title: string;
  subtitle?: string;
  items?: HubBotCardItem[];
  callout?: HubBotCardCallout;
  actions?: HubBotCardAction[];
}

/** Canonical fence language tag shared verbatim with Mobile & Web. */
export const HUBBOT_CARD_FENCE = "hubbot-card";

const HUBBOT_CARD_ITEM_TONES: readonly HubBotCardItemTone[] = Object.freeze([
  "info",
  "review",
  "neutral",
  "success",
  "warn",
  "danger",
]);
const HUBBOT_CARD_CALLOUT_TONES: readonly HubBotCardCalloutTone[] = Object.freeze([
  "warn",
  "warning",
  "info",
  "danger",
  "success",
]);

/** Infer an item tone from a plain-string item the LLM emitted. */
function inferHubBotCardItemTone(text: string): HubBotCardItemTone | undefined {
  const value = (text ?? "").trim();
  if (!value) return undefined;
  if (/^🚨|긴급|장애|실패|오류|에러|중단|중지/.test(value)) return "danger";
  if (/^⚠️|주의|경고|위험|지연/.test(value)) return "warn";
  if (/^✅|완료|성공|정상/.test(value)) return "success";
  if (/^⏳|진행\s*중|진행|대기|예정|리뷰/.test(value)) return "review";
  return undefined;
}

function inferHubBotCardItemBadge(text: string): string | undefined {
  const match = /^([\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}\u{2B00}-\u{2BFF}\u{FE0F}]+)/u.exec((text ?? "").trim());
  return match?.[1]?.trim() || undefined;
}

function cardText(value: unknown, max = 240): string {
  if (typeof value !== "string") return "";
  return clip(value, max);
}

function cardOptionalText(value: unknown, max = 240): string | undefined {
  const text = cardText(value, max);
  return text ? text : undefined;
}

/**
 * Validate + normalize an arbitrary payload into a `HubBotCardSpec`.
 * Returns `null` for anything that cannot be rendered as a card (no title).
 */
export function normalizeHubBotCardSpec(value: unknown): HubBotCardSpec | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const raw = value as Record<string, unknown>;
  const title = cardText(raw.title, 160);
  if (!title) return null;
  const spec: HubBotCardSpec = { title };
  const subtitle = cardOptionalText(raw.subtitle, 240);
  if (subtitle) spec.subtitle = subtitle;
  if (Array.isArray(raw.items)) {
    const items: HubBotCardItem[] = [];
    for (const entry of raw.items) {
      // LLMs regularly emit a plain string list instead of objects. Promote a
      // non-empty string to a full item so the card still renders.
      if (typeof entry === "string") {
        const itemTitle = cardText(entry, 160);
        if (!itemTitle) continue;
        const item: HubBotCardItem = { title: itemTitle };
        const tone = inferHubBotCardItemTone(itemTitle);
        if (tone) item.tone = tone;
        const badge = inferHubBotCardItemBadge(itemTitle);
        if (badge) item.badge = badge;
        items.push(item);
        continue;
      }
      if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
      const row = entry as Record<string, unknown>;
      const itemTitle = cardText(row.title, 160);
      if (!itemTitle) continue;
      const item: HubBotCardItem = { title: itemTitle };
      const id = cardOptionalText(row.id, 80);
      if (id) item.id = id;
      const meta = cardOptionalText(row.meta, 160);
      if (meta) item.meta = meta;
      const badge = cardOptionalText(row.badge, 40);
      if (badge) item.badge = badge;
      const tone = typeof row.tone === "string" ? row.tone.trim().toLowerCase() : "";
      if ((HUBBOT_CARD_ITEM_TONES as readonly string[]).includes(tone)) item.tone = tone as HubBotCardItemTone;
      items.push(item);
    }
    if (items.length) spec.items = items;
  }
  const rawCallout = raw.callout;
  if (typeof rawCallout === "string") {
    const calloutBody = cardText(rawCallout, 400);
    if (calloutBody) {
      spec.callout = { tone: "warning", title: "요약", body: calloutBody };
    }
  } else if (rawCallout && typeof rawCallout === "object" && !Array.isArray(rawCallout)) {
    const calloutRow = rawCallout as Record<string, unknown>;
    const calloutTitle = cardText(calloutRow.title, 120);
    const calloutBody = cardText(calloutRow.body, 400);
    if (calloutTitle && calloutBody) {
      const callout: HubBotCardCallout = { title: calloutTitle, body: calloutBody };
      const tone = typeof calloutRow.tone === "string" ? calloutRow.tone.trim().toLowerCase() : "";
      if ((HUBBOT_CARD_CALLOUT_TONES as readonly string[]).includes(tone)) {
        callout.tone = tone as HubBotCardCalloutTone;
      }
      spec.callout = callout;
    }
  }
  if (Array.isArray(raw.actions)) {
    const actions: HubBotCardAction[] = [];
    for (const entry of raw.actions) {
      if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
      const row = entry as Record<string, unknown>;
      const label = cardText(row.label, 60);
      if (!label) continue;
      const action: HubBotCardAction = { label };
      const prompt = cardOptionalText(row.prompt, 400);
      if (prompt) action.prompt = prompt;
      if (row.action === "send" || row.action === "expand") action.action = row.action;
      if (row.primary === true) action.primary = true;
      actions.push(action);
    }
    if (actions.length) spec.actions = actions;
  }
  return spec;
}

/**
 * Render a validated `HubBotCardSpec` as a fenced ```hubbot-card JSON block.
 * Throws when the spec has no usable title so a broken card never ships.
 */
export function formatHubBotCardBlock(spec: HubBotCardSpec): string {
  const normalized = normalizeHubBotCardSpec(spec);
  if (!normalized) {
    throw new Error("hubbot-card: title is required");
  }
  return [`\`\`\`${HUBBOT_CARD_FENCE}`, JSON.stringify(normalized, null, 2), "```"].join("\n");
}

/**
 * Extract the first ```hubbot-card block from an assistant reply.
 *
 * Never throws: malformed JSON yields `{ card: null }` and the broken block is
 * stripped from `remainingText` so clients can fall back to crisp plain text
 * without ever echoing raw JSON to a human. Handles both a bare card fence and
 * the `LLM wrapped the card in an outer ``` fence` case.
 */
export function extractHubBotCard(text: string): { card: HubBotCardSpec | null; remainingText: string } {
  const source = typeof text === "string" ? text : "";
  if (!source) return { card: null, remainingText: "" };
  const patterns = [
    // Nested: outer ``` fence wrapping a ```hubbot-card fence.
    /```[ \t]*\n[ \t]*```hubbot-card[^\n]*\n([\s\S]*?)```[ \t]*\n?[ \t]*```/,
    // Standard single fence.
    /```hubbot-card[^\n]*\n([\s\S]*?)```/,
  ];
  for (const fence of patterns) {
    const match = fence.exec(source);
    if (!match) continue;
    const payload = match[1]
      .replace(/^\s*```hubbot-card[^\n]*\n/i, "")
      .replace(/\n\s*```\s*$/, "");
    let card: HubBotCardSpec | null = null;
    try {
      card = normalizeHubBotCardSpec(JSON.parse(payload.trim()));
    } catch {
      card = null;
    }
    const remainingText = (source.slice(0, match.index) + source.slice(match.index + match[0].length))
      .replace(/\n{3,}/g, "\n\n")
      .trim();
    return { card, remainingText };
  }
  return { card: null, remainingText: source };
}

/** Backward-compatible alias for `extractHubBotCard`. */
export function parseHubBotCardBlock(text: string): { card: HubBotCardSpec | null; remainingText: string } {
  return extractHubBotCard(text);
}

/**
 * Deterministic last-mile cleanup for voice-call replies.
 *
 * Voice output must sound spoken: no card JSON, no `[선택지]` menus, no
 * markdown syntax. A response that was only a card falls back to the card's
 * title + subtitle + callout so the operator still hears the content.
 */
export function sanitizeHubBotVoiceReply(text: string): string {
  const source = typeof text === "string" ? text : "";
  if (!source.trim()) return "";
  const fallbackParts: string[] = [];
  const captureCard = (payload: string) => {
    try {
      const spec = normalizeHubBotCardSpec(JSON.parse(payload.trim()));
      if (!spec) return;
      const parts = [spec.title, spec.subtitle ?? ""];
      if (spec.callout) parts.push(`${spec.callout.title}: ${spec.callout.body}`);
      const rendered = parts.filter(Boolean).join(". ").trim();
      if (rendered) fallbackParts.push(rendered);
    } catch { /* malformed card: still strip it below */ }
  };
  let working = source
    .replace(/```[ \t]*\n[ \t]*```hubbot-card[^\n]*\n([\s\S]*?)```[ \t]*\n?[ \t]*```/g, (_full, payload: string) => {
      captureCard(payload);
      return " ";
    })
    .replace(/```hubbot-card[^\n]*\n([\s\S]*?)```/g, (_full, payload: string) => {
      captureCard(payload);
      return " ";
    });
  let cleaned = working
    .replace(/\[(?:선택지|Choices|CHOICES)\][\s\S]*/i, " ")
    .replace(/```[\s\S]*?```/g, " ")
    .replace(/```/g, " ")
    .replace(/^[ \t]{0,3}#{1,6}[ \t]*/gm, "")
    .replace(/\*\*/g, "")
    .replace(/`([^`]*)`/g, "$1")
    .replace(/`/g, "")
    .replace(/[ \t]+/g, " ")
    .replace(/\s*\n\s*/g, " ")
    .replace(/\s{2,}/g, " ")
    .trim();
  if (!cleaned) cleaned = fallbackParts.join(" ").replace(/\s+/g, " ").trim();
  return cleaned;
}

export interface HubBotWatchdogBackgroundVerdict {
  silent: boolean;
  text: string;
}

/** Markers a background triage turn may answer with to mean "stay quiet". */
const HUBBOT_WATCHDOG_SILENT_MARKERS = ["[SILENT]", "SILENT", "[NO_ALERT]", "NO_ALERT"] as const;

/**
 * Interprets a background watchdog triage reply.
 *
 * Empty output and any `[SILENT]` / `SILENT` / `NO_ALERT` / `[NO_ALERT]` marker
 * (case-insensitive, leading/trailing whitespace ignored) mean "say nothing".
 * Everything else is a real contextual note HubBot decided to send.
 */
export function parseWatchdogBackgroundVerdict(rawText: string): HubBotWatchdogBackgroundVerdict {
  const text = typeof rawText === "string" ? rawText.trim() : "";
  if (!text) return { silent: true, text: "" };
  const upper = text.toUpperCase();
  for (const marker of HUBBOT_WATCHDOG_SILENT_MARKERS) {
    // Equals or merely starts with the marker (e.g. "[SILENT] — 이미 논의됨"):
    // any trailing explanation is reasoning, never something to send to chat.
    if (upper === marker || upper.startsWith(marker)) return { silent: true, text: "" };
  }
  return { silent: false, text };
}

export interface HubBotBackgroundWatchdogInput {
  config: HubBotConfig;
  signals: Array<{ key: string; line: string }>;
  briefingSummary?: string;
}

export interface HubBotBackgroundWatchdogResult {
  silent: boolean;
  posted: boolean;
  text: string;
}

/**
 * `HubBotConfig` carries no explicit mode, but some callers pass the public
 * config through; an explicit valid mode always wins over the derived one.
 */
function resolveHubBotWatchdogMode(config: HubBotConfig): HubBotMode {
  const explicit = (config as (HubBotConfig & { mode?: unknown }) | null | undefined)?.mode;
  if (explicit === "autonomous" || explicit === "builtin_stage1") return explicit;
  return deriveHubBotMode(config);
}

/**
 * The triage instruction handed to the LLM on a background tick. Deliberately
 * blunt about the `[SILENT]` default and about never echoing mechanical text:
 * silence is the expected answer for anything the operator already knows.
 */
function buildHubBotBackgroundWatchdogPrompt(
  signals: Array<{ key: string; line: string }>,
  briefingSummary?: string,
): string {
  const summary = (briefingSummary ?? "").trim();
  return [
    "[백그라운드 허브 모니터링 신호]",
    ...signals.map((signal) => signal.line),
    ...(summary ? ["", `브리핑 요약: ${summary}`] : []),
    "",
    "지금은 운영자의 채팅 메시지가 아니라 백그라운드 점검입니다.",
    "위 신호를 최근 대화 기록과 운영 규칙·기억에 비추어 판단하세요.",
    "• 운영자가 이미 알고 있거나, 최근에 논의했거나, 우선순위가 낮거나, 맥락에서 벗어난 잡음이면 `[SILENT]` 한 줄만 답하세요.",
    "• 정말로 새롭고 급하며 지금 바로 행동이 필요할 때만, 자연스러운 한국어 1~2문장으로 짧게 알리세요.",
    "• 기계적 템플릿(예: \"🐝 확인이 필요한 항목 N건이에요.\"), 항목 나열, [선택지] 목록은 절대 쓰지 마세요.",
    "• 도구를 호출하지 말고 텍스트로만 답하세요.",
  ].join("\n");
}

export interface HubBotSnapshotInput {
  config: {
    provider: string;
    auth_type: string;
    model: string;
    confirm_before_action: boolean;
    auto_welcome: boolean;
    configured: boolean;
  };
  mode: "autonomous" | "builtin_stage1";
  activity: HubBotActivity;
  activityDetail?: string;
  activityUpdatedAt?: number | null;
  pendingAction?: { id: string; summary: string } | null;
  lastMessage?: { id: number; from_id: string; text: string; created_at: string } | null;
  ops?: {
    proactive_watchdog: boolean;
    stall_threshold_minutes: number;
    needs_you_count: number;
    active_memories_count: number;
    running_missions_count: number;
  } | null;
  skills?: {
    enabled_skills: string[];
    last_dream_at: number | null;
    pending_evolutions_count: number;
  } | null;
}

export function buildHubBotSnapshot(input: HubBotSnapshotInput): Record<string, unknown> {
  const autonomous = input.mode === "autonomous";
  const defaultDetail = autonomous ? "AI 자율 운영 대기 중" : "기본 운영 모드 (API/구독 연결 가능)";
  return {
    id: HUBBOT_ID,
    name: HUBBOT_NAME,
    display_name: HUBBOT_NAME,
    kind: "hubbot",
    is_builtin: true,
    status: "online",
    online: true,
    room_id: HUBBOT_ROOM_ID,
    activity: input.activity,
    activity_detail: input.activityDetail || defaultDetail,
    ...(input.activityUpdatedAt !== null && input.activityUpdatedAt !== undefined
      ? { activity_updated_at: input.activityUpdatedAt }
      : {}),
    summary: HUBBOT_SUMMARY,
    mode: input.mode,
    provider: input.config.provider || "none",
    auth_type: input.config.auth_type || "none",
    model: input.config.model || "",
    configured: Boolean(input.config.configured),
    confirm_before_action: input.config.confirm_before_action !== false,
    auto_welcome: input.config.auto_welcome !== false,
    avatar_id: HUBBOT_AVATAR_ID,
    avatar_color: HUBBOT_AVATAR_COLOR,
    pending_action: input.pendingAction ?? null,
    last_message: input.lastMessage ?? null,
    proactive_watchdog: input.ops?.proactive_watchdog !== false,
    stall_threshold_minutes: typeof input.ops?.stall_threshold_minutes === "number"
      ? input.ops.stall_threshold_minutes
      : 15,
    needs_you_count: Number(input.ops?.needs_you_count ?? 0) || 0,
    active_memories_count: Number(input.ops?.active_memories_count ?? 0) || 0,
    running_missions_count: Number(input.ops?.running_missions_count ?? 0) || 0,
    ...(input.skills
      ? {
          enabled_skills: Array.isArray(input.skills.enabled_skills) ? [...input.skills.enabled_skills] : [],
          last_dream_at: input.skills.last_dream_at ?? null,
          pending_evolutions_count: Number(input.skills.pending_evolutions_count ?? 0) || 0,
        }
      : {}),
  };
}

export function buildHubBotWelcomeMessage(peers: HubBotPeerView[]): string {
  const external = peers.filter((peer) => peer.id !== HUBBOT_ID && !isHuman(peer));
  if (external.length === 0) {
    return [
      "안녕하세요! 저는 내장 운영 비서 **허브봇**입니다. 🐝",
      "",
      "아직 연결된 봇이 없어요. 함께 시작해 볼까요?",
      "봇을 연결하면 제가 현황 파악, 업무 배분, 장애 복구, 승인·미응답 정리까지 도와드립니다.",
      "",
      "**빠른 시작**",
      "1. 앱봇(피클·부이) 연결",
      "2. 클라우드 봇(뮤즈·그록봇) 연결",
      "3. 내 PC·서버 봇(OpenBot·Hermes·코딩 CLI) 연결",
      "4. AI 데스크톱 앱(Claude·Cursor) 연결",
      "",
      "AI 두뇌(API 키 또는 구독 인증)를 연결하면 자유로운 대화도 가능합니다. 지금은 기본 모드로도 충분히 안내해 드릴게요.",
      "",
      choicesBlock([
        "온보딩 시작",
        "봇 연결 방법 알려줘",
        "AI 두뇌 연결하기",
        "허브봇 사용법",
      ]),
    ].join("\n");
  }
  const online = external.filter((peer) => peer.status === "online").length;
  return [
    "안녕하세요! 내장 운영 비서 **허브봇**입니다. 🐝",
    "",
    `현재 외부 봇 ${external.length}대를 관리 중입니다 (온라인 ${online}대).`,
    "아래에서 바로 운영을 시작해 보세요:",
    "",
    choicesBlock([
      "봇 현황 보여줘",
      "유휴 봇에 업무 배분",
      "끊긴 봇 복구",
      "AI 두뇌 연결하기",
    ]),
  ].join("\n");
}

export interface HubBotTurnInput {
  sender_id: string;
  text: string;
  message_id?: number | null;
  config: HubBotConfig;
  mode: "autonomous" | "builtin_stage1";
  /** True while a voice call is active; switches replies to spoken Korean. */
  voiceCall?: boolean;
  /** Per-turn cancellation: a superseded turn aborts its in-flight LLM call. */
  signal?: AbortSignal;
  /** Optional per-turn LLM timeout override (voice turns use a brisk 30s). */
  timeoutMs?: number;
  /** Optional granular progress callback for live "working" presence labels. */
  onProgress?: (detail: string) => void;
  /**
   * Optional 2-tier decision runtime (telemetry sink). Injected by the broker so
   * the engine stays storage-agnostic and privacy-safe telemetry is opt-in.
   */
  decision?: HubBotDecisionRuntime | null;
  /** Compressed decision-tier facts injected into the main-LLM system prompt. */
  decisionContext?: string;
}

/** Telemetry sink for decision events (never receives raw user text). */
export interface HubBotDecisionRuntime {
  recordEvent(event: HubBotDecisionEventInput): void;
}

const HUBBOT_TOOL_PROGRESS_LABELS: Record<string, string> = {
  list_peers: "봇 현황 확인 중…",
  get_status: "봇 현황 확인 중…",
  send_message: "봇에게 작업 전달 중…",
  broadcast_message: "전체 봇에게 일괄 전달 중…",
  delegate_task: "봇에게 작업 전달 중…",
  run_dream_cycle: "기억 통합 실행 중…",
  diagnose_stuck_task: "막힌 작업 원인 분석 중…",
  create_mission: "미션 계획 수립 중…",
  hide_task_room: "완료 업무방 숨기는 중…",
  hide_done_task_rooms: "완료 업무방 정리 중…",
  list_rooms: "채팅방 목록 확인 중…",
  read_room_messages: "방 대화 읽는 중…",
  search_messages: "메시지 검색 중…",
  fleet_health_audit: "인프라 감사 중…",
  create_decision_card: "결정 카드 만드는 중…",
  create_room: "그룹방 만드는 중…",
  update_peer: "원격 업데이트 요청 중…",
  interrupt_peer: "중단 신호 보내는 중…",
  update_task: "업무 수정 중…",
  cancel_mission: "미션 취소 중…",
  decide_approval: "결정 회신 중…",
};

function hubBotToolProgressLabel(toolName: string): string {
  return HUBBOT_TOOL_PROGRESS_LABELS[toolName] ?? `도구 실행 중 (${toolName})…`;
}

export interface HubBotTurnResult {
  text: string;
  staged?: boolean;
  action_id?: string;
  fallback?: boolean;
}

// -- Scheduled autonomous routines ------------------------------------------

export const HUBBOT_ROUTINE_MAX_TOOL_ROUNDS = 3;
export const HUBBOT_ROUTINE_MAX_OUTREACH = 3;

/** Read tools an unattended routine tick may execute without confirmation. */
export const HUBBOT_ROUTINE_READ_TOOLS: readonly string[] = Object.freeze([
  "get_fleet_status",
  "list_tasks",
  "list_pending_approvals",
  "list_shared_memories",
  "list_missions",
  "list_routines",
  "diagnose_stuck_task",
  // COO room intel + infra audit run unattended: a "해커톤 진행 감시" routine
  // must be able to read `grp:hackathon-*`, spot `due_at` deadlines and raise a
  // formal `create_decision_card` without ever mutating a bot.
  "list_rooms",
  "read_room_messages",
  "search_messages",
  "fleet_health_audit",
  "create_decision_card",
]);

/** Safe, progress-driving outreach (only when `allow_bot_outreach === true`). */
export const HUBBOT_ROUTINE_OUTREACH_TOOLS: readonly string[] = Object.freeze([
  "send_message_to_bot",
  "create_and_assign_task",
  "plan_mission",
  "launch_mission",
]);

export interface HubBotRoutineTurnInput {
  config: HubBotConfig;
  routine: HubBotRoutinePublic;
  trigger: HubBotRoutineTrigger;
  timeoutMs?: number;
}

export interface HubBotRoutineTurnOutcome {
  status: "ok" | "silent" | "error";
  notified: boolean;
  actions: string[];
  summary: string;
}

export class HubBotEngine {
  private pending = new Map<string, PendingHubBotAction>();
  private pendingSeq = 0;

  constructor(private readonly host: HubBotHost) {}

  listPendingActions(): PendingHubBotAction[] {
    this.prunePending();
    return Array.from(this.pending.values());
  }

  getPendingAction(senderId: string): PendingHubBotAction | null {
    this.prunePending();
    return this.pending.get(senderId) ?? null;
  }

  getLatestPendingSummary(): { id: string; summary: string } | null {
    this.prunePending();
    const latest = Array.from(this.pending.values()).sort((a, b) => b.created_at - a.created_at)[0];
    return latest ? { id: latest.id, summary: latest.summary } : null;
  }

  clearPending(senderId: string): boolean {
    return this.pending.delete(senderId);
  }

  private prunePending(): void {
    const now = Date.now();
    for (const [senderId, pending] of this.pending) {
      if (pending.expires_at <= now) this.pending.delete(senderId);
    }
  }

  /**
   * Background watchdog triage: HubBot — never a mechanical template — decides
   * whether fresh hub monitoring signals are worth an operator message.
   *
   * Fail-quiet by design: a non-autonomous mode, an empty signal list, an LLM
   * error/timeout, or any unexpected failure means "say nothing". The chat room
   * must never receive a `🐝 확인이 필요한 항목 N건이에요.` template from a
   * background tick.
   */
  async evaluateBackgroundWatchdog(input: HubBotBackgroundWatchdogInput): Promise<HubBotBackgroundWatchdogResult> {
    const quiet: HubBotBackgroundWatchdogResult = { silent: true, posted: false, text: "" };
    try {
      if (resolveHubBotWatchdogMode(input.config) !== "autonomous") return quiet;
      const signals = (input.signals ?? [])
        .map((signal) => ({ key: (signal?.key ?? "").trim(), line: (signal?.line ?? "").trim() }))
        .filter((signal) => signal.line.length > 0);
      if (!signals.length) return quiet;

      const messages: HubBotLLMMessage[] = [
        { role: "system", content: this.systemPrompt(input.config) },
        ...this.historyMessages(12),
        { role: "user", content: buildHubBotBackgroundWatchdogPrompt(signals, input.briefingSummary) },
      ];
      // Triage needs no tools: it only reads the signals + recent context.
      const result = await callHubBotLLM(input.config, messages, []);
      if (!result.ok) return quiet;

      const verdict = parseWatchdogBackgroundVerdict(result.content);
      if (verdict.silent) return quiet;
      const text = verdict.text.trim();
      if (!text) return quiet;
      if (!this.host.postProactiveToHubChat) return quiet;
      this.host.postProactiveToHubChat(text);
      return { silent: false, posted: true, text };
    } catch {
      // Background ticks are best-effort: never spam, never throw into the broker.
      return quiet;
    }
  }

  private externalPeers(): HubBotPeerView[] {
    return this.host.listPeers().filter((peer) => peer.id !== HUBBOT_ID && !isHuman(peer));
  }

  // -- scheduled autonomous routines --------------------------------------

  /**
   * Runs ONE routine tick. Completely isolated from interactive chat turns:
   * it never touches the pending-action map, never uses `direct:hubbot`'s
   * AbortController and never aborts an in-flight user turn.
   */
  async executeRoutineTurn(input: HubBotRoutineTurnInput): Promise<HubBotRoutineTurnOutcome> {
    try {
      if (resolveHubBotWatchdogMode(input.config) === "autonomous") {
        return await this.runAutonomousRoutine(input);
      }
      return this.runStage1Routine(input);
    } catch (error) {
      const message = redactSecrets(error instanceof Error ? error.message : String(error), [
        input.config.api_key,
        input.config.oauth_token,
        input.config.oauth_refresh_token,
        input.config.decision_api_key,
      ]);
      return { status: "error", notified: false, actions: [], summary: clip(message, 400) };
    }
  }

  /** Post a routine report into the operator's `direct:hubbot` room. */
  private postRoutineReport(routine: HubBotRoutinePublic, reply: string): boolean {
    const body = (reply ?? "").trim();
    if (!body) return false;
    const poster = this.host.postProactiveToHubChat;
    if (!poster) return false;
    try {
      poster.call(this.host, `⏰ **[루틴 · ${clip(routine.title, 80)}]**\n\n${body}`);
      return true;
    } catch {
      return false;
    }
  }

  /** Strip card fences and `[선택지]` menus: a routine report is plain prose. */
  private cleanRoutineReply(text: string): string {
    const raw = typeof text === "string" ? text : "";
    if (!raw.trim()) return "";
    const { remainingText } = extractHubBotCard(raw);
    const withoutChoices = remainingText.split("[선택지]")[0];
    return (withoutChoices || remainingText).trim();
  }

  private routineGroupRoomLines(): string[] {
    let rooms: Array<{ id: string; name: string; members: string[] }> = [];
    try {
      rooms = this.host.listGroupRooms?.() ?? [];
    } catch {
      rooms = [];
    }
    if (!rooms.length) return ["[그룹 채팅방]", "• 없음"];
    return [
      "[그룹 채팅방]",
      ...rooms.slice(0, 12).map((room) => `• ${room.id} ${room.name || "(이름 없음)"} · 멤버 ${room.members.length}명`),
    ];
  }

  private buildRoutineSystemPrompt(routine: HubBotRoutinePublic): string {
    const notifyPolicy = routine.notify_policy;
    const allowOutreach = routine.allow_bot_outreach ? "허용" : "금지";
    let activeMemories = "";
    try {
      activeMemories = (this.host.activeMemoriesBlock?.() ?? "").trim();
    } catch {
      activeMemories = "";
    }
    return [
      "당신은 peers 브릿지 허브의 내장 운영 비서 '허브봇'입니다.",
      "지금은 사용자 채팅이 아니라 예약된 자동 루틴 실행입니다. 짧고 실행 중심적인 한국어 보고를 작성하세요.",
      "",
      `[루틴 #${routine.id}] ${routine.title}`,
      `• 지시: ${routine.prompt}`,
      `• 알림 정책: ${notifyPolicy} · 봇 자동 실행: ${allowOutreach}`,
      `• 최근 실행 요약: ${routine.last_summary ? clip(routine.last_summary, 400) : "없음"}`,
      "",
      buildHubBotCoreOpsPrompt(),
      ...(activeMemories ? ["", activeMemories] : []),
      "",
      "[허용되는 도구]",
      `• 읽기 전용: ${HUBBOT_ROUTINE_READ_TOOLS.join(", ")}`,
      routine.allow_bot_outreach
        ? `• 진행 독려(자동 실행, 실행당 최대 ${HUBBOT_ROUTINE_MAX_OUTREACH}건 메시지): ${HUBBOT_ROUTINE_OUTREACH_TOOLS.join(", ")}`
        : "• 진행 독려: 이 루틴은 봇 자동 실행이 금지되어 있습니다 (읽기 도구만 사용).",
      "• 삭제(delete_*)·숨김(hide_*)·전체 공지(broadcast_message)·루틴 생성/수정/삭제는 무인 실행에서 금지됩니다.",
      "",
      "[규칙]",
      "• 새롭고 의미 있는 변화나 조치가 있을 때만 1~4문장으로 간결하게 보고하세요.",
      "• 지난 실행에서 이미 보고한 내용을 반복하지 마세요.",
      notifyPolicy === "always"
        ? "• 이 루틴은 항상 보고합니다. 변화가 없으면 '변경 사항 없음' 한 줄로만 답하세요."
        : "• 보고할 변화가 없으면 `[SILENT]` 한 줄만 답하세요 (채팅에 게시되지 않습니다).",
      "• ```hubbot-card 코드블록, [선택지], 마크다운 표는 쓰지 마세요.",
    ].filter((line, index, all) => line !== "" || (index > 0 && all[index - 1] !== "")).join("\n");
  }

  private buildRoutineUserMessage(routine: HubBotRoutinePublic): string {
    const peers = this.externalPeers();
    const bots = this.assignableBots();
    const hosts = this.hostPeers();
    const taskMap = this.activeTaskMap();
    const tasks = this.host.listTasks().filter((task) => task.status !== "done");
    const approvals = this.host.listPendingApprovals(50).filter((item) => item.status === "pending");
    const working = bots.filter((peer) => (taskMap.get(peer.id)?.length ?? 0) > 0).length;
    const idle = bots.filter((peer) => peer.status === "online" && !isDegraded(peer) && (taskMap.get(peer.id)?.length ?? 0) === 0).length;
    const degraded = bots.filter((peer) => isDegraded(peer)).length;
    const offline = bots.filter((peer) => peer.status === "offline").length;
    let routines: HubBotRoutinePublic[] = [];
    try {
      routines = this.host.listRoutines?.() ?? [];
    } catch {
      routines = [];
    }
    return [
      "[지금 실행할 루틴]",
      `제목: ${routine.title}`,
      `지시: ${routine.prompt}`,
      "",
      "[현재 허브 상태]",
      this.fleetSummaryLine(),
      `• 에이전트 봇 ${bots.length}대 (작업 중 ${working} · 유휴 ${idle} · API 끊김 ${degraded} · 오프라인 ${offline}) · 서버·호스트 ${hosts.length}대 · 외부 피어 ${peers.length}`,
      ...(tasks.length
        ? ["", "[진행 중 업무]", ...tasks.slice(0, 12).map((task) => {
          const due = formatDueAtLabel(task.due_at);
          const who = (task.assignees ?? []).map((id) => this.labelForId(id)).join(", ") || "미지정";
          return `• #${task.id} [${task.status}] ${clip(task.title, 70)} — ${who}${due ? ` · 마감 ${due}` : ""}`;
        })]
        : ["", "[진행 중 업무]", "• 없음"]),
      "",
      "[대기 중인 승인]",
      ...(approvals.length ? approvals.slice(0, 8).map((item) => `• #${item.id} ${clip(item.title, 70)}`) : ["• 없음"]),
      "",
      ...this.routineGroupRoomLines(),
      "",
      "[다른 루틴]",
      ...(routines.filter((entry) => entry.id !== routine.id).length
        ? routines.filter((entry) => entry.id !== routine.id).slice(0, 8).map((entry) => `• #${entry.id} ${clip(entry.title, 60)} (${describeRoutineSchedule(entry)})`)
        : ["• 없음"]),
      "",
      "위 상태를 근거로 루틴 지시를 수행하세요. 읽기 도구로 필요한 사실을 확인하고,",
      routine.allow_bot_outreach
        ? "필요하면 봇에게 진행을 독려하는 메시지·업무·미션을 실제 도구로 실행하세요."
        : "봇에게 작업을 보내지 말고 상태 보고만 작성하세요.",
      "마지막 답변은 사장님께 그대로 전달되는 짧은 보고문입니다. 보고할 것이 없으면 [SILENT]만 출력하세요.",
    ].join("\n");
  }

  private routineActionKey(action: HubBotAction): string {
    switch (action.type) {
      case "send_message_to_bot": return `send_message_to_bot:${action.bot_id}`;
      case "create_and_assign_task": return `create_and_assign_task:${action.bot_id}`;
      case "plan_mission": return "plan_mission";
      case "launch_mission": return `launch_mission:${action.mission_id}`;
      default: return action.type;
    }
  }

  private async runAutonomousRoutine(input: HubBotRoutineTurnInput): Promise<HubBotRoutineTurnOutcome> {
    const routine = input.routine;
    const allowedTools = new Set<string>([
      ...HUBBOT_ROUTINE_READ_TOOLS,
      ...(routine.allow_bot_outreach ? HUBBOT_ROUTINE_OUTREACH_TOOLS : []),
    ]);
    const tools = HUBBOT_TOOLS.filter((tool) => allowedTools.has(tool.name));
    const messages: HubBotLLMMessage[] = [
      { role: "system", content: this.buildRoutineSystemPrompt(routine) },
      { role: "user", content: this.buildRoutineUserMessage(routine) },
    ];
    const actions: string[] = [];
    let outreachCount = 0;
    let finalText = "";
    for (let round = 0; round < HUBBOT_ROUTINE_MAX_TOOL_ROUNDS; round += 1) {
      const result = await callHubBotLLM(input.config, messages, [...tools], {
        ...(input.timeoutMs ? { timeoutMs: input.timeoutMs } : {}),
      });
      if (!result.ok) {
        return {
          status: "error",
          notified: false,
          actions,
          summary: clip(result.error ?? "LLM call failed", 400),
        };
      }
      if (!result.tool_calls.length) {
        finalText = result.content ?? "";
        break;
      }
      messages.push({ role: "assistant", content: result.content, tool_calls: result.tool_calls });
      for (const call of result.tool_calls) {
        const toolName = (call.name ?? "").trim();
        const respond = (payload: Record<string, unknown>): void => {
          messages.push({
            role: "tool",
            tool_call_id: call.id,
            name: call.name,
            content: JSON.stringify(payload),
          });
        };
        if (!allowedTools.has(toolName)) {
          respond({ ok: false, error: "이 작업은 무인 루틴 실행에서 허용되지 않습니다." });
          continue;
        }
        const action = actionFromToolCall(toolName, call.arguments);
        if (!action) {
          respond({ ok: false, error: `unknown tool ${toolName}` });
          continue;
        }
        if (action.type === "send_message_to_bot" && outreachCount >= HUBBOT_ROUTINE_MAX_OUTREACH) {
          respond({ ok: false, error: `루틴 1회 실행당 봇 메시지는 최대 ${HUBBOT_ROUTINE_MAX_OUTREACH}건입니다.` });
          continue;
        }
        // Unattended ticks are pre-approved for read + safe outreach only; the
        // confirmation gate is bypassed with `confirmed: true` but destructive
        // actions stay denied by the allowed-tools whitelist above.
        const decision = evaluateHubBotAction(action, false, true, this.host);
        if (decision !== "allow") {
          respond({ ok: false, error: this.denialMessage(action) });
          continue;
        }
        const execution = await this.executeAction(action);
        if (execution.ok) actions.push(this.routineActionKey(action));
        if (action.type === "send_message_to_bot" && execution.ok) outreachCount += 1;
        respond({ ok: execution.ok, message: execution.message, data: execution.data ?? {} });
      }
    }
    const cleaned = this.cleanRoutineReply(finalText);
    const verdict = parseWatchdogBackgroundVerdict(cleaned);
    if (verdict.silent && routine.notify_policy !== "always") {
      return {
        status: "silent",
        notified: false,
        actions,
        summary: clip(`${routine.title} · 변경 사항 없음`, 400),
      };
    }
    const reply = verdict.silent
      ? `변경 사항 없음 (${routine.title} 정기 점검 완료)${actions.length ? ` · 실행: ${actions.slice(0, 4).join(", ")}` : ""}`
      : verdict.text;
    const notified = this.postRoutineReport(routine, reply);
    return {
      status: "ok",
      notified,
      actions,
      summary: clip(reply, 400),
    };
  }

  /** Stage-1 (no LLM): deterministic fleet/task/approval digest. */
  private runStage1Routine(input: HubBotRoutineTurnInput): HubBotRoutineTurnOutcome {
    const routine = input.routine;
    const bots = this.assignableBots();
    const taskMap = this.activeTaskMap();
    const tasks = this.host.listTasks().filter((task) => task.status !== "done");
    const approvals = this.host.listPendingApprovals(50).filter((item) => item.status === "pending");
    const working = bots.filter((peer) => (taskMap.get(peer.id)?.length ?? 0) > 0).length;
    const idle = bots.filter((peer) => peer.status === "online" && !isDegraded(peer) && (taskMap.get(peer.id)?.length ?? 0) === 0).length;
    const degraded = bots.filter((peer) => isDegraded(peer)).length;
    const offline = bots.filter((peer) => peer.status === "offline").length;
    const body = [
      `에이전트 봇 ${bots.length}대 · 작업 중 ${working} · 유휴 ${idle} · API 끊김 ${degraded} · 오프라인 ${offline}`,
      `진행 중 업무 ${tasks.length}건 · 대기 승인 ${approvals.length}건`,
      ...(approvals.slice(0, 3).map((item) => `• 승인 대기 #${item.id} ${clip(item.title, 60)}`)),
    ].join("\n");
    const shouldNotify = routine.notify_policy === "always"
      || input.trigger === "manual"
      || approvals.length > 0
      || degraded > 0;
    if (!shouldNotify) {
      return {
        status: "silent",
        notified: false,
        actions: [],
        summary: clip(`${routine.title} · 변화 없음 (${body.split("\n")[0]})`, 400),
      };
    }
    const notified = this.postRoutineReport(routine, body);
    return { status: "ok", notified, actions: [], summary: clip(body, 400) };
  }

  /** Real agent bots only: server host runtimes are never assignable targets. */
  private assignableBots(): HubBotPeerView[] {
    return this.externalPeers().filter(isAssignableWorkerBot);
  }

  /** Server·host runtimes: monitoring and recovery only. */
  private hostPeers(): HubBotPeerView[] {
    return this.externalPeers().filter((peer) => classifyHubBotPeerCategory(peer) === "host");
  }

  private activeTaskMap(): Map<string, HubBotTaskInfo[]> {
    const map = new Map<string, HubBotTaskInfo[]>();
    for (const task of this.host.listTasks()) {
      if (task.status === "done") continue;
      for (const assignee of task.assignees ?? []) {
        const list = map.get(assignee) ?? [];
        list.push(task);
        map.set(assignee, list);
      }
    }
    return map;
  }

  private fleetSummaryLine(): string {
    const peers = this.externalPeers();
    if (!peers.length) return "현재 연결된 외부 봇이 없습니다.";
    const tasks = this.activeTaskMap();
    const bots = this.assignableBots();
    const hosts = this.hostPeers();
    const working = bots.filter((p) => p.status === "online" && !isDegraded(p) && (tasks.get(p.id)?.length ?? 0) > 0).length;
    const idle = bots.filter((p) => p.status === "online" && !isDegraded(p) && (tasks.get(p.id)?.length ?? 0) === 0).length;
    const degraded = bots.filter((p) => isDegraded(p)).length;
    const offline = bots.filter((p) => p.status === "offline").length;
    return `에이전트 봇 ${bots.length}대 · 작업 중 ${working} · 유휴 ${idle} · API 끊김 ${degraded} · 오프라인 ${offline} · 서버·호스트 ${hosts.length}대`;
  }

  private labelForId(id: string | null | undefined): string {
    if (!id) return "";
    const peer = this.host.listPeers().find((entry) => entry.id === id);
    // User-facing labels never carry internal ids/UUIDs when a friendly name exists.
    return peer ? peerLabel(peer) : id;
  }

  /** Helpful rejection when an action targets a server host instead of an agent bot. */
  private hostTargetRejection(peerId: string | null | undefined): HubBotActionResult | null {
    const id = (peerId ?? "").trim();
    if (!id) return null;
    const peers = this.host.listPeers();
    const peer = peers.find((entry) => entry.id === id);
    if (!peer || classifyHubBotPeerCategory(peer) !== "host") return null;
    return { ok: false, message: hostAssignmentRejectionMessage(peer, peers) };
  }

  private formatOnboarding(text = ""): string {
    const lower = text.toLowerCase();
    if (/앱봇|피클|부이/.test(lower)) {
      return [
        "📱 **앱봇(피클·부이) 연결**",
        "1. 폰에서 피클 또는 부이 앱을 열어 주세요.",
        "2. 허브 주소와 초대 토큰을 입력합니다.",
        "3. 연결 후 이 대시보드의 봇 목록에 자동으로 나타납니다.",
        "4. 봇이 보이면 저에게 \"현황\"이라고 말해 주세요.",
        "",
        choicesBlock(["클라우드 봇 안내", "내 PC·서버 봇 안내", "온보딩 다시 보기", "봇 현황 보여줘"]),
      ].join("\n");
    }
    if (/클라우드|뮤즈|그록봇/.test(lower)) {
      return [
        "☁️ **클라우드 봇(뮤즈·그록봇) 연결**",
        "1. 클라우드 봇의 브릿지를 실행하고 허브 주소를 지정합니다.",
        "2. `CLAUDE_PEERS_HUB_TOKEN`을 대시보드 토큰과 동일하게 설정합니다.",
        "3. 봇이 주기적으로 체크인하면 온라인으로 표시됩니다(최대 90분 유예).",
        "4. 연결 후 \"현황\"으로 상태를 확인하세요.",
        "",
        choicesBlock(["앱봇(피클·부이) 안내", "내 PC·서버 봇 안내", "온보딩 다시 보기", "봇 현황 보여줘"]),
      ].join("\n");
    }
    if (/pc|서버|openbot|hermes|코딩|cli|터미널/.test(lower)) {
      return [
        "💻 **내 PC·서버 봇(OpenBot·Hermes·코딩 CLI) 연결**",
        "1. 봇을 실행할 PC/서버에서 peers 브릿지를 설치합니다.",
        "2. `peers-bridge register`로 허브에 등록합니다.",
        "3. OpenBot·Hermes·Claude Code·Codex 등 원하는 CLI를 연결합니다.",
        "4. 봇이 온라인이 되면 업무를 배정할 수 있습니다.",
        "",
        choicesBlock(["앱봇(피클·부이) 안내", "클라우드 봇 안내", "온보딩 다시 보기", "봇 현황 보여줘"]),
      ].join("\n");
    }
    if (/데스크톱|claude|cursor|앱/.test(lower)) {
      return [
        "🖥️ **AI 데스크톱 앱(Claude·Cursor) 연결**",
        "1. Claude Desktop 또는 Cursor를 엽니다.",
        "2. MCP 서버에 peers 브릿지를 추가합니다.",
        "3. 허브 주소와 토큰을 입력하고 재시작합니다.",
        "4. 데스크톱 앱이 봇으로 등록되면 제가 업무를 배분합니다.",
        "",
        choicesBlock(["앱봇(피클·부이) 안내", "클라우드 봇 안내", "내 PC·서버 봇 안내", "봇 현황 보여줘"]),
      ].join("\n");
    }
    return [
      "🐝 **허브봇 온보딩 — 봇 연결 4가지 방법**",
      "",
      "1. **앱봇 (피클·부이)**: 폰 앱에서 허브 주소와 토큰 입력",
      "2. **클라우드 봇 (뮤즈·그록봇)**: 클라우드 브릿지가 주기적으로 체크인",
      "3. **내 PC·서버 봇 (OpenBot·Hermes·코딩 CLI)**: 브릿지 등록 후 CLI 연결",
      "4. **AI 데스크톱 앱 (Claude·Cursor)**: MCP 서버로 허브 연결",
      "",
      "원하는 유형을 선택하시면 단계별로 안내해 드릴게요.",
      "",
      choicesBlock([
        "앱봇(피클·부이) 안내",
        "클라우드 봇 안내",
        "내 PC·서버 봇 안내",
        "AI 데스크톱 앱 안내",
      ]),
    ].join("\n");
  }

  private formatFleetStatus(): string {
    const peers = this.externalPeers();
    if (!peers.length) {
      return [
        "📊 아직 연결된 외부 봇이 없습니다.",
        "먼저 봇을 하나 연결하면 현황·업무 배분·복구를 바로 도와드릴 수 있어요.",
        "",
        choicesBlock(["온보딩 시작", "봇 연결 방법 알려줘", "AI 두뇌 연결하기", "허브봇 사용법"]),
      ].join("\n");
    }
    const tasks = this.activeTaskMap();
    const bots = this.assignableBots();
    const hosts = this.hostPeers();
    const working = bots.filter((p) => p.status === "online" && (tasks.get(p.id)?.length ?? 0) > 0);
    const idle = bots.filter((p) => p.status === "online" && !isDegraded(p) && (tasks.get(p.id)?.length ?? 0) === 0);
    const degraded = bots.filter((p) => isDegraded(p));
    const offline = bots.filter((p) => p.status === "offline");
    const botEntry = (p: HubBotPeerView, suffix: string): string => `• **${peerLabel(p)}** — ${suffix}`;
    const lines = [
      `📊 **봇 현황** — 에이전트 봇 ${bots.length}대 · 서버·호스트 ${hosts.length}대`,
      "",
      `🤖 **에이전트 봇** — 실제 업무 배정·대화 대상`,
      "",
      `🟢 작업 중 (${working.length})`,
      ...(working.length
        ? working.map((p) => botEntry(p, `업무 ${tasks.get(p.id)?.length ?? 0}개 · 미응답 ${p.unanswered_count ?? 0}`))
        : ["• 없음"]),
      "",
      `⚪ 유휴 · 바로 투입 가능 (${idle.length})`,
      ...(idle.length
        ? idle.map((p) => botEntry(p, `대기 중 · 미응답 ${p.unanswered_count ?? 0}`))
        : ["• 없음"]),
      "",
      `🟠 API 끊김 (${degraded.length})`,
      ...(degraded.length
        ? degraded.map((p) => botEntry(p, clip(p.backend_error || "backend degraded", 100)))
        : ["• 없음"]),
      "",
      `⚫ 오프라인 (${offline.length})`,
      ...(offline.length
        ? offline.map((p) => botEntry(p, `마지막 활동 ${clip(p.activity_detail || "정보 없음", 60)}`))
        : ["• 없음"]),
      "",
      `🖥️ **서버·호스트 환경 (업무 배정 제외)** — 상태 모니터링·복구 전용`,
      ...(hosts.length
        ? hosts.map((host) => {
          const children = hostChildAgentBots(host, peers);
          const childText = children.length
            ? ` · 하위 에이전트 ${children.length}대 (${children.map((child) => peerLabel(child)).join(", ")})`
            : " · 하위 에이전트 없음";
          return `• **${resolvePeerLabel(host)}** — ${host.status === "offline" ? "오프라인" : "온라인"}${childText} · 업무 배정 불가`;
        })
        : ["• 없음"]),
      "",
      choicesBlock(idle.length
        ? ["유휴 봇에 업무 배분", "승인·미응답 확인", "끊긴 봇 복구", "봇 현황 새로고침"]
        : ["승인·미응답 확인", "끊긴 봇 복구", "봇 현황 새로고침", "온보딩 다시 보기"]),
    ];
    return lines.join("\n");
  }

  private idleCandidates(): HubBotPeerView[] {
    const tasks = this.activeTaskMap();
    return this.assignableBots()
      .filter((p) => p.status === "online" && !isDegraded(p) && (tasks.get(p.id)?.length ?? 0) === 0)
      .sort((a, b) => {
        const aActive = tasks.get(a.id)?.length ?? 0;
        const bActive = tasks.get(b.id)?.length ?? 0;
        if (aActive !== bActive) return aActive - bActive;
        return peerLabel(a).localeCompare(peerLabel(b));
      });
  }

  private overloadedPeers(): Array<{ peer: HubBotPeerView; tasks: HubBotTaskInfo[] }> {
    const tasks = this.activeTaskMap();
    return this.assignableBots()
      .filter((p) => p.status === "online" && !isDegraded(p) && (tasks.get(p.id)?.length ?? 0) >= 2)
      .map((peer) => ({ peer, tasks: (tasks.get(peer.id) ?? []).sort((a, b) => b.id - a.id) }))
      .sort((a, b) => b.tasks.length - a.tasks.length);
  }

  private formatRecommendation(): string {
    const idle = this.idleCandidates();
    const overloaded = this.overloadedPeers();
    const hosts = this.hostPeers();
    if (!idle.length) {
      return [
        "🤖 지금은 바로 투입할 유휴 봇이 없습니다.",
        overloaded.length
          ? `과부하 봇: ${overloaded.map(({ peer, tasks }) => `${peerLabel(peer)}(${tasks.length}개)`).join(", ")}`
          : "모든 봇이 오프라인이거나 작업 중입니다.",
        ...(hosts.length
          ? [`🖥️ 서버·호스트 환경(${hosts.map((host) => resolvePeerLabel(host)).join(", ")})은 업무 배정 대상이 아닙니다.`]
          : []),
        "봇을 추가로 연결하거나, 끊긴 봇을 복구한 뒤 다시 시도해 주세요.",
        "",
        choicesBlock(["끊긴 봇 복구", "봇 현황 보여줘", "온보딩 시작", "승인·미응답 확인"]),
      ].join("\n");
    }
    const best = idle[0];
    const lines = ["🎯 **지금 투입하기 좋은 유휴 봇**", ""];
    for (const peer of idle.slice(0, 3)) {
      lines.push(`• **${peerLabel(peer)}** — 작업 0개 · 온라인 · 정상`);
    }
    if (overloaded.length) {
      const { peer, tasks } = overloaded[0];
      lines.push("", `⚖️ **재배치 후보**: ${peerLabel(peer)}에 업무 ${tasks.length}개가 몰려 있습니다.`);
      lines.push(`가장 최근 업무 #${tasks[0].id} "${clip(tasks[0].title, 60)}"을(를) ${peerLabel(best)}에게 옮기는 것을 추천합니다.`);
    } else {
      lines.push("", `추천: **${peerLabel(best)}**에게 새 업무를 배정하세요.`);
    }
    lines.push("", choicesBlock(["유휴 봇에 업무 배분", "봇 현황 보여줘", "끊긴 봇 복구", "승인·미응답 확인"]));
    return lines.join("\n");
  }

  private formatApprovals(): string {
    const approvals = this.host.listPendingApprovals(50).filter((item) => item.status === "pending");
    const peers = this.externalPeers();
    const unansweredTotal = peers.reduce((sum, peer) => sum + (peer.unanswered_count ?? 0), 0);
    const lines = [
      "📋 **승인·미응답 요약**",
      "",
      `• 대기 중인 사람 승인: **${approvals.length}건**`,
      ...approvals.slice(0, 5).map((item) => `  - #${item.id} ${clip(item.title, 70)}${item.requester_alias ? ` (${item.requester_alias})` : ""}`),
      `• 미응답 메시지: **${unansweredTotal}건**`,
      ...peers.filter((p) => (p.unanswered_count ?? 0) > 0).slice(0, 5)
        .map((p) => `  - ${peerLabel(p)}: ${p.unanswered_count}건`),
      "",
      choicesBlock([
        ...(unansweredTotal > 0 ? ["미응답 모두 정리"] : []),
        "승인 목록 다시 보기",
        "봇 현황 보여줘",
        "유휴 봇에 업무 배분",
      ]),
    ];
    return lines.join("\n");
  }

  private formatTasks(
    botId?: string | null,
    status?: HubBotTaskStatusFilter | null,
    limit?: number | null,
  ): string {
    const peers = this.externalPeers();
    const filter = normalizeHubBotTaskStatusFilter(status);
    const limitValue = clampHubBotTaskListLimit(limit);
    const matchesStatus = (taskStatus: string): boolean => {
      if (filter === "all") return true;
      // `active` keeps the historical behavior: every status except `done`.
      if (filter === "active") return taskStatus !== "done";
      return taskStatus === filter;
    };
    const tasks = this.host.listTasks().filter((task) => {
      if (!matchesStatus(task.status)) return false;
      if (botId) return task.assignees.includes(botId);
      return true;
    });
    let hiddenRoomIds: Set<string> | null = null;
    try {
      const ids = this.host.getHiddenTaskRoomIds?.();
      if (Array.isArray(ids)) hiddenRoomIds = new Set(ids.map((id) => String(id).trim()));
    } catch {
      hiddenRoomIds = null;
    }
    const heading = filter === "active"
      ? "진행 중 업무"
      : filter === "done"
        ? "완료 업무"
        : filter === "all"
          ? "전체 업무"
          : `${filter} 업무`;
    if (!tasks.length) {
      const emptyText = filter === "done"
        ? (botId ? `📌 ${botId} 봇에게 완료된 업무가 없습니다.` : "📌 완료된 업무가 없습니다.")
        : filter === "active"
          ? (botId ? `📌 ${botId} 봇에게 진행 중인 업무가 없습니다.` : "📌 진행 중인 업무가 없습니다.")
          : (botId ? `📌 ${botId} 봇에게 ${heading}가 없습니다.` : `📌 ${heading}가 없습니다.`);
      return [
        emptyText,
        "",
        choicesBlock(["유휴 봇에 업무 배분", "봇 현황 보여줘", "승인·미응답 확인", "온보딩 시작"]),
      ].join("\n");
    }
    const lines = [`📌 **${heading} ${tasks.length}건**`, ""];
    for (const task of tasks.slice(0, limitValue)) {
      const names = task.assignees.map((id) => {
        const peer = peers.find((p) => p.id === id);
        return peer ? peerLabel(peer) : id;
      }).join(", ");
      const hidden = hiddenRoomIds?.has(`task:${task.id}`) ? " (숨김됨)" : "";
      const due = formatDueAtLabel(task.due_at);
      lines.push(`• #${task.id} [${task.status}]${hidden} ${clip(task.title, 70)}${names ? ` — ${names}` : ""}${due ? ` · 마감 ${due}` : ""}`);
    }
    if (tasks.length > limitValue) {
      lines.push(`… 외 ${tasks.length - limitValue}건 (limit ${limitValue})`);
    }
    lines.push("", choicesBlock(["유휴 봇에 업무 배분", "봇 현황 보여줘", "승인·미응답 확인", "끊긴 봇 복구"]));
    return lines.join("\n");
  }

  private formatRoutines(): string {
    const routines = this.host.listRoutines?.() ?? [];
    if (!routines.length) {
      return [
        "🗓️ 아직 예약된 루틴이 없습니다.",
        "예: \"매일 오전 9시에 해커톤 진행 상황 점검해줘\"라고 하면 자동 루틴으로 만들어 드립니다.",
        "",
        choicesBlock(["루틴 만들어줘", "봇 현황 보여줘", "미션 현황"]),
      ].join("\n");
    }
    const lines = [`🗓️ **예약 루틴 ${routines.length}개**`, ""];
    for (const routine of routines.slice(0, 12)) {
      const statusMark = !routine.enabled ? "⏸️" : routine.last_status === "error" ? "🚨" : "✅";
      lines.push(`${statusMark} **#${routine.id} ${clip(routine.title, 70)}**`);
      lines.push(`  · 주기: ${describeRoutineSchedule(routine)}`);
      lines.push(`  · 다음 실행: ${formatRoutineNextRun(routine.next_run_at, routine.timezone)} · 알림 ${routine.notify_policy}`);
      lines.push(`  · 실행 ${routine.run_count}회 · 최근 상태 ${routine.last_status}${routine.consecutive_failures ? ` (연속 실패 ${routine.consecutive_failures})` : ""}`);
      if (routine.last_summary) lines.push(`  · 최근 요약: ${clip(routine.last_summary, 160)}`);
    }
    if (routines.length > 12) lines.push(`… 외 ${routines.length - 12}개`);
    lines.push("", choicesBlock(["루틴 만들어줘", "루틴 일시중지", "루틴 지금 실행", "봇 현황 보여줘"]));
    return lines.join("\n");
  }

  private formatRoutineCreated(routine: HubBotRoutinePublic): string {
    return [
      `🗓️ 루틴 #${routine.id} **${clip(routine.title, 80)}**을(를) 만들었습니다.`,
      `• 주기: ${describeRoutineSchedule(routine)}`,
      `• 다음 실행: ${formatRoutineNextRun(routine.next_run_at, routine.timezone)}`,
      `• 알림 정책: ${routine.notify_policy} · 봇 자동 실행 ${routine.allow_bot_outreach ? "허용" : "금지"}`,
      "이제 제가 정해진 시각에 스스로 점검하고, 필요할 때만 보고합니다.",
      "",
      choicesBlock(["루틴 목록", "루틴 지금 실행", "봇 현황 보여줘"]),
    ].join("\n");
  }

  private formatRoutineUpdated(routine: HubBotRoutinePublic): string {
    return [
      `🗓️ 루틴 #${routine.id} **${clip(routine.title, 80)}**을(를) 수정했습니다.`,
      `• 상태: ${routine.enabled ? "활성" : "일시중지"}`,
      `• 주기: ${describeRoutineSchedule(routine)}`,
      `• 다음 실행: ${formatRoutineNextRun(routine.next_run_at, routine.timezone)}`,
      "",
      choicesBlock(["루틴 목록", "루틴 지금 실행", "봇 현황 보여줘"]),
    ].join("\n");
  }

  private formatRooms(kind?: string | null, q?: string | null): string {
    const rooms = this.host.listRooms?.({ ...(kind ? { kind } : {}), ...(q ? { q } : {}) }) ?? [];
    if (!rooms.length) {
      return [
        "🏠 조건에 맞는 활성 채팅방이 없습니다.",
        kind ? `• 필터: kind=${kind}` : "",
        q ? `• 검색어: ${clip(q, 40)}` : "",
        "",
        choicesBlock(["방 만들기", "봇 현황 보여줘", "업무 목록", "루틴 목록"]),
      ].filter(Boolean).join("\n");
    }
    const lines = [`🏠 **활성 채팅방 ${rooms.length}개**`, ""];
    for (const room of rooms.slice(0, 20)) {
      const members = room.members.map((id) => this.labelForId(id)).filter(Boolean);
      const shown = members.length > 6 ? `${members.slice(0, 6).join(", ")} 외 ${members.length - 6}명` : members.join(", ");
      lines.push(`• \`${room.id}\` ${clip(room.name || "(이름 없음)", 50)}`);
      lines.push(`  · 멤버 ${room.members.length}명${shown ? `: ${shown}` : ""} · 갱신 ${room.updated_at.slice(0, 16).replace("T", " ")}`);
    }
    if (rooms.length > 20) lines.push(`… 외 ${rooms.length - 20}개`);
    lines.push("", choicesBlock(["방 만들기", "방 대화 읽기", "봇 현황 보여줘", "업무 목록"]));
    return lines.join("\n");
  }

  private formatRoomMessages(
    roomIdOrPeer: string,
    result: { room_id: string; messages: HubBotRoomMessageView[] },
  ): string {
    const target = (roomIdOrPeer ?? "").trim();
    const roomId = result.room_id || target;
    if (!result.messages.length) {
      return [
        `💬 **${roomId}** — 최근 메시지가 없습니다.`,
        "",
        choicesBlock(["채팅방 목록", "봇 현황 보여줘", "메시지 검색"]),
      ].join("\n");
    }
    const lines = [`💬 **${roomId}** 최근 ${result.messages.length}건`, ""];
    for (const message of result.messages) {
      const when = (message.sent_at ?? "").slice(0, 16).replace("T", " ");
      const reply = message.reply_to_id ? ` ↩#${message.reply_to_id}` : "";
      lines.push(`• [${when}] **${clip(message.from_name, 30)}**${reply}: ${clip(message.text, 400)}`);
    }
    lines.push("", choicesBlock(["메시지 검색", "채팅방 목록", "봇 현황 보여줘"]));
    return lines.join("\n");
  }

  private formatSearchHits(query: string, hits: ReturnType<NonNullable<HubBotHost["searchMessages"]>>): string {
    const needle = clip(query, 60);
    if (!hits.length) {
      return [`🔎 "${needle}" 검색 결과가 없습니다.`, "", choicesBlock(["채팅방 목록", "업무 목록", "봇 현황 보여줘"])].join("\n");
    }
    const lines = [`🔎 **"${needle}" 검색 결과 ${hits.length}건**`, ""];
    for (const hit of hits) {
      const when = (hit.sent_at ?? "").slice(0, 16).replace("T", " ");
      lines.push(`• [${when}] ${hit.room_id ? `\`${hit.room_id}\` · ` : ""}**${clip(hit.from_name, 30)}**: ${clip(hit.text, 240)}`);
    }
    lines.push("", choicesBlock(["채팅방 목록", "방 대화 읽기", "봇 현황 보여줘"]));
    return lines.join("\n");
  }

  private formatFleetAudit(audit: HubBotFleetHealthAudit): string {
    const lines = [
      `🩺 **인프라 감사** — 허브 버전 ${audit.hub_version}`,
      "",
    ];
    const section = (
      title: string,
      entries: string[],
    ): void => {
      lines.push(`${title} (${entries.length})`);
      lines.push(...(entries.length ? entries : ["• 없음"]));
      lines.push("");
    };
    section(
      "⬆️ 구버전 호스트·봇 (update_peer 대상)",
      audit.outdated_peers.map((peer) => `• ${clip(peer.name, 40)}${peer.category === "host" ? " (호스트)" : ""} · ${peer.client_version ?? "버전 미보고"}`),
    );
    section("⚫ 오프라인 봇", audit.offline_bots.map((peer) => `• ${clip(peer.name, 40)} · 마지막 ${peer.last_seen ? peer.last_seen.slice(0, 16).replace("T", " ") : "정보 없음"}`));
    section("🟠 API 끊김 봇", audit.degraded_bots.map((peer) => `• ${clip(peer.name, 40)} · ${clip(peer.backend_error, 110)}`));
    section(
      "🐢 하트비트가 멈춘 작업중 피어 (interrupt_peer 후보)",
      audit.stale_working_peers.map((peer) => `• ${clip(peer.name, 40)} · ${peer.stale_minutes}분 경과${peer.activity_detail ? ` · ${clip(peer.activity_detail, 80)}` : ""}`),
    );
    section(
      "🧩 호스트에 보고됐지만 미등록된 에이전트",
      audit.unregistered_host_agents.map((agent) => `• ${clip(agent.host_name, 30)} → ${clip(agent.agent_name || agent.agent_id, 40)}`),
    );
    lines.push(choicesBlock(["구버전 업데이트", "폭주 봇 중단", "봇 현황 보여줘", "채팅방 목록"]));
    return lines.join("\n");
  }

  private formatRoutineRun(routine: HubBotRoutinePublic, run: HubBotRoutineRunPublic): string {
    const statusLabel = run.status === "ok" ? "보고 완료" : run.status === "silent" ? "변경 없음 (조용히 종료)" : "오류";
    return [
      `⏰ 루틴 #${routine.id} **${clip(routine.title, 80)}**을(를) 즉시 실행했습니다.`,
      `• 결과: ${statusLabel}${run.notified ? " · 채팅 보고 게시" : ""}`,
      ...(run.summary ? [`• 요약: ${clip(run.summary, 300)}`] : []),
      ...(run.actions.length ? [`• 실행한 작업: ${run.actions.slice(0, 6).join(", ")}`] : []),
    ].join("\n");
  }

  private pendingPreview(action: HubBotAction, summary: string): string {
    const lines = [
      "🔎 실행 전 확인이 필요합니다.",
      "",
      `**${summary}**`,
    ];
    if (action.type === "create_and_assign_task") {
      lines.push(`• 업무: ${clip(action.title, 100)}`);
      lines.push(`• 담당: ${this.labelForId(action.bot_id)}`);
      if (action.description) lines.push(`• 설명: ${clip(action.description, 120)}`);
      if (action.due_at) lines.push(`• 마감: ${formatDueAtLabel(action.due_at)}`);
    } else if (action.type === "reassign_task") {
      lines.push(`• 업무 #${action.task_id} → ${this.labelForId(action.bot_id)}`);
      if (action.from_bot_id) lines.push(`• 기존 담당: ${this.labelForId(action.from_bot_id)}`);
    } else if (action.type === "reconnect_bot") {
      lines.push(`• 대상: ${this.labelForId(action.bot_id)}`);
      lines.push(`• 방식: ${action.mode === "restart" ? "재시작(restart)" : "재연결(probe)"}`);
    } else if (action.type === "send_message_to_bot") {
      lines.push(`• 대상: ${this.labelForId(action.bot_id)}`);
      lines.push(`• 내용: ${clip(action.text, 160)}`);
    } else if (action.type === "broadcast_message") {
      const plan = resolveHubBotBroadcast(action, this.host.listPeers());
      const explicit = hasExplicitBroadcastIds(action);
      const modeLabel = explicit ? "지정 봇" : hubBotBroadcastTargetLabel(plan.target);
      if (plan.room_all) {
        lines.push(`• 대상: ${hubBotBroadcastTargetLabel("room_all")} · 1회 게시`);
      } else {
        lines.push(`• 대상: ${modeLabel} · 총 ${plan.bot_ids.length}대`);
        const names = plan.bot_ids.map((id) => this.labelForId(id)).filter(Boolean);
        const shown = names.length > 8 ? [...names.slice(0, 8), `외 ${names.length - 8}대`] : names;
        lines.push(`• 수신: ${shown.join(", ") || "없음"}`);
      }
      lines.push(`• 내용: ${clip(action.text, 160)}`);
    } else if (action.type === "clear_unanswered") {
      lines.push(`• 범위: ${action.all ? "전체 미응답" : action.bot_id ?? "지정 봇"}`);
    } else if (action.type === "save_shared_memory") {
      lines.push(`• 규칙: ${clip(action.title, 100)}`);
      lines.push(`• 내용: ${clip(action.rule, 160)}`);
      if (action.scope) lines.push(`• 범위: ${clip(action.scope, 40)}`);
    } else if (action.type === "delete_shared_memory") {
      lines.push(`• 기억 카드 #${action.memory_id} 삭제`);
    } else if (action.type === "plan_mission") {
      lines.push(`• 목표: ${clip(action.goal, 160)}`);
      lines.push("• 단계: 자동 분해 후 드래프트 저장");
    } else if (action.type === "launch_mission") {
      lines.push(`• 미션: #${action.mission_id}${action.mission_title ? ` ${clip(action.mission_title, 80)}` : ""}`);
      if (action.step_count) lines.push(`• 단계: ${action.step_count}개를 실제 업무로 생성·발송`);
    } else if (action.type === "hide_task_room") {
      const task = this.host.listTasks().find((entry) => entry.id === action.task_id);
      lines.push(`• 업무: #${action.task_id}${task ? ` ${clip(task.title, 80)}` : ""}`);
      lines.push(`• 작업: 채팅방목록에서 task:${action.task_id} 숨김 (완료된 업무방)`);
    } else if (action.type === "hide_done_task_rooms") {
      const doneCount = this.host.listTasks().filter((task) => task.status === "done").length;
      lines.push(`• 대상: 완료(done) 업무방 ${doneCount}개`);
      lines.push("• 작업: 완료된 업무방 전체 숨김 (진행 중 업무방은 유지)");
    } else if (action.type === "create_routine") {
      lines.push(`• 루틴: ${clip(action.title, 100)}`);
      lines.push(`• 주기: ${describeRoutineSchedule({
        schedule_kind: action.schedule_kind ?? "interval",
        interval_minutes: action.interval_minutes ?? 120,
        time_of_day: action.time_of_day ?? "09:00",
        days_of_week: action.days_of_week ?? [],
        timezone: action.timezone ?? "Asia/Seoul",
        quiet_hours_start: action.quiet_hours_start ?? "",
        quiet_hours_end: action.quiet_hours_end ?? "",
      })}`);
      lines.push(`• 지시: ${clip(action.prompt, 200)}`);
      lines.push(`• 알림: ${action.notify_policy ?? "changes_only"} · 봇 자동 실행 ${action.allow_bot_outreach === false ? "아니오" : "예"}`);
    } else if (action.type === "update_routine") {
      lines.push(`• 루틴 #${action.routine_id} 수정`);
      if (action.title) lines.push(`• 제목: ${clip(action.title, 100)}`);
      if (action.prompt) lines.push(`• 지시: ${clip(action.prompt, 160)}`);
      if (action.schedule_kind) lines.push(`• 반복 방식: ${action.schedule_kind}`);
      if (action.interval_minutes !== undefined) lines.push(`• 주기: ${action.interval_minutes}분`);
      if (action.time_of_day) lines.push(`• 시각: ${action.time_of_day}`);
      if (action.notify_policy) lines.push(`• 알림 정책: ${action.notify_policy}`);
      if (action.enabled !== undefined) lines.push(`• 상태: ${action.enabled ? "재개" : "일시중지"}`);
    } else if (action.type === "delete_routine") {
      lines.push(`• 루틴 #${action.routine_id} 삭제 (실행 이력도 함께 삭제)`);
    } else if (action.type === "create_room") {
      lines.push(`• 방 이름: ${clip(action.name, 60)}`);
      if (action.id) lines.push(`• 방 id: ${clip(action.id, 60)}`);
      lines.push(`• 멤버 ${action.members.length}명: ${action.members.slice(0, 8).map((id) => this.labelForId(id)).join(", ")}${action.members.length > 8 ? ` 외 ${action.members.length - 8}명` : ""}`);
      lines.push(`• 봇 간 중계: ${action.bot_relay ? "사용" : "사용 안 함"}`);
    } else if (action.type === "update_peer") {
      lines.push(`• 대상: ${this.labelForId(action.peer_id)}`);
      lines.push("• 작업: 허브 버전 기준 원격 자기 업데이트 요청");
    } else if (action.type === "interrupt_peer") {
      lines.push(`• 대상: ${this.labelForId(action.peer_id)}`);
      lines.push(`• 작업: 중단(interrupt) 신호 전송${action.reason ? ` · 사유: ${clip(action.reason, 120)}` : ""}`);
    } else if (action.type === "update_task") {
      const task = this.host.listTasks().find((entry) => entry.id === action.task_id);
      lines.push(`• 업무: #${action.task_id}${task ? ` ${clip(task.title, 80)}` : ""}`);
      if (action.title) lines.push(`• 제목: ${clip(action.title, 100)}`);
      if (action.status) lines.push(`• 상태: ${action.status}`);
      if (action.priority) lines.push(`• 우선순위: ${action.priority}`);
      if (action.due_at !== undefined) lines.push(`• 마감: ${action.due_at ? formatDueAtLabel(action.due_at) : "해제"}`);
      if (action.assignees?.length) lines.push(`• 담당: ${action.assignees.map((id) => this.labelForId(id)).join(", ")}`);
      if (action.latest_update) lines.push(`• 진행 메모: ${clip(action.latest_update, 160)}`);
    } else if (action.type === "cancel_mission") {
      lines.push(`• 미션 #${action.mission_id} 취소 (남은 단계 중단 처리)`);
    } else if (action.type === "decide_approval") {
      const label = action.decision === "approve" ? "승인" : action.decision === "reject" ? "거절" : "수정 지시";
      lines.push(`• 승인 카드 #${action.approval_id} → ${label}`);
      if (action.note) lines.push(`• 메모: ${clip(action.note, 160)}`);
      lines.push("• 결정은 요청 봇과 원래 대화방에 바로 회신됩니다.");
    }
    lines.push("", "이 작업을 지금 실행할까요?", "", choicesBlock([HUBBOT_CONFIRM_CHOICE, HUBBOT_CANCEL_CHOICE]));
    return lines.join("\n");
  }

  private stageAction(senderId: string, action: HubBotAction, summary: string): PendingHubBotAction {
    this.pendingSeq += 1;
    const now = Date.now();
    const pending: PendingHubBotAction = {
      id: `hubbot-pending-${now}-${this.pendingSeq}`,
      sender_id: senderId,
      action,
      summary,
      preview: this.pendingPreview(action, summary),
      created_at: now,
      expires_at: now + HUBBOT_PENDING_TTL_MS,
    };
    this.pending.set(senderId, pending);
    return pending;
  }

  private summaryForAction(action: HubBotAction): string {
    switch (action.type) {
      case "create_and_assign_task": return `업무 배정: "${clip(action.title, 80)}" → ${this.labelForId(action.bot_id)}`;
      case "reassign_task": return `업무 #${action.task_id} 재배치 → ${this.labelForId(action.bot_id)}`;
      case "send_message_to_bot": return `봇 메시지 발송 → ${this.labelForId(action.bot_id)}`;
      case "broadcast_message": {
        const plan = resolveHubBotBroadcast(action, this.host.listPeers());
        if (plan.room_all) return `일괄 메시지 발송 → ${hubBotBroadcastTargetLabel("room_all")} 1회 게시`;
        const modeLabel = hasExplicitBroadcastIds(action) ? "지정 봇" : hubBotBroadcastTargetLabel(plan.target);
        return `일괄 메시지 발송 → ${modeLabel} 총 ${plan.bot_ids.length}대`;
      }
      case "reconnect_bot": return `${this.labelForId(action.bot_id)} ${action.mode === "restart" ? "재시작" : "재연결"} 요청`;
      case "clear_unanswered": return action.all ? "전체 미응답 정리" : `미응답 정리 → ${this.labelForId(action.bot_id)}`;
      case "save_shared_memory": return `공유 규칙 저장: "${clip(action.title, 80)}"`;
      case "delete_shared_memory": return `기억 카드 #${action.memory_id} 삭제`;
      case "plan_mission": return `미션 계획: "${clip(action.goal, 80)}"`;
      case "launch_mission": return `미션 #${action.mission_id} 실행`;
      case "list_shared_memories": return "공유 규칙 목록";
      case "list_missions": return "미션 현황";
      case "run_dream_cycle": return action.dry_run ? "Dreaming 미리보기" : "Dreaming 기억 통합";
      case "diagnose_stuck_task": return "막힌 작업 원인 진단";
      case "propose_harness_evolution": return `하네스 개선 제안: "${clip(action.hypothesis, 80)}"`;
      case "hide_task_room": return `완료 업무방 숨김: task:${action.task_id}`;
      case "hide_done_task_rooms": return "완료된 업무방 전체 숨김";
      case "list_routines": return "예약 루틴 목록";
      case "create_routine": return `루틴 생성: "${clip(action.title, 80)}"`;
      case "update_routine": return `루틴 #${action.routine_id} 수정`;
      case "delete_routine": return `루틴 #${action.routine_id} 삭제`;
      case "run_routine_now": return `루틴 #${action.routine_id} 지금 실행`;
      case "create_room": return `그룹방 생성: "${clip(action.name, 60)}" · 멤버 ${action.members.length}명`;
      case "update_peer": return `${this.labelForId(action.peer_id)} 원격 업데이트 요청`;
      case "interrupt_peer": return `${this.labelForId(action.peer_id)} 중단 요청${action.reason ? ` (${clip(action.reason, 40)})` : ""}`;
      case "update_task": return `업무 #${action.task_id} 수정`;
      case "cancel_mission": return `미션 #${action.mission_id} 취소`;
      case "decide_approval": {
        const label = action.decision === "approve" ? "승인" : action.decision === "reject" ? "거절" : "수정 지시";
        return `승인 #${action.approval_id} ${label}`;
      }
      case "list_rooms": return "채팅방 목록";
      case "read_room_messages": return `방 대화 읽기: ${clip(action.room_id || action.peer || "", 60)}`;
      case "search_messages": return `메시지 검색: "${clip(action.query, 60)}"`;
      case "fleet_health_audit": return "인프라 상태 감사";
      case "create_decision_card": return `결정 카드: "${clip(action.title, 80)}"`;
      default: return action.type;
    }
  }

  private async executeAction(action: HubBotAction): Promise<HubBotActionResult> {
    switch (action.type) {
      case "get_fleet_status":
        return { ok: true, message: this.formatFleetStatus() };
      case "list_tasks":
        return { ok: true, message: this.formatTasks(action.bot_id, action.status, action.limit) };
      case "list_pending_approvals":
        return { ok: true, message: this.formatApprovals() };
      case "get_onboarding_guide":
        return { ok: true, message: this.formatOnboarding() };
      case "recommend_bot":
        return { ok: true, message: this.formatRecommendation() };
      case "create_and_assign_task":
        return this.hostTargetRejection(action.bot_id) ?? await this.host.createTask({
          title: action.title,
          description: action.description,
          assignees: [action.bot_id],
          created_by: HUBBOT_ID,
          ...(action.due_at !== undefined ? { due_at: action.due_at } : {}),
        });
      case "reassign_task":
        return this.hostTargetRejection(action.bot_id) ?? await this.host.reassignTask({
          task_id: action.task_id,
          bot_id: action.bot_id,
          from_bot_id: action.from_bot_id ?? null,
        });
      case "send_message_to_bot":
        return this.hostTargetRejection(action.bot_id) ?? await this.host.sendMessageToBot({ bot_id: action.bot_id, text: action.text });
      case "broadcast_message": {
        if (!this.host.broadcastMessageToBots) return { ok: false, message: "일괄 발송 기능을 사용할 수 없습니다." };
        return await this.host.broadcastMessageToBots({
          bot_ids: action.bot_ids,
          target: action.target,
          text: action.text,
        });
      }
      case "reconnect_bot":
        return await this.host.reconnectPeer({ bot_id: action.bot_id, mode: action.mode });
      case "clear_unanswered":
        return await this.host.clearUnanswered({ bot_id: action.bot_id ?? null, all: action.all === true });
      case "save_shared_memory":
        return await this.host.saveSharedMemory({
          title: action.title,
          rule: action.rule,
          scope: action.scope,
          tags: action.tags,
          source_bot: HUBBOT_ID,
        });
      case "list_shared_memories":
        return await this.host.listSharedMemories();
      case "delete_shared_memory":
        return await this.host.deleteSharedMemory({ memory_id: action.memory_id });
      case "plan_mission":
        return await this.host.planMission({
          goal: action.goal,
          title: action.title,
          auto_plan: action.auto_plan !== false,
          steps: action.steps,
        });
      case "launch_mission":
        return await this.host.launchMission({ mission_id: action.mission_id });
      case "list_missions":
        return await this.host.listMissions();
      case "run_dream_cycle":
        if (!this.host.runDreamCycle) return { ok: false, message: "Dreaming 스킬을 사용할 수 없습니다." };
        return await this.host.runDreamCycle({ dry_run: action.dry_run });
      case "diagnose_stuck_task":
        if (!this.host.diagnoseStuckTask) return { ok: false, message: "멈춘 작업 진단 기능을 사용할 수 없습니다." };
        return await this.host.diagnoseStuckTask({
          task_id: action.task_id,
          bot_id: action.bot_id,
          query: action.query,
          attempts: action.attempts,
        });
      case "propose_harness_evolution":
        if (!this.host.proposeHarnessEvolution) return { ok: false, message: "RRSI 스킬을 사용할 수 없습니다." };
        return await this.host.proposeHarnessEvolution({
          component: action.component,
          hypothesis: action.hypothesis,
          diff_summary: action.diff_summary,
          evidence: action.evidence,
          target_memory_id: action.target_memory_id,
        });
      case "hide_task_room": {
        if (!this.host.hideTaskRooms) return { ok: false, message: "업무방 숨김 기능을 사용할 수 없습니다." };
        const task = this.host.listTasks().find((entry) => entry.id === action.task_id);
        if (!task || task.status !== "done") {
          return { ok: false, message: this.denialMessage(action) };
        }
        const result = this.host.hideTaskRooms({ task_ids: [action.task_id] });
        return {
          ok: true,
          message: result.added_count > 0
            ? `업무 #${action.task_id} "${clip(task.title, 60)}"의 주제방(task:${action.task_id})을(를) 채팅방 목록에서 숨겼습니다.`
            : `업무 #${action.task_id} 주제방(task:${action.task_id})은(는) 이미 숨김 상태입니다.`,
          data: { task_id: action.task_id, room_id: `task:${action.task_id}`, added_count: result.added_count, hidden_room_ids: result.hidden_room_ids },
        };
      }
      case "hide_done_task_rooms": {
        if (!this.host.hideDoneTaskRooms) return { ok: false, message: "업무방 숨김 기능을 사용할 수 없습니다." };
        const result = this.host.hideDoneTaskRooms();
        return {
          ok: true,
          message: result.added_count > 0
            ? `완료된 업무방 ${result.added_count}개를 채팅방 목록에서 숨겼습니다. (진행 중 업무방은 그대로 둡니다.)`
            : "새로 숨길 완료 업무방이 없습니다. (이미 모두 숨김 상태입니다.)",
          data: { added_count: result.added_count, hidden_room_ids: result.hidden_room_ids },
        };
      }
      case "list_routines": {
        if (!this.host.listRoutines) return { ok: false, message: "루틴 스케줄러를 사용할 수 없습니다." };
        return { ok: true, message: this.formatRoutines(), data: { routines: this.host.listRoutines() } };
      }
      case "create_routine": {
        if (!this.host.createRoutine) return { ok: false, message: "루틴 스케줄러를 사용할 수 없습니다." };
        const routine = this.host.createRoutine({
          title: action.title,
          prompt: action.prompt,
          schedule_kind: action.schedule_kind,
          interval_minutes: action.interval_minutes,
          time_of_day: action.time_of_day,
          days_of_week: action.days_of_week,
          timezone: action.timezone,
          notify_policy: action.notify_policy,
          allow_bot_outreach: action.allow_bot_outreach,
          quiet_hours_start: action.quiet_hours_start,
          quiet_hours_end: action.quiet_hours_end,
        });
        return { ok: true, message: this.formatRoutineCreated(routine), data: { routine } };
      }
      case "update_routine": {
        if (!this.host.updateRoutine) return { ok: false, message: "루틴 스케줄러를 사용할 수 없습니다." };
        const routine = this.host.updateRoutine(action.routine_id, {
          title: action.title,
          prompt: action.prompt,
          schedule_kind: action.schedule_kind,
          interval_minutes: action.interval_minutes,
          time_of_day: action.time_of_day,
          days_of_week: action.days_of_week,
          timezone: action.timezone,
          notify_policy: action.notify_policy,
          allow_bot_outreach: action.allow_bot_outreach,
          quiet_hours_start: action.quiet_hours_start,
          quiet_hours_end: action.quiet_hours_end,
          enabled: action.enabled,
        });
        return { ok: true, message: this.formatRoutineUpdated(routine), data: { routine } };
      }
      case "delete_routine": {
        if (!this.host.deleteRoutine) return { ok: false, message: "루틴 스케줄러를 사용할 수 없습니다." };
        const deleted = this.host.deleteRoutine(action.routine_id);
        return deleted
          ? { ok: true, message: `🗑️ 루틴 #${action.routine_id}을(를) 삭제했습니다.`, data: { deleted_id: action.routine_id } }
          : { ok: false, message: `루틴 #${action.routine_id}을(를) 찾을 수 없습니다.` };
      }
      case "run_routine_now": {
        if (!this.host.runRoutineNow) return { ok: false, message: "루틴 스케줄러를 사용할 수 없습니다." };
        try {
          const result = await this.host.runRoutineNow(action.routine_id);
          return {
            ok: true,
            message: this.formatRoutineRun(result.routine, result.run),
            data: { routine: result.routine, run: result.run },
          };
        } catch (error) {
          return { ok: false, message: error instanceof Error ? error.message : "루틴을 실행하지 못했습니다." };
        }
      }
      case "list_rooms":
        if (!this.host.listRooms) return { ok: false, message: "채팅방 조회 기능을 사용할 수 없습니다." };
        return {
          ok: true,
          message: this.formatRooms(action.kind, action.q),
          data: { rooms: this.host.listRooms({ ...(action.kind ? { kind: action.kind } : {}), ...(action.q ? { q: action.q } : {}) }) },
        };
      case "read_room_messages": {
        const target = (action.room_id ?? "").trim() || (action.peer ?? "").trim();
        if (!this.host.readRoomMessages) return { ok: false, message: "방 대화 읽기 기능을 사용할 수 없습니다." };
        if (!target) return { ok: false, message: "읽을 방 id 또는 봇 이름이 필요합니다." };
        const limit = Math.min(40, Math.max(1, Math.round(Number(action.limit) || 15)));
        const result = await this.host.readRoomMessages(target, limit);
        return {
          ok: true,
          message: this.formatRoomMessages(target, result),
          data: { room_id: result.room_id, messages: result.messages },
        };
      }
      case "search_messages": {
        if (!this.host.searchMessages) return { ok: false, message: "메시지 검색 기능을 사용할 수 없습니다." };
        const query = (action.query ?? "").trim();
        if (!query) return { ok: false, message: "검색어가 필요합니다." };
        const limit = Math.min(40, Math.max(1, Math.round(Number(action.limit) || 15)));
        const hits = this.host.searchMessages(query, {
          ...(action.room_id ? { room_id: action.room_id } : {}),
          limit,
        });
        return { ok: true, message: this.formatSearchHits(query, hits), data: { query, hits } };
      }
      case "fleet_health_audit": {
        if (!this.host.fleetHealthAudit) return { ok: false, message: "인프라 감사 기능을 사용할 수 없습니다." };
        const audit = this.host.fleetHealthAudit();
        return { ok: true, message: this.formatFleetAudit(audit), data: { audit } };
      }
      case "create_decision_card": {
        if (!this.host.createDecisionCard) return { ok: false, message: "결정 카드 기능을 사용할 수 없습니다." };
        return await this.host.createDecisionCard({
          title: action.title,
          summary: action.summary,
          ...(action.peer_id ? { peer_id: action.peer_id } : {}),
          ...(action.room_id ? { room_id: action.room_id } : {}),
        });
      }
      case "create_room": {
        if (!this.host.createRoom) return { ok: false, message: "방 생성 기능을 사용할 수 없습니다." };
        return await this.host.createRoom({
          name: action.name,
          members: action.members,
          ...(action.id ? { id: action.id } : {}),
          ...(action.bot_relay ? { bot_relay: true } : {}),
        });
      }
      case "update_peer": {
        if (!this.host.updatePeer) return { ok: false, message: "원격 업데이트 기능을 사용할 수 없습니다." };
        return await this.host.updatePeer(action.peer_id);
      }
      case "interrupt_peer": {
        if (!this.host.interruptPeer) return { ok: false, message: "중단 요청 기능을 사용할 수 없습니다." };
        return await this.host.interruptPeer(action.peer_id, action.reason || undefined);
      }
      case "update_task": {
        if (!this.host.updateTask) return { ok: false, message: "업무 수정 기능을 사용할 수 없습니다." };
        return await this.host.updateTask({
          task_id: action.task_id,
          ...(action.title !== undefined ? { title: action.title } : {}),
          ...(action.status !== undefined ? { status: action.status } : {}),
          ...(action.priority !== undefined ? { priority: action.priority } : {}),
          ...(action.due_at !== undefined ? { due_at: action.due_at } : {}),
          ...(action.latest_update !== undefined ? { latest_update: action.latest_update } : {}),
          ...(action.assignees !== undefined ? { assignees: action.assignees } : {}),
        });
      }
      case "cancel_mission": {
        if (!this.host.cancelMission) return { ok: false, message: "미션 취소 기능을 사용할 수 없습니다." };
        return await this.host.cancelMission(action.mission_id);
      }
      case "decide_approval": {
        if (!this.host.decideApproval) return { ok: false, message: "승인 결정 기능을 사용할 수 없습니다." };
        return await this.host.decideApproval({
          approval_id: action.approval_id,
          decision: action.decision,
          ...(action.note ? { note: action.note } : {}),
        });
      }
      default:
        return { ok: false, message: "지원하지 않는 작업입니다." };
    }
  }

  /** Clear Korean refusal text for a governance-denied action. */
  private denialMessage(action: HubBotAction): string {
    if (action.type === "broadcast_message") {
      const plan = resolveHubBotBroadcast(action, this.host.listPeers());
      if (!action.text?.trim()) return "⛔ 보낼 메시지 내용이 비어 있어 일괄 발송할 수 없습니다.";
      if (hasExplicitBroadcastIds(action) || (!plan.room_all && !plan.bot_ids.length)) {
        return [
          "⛔ 일괄 발송할 유효한 에이전트 봇이 없습니다.",
          "지정한 봇이 서버·호스트(openbot-host)·사람·허브봇이거나 존재하지 않습니다.",
          "실제 에이전트 봇 id를 지정하거나 target을 online_bots/all_bots로 다시 시도해 주세요.",
        ].join("\n");
      }
      return "⛔ 일괄 발송을 실행할 수 없습니다.";
    }
    if (action.type === "hide_task_room") {
      const task = this.host.listTasks().find((entry) => entry.id === action.task_id);
      if (!task) return `⛔ 업무 #${action.task_id}을(를) 찾을 수 없습니다.`;
      return `⛔ 업무 #${task.id}은(는) 완료(done) 상태가 아니어서 숨길 수 없습니다 (현재: ${task.status}). 완료된 업무방만 숨길 수 있습니다.`;
    }
    if (action.type === "update_peer" || action.type === "interrupt_peer") {
      const target = (action.peer_id ?? "").trim();
      if (!target) return "⛔ 대상 호스트·봇을 지정해 주세요.";
      if (target === HUBBOT_ID) return "⛔ 허브봇 자신은 업데이트·중단 대상이 아닙니다.";
      const peer = this.host.listPeers().find((entry) => peerMatchesHubBotTarget(entry, target));
      if (!peer) return "⛔ 지정한 호스트·봇을 찾을 수 없습니다. 정확한 id로 다시 시도해 주세요.";
      return "⛔ 이 호스트·봇에는 해당 작업을 실행할 수 없습니다.";
    }
    if (action.type === "update_task") {
      const task = this.host.listTasks().find((entry) => entry.id === action.task_id);
      if (!task) return `⛔ 업무 #${action.task_id}을(를) 찾을 수 없습니다.`;
      if (!isValidHubBotDueAtInput(action.due_at)) {
        return "⛔ 마감기한(due_at) 형식이 올바르지 않습니다. ISO-8601(예: 2026-03-05T09:00:00Z) 또는 빈 문자열로 다시 시도해 주세요.";
      }
      return "⛔ 업무를 수정할 수 없습니다. 상태·우선순위·마감기한 값을 확인해 주세요.";
    }
    if (action.type === "create_room") return "⛔ 방 이름과 최소 1명 이상의 멤버가 필요합니다.";
    if (action.type === "decide_approval") {
      if (action.decision === "revise" && !(action.note ?? "").trim()) {
        return "⛔ 수정 지시(revise)에는 어떤 점을 고칠지 메모(note)가 필요합니다.";
      }
      return "⛔ 승인 카드 번호와 결정 값(approve/reject/revise)을 확인해 주세요.";
    }
    if (action.type === "cancel_mission") return "⛔ 취소할 미션 번호가 올바르지 않습니다.";
    return "⛔ 이 작업은 실행할 수 없습니다. 대상 봇을 확인해 주세요.";
  }

  private async runOrStage(
    senderId: string,
    action: HubBotAction,
    config: HubBotConfig,
  ): Promise<HubBotTurnResult> {
    const decision = evaluateHubBotAction(action, config.confirm_before_action, false, this.host);
    if (decision === "deny") {
      return { text: this.denialMessage(action) };
    }
    if (decision === "require_confirmation") {
      const summary = this.summaryForAction(action);
      const pending = this.stageAction(senderId, action, summary);
      return { text: pending.preview, staged: true, action_id: pending.id };
    }
    const result = await this.executeAction(action);
    return { text: result.message };
  }

  private async handlePending(senderId: string, text: string, config: HubBotConfig): Promise<HubBotTurnResult | null> {
    const pending = this.getPendingAction(senderId);
    if (!pending) return null;
    if (isHubBotConfirmText(text)) {
      this.pending.delete(senderId);
      const decision = evaluateHubBotAction(pending.action, config.confirm_before_action, true, this.host);
      if (decision === "deny") {
        return { text: `⛔ 대기 중이던 작업을 실행할 수 없습니다.\n\n${this.denialMessage(pending.action)}` };
      }
      const result = await this.executeAction(pending.action);
      return {
        text: result.ok
          ? `✅ 실행했습니다.\n\n${result.message}`
          : `⚠️ 실행에 실패했습니다.\n\n${result.message}`,
      };
    }
    if (isHubBotCancelText(text)) {
      this.pending.delete(senderId);
      return { text: `❌ 취소했습니다. 대기 중이던 작업(${pending.summary})을 실행하지 않았습니다.` };
    }
    return null;
  }

  private buildAssignmentTurn(senderId: string, text: string, config: HubBotConfig): Promise<HubBotTurnResult> {
    const idle = this.idleCandidates();
    const overloaded = this.overloadedPeers();
    if (!idle.length) {
      return Promise.resolve({ text: this.formatRecommendation() });
    }
    const target = idle[0];
    if (overloaded.length) {
      const { peer, tasks } = overloaded[0];
      const task = tasks[0];
      const action: HubBotAction = {
        type: "reassign_task",
        task_id: task.id,
        bot_id: target.id,
        from_bot_id: peer.id,
      };
      return this.runOrStage(senderId, action, config).then((result) => ({
        ...result,
        text: result.staged
          ? result.text
          : `⚖️ 과부하 봇 **${peerLabel(peer)}**의 업무 #${task.id}을(를) 유휴 봇 **${peerLabel(target)}**에게 재배치했습니다.\n\n${result.text}`,
      }));
    }
    const action: HubBotAction = {
      type: "create_and_assign_task",
      title: deriveTaskTitle(text),
      description: `허브봇이 요청으로 생성: ${clip(text, 200)}`,
      bot_id: target.id,
    };
    return this.runOrStage(senderId, action, config).then((result) => ({
      ...result,
      text: result.staged
        ? result.text
        : `✅ 유휴 봇 **${peerLabel(target)}**에게 새 업무를 배정했습니다.\n\n${result.text}`,
    }));
  }

  private buildRecoveryTurn(senderId: string, text: string, config: HubBotConfig): Promise<HubBotTurnResult> {
    const peers = this.externalPeers();
    const degraded = peers.filter((peer) => isDegraded(peer));
    const offline = peers.filter((peer) => peer.status === "offline");
    const candidates = degraded.length ? degraded : offline;
    if (!candidates.length) {
      return Promise.resolve({
        text: [
          "✅ 지금은 끊김/장애 상태인 봇이 없습니다.",
          this.fleetSummaryLine(),
          "",
          choicesBlock(["봇 현황 보여줘", "유휴 봇에 업무 배분", "승인·미응답 확인", "온보딩 시작"]),
        ].join("\n"),
      });
    }
    const target = candidates[0];
    const wantsRestart = /재시작|restart|다시\s*켜|재부팅/.test(text);
    const action: HubBotAction = {
      type: "reconnect_bot",
      bot_id: target.id,
      mode: wantsRestart ? "restart" : "probe",
    };
    const diagnosis = [
      `🔧 **${peerLabel(target)}** ${isDegraded(target) ? "진단" : "복구"} 준비`,
      isDegraded(target)
        ? `• 상태: API 끊김 (degraded)\n• 원인: ${clip(target.backend_error || "backend_error 없음", 160)}`
        : `• 상태: 오프라인\n• 마지막 활동: ${clip(target.activity_detail || "정보 없음", 100)}`,
      "",
    ].join("\n");
    return this.runOrStage(senderId, action, config).then((result) => ({
      ...result,
      text: result.staged ? `${diagnosis}${result.text}` : `${diagnosis}${result.text}`,
    }));
  }

  private buildClearUnansweredTurn(senderId: string, config: HubBotConfig): Promise<HubBotTurnResult> {
    const peers = this.externalPeers();
    const withUnanswered = peers.filter((p) => (p.unanswered_count ?? 0) > 0);
    if (!withUnanswered.length) {
      return Promise.resolve({
        text: ["✅ 정리할 미응답 메시지가 없습니다.", "", choicesBlock(["승인·미응답 확인", "봇 현황 보여줘", "유휴 봇에 업무 배분", "온보딩 시작"])].join("\n"),
      });
    }
    const action: HubBotAction = { type: "clear_unanswered", all: true };
    return this.runOrStage(senderId, action, config).then((result) => ({
      ...result,
      text: result.staged
        ? `🧹 ${withUnanswered.map((p) => `${peerLabel(p)} ${p.unanswered_count}건`).join(", ")}의 미응답을 정리합니다.\n\n${result.text}`
        : result.text,
    }));
  }


  private async buildMemorySaveTurn(raw: string): Promise<HubBotTurnResult> {
    const body = (raw ?? "").trim();
    if (!body) {
      return {
        text: [
          "저장할 규칙 내용을 함께 적어 주세요.",
          "예: `규칙 저장: 배포 규칙 | 금요일 18시 이후에는 배포하지 않는다`",
          "",
          choicesBlock(["공유 규칙 보여줘", "봇 현황 보여줘", "온보딩 시작"]),
        ].join("\n"),
      };
    }
    let title = "";
    let rule = body;
    const lines = body.split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
    if (lines.length >= 2) {
      title = lines[0];
      rule = lines.slice(1).join(" ");
    } else {
      const sep = /\s+[|｜]\s+|\s+::\s+/.exec(body);
      if (sep) {
        title = body.slice(0, sep.index).trim();
        rule = body.slice(sep.index + sep[0].length).trim();
      }
    }
    title = clip(title || rule, 120);
    rule = rule.slice(0, 1000);
    if (!title || !rule) {
      return { text: "규칙 제목과 내용을 모두 확인해 주세요." };
    }
    const result = await this.host.saveSharedMemory({ title, rule, source_bot: HUBBOT_ID });
    if (!result.ok) return { text: `⚠️ ${result.message}` };
    return {
      text: [
        `🧠 공유 규칙을 저장했습니다: **${clip(title, 80)}**`,
        `• 내용: ${clip(rule, 160)}`,
        "이후 업무 배정·메시지·미션 실행에 자동으로 함께 전달됩니다.",
        "",
        choicesBlock(["공유 규칙 보여줘", "봇 현황 보여줘", "유휴 봇에 업무 배분", "미션 현황"]),
      ].join("\n"),
    };
  }

  private async buildMissionPlanTurn(senderId: string, rawGoal: string, config: HubBotConfig): Promise<HubBotTurnResult> {
    const goal = (rawGoal ?? "").trim();
    if (!goal) {
      return {
        text: [
          "미션 목표를 함께 적어 주세요.",
          "예: `미션 시작: 랜딩페이지 리뉴얼`",
          "",
          choicesBlock(["미션 현황", "봇 현황 보여줘", "유휴 봇에 업무 배분"]),
        ].join("\n"),
      };
    }
    const planned = await this.host.planMission({ goal, auto_plan: true });
    if (!planned.ok) return { text: `⚠️ ${planned.message}` };
    const mission = (planned.data?.mission ?? null) as Record<string, unknown> | null;
    const missionId = Number(mission?.id ?? 0);
    if (!Number.isInteger(missionId) || missionId <= 0) {
      return { text: "⚠️ 미션 계획을 저장하지 못했습니다. 잠시 후 다시 시도해 주세요." };
    }
    const steps = Array.isArray(mission?.steps) ? (mission!.steps as unknown[]) : [];
    const action: HubBotAction = {
      type: "launch_mission",
      mission_id: missionId,
      mission_title: String(mission?.title ?? ""),
      step_count: steps.length,
    };
    const preview = steps
      .slice(0, 6)
      .map((step, idx) => {
        const row = (step ?? {}) as Record<string, unknown>;
        const who = String(row.assignee_name ?? row.assignee_id ?? "미지정");
        return `${idx + 1}. ${clip(String(row.title ?? ""), 70)} — ${who}`;
      });
    const staged = await this.runOrStage(senderId, action, config);
    if (!staged.staged) return staged;
    return {
      ...staged,
      text: [
        `🎯 미션 드래프트 #${missionId}: **${clip(String(mission?.title ?? goal), 80)}**`,
        ...preview,
        "",
        staged.text,
      ].join("\n"),
    };
  }

  private runStage1(senderId: string, text: string, config: HubBotConfig): Promise<HubBotTurnResult> | HubBotTurnResult {
    const value = (text ?? "").trim();
    if (!value) {
      return {
        text: [
          "무엇을 도와드릴까요?",
          this.fleetSummaryLine(),
          "",
          choicesBlock(["봇 현황 보여줘", "유휴 봇에 업무 배분", "끊긴 봇 복구", "온보딩 시작"]),
        ].join("\n"),
      };
    }
    const memorySave = /^(?:규칙\s*저장|기억해)\s*[:：]\s*([\s\S]+)$/.exec(value);
    if (memorySave) {
      return this.buildMemorySaveTurn(memorySave[1]);
    }
    // Stage-1 deterministic skill commands (no API key required).
    if (/^(?:스킬|skill)\s*(?:목록|리스트|보여줘|보여|조회)|스킬\s*목록|skills?\s*list/i.test(value)) {
      if (!this.host.listSkills) return { text: "스킬 레지스트리를 사용할 수 없습니다." };
      return this.host.listSkills().then((result) => ({ text: result.message }));
    }
    if (/^(?:드림|dream)\s*(?:정리|통합|사이클|실행)|드림\s*정리|dream\s*cycle/i.test(value)) {
      if (!this.host.runDreamCycle) return { text: "Dreaming 스킬을 사용할 수 없습니다." };
      return this.host.runDreamCycle({ dry_run: !/적용|실행|merge|병합/i.test(value) }).then((result) => ({ text: result.message }));
    }
    if (/막힌\s*(?:작업|업무)\s*진단|멈춘\s*(?:작업|업무)\s*진단|neverstuck|stuck\s*(?:diagnos|task)/i.test(value)) {
      if (!this.host.diagnoseStuckTask) return { text: "멈춘 작업 진단 기능을 사용할 수 없습니다." };
      return this.host.diagnoseStuckTask({ query: value }).then((result) => ({ text: result.message }));
    }
    if (/자기\s*개선\s*(?:이력|목록|현황)|(?:rrsi|evolution)\s*(?:list|이력|목록|현황)/i.test(value)) {
      if (!this.host.listEvolutions) return { text: "RRSI 스킬을 사용할 수 없습니다." };
      return this.host.listEvolutions().then((result) => ({ text: result.message }));
    }
    if (/^(?:공유\s*규칙|메모리|기억)\s*(?:목록|보여줘|보여|조회|리스트)/.test(value) || /공유\s*규칙\s*보여/.test(value)) {
      return this.host.listSharedMemories().then((result) => ({ text: result.message }));
    }
    const missionPlan = /^(?:미션\s*시작|미션\s*계획|미션\s*실행)\s*[:：]\s*([\s\S]+)$/.exec(value);
    if (missionPlan) {
      return this.buildMissionPlanTurn(senderId, missionPlan[1], config);
    }
    if (/미션\s*(?:현황|목록|상태)|진행\s*중인\s*미션/.test(value)) {
      return this.host.listMissions().then((result) => ({ text: result.message }));
    }
    if (/미응답.*(정리|클리어|삭제|비우)|(?:정리|클리어).*미응답|clear.?unanswered/i.test(value)) {
      return this.buildClearUnansweredTurn(senderId, config);
    }
    if (/복구|재연결|재시작|끊김|장애|reconnect|restart/i.test(value)) {
      return this.buildRecoveryTurn(senderId, value, config);
    }
    if (/승인|미응답|밀린|할\s*일|approvals?/i.test(value)) {
      return { text: this.formatApprovals() };
    }
    if (/배분|배정|추천|재배치|재분배|맡겨|assign|rebalance|업무.*(?:할당|주)/i.test(value)) {
      return this.buildAssignmentTurn(senderId, value, config);
    }
    if (/현황|상태|놀고|유휴|부하|바쁜|fleet|status|뭐\s*하고|일하고/i.test(value)) {
      return { text: this.formatFleetStatus() };
    }
    if (
      /온보딩|봇\s*연결|봇연결|설치|시작|help|도움|getting\s*started|사용법|앱봇|피클|부이|클라우드\s*봇|뮤즈|그록봇|데스크톱\s*앱|AI\s*데스크톱/i.test(
        value,
      )
    ) {
      return { text: this.formatOnboarding(value) };
    }
    if (/ai\s*두뇌|api\s*키|구독|인증|설정/i.test(value)) {
      return {
        text: [
          "🧠 **AI 두뇌 연결 안내**",
          "채팅방 상단의 **AI 두뇌 설정** 버튼을 눌러 주세요.",
          "• 구독 인증: ChatGPT(Codex)·Claude·Grok 공식 CLI 로그인",
          "• API 키: OpenAI·Anthropic·Gemini·OpenRouter·Ollama/OpenAI 호환",
          "연결이 완료되면 자유로운 대화와 자율 도구 실행이 가능합니다.",
          "",
          choicesBlock(["봇 현황 보여줘", "유휴 봇에 업무 배분", "승인·미응답 확인", "온보딩 시작"]),
        ].join("\n"),
      };
    }
    return {
      text: [
        this.fleetSummaryLine(),
        "",
        "자유 대화는 AI 두뇌(API 키 또는 구독 인증)를 연결하면 더 똑똑해집니다. 지금은 아래 빠른 작업을 바로 실행할 수 있어요.",
        "",
        choicesBlock(["봇 현황 보여줘", "유휴 봇에 업무 배분", "끊긴 봇 복구", "온보딩 시작"]),
      ].join("\n"),
    };
  }

  private systemPrompt(config: HubBotConfig, voiceCall = false, decisionContext = ""): string {
    let skillSection = "";
    try {
      skillSection = this.host.getActiveSkillPromptSection?.() ?? "";
    } catch {
      skillSection = "";
    }
    let activeMemories = "";
    try {
      activeMemories = (this.host.activeMemoriesBlock?.() ?? "").trim();
    } catch {
      activeMemories = "";
    }
    return buildHubBotSystemPrompt({
      voiceCall,
      fleetSummary: this.fleetSummaryLine(),
      peerSections: buildHubBotPeerPromptSections(this.externalPeers(), { includeIds: true }),
      decisionContext,
      activeMemories,
      skillSection,
      systemPromptExtra: config.system_prompt_extra,
    });
  }

  private historyMessages(limit = 16): HubBotLLMMessage[] {
    const rows = this.host.loadHistory?.(limit) ?? [];
    const ordered = [...rows].sort((a, b) => a.id - b.id);
    return ordered
      .filter((row) => (row.text ?? "").trim())
      .slice(-limit)
      .map((row) => ({
        role: row.from_id === HUBBOT_ID ? "assistant" as const : "user" as const,
        content: row.text.slice(0, 2000),
      }));
  }

  /**
   * Parse one LLM turn's tool calls into executable actions, then coalesce
   * repeated `send_message_to_bot` sends into a single `broadcast_message`
   * BEFORE any confirmation gate runs. Each planned action keeps the tool-call
   * ids it answers so every `tool_call_id` still receives a result.
   */
  private planToolCalls(
    toolCalls: HubBotToolCall[],
  ): Array<{ action: HubBotAction | null; calls: HubBotToolCall[] }> {
    const parsed = toolCalls.map((call) => ({ call, action: actionFromToolCall(call.name, call.arguments) }));
    const coalesced = coalesceHubBotToolActions(
      parsed.map((entry) => entry.action).filter((action): action is HubBotAction => action !== null),
    );
    const sendCountByText = new Map<string, number>();
    for (const entry of parsed) {
      if (!entry.action || entry.action.type !== "send_message_to_bot") continue;
      const text = (entry.action.text ?? "").trim();
      if (!text || !(entry.action.bot_id ?? "").trim()) continue;
      sendCountByText.set(text, (sendCountByText.get(text) ?? 0) + 1);
    }
    const broadcastByText = new Map<string, HubBotAction>();
    for (const action of coalesced) {
      if (action.type === "broadcast_message") broadcastByText.set((action.text ?? "").trim(), action);
    }
    const effectiveFor = (action: HubBotAction): HubBotAction => {
      if (action.type !== "send_message_to_bot") return action;
      const text = (action.text ?? "").trim();
      if ((sendCountByText.get(text) ?? 0) < 2) return action;
      return broadcastByText.get(text) ?? action;
    };
    const planned = new Map<HubBotAction, { action: HubBotAction; calls: HubBotToolCall[] }>();
    const result: Array<{ action: HubBotAction | null; calls: HubBotToolCall[] }> = [];
    for (const entry of parsed) {
      if (!entry.action) {
        // Unknown tool: answer it directly, there is no action to run.
        result.push({ action: null, calls: [entry.call] });
        continue;
      }
      const effective = effectiveFor(entry.action);
      const bucket = planned.get(effective);
      if (bucket) {
        bucket.calls.push(entry.call);
      } else {
        const created = { action: effective, calls: [entry.call] };
        planned.set(effective, created);
        result.push(created);
      }
    }
    return result;
  }

  private async runAutonomous(input: HubBotTurnInput): Promise<HubBotTurnResult> {
    const messages: HubBotLLMMessage[] = [
      { role: "system", content: this.systemPrompt(input.config, input.voiceCall === true, input.decisionContext ?? "") },
      ...this.historyMessages(16),
      { role: "user", content: input.text },
    ];
    const voiceCall = input.voiceCall === true;
    const timeoutMs = input.timeoutMs
      ?? (voiceCall ? HUBBOT_VOICE_LLM_TIMEOUT_MS : HUBBOT_LLM_TIMEOUT_DEFAULT_MS);
    let lastError = "";
    for (let round = 0; round < 5; round += 1) {
      if (input.signal?.aborted) throw new Error("LLM request aborted: superseded");
      input.onProgress?.(round === 0 ? "답변을 작성하고 있어요…" : "결과를 정리하고 있어요…");
      const result = await callHubBotLLM(input.config, messages, [...HUBBOT_TOOLS], {
        timeoutMs,
        signal: input.signal,
      });
      if (!result.ok) {
        lastError = result.error ?? "LLM call failed";
        throw new Error(lastError);
      }
      if (result.tool_calls.length) {
        messages.push({
          role: "assistant",
          content: result.content,
          tool_calls: result.tool_calls,
        });
        for (const planned of this.planToolCalls(result.tool_calls)) {
          const action = planned.action;
          input.onProgress?.(hubBotToolProgressLabel(planned.calls[0]?.name ?? ""));
          if (!action) {
            for (const call of planned.calls) {
              messages.push({
                role: "tool",
                tool_call_id: call.id,
                name: call.name,
                content: JSON.stringify({ ok: false, error: `unknown tool ${call.name}` }),
              });
            }
            continue;
          }
          const decision = evaluateHubBotAction(action, input.config.confirm_before_action, false, this.host);
          if (decision === "deny") {
            for (const call of planned.calls) {
              messages.push({
                role: "tool",
                tool_call_id: call.id,
                name: call.name,
                content: JSON.stringify({ ok: false, error: this.denialMessage(action) }),
              });
            }
            continue;
          }
          if (decision === "require_confirmation") {
            const summary = this.summaryForAction(action);
            const pending = this.stageAction(input.sender_id, action, summary);
            return { text: pending.preview, staged: true, action_id: pending.id };
          }
          const execution = await this.executeAction(action);
          for (const call of planned.calls) {
            messages.push({
              role: "tool",
              tool_call_id: call.id,
              name: call.name,
              content: JSON.stringify({ ok: execution.ok, message: execution.message, data: execution.data ?? {} }),
            });
          }
        }
        continue;
      }
      if (result.content.trim()) {
        return { text: result.content.trim() };
      }
      break;
    }
    const fallback = await this.runStage1(input.sender_id, input.text, input.config);
    return {
      text: [
        "AI 응답이 비어 있어 1단계 기본 모드로 안내합니다.",
        fallback.text,
      ].join("\n\n"),
      fallback: true,
    };
  }

  private async runStage1Text(senderId: string, text: string, config: HubBotConfig): Promise<string> {
    const output = await this.runStage1(senderId, text, config);
    return output.text;
  }

  // -- 2-tier decision model (Tier-0 local skip + Tier-1 classifier) ---------

  /** Deterministic DB facts for the decision tier, marker-delimited for filtering. */
  private decisionContextSections(): Record<string, string> {
    const peers = this.externalPeers();
    const tasks = this.host.listTasks().slice(0, 20);
    const peerSections = buildHubBotPeerPromptSections(peers, { includeIds: true });
    return {
      fleet: this.fleetSummaryLine(),
      // Hosts and agent bots stay in two clearly separated blocks so the main
      // LLM can never assign work to a server runtime by mistake.
      peers: peers.length ? `${peerSections.agentBots}\n\n${peerSections.hosts}` : "연결된 외부 봇 없음",
      tasks: tasks.length
        ? tasks
          .map((task) => `#${task.id} ${clip(task.title, 60)} [${task.status}] → ${(task.assignees ?? []).map((id) => this.labelForId(id)).join(", ") || "미지정"}`)
          .join("\n")
        : "진행 중인 작업 없음",
      approvals: this.decisionApprovalsFact(),
    };
  }

  private decisionApprovalsFact(): string {
    const pending = this.host.listPendingApprovals(50).filter((item) => item.status === "pending");
    const unanswered = this.externalPeers().reduce((sum, peer) => sum + (peer.unanswered_count ?? 0), 0);
    return pending.length
      ? `대기 승인 ${pending.length}건: ${pending.slice(0, 5).map((item) => `#${item.id} ${clip(item.title, 40)}`).join(", ")} · 미응답 ${unanswered}건`
      : `대기 승인 0건 · 미응답 ${unanswered}건`;
  }

  /**
   * Decision tier entry point. Returns a zero-token fast-path turn, a compressed
   * context for the main LLM, or `null` (unknown/off/abstain → normal flow).
   * Every failure is swallowed on purpose: the decision model is an accelerator,
   * never a dependency, so it can never surface a user-facing error.
   */
  private async runDecisionTier(input: HubBotTurnInput): Promise<{
    fastPathTurn?: HubBotTurnResult;
    compressedContext?: string;
  } | null> {
    const runtime = input.decision ?? null;
    const mode = resolveEffectiveDecisionMode(input.config);
    if (mode === "off") return null;
    if (input.signal?.aborted) return null;
    // Voice calls keep their spoken-Korean contract completely untouched.
    if (input.voiceCall === true) return null;
    const requestId = newDecisionRequestId();
    try {
      const tier0 = evaluateTier0LocalSkip(input.text, { peers: this.host.listPeers() });
      if (tier0.skip) {
        runtime?.recordEvent(buildDecisionEvent({
          request_id: requestId,
          mode,
          provider: "none",
          model: "",
          api_style: "tier0",
          intent: "unsure",
          verdict: "local_skip",
          local_prob: 0.01,
          confidence: 1,
          latency_ms: 0,
          estimated_tokens_saved: 0,
          user_text: input.text,
          error_code: "",
        }));
        return null;
      }
      const fullContext = buildHubBotDecisionContext(this.decisionContextSections());
      const result = await runHubBotDecision({
        userText: input.text,
        config: input.config,
        requestId,
        signal: input.signal,
      });
      const guards = tier0.hardGuards;
      const verdict = computeHubBotDecisionVerdict(result, input.config.decision_confidence_threshold, guards);
      const filteredContext = verdict === "compressed_llm"
        ? filterHubBotContextByDecision(fullContext, result.intent, guards, input.text)
        : "";
      const savedTokens = estimateDecisionTokensSaved(
        fullContext.length,
        verdict === "fast_path" ? 0 : filteredContext.length,
      );
      const baseEvent = {
        request_id: requestId,
        provider: result.provider,
        model: result.model,
        api_style: result.api_style,
        intent: result.intent,
        local_prob: result.local_prob,
        confidence: result.confidence,
        latency_ms: result.latency_ms,
        user_text: input.text,
        error_code: result.error_code,
      };
      if (mode === "shadow") {
        // Measure everything, change nothing: the reply path below is identical.
        runtime?.recordEvent(buildDecisionEvent({
          ...baseEvent,
          mode: "shadow",
          verdict: verdict === "insufficient_evidence" ? "abstain" : verdict,
          estimated_tokens_saved: savedTokens,
        }));
        return null;
      }
      if (verdict === "fast_path") {
        runtime?.recordEvent(buildDecisionEvent({
          ...baseEvent,
          mode,
          verdict: "fast_path",
          estimated_tokens_saved: savedTokens,
        }));
        return { fastPathTurn: await this.decisionFastPathTurn(input, result) };
      }
      if (verdict === "compressed_llm") {
        runtime?.recordEvent(buildDecisionEvent({
          ...baseEvent,
          mode,
          verdict: "compressed_llm",
          estimated_tokens_saved: savedTokens,
        }));
        return { compressedContext: filteredContext };
      }
      runtime?.recordEvent(buildDecisionEvent({
        ...baseEvent,
        mode,
        verdict: result.ok ? "abstain" : "fallback_error",
        estimated_tokens_saved: 0,
      }));
      return null;
    } catch {
      return null;
    }
  }

  /** Zero-main-LLM fast path: deterministic facts only. */
  private async decisionFastPathTurn(input: HubBotTurnInput, result: HubBotDecisionResult): Promise<HubBotTurnResult> {
    if (result.intent === "find_status" || result.intent === "bot_status") {
      return { text: this.formatFleetStatus() };
    }
    // triage_clean / recover_bots stay deterministic and zero-token while the
    // normal confirmation staging for any mutation is preserved.
    return this.runStage1(input.sender_id, input.text, input.config);
  }

  async handleMessage(input: HubBotTurnInput): Promise<HubBotTurnResult> {
    const result = await this.handleTurn(input);
    if (input.voiceCall === true) {
      return { ...result, text: sanitizeHubBotVoiceReply(result.text) };
    }
    return result;
  }

  private async handleTurn(input: HubBotTurnInput): Promise<HubBotTurnResult> {
    const pendingResult = await this.handlePending(input.sender_id, input.text, input.config);
    if (pendingResult) return pendingResult;
    const decisionTurn = await this.runDecisionTier(input);
    if (decisionTurn?.fastPathTurn) return decisionTurn.fastPathTurn;
    const turnInput: HubBotTurnInput = decisionTurn?.compressedContext
      ? { ...input, decisionContext: decisionTurn.compressedContext }
      : input;
    if (turnInput.mode === "autonomous") {
      try {
        return await this.runAutonomous(turnInput);
      } catch (error) {
        // A superseded turn must exit silently: never run the Stage-1 fallback
        // and never surface a stale timeout notice.
        if (turnInput.signal?.aborted) throw error;
        const redacted = redactSecrets(error instanceof Error ? error.message : String(error), [
          turnInput.config.api_key,
          turnInput.config.oauth_token,
          turnInput.config.oauth_refresh_token,
          turnInput.config.decision_api_key,
        ]);
        const fallback = await this.runStage1(turnInput.sender_id, turnInput.text, turnInput.config);
        // A slow generation is not a broken connection: timeouts fall back with a
        // notice that says so, while real auth/network/API failures keep the warning.
        const timedOut = /timed out|timeout|aborted/i.test(redacted);
        const notice = timedOut
          ? `⏱️ AI 응답이 제한 시간을 초과해 1단계 기본 모드로 응답합니다. (AI 연결은 정상입니다 — 긴 생성 요청은 나눠 보내거나 다시 시도해 주세요 · ${clip(redacted, 100)})`
          : `⚠️ AI 두뇌 연결에 실패해 1단계 기본 모드로 응답합니다. (${clip(redacted, 140)})`;
        return { text: `${notice}\n\n${fallback.text}`, fallback: true };
      }
    }
    const stage1 = await this.runStage1(turnInput.sender_id, turnInput.text, turnInput.config);
    return { text: stage1.text };
  }
}
