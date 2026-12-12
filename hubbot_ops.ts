/**
 * HubBot operations: proactive "needs you" briefing, stall watchdog,
 * vendor-agnostic shared decision memory and conductor missions.
 *
 * This module is a clean-room implementation. It only depends on Bun's
 * built-in SQLite driver plus the small host adapter the broker passes in, so
 * the broker stays the single owner of transport, rooms and peer state.
 *
 * Licensed under AGPL-3.0 (see LICENSE).
 */

import type { Database } from "bun:sqlite";
import {
  HUBBOT_ID,
  HUBBOT_NAME,
  HUBBOT_ROOM_ID,
  classifyHubBotPeerCategory,
  hostAssignmentRejectionMessage,
  isAssignableWorkerBot,
  peerLabel,
  type HubBotPeerView,
  type HubBotTaskInfo,
  type HubBotDefaultGuideline,
} from "./hubbot_engine";

// ---------------------------------------------------------------------------
// Shared shapes
// ---------------------------------------------------------------------------

export interface HubBotOpsApproval {
  id: number;
  title: string;
  status: string;
  requester_alias?: string;
  requester_id?: string;
  room_id?: string | null;
  created_at?: string | null;
}

export interface HubBotOpsTaskInfo extends HubBotTaskInfo {
  room_id?: string | null;
  latest_update?: string | null;
  updated_at?: string | null;
  /** Kind of the newest task update entry (`reply` | `followup` | `note` | `status`). */
  last_update_kind?: string | null;
  /** Peer id that wrote the newest task update entry. */
  last_update_by?: string | null;
  /** Assignees that already replied to the task (human-owned completion). */
  responded?: string[];
  /** True when the task room currently holds a human message nobody answered. */
  has_unanswered_human_message?: boolean;
}

export interface HubBotOpsUnansweredRoom {
  peer_id: string;
  room_id: string;
  count: number;
  oldest_at: string | null;
}

export interface HubBotOpsMessage {
  id: number;
  from_id: string;
  text: string;
  created_at: string;
}

export interface HubBotWatchdogSettings {
  proactive_watchdog: boolean;
  stall_threshold_minutes: number;
  watchdog_cooldown_minutes: number;
  /** Global quiet window between two proactive watchdog posts (0 disables). */
  watchdog_global_cooldown_minutes?: number;
}

export interface HubBotOpsHost {
  listPeers(): HubBotPeerView[];
  listTasks(): HubBotOpsTaskInfo[];
  listPendingApprovals(limit?: number): HubBotOpsApproval[];
  listUnansweredRooms(): HubBotOpsUnansweredRoom[];
  postToHubChat(text: string): HubBotOpsMessage;
  broadcastSnapshot(): void;
  getWatchdogConfig(): HubBotWatchdogSettings;
  createMissionTask(input: { title: string; description: string; assignee_id: string }): { task_id: number; room_id: string };
  /**
   * Optional durable watchdog state (broker wires it to `hub_settings`), so the
   * 4-hour per-alert / 30-minute global cooldowns survive broker restarts and a
   * restart never re-spams already-seen alerts into the chat room.
   */
  getWatchdogState?(): HubBotWatchdogState | null;
  saveWatchdogState?(state: HubBotWatchdogState): void;
}

export interface HubBotWatchdogState {
  /** `alert key -> epoch ms of the last post/handled stamp`. */
  cooldowns: Record<string, number>;
  /** Epoch ms of the last proactive watchdog chat post (0 = never). */
  last_post_at: number;
}

/** Persisted cooldown entries older than this are pruned on every save. */
export const HUBBOT_WATCHDOG_COOLDOWN_RETENTION_MS = 24 * 60 * 60_000;

export interface HubBotWatchdogAlert {
  key: string;
  line: string;
}

export class HubBotOpsError extends Error {
  constructor(
    message: string,
    readonly status: number = 400,
    readonly code: string = "invalid_request",
  ) {
    super(message);
    this.name = "HubBotOpsError";
  }
}

// ---------------------------------------------------------------------------
// Briefing shapes
// ---------------------------------------------------------------------------

export interface HubBotBriefingApproval {
  id: number;
  peer_id: string;
  peer_name: string;
  title: string;
  room_id: string;
  age_minutes: number;
}

export interface HubBotBriefingStalledTask {
  id: number;
  title: string;
  room_id: string;
  assignees: string[];
  assignee_names: string[];
  idle_minutes: number;
}

export interface HubBotBriefingDegradedBot {
  id: string;
  name: string;
  backend_error: string;
}

export interface HubBotBriefingUnansweredRoom {
  peer_id: string;
  peer_name: string;
  room_id: string;
  count: number;
  oldest_minutes: number;
}

export interface HubBotBriefingIdleBot {
  id: string;
  name: string;
  active_tasks: number;
}

export interface HubBotBriefingDueSoonTask {
  id: number;
  title: string;
  room_id: string;
  assignees: string[];
  assignee_names: string[];
  /** Normalized ISO-8601 UTC deadline. */
  due_at: string;
  /** Negative = overdue, positive = hours left. */
  hours_remaining: number;
  overdue: boolean;
}

export interface HubBotBriefing {
  generated_at: number;
  needs_you_count: number;
  summary: string;
  pending_approvals: HubBotBriefingApproval[];
  stalled_tasks: HubBotBriefingStalledTask[];
  degraded_bots: HubBotBriefingDegradedBot[];
  unanswered_rooms: HubBotBriefingUnansweredRoom[];
  idle_bots: HubBotBriefingIdleBot[];
  /**
   * Additive: non-done tasks whose deadline is overdue or within 24 hours.
   * Tasks without `due_at` never appear here, so `needs_you_count` (and every
   * legacy briefing assertion) stays untouched on a deadline-free hub.
   */
  due_soon_tasks?: HubBotBriefingDueSoonTask[];
}

/** A task counts as "due soon" from this many hours before its deadline. */
export const HUBBOT_DUE_SOON_WINDOW_HOURS = 24;

export interface HubBotWatchdogScanInput {
  post_to_chat?: boolean;
  force?: boolean;
  /**
   * Stamp the fresh alerts' cooldowns even though no chat post happened.
   * Defaults to `true` exactly when the scan would have posted (post_to_chat is
   * not false, nothing is held by the global quiet window and the watchdog is
   * enabled); a held/disabled alert is therefore never silently consumed.
   */
  record_cooldowns?: boolean;
}

export interface HubBotWatchdogScanResult {
  ok: true;
  posted: boolean;
  new_alerts_count: number;
  briefing: HubBotBriefing;
  message: HubBotOpsMessage | null;
  /**
   * Additive: the fresh (never-posted, not-cooling-down) signals of this scan.
   * Autonomous mode hands these to the LLM in the background instead of ever
   * posting the mechanical `🐝 확인이 필요한 항목 N건이에요.` template.
   */
  fresh_alerts: HubBotWatchdogAlert[];
}

// ---------------------------------------------------------------------------
// Shared decision memory shapes
// ---------------------------------------------------------------------------

export type HubBotMemoryKind = "rule" | "canon" | "mistake";

export interface SharedMemoryCard {
  id: number;
  title: string;
  rule: string;
  scope: string;
  tags: string[];
  source_bot: string;
  active: boolean;
  created_at: number;
  updated_at: number;
  kind?: HubBotMemoryKind;
  evidence?: string;
  verified?: boolean;
  superseded_by?: number | null;
  coupled_tags?: string[];
}

export interface SharedMemoryInput {
  title: string;
  rule: string;
  scope?: string;
  tags?: string[];
  source_bot?: string;
  active?: boolean;
  kind?: HubBotMemoryKind;
  evidence?: string;
  verified?: boolean;
  coupled_tags?: string[];
}

/**
 * Narrow bridge the broker wires to `HubBotSkillsManager` so ops can use the
 * MISTOLOGY compact preflight without importing the whole skill pack.
 */
export interface HubBotOpsSkillsBridge {
  isSkillEnabled(id: string): boolean;
  buildMistologyPreflight(queryText: string, limit?: number): string;
}

// ---------------------------------------------------------------------------
// Mission shapes
// ---------------------------------------------------------------------------

export type HubBotMissionStepStatus = "pending" | "in_progress" | "done" | "blocked" | "cancelled";
export type HubBotMissionStatus = "draft" | "running" | "completed" | "cancelled";

export interface HubBotMissionStep {
  index: number;
  title: string;
  instruction: string;
  assignee_id: string;
  assignee_name: string;
  task_id: number | null;
  room_id: string;
  status: HubBotMissionStepStatus;
  latest_update: string;
}

export interface HubBotMission {
  id: number;
  title: string;
  goal: string;
  status: HubBotMissionStatus;
  steps: HubBotMissionStep[];
  summary: string;
  created_at: number;
  updated_at: number;
}

export interface HubBotMissionProgress {
  total: number;
  done: number;
  in_progress: number;
  pending: number;
}

export interface HubBotMissionView extends HubBotMission {
  progress: HubBotMissionProgress;
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

const MEMORY_TITLE_MAX = 120;
const MEMORY_RULE_MAX = 1000;
const MEMORY_SCOPE_MAX = 60;
const MISSION_TITLE_MAX = 120;
const MISSION_GOAL_MAX = 2000;
const MISSION_STEP_TITLE_MAX = 140;
const MISSION_STEP_INSTRUCTION_MAX = 2000;
const MAX_MISSION_STEPS = 12;

function asString(value: unknown, max = 4000): string {
  return typeof value === "string" ? value.trim().slice(0, max) : "";
}

function clip(value: string, max: number): string {
  const clean = (value ?? "").replace(/\s+/g, " ").trim();
  return clean.length > max ? `${clean.slice(0, Math.max(1, max - 1))}…` : clean;
}

function parseStringArray(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  for (const item of raw) {
    if (typeof item !== "string") continue;
    // Default-guideline marker tags (`default:<id>`) can exceed 40 chars;
    // truncating them breaks idempotent seeding. Keep the cap small but large
    // enough for stable machine-readable tags.
    const value = item.trim().slice(0, 64);
    if (value && !out.includes(value)) out.push(value);
    if (out.length >= 12) break;
  }
  return out;
}

function parseTagsJson(raw: string | null | undefined): string[] {
  if (!raw) return [];
  try {
    return parseStringArray(JSON.parse(raw));
  } catch {
    return [];
  }
}

function parseMemoryKind(raw: unknown): HubBotMemoryKind {
  const value = typeof raw === "string" ? raw.trim().toLowerCase() : "";
  return value === "canon" || value === "mistake" ? value : "rule";
}

function parseStepsJson(raw: string | null | undefined): HubBotMissionStep[] {
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed.map((item, idx) => normalizeStoredStep(item, idx));
  } catch {
    return [];
  }
}

function normalizeStoredStep(raw: unknown, idx: number): HubBotMissionStep {
  const obj = (raw && typeof raw === "object" ? raw : {}) as Record<string, unknown>;
  const status = asString(obj.status, 20) as HubBotMissionStepStatus;
  const validStatus: HubBotMissionStepStatus[] = ["pending", "in_progress", "done", "blocked", "cancelled"];
  const taskId = typeof obj.task_id === "number" && Number.isInteger(obj.task_id) && obj.task_id > 0
    ? Number(obj.task_id)
    : null;
  return {
    index: typeof obj.index === "number" && Number.isInteger(obj.index) ? Number(obj.index) : idx + 1,
    title: asString(obj.title, MISSION_STEP_TITLE_MAX),
    instruction: asString(obj.instruction, MISSION_STEP_INSTRUCTION_MAX),
    assignee_id: asString(obj.assignee_id, 120),
    assignee_name: asString(obj.assignee_name, 120),
    task_id: taskId,
    room_id: asString(obj.room_id, 160),
    status: validStatus.includes(status) ? status : "pending",
    latest_update: asString(obj.latest_update, 500),
  };
}

function peerLabelOf(peer: HubBotPeerView | undefined): string {
  if (!peer) return "";
  return peerLabel(peer) || peer.id;
}

/**
 * Idle bots that can actually take work. Server host runtimes
 * (`kind: "openbot-host"`) are monitoring targets only and MUST never appear.
 */
export function listIdleBots(
  peers: readonly HubBotPeerView[],
  activeTaskCounts?: Map<string, number>,
): HubBotPeerView[] {
  return peers
    .filter(isAssignableWorkerBot)
    .filter((peer) => peer.status === "online" && !isDegradedPeer(peer))
    .filter((peer) => (activeTaskCounts ? (activeTaskCounts.get(peer.id) ?? 0) : (peer.active_tasks ?? 0)) === 0)
    .sort((a, b) => peerLabelOf(a).localeCompare(peerLabelOf(b)));
}

/**
 * Single recommendation target for "유휴 봇에 업무 배분". Never returns a
 * server host environment and never returns a human or HubBot itself.
 */
export function recommendIdleBot(
  peers: readonly HubBotPeerView[],
  activeTaskCounts?: Map<string, number>,
): HubBotPeerView | null {
  return listIdleBots(peers, activeTaskCounts)[0] ?? null;
}

/** One planned mission step (before it becomes a real task). */
export interface HubBotMissionPlanStep {
  title: string;
  assignee_id: string;
  assignee_name: string;
}

/**
 * Deterministic mission planning: split the goal into clauses and distribute
 * them round-robin across ASSIGNABLE agent bots only. Hosts are never planned.
 */
export function autoPlanMission(
  goal: string,
  available: readonly HubBotPeerView[],
  maxSteps = MAX_MISSION_STEPS,
): HubBotMissionPlanStep[] {
  const clauses = splitMissionGoalClauses(goal).slice(0, Math.max(1, maxSteps));
  const bots = available.filter(isAssignableWorkerBot);
  return clauses.map((clause, idx) => {
    const bot = bots.length ? bots[idx % bots.length] : undefined;
    return {
      title: clip(clause, MISSION_STEP_TITLE_MAX),
      assignee_id: bot?.id ?? "",
      assignee_name: bot ? peerLabelOf(bot) : "",
    };
  });
}

/** Throws a helpful Korean error when a mutation targets a server host. */
export function assertAssignableTarget(assigneeId: string | null | undefined, peers: readonly HubBotPeerView[]): void {
  const id = (assigneeId ?? "").trim();
  if (!id) return;
  const peer = peers.find((entry) => entry.id === id);
  if (!peer) return;
  if (classifyHubBotPeerCategory(peer) !== "host") return;
  throw new HubBotOpsError(
    hostAssignmentRejectionMessage(peer, [...peers]),
    400,
    "host_not_assignable",
  );
}

/**
 * Builds a single id → display-label lookup so briefing/mission code can
 * resolve peer names without re-walking the peer list (N+1 elimination).
 */
export function buildPeerLabelMap(peers: HubBotPeerView[]): Map<string, string> {
  const map = new Map<string, string>();
  for (const peer of peers) {
    const id = (peer.id ?? "").trim();
    if (!id) continue;
    map.set(id, peerLabelOf(peer) || id);
  }
  return map;
}

function isHumanPeer(peer: HubBotPeerView): boolean {
  return (peer.role ?? "").toLowerCase() === "human";
}

function isExternalBot(peer: HubBotPeerView): boolean {
  return peer.id !== HUBBOT_ID && !isHumanPeer(peer);
}

function isDegradedPeer(peer: HubBotPeerView): boolean {
  return (peer.backend_status ?? "").toLowerCase() === "degraded";
}

/** Additive heartbeat fields the broker attaches to peer views (optional). */
type HubBotPeerHeartbeat = HubBotPeerView & {
  last_seen?: string | null;
  activity_updated_at?: string | null;
};

/**
 * True when the peer is actively `working` with a heartbeat newer than the
 * stall threshold. `activity_updated_at` wins; a working peer without it falls
 * back to `last_seen` so an actively running long task never looks stalled.
 */
function isFreshlyWorkingPeer(peer: HubBotPeerView | undefined, now: number, thresholdMinutes: number): boolean {
  if (!peer) return false;
  if ((peer.status ?? "online") === "offline") return false;
  if ((peer.activity ?? "").toLowerCase() !== "working") return false;
  const heartbeat = peer as HubBotPeerHeartbeat;
  const stamp = (heartbeat.activity_updated_at ?? "").trim() || (heartbeat.last_seen ?? "").trim();
  if (!stamp) return false;
  const parsed = Date.parse(stamp);
  if (!Number.isFinite(parsed)) return false;
  return now - parsed <= Math.max(1, thresholdMinutes) * 60_000;
}

function minutesSince(iso: string | null | undefined, now: number): number {
  if (!iso) return 0;
  const parsed = Date.parse(iso);
  if (!Number.isFinite(parsed)) return 0;
  return Math.max(0, Math.floor((now - parsed) / 60_000));
}

export function formatActiveSharedMemoriesBlock(
  memories: SharedMemoryCard[],
  maxItems = 8,
  maxChars = 1200,
): string {
  const active = memories
    .filter((memory) => memory.active && memory.title.trim() && memory.rule.trim())
    .slice(0, Math.max(1, maxItems));
  if (!active.length) return "";
  const lines: string[] = ["[공유 운영 규칙]"];
  let used = lines[0].length + 1;
  for (const memory of active) {
    const line = `- ${memory.title.trim()}: ${memory.rule.trim()}`;
    if (used + line.length + 1 > maxChars) break;
    lines.push(line);
    used += line.length + 1;
  }
  return lines.length > 1 ? lines.join("\n") : "";
}

export function appendSharedMemoriesBlock(text: string, block: string): string {
  const base = (text ?? "").trim();
  if (!block.trim()) return base;
  if (base.includes("[공유 운영 규칙]")) return base;
  return base ? `${base}\n\n${block}` : block;
}

/**
 * Splits a free-form mission goal into deterministic step clauses.
 * Bullets/numbered lines win; otherwise commas/semicolons separate clauses;
 * if the goal is a single clause we synthesize a 3-step execution plan.
 */
export function splitMissionGoalClauses(goal: string): string[] {
  const lines = (goal ?? "")
    .split(/\r?\n/)
    .map((line) => line.replace(/^\s*(?:[-*•·]|\d{1,2}[.)])\s*/, "").trim())
    .filter(Boolean);
  let clauses = lines;
  if (clauses.length < 2) {
    const single = lines[0] ?? (goal ?? "").trim();
    const parts = single
      .split(/\s*(?:,|;|·|그리고|및)\s*/)
      .map((part) => part.trim())
      .filter(Boolean);
    clauses = parts.length >= 2 ? parts : [];
  }
  if (!clauses.length) {
    const base = (goal ?? "").trim();
    clauses = [`요구사항 정리: ${base}`, `실행: ${base}`, `검증·보고: ${base}`];
  }
  return clauses.slice(0, 8).map((clause) => clip(clause, MISSION_STEP_TITLE_MAX)).filter(Boolean);
}

function mapTaskStatusToStepStatus(taskStatus: string): HubBotMissionStepStatus | null {
  switch ((taskStatus ?? "").toLowerCase()) {
    case "done": return "done";
    case "in_progress": return "in_progress";
    case "review": return "in_progress";
    case "queued": return "pending";
    case "blocked": return "blocked";
    case "cancelled": return "cancelled";
    default: return null;
  }
}

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

export function ensureHubBotOpsSchema(db: Database): void {
  db.run(`
    CREATE TABLE IF NOT EXISTS hubbot_memories (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      rule TEXT NOT NULL,
      scope TEXT NOT NULL DEFAULT 'global',
      tags_json TEXT NOT NULL DEFAULT '[]',
      source_bot TEXT NOT NULL DEFAULT '',
      active INTEGER NOT NULL DEFAULT 1,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
  `);
  // Additive MISTOLOGY columns (safe for existing databases).
  const memoryColumns = new Set(
    (db.query("PRAGMA table_info(hubbot_memories)").all() as Array<{ name: string }>).map((column) => column.name),
  );
  for (const [column, definition] of [
    ["kind", "TEXT NOT NULL DEFAULT 'rule'"],
    ["evidence", "TEXT NOT NULL DEFAULT ''"],
    ["verified", "INTEGER NOT NULL DEFAULT 0"],
    ["superseded_by", "INTEGER"],
    ["coupled_tags_json", "TEXT NOT NULL DEFAULT '[]'"],
  ] as const) {
    if (!memoryColumns.has(column)) db.run(`ALTER TABLE hubbot_memories ADD COLUMN ${column} ${definition}`);
  }
  db.run(`
    CREATE TABLE IF NOT EXISTS hubbot_missions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      goal TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'draft',
      steps_json TEXT NOT NULL DEFAULT '[]',
      summary TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
  `);
  db.run("CREATE INDEX IF NOT EXISTS idx_hubbot_memories_active ON hubbot_memories(active, updated_at)");
  db.run("CREATE INDEX IF NOT EXISTS idx_hubbot_missions_status ON hubbot_missions(status, updated_at)");
}

// ---------------------------------------------------------------------------
// Ops service
// ---------------------------------------------------------------------------

export class HubBotOps {
  private alertCooldowns = new Map<string, number>();
  // Timestamp of the last proactive watchdog chat post. Used for the global
  // quiet window so a stream of *brand-new* signals still cannot page the CEO
  // more often than `watchdog_global_cooldown_minutes`.
  private lastWatchdogPostAt = 0;
  // Persisted state is hydrated at most once per instance; missing/broken state
  // must never break a watchdog scan.
  private watchdogStateHydrated = false;

  constructor(private readonly db: Database, private readonly host: HubBotOpsHost) {}

  // -- persisted watchdog cooldowns --------------------------------------

  private hydrateWatchdogState(): void {
    if (this.watchdogStateHydrated) return;
    this.watchdogStateHydrated = true;
    let state: HubBotWatchdogState | null = null;
    try {
      state = this.host.getWatchdogState?.() ?? null;
    } catch {
      state = null;
    }
    if (!state || typeof state !== "object") return;
    const cooldowns = state.cooldowns && typeof state.cooldowns === "object" ? state.cooldowns : {};
    for (const [key, value] of Object.entries(cooldowns)) {
      const stamp = Number(value);
      if (!key || !Number.isFinite(stamp) || stamp <= 0) continue;
      this.alertCooldowns.set(key, stamp);
    }
    const lastPostAt = Number(state.last_post_at ?? 0);
    if (Number.isFinite(lastPostAt) && lastPostAt > 0) this.lastWatchdogPostAt = lastPostAt;
  }

  /**
   * Writes the cooldown map back to the host store, pruning entries older than
   * 24h so the persisted JSON stays tiny. Host/serialization failures are
   * swallowed: a watchdog tick must never crash the broker.
   */
  private persistWatchdogState(now = Date.now()): void {
    const cutoff = now - HUBBOT_WATCHDOG_COOLDOWN_RETENTION_MS;
    const cooldowns: Record<string, number> = {};
    for (const [key, stamp] of this.alertCooldowns) {
      if (!Number.isFinite(stamp) || stamp < cutoff) {
        this.alertCooldowns.delete(key);
        continue;
      }
      cooldowns[key] = stamp;
    }
    try {
      this.host.saveWatchdogState?.({ cooldowns, last_post_at: this.lastWatchdogPostAt });
    } catch {
      /* Persistence is best-effort; in-memory cooldowns still hold this process. */
    }
  }

  /**
   * Stamps `keys` as handled WITHOUT posting anything to chat. Autonomous mode
   * uses it after handing the fresh signals to the LLM so the same signal is not
   * re-triaged (or re-posted) on every background tick, even after a restart.
   */
  markWatchdogAlertsHandled(keys: string[], now = Date.now()): number {
    this.hydrateWatchdogState();
    const stamp = Number.isFinite(now) ? now : Date.now();
    let updated = 0;
    for (const raw of keys ?? []) {
      const key = (raw ?? "").trim();
      if (!key) continue;
      this.alertCooldowns.set(key, stamp);
      updated += 1;
    }
    if (updated > 0) this.persistWatchdogState(stamp);
    return updated;
  }

  // -- peers -------------------------------------------------------------

  private allPeers(): HubBotPeerView[] {
    return this.host.listPeers();
  }

  private externalBots(): HubBotPeerView[] {
    return this.allPeers().filter(isExternalBot);
  }

  private labelFor(id: string): string {
    const peer = this.allPeers().find((entry) => entry.id === id);
    return peerLabelOf(peer) || id;
  }

  private static availableBotsFrom(peers: HubBotPeerView[]): HubBotPeerView[] {
    return peers
      .filter(isAssignableWorkerBot)
      .filter((peer) => peer.status === "online" && !isDegradedPeer(peer))
      .sort((a, b) => {
        if ((a.active_tasks ?? 0) !== (b.active_tasks ?? 0)) return (a.active_tasks ?? 0) - (b.active_tasks ?? 0);
        return peerLabelOf(a).localeCompare(peerLabelOf(b));
      });
  }

  private availableBots(): HubBotPeerView[] {
    return HubBotOps.availableBotsFrom(this.allPeers());
  }

  // -- briefing ----------------------------------------------------------

  computeBriefing(now = Date.now(), precomputedPeers?: HubBotPeerView[]): HubBotBriefing {
    const settings = this.host.getWatchdogConfig();
    const threshold = Math.max(1, Math.round(settings.stall_threshold_minutes || 15));
    // Fetch the peer list EXACTLY once per briefing even when the caller could
    // not precompute it: every label lookup below uses the map, not allPeers().
    const allPeers = precomputedPeers ?? this.allPeers();
    const peerLabelById = buildPeerLabelMap(allPeers);
    const labelOf = (id: string): string => peerLabelById.get((id ?? "").trim()) || id;
    const external = allPeers.filter(isExternalBot);
    const externalIds = new Set(external.map((peer) => peer.id));

    const pendingApprovals: HubBotBriefingApproval[] = this.host
      .listPendingApprovals(50)
      .filter((approval) => (approval.status ?? "").toLowerCase() === "pending")
      .map((approval) => {
        const peerId = (approval.requester_id ?? "").trim();
        return {
          id: approval.id,
          peer_id: peerId,
          peer_name: (approval.requester_alias ?? "").trim() || labelOf(peerId) || peerId,
          title: clip(approval.title ?? "", 160),
          room_id: (approval.room_id ?? "").trim(),
          age_minutes: minutesSince(approval.created_at, now),
        };
      })
      .sort((a, b) => b.age_minutes - a.age_minutes || a.id - b.id);

    const peersById = new Map<string, HubBotPeerView>();
    for (const peer of allPeers) peersById.set(peer.id, peer);

    const stalledTasks: HubBotBriefingStalledTask[] = [];
    for (const task of this.host.listTasks()) {
      if ((task.status ?? "").toLowerCase() !== "in_progress") continue;
      const idle = minutesSince(task.updated_at, now);
      if (idle < threshold) continue;
      const assignees = task.assignees ?? [];
      // A bot that is still `working` with a fresh heartbeat is NOT stalled —
      // long-running tasks must not trigger a false-positive 멈춤 알림.
      const workingAssignee = assignees.some((id) => {
        const peerId = (id ?? "").trim();
        if (!peerId || !externalIds.has(peerId)) return false;
        return isFreshlyWorkingPeer(peersById.get(peerId), now, threshold);
      });
      if (workingAssignee) continue;
      // A bot that is `working` but whose heartbeat is already older than the
      // stall threshold is genuinely hung mid-turn: that ALWAYS stays stalled,
      // even when it replied earlier in the same task.
      const staleWorkingAssignee = assignees.some((id) => {
        const peerId = (id ?? "").trim();
        if (!peerId || !externalIds.has(peerId)) return false;
        const peer = peersById.get(peerId);
        if (!peer || (peer.activity ?? "").toLowerCase() !== "working") return false;
        return !isFreshlyWorkingPeer(peer, now, threshold);
      });
      // Ongoing tasks intentionally stay `in_progress` until the human closes
      // them. Once the assigned bot replied (and no human message is waiting for
      // an answer), the task is answered-and-quiet — NOT 멈춤 의심.
      const lastKind = (task.last_update_kind ?? "").trim().toLowerCase();
      const lastBy = (task.last_update_by ?? "").trim();
      const assigneeSet = new Set(assignees.map((id) => (id ?? "").trim()).filter(Boolean));
      const responded = (task.responded ?? []).map((id) => (id ?? "").trim()).filter(Boolean);
      const botRepliedLast = lastKind === "reply"
        && (assigneeSet.size === 0 || !lastBy || assigneeSet.has(lastBy) || externalIds.has(lastBy));
      const adminNoteAfterReply = lastKind === "note"
        && responded.some((id) => assigneeSet.size === 0 || assigneeSet.has(id));
      const answeredAndQuiet = (botRepliedLast || adminNoteAfterReply)
        && task.has_unanswered_human_message !== true
        && !staleWorkingAssignee;
      if (answeredAndQuiet) continue;
      stalledTasks.push({
        id: task.id,
        title: clip(task.title ?? "", 140),
        room_id: (task.room_id ?? "").trim() || `task:${task.id}`,
        assignees,
        assignee_names: assignees.map((id) => labelOf(id)),
        idle_minutes: idle,
      });
    }
    stalledTasks.sort((a, b) => b.idle_minutes - a.idle_minutes || a.id - b.id);

    const degradedBots: HubBotBriefingDegradedBot[] = external
      .filter(isDegradedPeer)
      .map((peer) => ({
        id: peer.id,
        name: peerLabelOf(peer) || peer.id,
        backend_error: clip(peer.backend_error ?? "", 200),
      }))
      .sort((a, b) => a.name.localeCompare(b.name));

    const unansweredRooms: HubBotBriefingUnansweredRoom[] = this.host
      .listUnansweredRooms()
      .filter((room) => room.count > 0 && externalIds.has(room.peer_id))
      .map((room) => ({
        peer_id: room.peer_id,
        peer_name: labelOf(room.peer_id),
        room_id: room.room_id || `direct:${room.peer_id}`,
        count: Number(room.count) || 0,
        oldest_minutes: minutesSince(room.oldest_at, now),
      }))
      .sort((a, b) => b.oldest_minutes - a.oldest_minutes || a.peer_id.localeCompare(b.peer_id));

    const idleBots: HubBotBriefingIdleBot[] = external
      .filter(isAssignableWorkerBot)
      .filter((peer) => peer.status === "online" && !isDegradedPeer(peer) && (peer.active_tasks ?? 0) === 0)
      .map((peer) => ({ id: peer.id, name: peerLabelOf(peer) || peer.id, active_tasks: 0 }))
      .sort((a, b) => a.name.localeCompare(b.name));

    // Deadlines: only tasks that actually carry a `due_at` can ever show up here,
    // so a deadline-free hub keeps `due_soon_tasks: []` and the legacy
    // `needs_you_count` arithmetic stays byte-identical.
    const dueSoonTasks: HubBotBriefingDueSoonTask[] = [];
    for (const task of this.host.listTasks()) {
      if ((task.status ?? "").toLowerCase() === "done") continue;
      const dueAtRaw = (task.due_at ?? "").trim();
      if (!dueAtRaw) continue;
      const dueMs = Date.parse(dueAtRaw);
      if (!Number.isFinite(dueMs)) continue;
      const hoursRemaining = (dueMs - now) / 3_600_000;
      if (hoursRemaining > HUBBOT_DUE_SOON_WINDOW_HOURS) continue;
      const assignees = task.assignees ?? [];
      dueSoonTasks.push({
        id: task.id,
        title: clip(task.title ?? "", 140),
        room_id: (task.room_id ?? "").trim() || `task:${task.id}`,
        assignees,
        assignee_names: assignees.map((id) => labelOf(id)),
        due_at: new Date(dueMs).toISOString(),
        hours_remaining: Math.round(hoursRemaining * 10) / 10,
        overdue: hoursRemaining < 0,
      });
    }
    dueSoonTasks.sort((a, b) => a.hours_remaining - b.hours_remaining || a.id - b.id);

    const unansweredTotal = unansweredRooms.reduce((sum, room) => sum + room.count, 0);
    const needsYouCount = pendingApprovals.length + stalledTasks.length + degradedBots.length + unansweredTotal;

    const summaryParts: string[] = [];
    if (pendingApprovals.length) summaryParts.push(`승인 대기 ${pendingApprovals.length}건`);
    if (stalledTasks.length) summaryParts.push(`멈춤 의심 업무 ${stalledTasks.length}건`);
    if (degradedBots.length) summaryParts.push(`API 끊김 ${degradedBots.length}대`);
    if (unansweredTotal) summaryParts.push(`미응답 메시지 ${unansweredTotal}건`);
    const baseSummary = needsYouCount > 0
      ? `지금 확인 필요 ${needsYouCount}건 — ${summaryParts.join(", ")}`
      : "지금은 사람이 확인할 긴급 항목이 없습니다.";
    // Deadlines are surfaced as an ADDITIVE hint: they never inflate
    // `needs_you_count` (the existing briefing arithmetic stays untouched).
    const overdueCount = dueSoonTasks.filter((task) => task.overdue).length;
    const dueSuffix = dueSoonTasks.length
      ? ` · 마감 임박 업무 ${dueSoonTasks.length - overdueCount}건${overdueCount ? ` · 마감 초과 ${overdueCount}건` : ""}`
      : "";
    const summary = `${baseSummary}${dueSuffix}`;

    return {
      generated_at: now,
      needs_you_count: needsYouCount,
      summary,
      pending_approvals: pendingApprovals,
      stalled_tasks: stalledTasks,
      degraded_bots: degradedBots,
      unanswered_rooms: unansweredRooms,
      idle_bots: idleBots,
      due_soon_tasks: dueSoonTasks,
    };
  }

  needsYouCount(precomputedPeers?: HubBotPeerView[]): number {
    return this.computeBriefing(Date.now(), precomputedPeers).needs_you_count;
  }

  // -- watchdog ----------------------------------------------------------

  private collectAlertKeys(briefing: HubBotBriefing): HubBotWatchdogAlert[] {
    const alerts: HubBotWatchdogAlert[] = [];
    for (const approval of briefing.pending_approvals) {
      alerts.push({
        key: `approval:${approval.id}`,
        line: `• 승인 대기 #${approval.id} ${clip(approval.title, 80)} — ${approval.peer_name || "요청자"} · ${approval.age_minutes}분`,
      });
    }
    for (const task of briefing.stalled_tasks) {
      alerts.push({
        key: `stalled:${task.id}`,
        line: `• 멈춤 의심 #${task.id} ${clip(task.title, 80)} — ${task.assignee_names.join(", ") || "담당 없음"} · ${task.idle_minutes}분 무응답`,
      });
    }
    for (const bot of briefing.degraded_bots) {
      alerts.push({
        key: `degraded:${bot.id}`,
        line: `• API 끊김 ${bot.name} — ${clip(bot.backend_error || "backend degraded", 100)}`,
      });
    }
    for (const room of briefing.unanswered_rooms) {
      alerts.push({
        key: `unanswered:${room.peer_id}:${room.room_id}`,
        line: `• 미응답 ${room.peer_name} · ${room.room_id} ${room.count}건 (${room.oldest_minutes}분 경과)`,
      });
    }
    return alerts;
  }

  runWatchdogScan(input: HubBotWatchdogScanInput = {}): HubBotWatchdogScanResult {
    this.hydrateWatchdogState();
    const now = Date.now();
    const settings = this.host.getWatchdogConfig();
    const briefing = this.computeBriefing(now);
    const alerts = this.collectAlertKeys(briefing);
    const cooldownMs = Math.max(1, Math.round(settings.watchdog_cooldown_minutes || 240)) * 60_000;
    const force = input.force === true;
    const fresh = alerts.filter((alert) => {
      const last = this.alertCooldowns.get(alert.key);
      return force || last === undefined || now - last >= cooldownMs;
    });

    // Global quiet window: independent of which alert fired, two proactive
    // posts can never be closer than this. `0` disables it, `force` bypasses it.
    const globalCooldownMin = settings.watchdog_global_cooldown_minutes === undefined
      ? 30
      : settings.watchdog_global_cooldown_minutes;
    const globalCooldownMs = Math.max(0, Math.round(globalCooldownMin)) * 60_000;
    const inGlobalQuiet = !force
      && globalCooldownMs > 0
      && this.lastWatchdogPostAt > 0
      && (now - this.lastWatchdogPostAt) < globalCooldownMs;

    // A suppressed post must NOT stamp `alertCooldowns`: the signal has to stay
    // fresh so it is still reported once the quiet window elapses.
    const shouldPost = input.post_to_chat !== false
      && fresh.length > 0
      && !inGlobalQuiet
      && (settings.proactive_watchdog || force);

    // Default mirrors "what a post would have stamped": a *suppressed* alert is
    // never consumed. An explicit `record_cooldowns: true` stamps even when the
    // caller deliberately does not post (e.g. autonomous background triage).
    const recordCooldowns = input.record_cooldowns === undefined
      ? (input.post_to_chat !== false && shouldPost)
      : input.record_cooldowns === true;

    let message: HubBotOpsMessage | null = null;
    if (shouldPost) {
      // Header count must ALWAYS match the bullets below it: cooled-down or
      // otherwise omitted signals must never inflate the displayed number.
      // `briefing.needs_you_count` stays untouched for snapshot/briefing callers.
      const lines = [
        `🐝 확인이 필요한 항목 ${fresh.length}건이에요.`,
        "",
        ...fresh.slice(0, 12).map((alert) => alert.line),
      ];
      const hidden = fresh.length - Math.min(12, fresh.length);
      if (hidden > 0) lines.push(`• 그 외 ${hidden}건`);
      lines.push("", "[선택지]", "끊긴 봇 복구", "멈춤 업무 재배치", "승인·미응답 정리", "봇 현황 보여줘");
      message = this.host.postToHubChat(lines.join("\n"));
      const stamp = Date.now();
      for (const alert of fresh) this.alertCooldowns.set(alert.key, stamp);
      this.lastWatchdogPostAt = stamp;
      this.persistWatchdogState(stamp);
      this.host.broadcastSnapshot();
    } else if (recordCooldowns && fresh.length > 0) {
      const stamp = Date.now();
      for (const alert of fresh) this.alertCooldowns.set(alert.key, stamp);
      this.persistWatchdogState(stamp);
    }

    return {
      ok: true,
      posted: Boolean(message),
      new_alerts_count: fresh.length,
      briefing,
      message,
      fresh_alerts: fresh.map((alert) => ({ key: alert.key, line: alert.line })),
    };
  }

  // -- shared decision memory -------------------------------------------

  private skillsBridge: HubBotOpsSkillsBridge | null = null;

  setSkillsManager(skills: HubBotOpsSkillsBridge | null): void {
    this.skillsBridge = skills;
  }

  private rowToMemory(row: Record<string, unknown>): SharedMemoryCard {
    const supersededBy = Number(row.superseded_by ?? 0);
    return {
      id: Number(row.id),
      title: String(row.title ?? ""),
      rule: String(row.rule ?? ""),
      scope: String(row.scope ?? "global"),
      tags: parseTagsJson(row.tags_json as string | null),
      source_bot: String(row.source_bot ?? ""),
      active: Number(row.active ?? 1) !== 0,
      created_at: Number(row.created_at ?? 0),
      updated_at: Number(row.updated_at ?? 0),
      kind: parseMemoryKind(row.kind),
      evidence: String(row.evidence ?? ""),
      verified: Number(row.verified ?? 0) !== 0,
      superseded_by: Number.isFinite(supersededBy) && supersededBy > 0 ? supersededBy : null,
      coupled_tags: parseTagsJson(row.coupled_tags_json as string | null),
    };
  }

  listMemories(activeOnly = false): SharedMemoryCard[] {
    const where = activeOnly ? "WHERE active = 1" : "";
    const rows = this.db.query(
      `SELECT * FROM hubbot_memories ${where} ORDER BY active DESC, updated_at DESC, id DESC`,
    ).all() as Array<Record<string, unknown>>;
    return rows.map((row) => this.rowToMemory(row));
  }

  getMemory(id: number): SharedMemoryCard | null {
    const row = this.db.query("SELECT * FROM hubbot_memories WHERE id = ?").get(id) as Record<string, unknown> | null;
    return row ? this.rowToMemory(row) : null;
  }

  activeMemoriesBlock(): string {
    return formatActiveSharedMemoriesBlock(this.listMemories(true));
  }

  /**
   * Idempotently seeds the built-in public operating guidelines as shared canon
   * memories.
   *
   * Deduplication is two-sided so an upgrade can never duplicate a rule that a
   * previous release already seeded (those rows carry no `default:<id>` tag):
   *  - the `default:<id>` marker tag is already present, OR
   *  - an existing memory already has the same (case-insensitive) title.
   * User-created memories are never modified, overwritten or deleted.
   */
  seedDefaultGuidelines(
    guidelines: readonly HubBotDefaultGuideline[],
  ): { created: SharedMemoryCard[]; skipped: number; memories: SharedMemoryCard[] } {
    const existing = this.listMemories(false);
    const existingTitles = new Set(
      existing.map((memory) => memory.title.trim().toLowerCase()).filter(Boolean),
    );
    const existingTags = new Set(existing.flatMap((memory) => memory.tags));
    const created: SharedMemoryCard[] = [];
    let skipped = 0;
    for (const guideline of guidelines) {
      const key = guideline.title.trim().toLowerCase();
      const marker = `default:${guideline.id}`;
      if (!key || existingTitles.has(key) || existingTags.has(marker)) {
        skipped += 1;
        continue;
      }
      const tags = Array.from(new Set([...guideline.tags, marker])).slice(0, 12);
      const memory = this.createMemory({
        title: guideline.title,
        rule: guideline.rule,
        scope: "global",
        tags,
        source_bot: "hubbot-default",
        active: true,
        kind: "canon",
        evidence: "Built-in default hub operating guideline",
        verified: true,
      });
      existingTitles.add(key);
      for (const tag of tags) existingTags.add(tag);
      created.push(memory);
    }
    return { created, skipped, memories: this.listMemories(false) };
  }

  injectIntoText(text: string): string {
    try {
      if (this.skillsBridge?.isSkillEnabled("mistology")) {
        return appendSharedMemoriesBlock(text ?? "", this.skillsBridge.buildMistologyPreflight(text ?? ""));
      }
      return appendSharedMemoriesBlock(text ?? "", this.activeMemoriesBlock());
    } catch {
      return (text ?? "").trim();
    }
  }

  createMemory(input: SharedMemoryInput): SharedMemoryCard {
    const title = asString(input.title, MEMORY_TITLE_MAX + 1);
    if (!title) throw new HubBotOpsError("title must be a non-empty string");
    if (title.length > MEMORY_TITLE_MAX) throw new HubBotOpsError(`title must be at most ${MEMORY_TITLE_MAX} characters`);
    const rule = asString(input.rule, MEMORY_RULE_MAX + 1);
    if (!rule) throw new HubBotOpsError("rule must be a non-empty string");
    if (rule.length > MEMORY_RULE_MAX) throw new HubBotOpsError(`rule must be at most ${MEMORY_RULE_MAX} characters`);
    const scope = asString(input.scope, MEMORY_SCOPE_MAX) || "global";
    const tags = parseStringArray(input.tags);
    const sourceBot = asString(input.source_bot, 120);
    const active = input.active === false ? 0 : 1;
    const kind = parseMemoryKind(input.kind);
    const evidence = asString(input.evidence, 2000);
    const verified = input.verified === true ? 1 : 0;
    const coupledTags = parseStringArray(input.coupled_tags);
    const now = Date.now();
    this.db.run(
      `INSERT INTO hubbot_memories
         (title, rule, scope, tags_json, source_bot, active, created_at, updated_at, kind, evidence, verified, superseded_by, coupled_tags_json)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)`,
      [title, rule, scope, JSON.stringify(tags), sourceBot, active, now, now, kind, evidence, verified, JSON.stringify(coupledTags)],
    );
    const row = this.db.query("SELECT * FROM hubbot_memories ORDER BY id DESC LIMIT 1").get() as Record<string, unknown>;
    return this.rowToMemory(row);
  }

  patchMemory(id: number, patch: Record<string, unknown>): SharedMemoryCard {
    const existing = this.getMemory(id);
    if (!existing) throw new HubBotOpsError(`memory ${id} not found`, 404, "not_found");
    let title = existing.title;
    if ("title" in patch) {
      title = asString(patch.title, MEMORY_TITLE_MAX + 1);
      if (!title) throw new HubBotOpsError("title must be a non-empty string");
      if (title.length > MEMORY_TITLE_MAX) throw new HubBotOpsError(`title must be at most ${MEMORY_TITLE_MAX} characters`);
    }
    let rule = existing.rule;
    if ("rule" in patch) {
      rule = asString(patch.rule, MEMORY_RULE_MAX + 1);
      if (!rule) throw new HubBotOpsError("rule must be a non-empty string");
      if (rule.length > MEMORY_RULE_MAX) throw new HubBotOpsError(`rule must be at most ${MEMORY_RULE_MAX} characters`);
    }
    const scope = "scope" in patch ? (asString(patch.scope, MEMORY_SCOPE_MAX) || "global") : existing.scope;
    const tags = "tags" in patch ? parseStringArray(patch.tags) : existing.tags;
    const active = typeof patch.active === "boolean" ? (patch.active ? 1 : 0) : (existing.active ? 1 : 0);
    const sourceBot = "source_bot" in patch ? asString(patch.source_bot, 120) : existing.source_bot;
    const kind = "kind" in patch ? parseMemoryKind(patch.kind) : (existing.kind ?? "rule");
    const evidence = "evidence" in patch ? asString(patch.evidence, 2000) : (existing.evidence ?? "");
    const verified = "verified" in patch ? (patch.verified === true ? 1 : 0) : (existing.verified ? 1 : 0);
    const coupledTags = "coupled_tags" in patch ? parseStringArray(patch.coupled_tags) : (existing.coupled_tags ?? []);
    const now = Date.now();
    this.db.run(
      `UPDATE hubbot_memories SET title = ?, rule = ?, scope = ?, tags_json = ?, source_bot = ?, active = ?, updated_at = ?,
         kind = ?, evidence = ?, verified = ?, coupled_tags_json = ?
       WHERE id = ?`,
      [
        title, rule, scope, JSON.stringify(tags), sourceBot, active, now,
        kind, evidence, verified, JSON.stringify(coupledTags), id,
      ],
    );
    return this.getMemory(id)!;
  }

  deleteMemory(id: number): void {
    const existing = this.getMemory(id);
    if (!existing) throw new HubBotOpsError(`memory ${id} not found`, 404, "not_found");
    this.db.run("DELETE FROM hubbot_memories WHERE id = ?", [id]);
  }

  activeMemoryCount(): number {
    const row = this.db.query("SELECT COUNT(*) AS n FROM hubbot_memories WHERE active = 1").get() as { n: number } | null;
    return Number(row?.n ?? 0) || 0;
  }

  // -- missions ----------------------------------------------------------

  private rowToMission(row: Record<string, unknown>): HubBotMission {
    const status = String(row.status ?? "draft") as HubBotMissionStatus;
    const valid: HubBotMissionStatus[] = ["draft", "running", "completed", "cancelled"];
    return {
      id: Number(row.id),
      title: String(row.title ?? ""),
      goal: String(row.goal ?? ""),
      status: valid.includes(status) ? status : "draft",
      steps: parseStepsJson(row.steps_json as string | null),
      summary: String(row.summary ?? ""),
      created_at: Number(row.created_at ?? 0),
      updated_at: Number(row.updated_at ?? 0),
    };
  }

  private missionView(mission: HubBotMission): HubBotMissionView {
    const progress: HubBotMissionProgress = { total: mission.steps.length, done: 0, in_progress: 0, pending: 0 };
    for (const step of mission.steps) {
      if (step.status === "done") progress.done += 1;
      else if (step.status === "in_progress") progress.in_progress += 1;
      else if (step.status === "pending") progress.pending += 1;
    }
    return { ...mission, progress };
  }

  listMissions(): HubBotMissionView[] {
    const rows = this.db.query(
      "SELECT * FROM hubbot_missions ORDER BY CASE status WHEN 'running' THEN 0 WHEN 'draft' THEN 1 ELSE 2 END, updated_at DESC, id DESC",
    ).all() as Array<Record<string, unknown>>;
    return rows.map((row) => this.missionView(this.rowToMission(row)));
  }

  getMission(id: number): HubBotMissionView | null {
    const row = this.db.query("SELECT * FROM hubbot_missions WHERE id = ?").get(id) as Record<string, unknown> | null;
    return row ? this.missionView(this.rowToMission(row)) : null;
  }

  runningMissionCount(): number {
    const row = this.db.query("SELECT COUNT(*) AS n FROM hubbot_missions WHERE status = 'running'").get() as { n: number } | null;
    return Number(row?.n ?? 0) || 0;
  }

  private saveMission(mission: HubBotMission): void {
    this.db.run(
      "UPDATE hubbot_missions SET title = ?, goal = ?, status = ?, steps_json = ?, summary = ?, updated_at = ? WHERE id = ?",
      [mission.title, mission.goal, mission.status, JSON.stringify(mission.steps), mission.summary, mission.updated_at, mission.id],
    );
  }

  private buildPlanSteps(
    goal: string,
    available: HubBotPeerView[],
    assigneeHint?: string,
    labels?: Map<string, string>,
  ): HubBotMissionStep[] {
    const labelOf = (id: string): string => labels ? (labels.get(id) || id) : this.labelFor(id);
    const plan = autoPlanMission(goal, available);
    return plan.map((step, idx) => {
      const assigneeId = assigneeHint && plan.length === 1 ? assigneeHint : step.assignee_id;
      const assigneeName = assigneeId
        ? (peerLabelOf(available.find((peer) => peer.id === assigneeId)) || labelOf(assigneeId))
        : "";
      return {
        index: idx + 1,
        title: step.title,
        instruction: `미션 목표: ${goal}\n이번 단계: ${step.title}`,
        assignee_id: assigneeId,
        assignee_name: assigneeName,
        task_id: null,
        room_id: "",
        status: "pending",
        latest_update: "",
      };
    });
  }

  private normalizeProvidedSteps(
    rawSteps: unknown[],
    available: HubBotPeerView[] = this.availableBots(),
    labels?: Map<string, string>,
  ): HubBotMissionStep[] {
    const labelOf = (id: string): string => labels ? (labels.get(id) || id) : this.labelFor(id);
    const steps: HubBotMissionStep[] = [];
    for (let idx = 0; idx < rawSteps.length && steps.length < MAX_MISSION_STEPS; idx += 1) {
      const item = rawSteps[idx];
      if (!item || typeof item !== "object" || Array.isArray(item)) {
        throw new HubBotOpsError("each mission step must be an object");
      }
      const obj = item as Record<string, unknown>;
      const title = asString(obj.title, MISSION_STEP_TITLE_MAX + 1) || clip(asString(obj.instruction, 300), MISSION_STEP_TITLE_MAX);
      if (!title) throw new HubBotOpsError("each mission step needs a title or instruction");
      if (title.length > MISSION_STEP_TITLE_MAX) throw new HubBotOpsError(`step title must be at most ${MISSION_STEP_TITLE_MAX} characters`);
      const instruction = asString(obj.instruction, MISSION_STEP_INSTRUCTION_MAX + 1) || title;
      if (instruction.length > MISSION_STEP_INSTRUCTION_MAX) {
        throw new HubBotOpsError(`step instruction must be at most ${MISSION_STEP_INSTRUCTION_MAX} characters`);
      }
      const hinted = asString(obj.assignee_id, 120);
      // Assignee hints may be an id or a display name; hosts are rejected by createMission.
      const hintedPeer = hinted
        ? available.find((peer) => peer.id === hinted) ?? available.find((peer) => peerLabelOf(peer) === hinted)
        : undefined;
      const bot = hintedPeer
        ?? (hinted ? undefined : available[steps.length % Math.max(1, available.length)]);
      steps.push({
        index: steps.length + 1,
        title,
        instruction,
        assignee_id: bot?.id ?? hinted,
        assignee_name: bot ? peerLabelOf(bot) : (hinted ? labelOf(hinted) : ""),
        task_id: null,
        room_id: "",
        status: "pending",
        latest_update: "",
      });
    }
    if (!steps.length) throw new HubBotOpsError("at least one mission step is required");
    return steps;
  }

  createMission(input: { title?: unknown; goal?: unknown; steps?: unknown; auto_plan?: unknown }): HubBotMissionView {
    const goal = asString(input.goal, MISSION_GOAL_MAX + 1);
    if (!goal) throw new HubBotOpsError("goal must be a non-empty string");
    if (goal.length > MISSION_GOAL_MAX) throw new HubBotOpsError(`goal must be at most ${MISSION_GOAL_MAX} characters`);
    const rawTitle = asString(input.title, MISSION_TITLE_MAX + 1);
    if (rawTitle.length > MISSION_TITLE_MAX) throw new HubBotOpsError(`title must be at most ${MISSION_TITLE_MAX} characters`);
    const title = rawTitle || clip(goal, 60);
    const stepList = Array.isArray(input.steps) ? input.steps : [];
    const autoPlan = input.auto_plan === true || stepList.length === 0;
    // One peer read per mission create (planning, normalization, labels).
    const allPeers = this.allPeers();
    const labels = buildPeerLabelMap(allPeers);
    const available = HubBotOps.availableBotsFrom(allPeers);
    const steps = autoPlan
      ? this.buildPlanSteps(goal, available, undefined, labels)
      : this.normalizeProvidedSteps(stepList, available, labels);
    // A mission step must never land on a server host runtime.
    for (const step of steps) assertAssignableTarget(step.assignee_id, allPeers);
    const now = Date.now();
    this.db.run(
      `INSERT INTO hubbot_missions (title, goal, status, steps_json, summary, created_at, updated_at)
       VALUES (?, ?, 'draft', ?, '', ?, ?)`,
      [title, goal, JSON.stringify(steps), now, now],
    );
    const row = this.db.query("SELECT * FROM hubbot_missions ORDER BY id DESC LIMIT 1").get() as Record<string, unknown>;
    return this.missionView(this.rowToMission(row));
  }

  launchMission(id: number): HubBotMissionView {
    const mission = this.getMission(id);
    if (!mission) throw new HubBotOpsError(`mission ${id} not found`, 404, "not_found");
    if (mission.status === "completed") throw new HubBotOpsError("mission is already completed");
    if (mission.status === "cancelled") throw new HubBotOpsError("mission was cancelled");
    const allPeers = this.allPeers();
    const labels = buildPeerLabelMap(allPeers);
    const available = HubBotOps.availableBotsFrom(allPeers);
    let launched = 0;
    for (const step of mission.steps) {
      if (step.status !== "pending") continue;
      let assigneeId = step.assignee_id;
      if (!assigneeId) {
        const bot = available[launched % Math.max(1, available.length)];
        if (!bot) throw new HubBotOpsError("no online bot is available to launch this mission");
        assigneeId = bot.id;
      }
      const assigneeName = step.assignee_name || labels.get(assigneeId) || assigneeId;
      assertAssignableTarget(assigneeId, allPeers);
      const created = this.host.createMissionTask({
        title: step.title,
        description: step.instruction,
        assignee_id: assigneeId,
      });
      step.assignee_id = assigneeId;
      step.assignee_name = assigneeName;
      step.task_id = created.task_id;
      step.room_id = created.room_id;
      step.status = "in_progress";
      step.latest_update = "업무 생성·발송됨";
      launched += 1;
    }
    if (launched === 0 && mission.status === "draft") {
      throw new HubBotOpsError("mission has no pending step to launch");
    }
    mission.status = "running";
    mission.updated_at = Date.now();
    this.saveMission(mission);
    this.host.broadcastSnapshot();
    return this.missionView(mission);
  }

  cancelMission(id: number): HubBotMissionView {
    const mission = this.getMission(id);
    if (!mission) throw new HubBotOpsError(`mission ${id} not found`, 404, "not_found");
    if (mission.status === "completed") throw new HubBotOpsError("mission is already completed");
    mission.status = "cancelled";
    mission.updated_at = Date.now();
    for (const step of mission.steps) {
      if (step.status === "pending" || step.status === "in_progress") {
        step.status = "cancelled";
        if (!step.latest_update) step.latest_update = "미션 취소";
      }
    }
    this.saveMission(mission);
    this.host.broadcastSnapshot();
    return this.missionView(mission);
  }

  private buildCompletionSummary(mission: HubBotMission): string {
    const done = mission.steps.filter((step) => step.status === "done").length;
    return `미션 완료 · ${done}/${mission.steps.length} 단계 · ${mission.title}`;
  }

  private buildCompletionReport(mission: HubBotMission): string {
    const lines = [
      `🎯 미션 완료 — **${mission.title}**`,
      `목표: ${clip(mission.goal, 200)}`,
      "",
    ];
    for (const step of mission.steps) {
      const who = step.assignee_name || step.assignee_id || "미지정";
      const update = clip(step.latest_update || "완료", 120);
      lines.push(`${step.index}. ${step.title} — ${who} · ${update}`);
    }
    const done = mission.steps.filter((step) => step.status === "done").length;
    lines.push("", `요약: ${done}/${mission.steps.length} 단계 완료`);
    lines.push("", "[선택지]", "미션 현황", "봇 현황 보여줘", "승인·미응답 확인", "유휴 봇에 업무 배분");
    return lines.join("\n");
  }

  /**
   * Called whenever a task changes. Updates every running mission step bound
   * to the task and consolidates the mission once all steps are done.
   */
  syncForTask(taskId: number, taskStatus: string, latestUpdate: string): HubBotMission[] {
    const now = Date.now();
    const running = (this.db.query("SELECT * FROM hubbot_missions WHERE status = 'running'").all() as Array<Record<string, unknown>>)
      .map((row) => this.rowToMission(row));
    const completed: HubBotMission[] = [];
    for (const mission of running) {
      let touched = false;
      for (const step of mission.steps) {
        if (step.task_id === null || step.task_id !== taskId) continue;
        const mapped = mapTaskStatusToStepStatus(taskStatus);
        if (mapped) step.status = mapped;
        const update = (latestUpdate ?? "").trim();
        if (update) step.latest_update = clip(update, 500);
        else if (step.status === "done" && !step.latest_update) step.latest_update = "완료";
        touched = true;
      }
      if (!touched) continue;
      if (mission.steps.length > 0 && mission.steps.every((step) => step.status === "done")) {
        mission.status = "completed";
        mission.summary = this.buildCompletionSummary(mission);
        completed.push(mission);
      }
      mission.updated_at = now;
      this.saveMission(mission);
    }
    if (completed.length) {
      for (const mission of completed) {
        try {
          this.host.postToHubChat(this.buildCompletionReport(mission));
        } catch {
          /* Reporting must never fail the task update. */
        }
      }
      this.host.broadcastSnapshot();
    }
    return completed;
  }
}

export const HUBBOT_OPS_ROOM_ID = HUBBOT_ROOM_ID;
export const HUBBOT_OPS_BOT_ID = HUBBOT_ID;
export const HUBBOT_OPS_BOT_NAME = HUBBOT_NAME;
