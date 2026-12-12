/**
 * HubBot scheduled autonomous routines: store + IANA timezone scheduler.
 *
 * A routine is a recurring, pre-approved operating instruction ("매일 09:00에
 * 해커톤 진행 상황 점검"). This module owns ONLY persistence, validation and the
 * deterministic schedule math — the LLM turn itself lives in `hubbot_engine.ts`
 * and the REST surface lives in `broker.remote-hub.ts`.
 *
 * Zero external dependencies: Bun's built-in `bun:sqlite` plus
 * `Intl.DateTimeFormat` (no date library, so DST/timezone math stays
 * deterministic and deploy-safe).
 *
 * Licensed under AGPL-3.0 (see LICENSE).
 */

import type { Database } from "bun:sqlite";

// ---------------------------------------------------------------------------
// Shared shapes (public JSON contract — Web & Mobile read this verbatim)
// ---------------------------------------------------------------------------

export type HubBotRoutineScheduleKind = "interval" | "daily" | "weekly";
export type HubBotRoutineNotifyPolicy = "changes_only" | "always" | "on_blocker";
export type HubBotRoutineLastStatus = "idle" | "running" | "ok" | "silent" | "error";
export type HubBotRoutineRunStatus = "ok" | "silent" | "error";
export type HubBotRoutineTrigger = "schedule" | "manual";

export const HUBBOT_ROUTINE_SCHEDULE_KINDS: readonly HubBotRoutineScheduleKind[] = Object.freeze([
  "interval",
  "daily",
  "weekly",
]);
export const HUBBOT_ROUTINE_NOTIFY_POLICIES: readonly HubBotRoutineNotifyPolicy[] = Object.freeze([
  "changes_only",
  "always",
  "on_blocker",
]);
export const HUBBOT_ROUTINE_TITLE_MAX = 120;
export const HUBBOT_ROUTINE_PROMPT_MAX = 4000;
export const HUBBOT_ROUTINE_SUMMARY_MAX = 500;
export const HUBBOT_ROUTINE_INTERVAL_MIN_MINUTES = 5;
export const HUBBOT_ROUTINE_INTERVAL_MAX_MINUTES = 10_080;
export const HUBBOT_ROUTINE_INTERVAL_DEFAULT_MINUTES = 120;
export const HUBBOT_ROUTINE_DEFAULT_TIME_OF_DAY = "09:00";
export const HUBBOT_ROUTINE_DEFAULT_TIMEZONE = "Asia/Seoul";
export const HUBBOT_ROUTINE_DEFAULT_WEEKDAYS: readonly number[] = Object.freeze([1, 2, 3, 4, 5]);
export const HUBBOT_ROUTINE_KEEP_RUNS = 20;
export const HUBBOT_ROUTINE_MAX_RUNS_LIMIT = 100;

export interface HubBotRoutineRunPublic {
  id: number;
  routine_id: number;
  trigger: HubBotRoutineTrigger;
  status: HubBotRoutineRunStatus;
  notified: boolean;
  actions: string[];
  summary: string;
  started_at: number;
  finished_at: number;
}

export interface HubBotRoutinePublic {
  id: number;
  title: string;
  prompt: string;
  schedule_kind: HubBotRoutineScheduleKind;
  interval_minutes: number;
  time_of_day: string;
  days_of_week: number[];
  timezone: string;
  notify_policy: HubBotRoutineNotifyPolicy;
  allow_bot_outreach: boolean;
  quiet_hours_start: string;
  quiet_hours_end: string;
  enabled: boolean;
  next_run_at: number;
  last_run_at: number;
  last_status: HubBotRoutineLastStatus;
  last_summary: string;
  run_count: number;
  consecutive_failures: number;
  created_at: number;
  updated_at: number;
  recent_runs: HubBotRoutineRunPublic[];
}

export interface CreateHubBotRoutineInput {
  title?: unknown;
  prompt?: unknown;
  schedule_kind?: unknown;
  interval_minutes?: unknown;
  time_of_day?: unknown;
  days_of_week?: unknown;
  timezone?: unknown;
  notify_policy?: unknown;
  allow_bot_outreach?: unknown;
  quiet_hours_start?: unknown;
  quiet_hours_end?: unknown;
  enabled?: unknown;
}

export interface UpdateHubBotRoutineInput {
  title?: unknown;
  prompt?: unknown;
  schedule_kind?: unknown;
  interval_minutes?: unknown;
  time_of_day?: unknown;
  days_of_week?: unknown;
  timezone?: unknown;
  notify_policy?: unknown;
  allow_bot_outreach?: unknown;
  quiet_hours_start?: unknown;
  quiet_hours_end?: unknown;
  enabled?: unknown;
  /** Explicit override (ops/testing only); normally derived from the schedule. */
  next_run_at?: unknown;
}

export interface RecordRoutineRunInput {
  trigger?: HubBotRoutineTrigger;
  status: HubBotRoutineRunStatus;
  notified?: boolean;
  actions?: string[];
  summary?: string;
  started_at?: number;
  finished_at?: number;
}

/** The schedule subset `computeNextRunAt` needs (a routine row qualifies). */
export interface HubBotRoutineScheduleSpec {
  schedule_kind: HubBotRoutineScheduleKind;
  interval_minutes: number;
  time_of_day: string;
  days_of_week: number[];
  timezone: string;
  quiet_hours_start: string;
  quiet_hours_end: string;
}

export class HubBotRoutinesError extends Error {
  constructor(
    message: string,
    readonly status: number = 400,
    readonly code: string = "invalid_request",
  ) {
    super(message);
    this.name = "HubBotRoutinesError";
  }
}

interface HubBotRoutineRow {
  id: number;
  title: string;
  prompt: string;
  schedule_kind: string;
  interval_minutes: number;
  time_of_day: string;
  days_of_week_json: string;
  timezone: string;
  notify_policy: string;
  allow_bot_outreach: number;
  quiet_hours_start: string;
  quiet_hours_end: string;
  enabled: number;
  next_run_at: number;
  last_run_at: number;
  last_status: string;
  last_summary: string;
  run_count: number;
  consecutive_failures: number;
  created_at: number;
  updated_at: number;
}

interface HubBotRoutineRunRow {
  id: number;
  routine_id: number;
  trigger: string;
  status: string;
  notified: number;
  actions_json: string;
  summary: string;
  started_at: number;
  finished_at: number;
}

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

export function ensureHubBotRoutinesSchema(db: Database): void {
  db.run(`
    CREATE TABLE IF NOT EXISTS hubbot_routines (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      prompt TEXT NOT NULL,
      schedule_kind TEXT NOT NULL DEFAULT 'interval',
      interval_minutes INTEGER NOT NULL DEFAULT 120,
      time_of_day TEXT NOT NULL DEFAULT '09:00',
      days_of_week_json TEXT NOT NULL DEFAULT '[]',
      timezone TEXT NOT NULL DEFAULT 'Asia/Seoul',
      notify_policy TEXT NOT NULL DEFAULT 'changes_only',
      allow_bot_outreach INTEGER NOT NULL DEFAULT 1,
      quiet_hours_start TEXT NOT NULL DEFAULT '',
      quiet_hours_end TEXT NOT NULL DEFAULT '',
      enabled INTEGER NOT NULL DEFAULT 1,
      next_run_at INTEGER NOT NULL DEFAULT 0,
      last_run_at INTEGER NOT NULL DEFAULT 0,
      last_status TEXT NOT NULL DEFAULT 'idle',
      last_summary TEXT NOT NULL DEFAULT '',
      run_count INTEGER NOT NULL DEFAULT 0,
      consecutive_failures INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
  `);
  db.run(`
    CREATE TABLE IF NOT EXISTS hubbot_routine_runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      routine_id INTEGER NOT NULL,
      trigger TEXT NOT NULL DEFAULT 'schedule',
      status TEXT NOT NULL,
      notified INTEGER NOT NULL DEFAULT 0,
      actions_json TEXT NOT NULL DEFAULT '[]',
      summary TEXT NOT NULL DEFAULT '',
      started_at INTEGER NOT NULL,
      finished_at INTEGER NOT NULL
    )
  `);
  db.run("CREATE INDEX IF NOT EXISTS idx_hubbot_routines_due ON hubbot_routines(enabled, next_run_at)");
  db.run(
    "CREATE INDEX IF NOT EXISTS idx_hubbot_routine_runs_routine ON hubbot_routine_runs(routine_id, finished_at DESC)",
  );
}

// ---------------------------------------------------------------------------
// Small validation helpers
// ---------------------------------------------------------------------------

function clipText(text: string, max: number): string {
  const value = typeof text === "string" ? text : "";
  return value.length > max ? value.slice(0, max) : value;
}

/** `HH:MM` (00:00..23:59) → `{ hour, minute }`, or `null` when invalid. */
export function parseTimeOfDay(value: unknown): { hour: number; minute: number } | null {
  if (typeof value !== "string") return null;
  const match = /^([01]?\d|2[0-3]):([0-5]\d)$/.exec(value.trim());
  if (!match) return null;
  return { hour: Number(match[1]), minute: Number(match[2]) };
}

/** Canonical `HH:MM` (zero padded) or `null` when the value is not a time. */
export function normalizeTimeOfDay(value: unknown): string | null {
  const parsed = parseTimeOfDay(value);
  if (!parsed) return null;
  return `${String(parsed.hour).padStart(2, "0")}:${String(parsed.minute).padStart(2, "0")}`;
}

export function isValidTimeZone(value: unknown): boolean {
  if (typeof value !== "string" || !value.trim()) return false;
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: value.trim() }).format(new Date(0));
    return true;
  } catch {
    return false;
  }
}

/** Valid IANA zone, else the safe `Asia/Seoul` fallback (never throws). */
export function normalizeTimeZone(value: unknown): string {
  return isValidTimeZone(value) ? String(value).trim() : HUBBOT_ROUTINE_DEFAULT_TIMEZONE;
}

export function normalizeScheduleKind(value: unknown): HubBotRoutineScheduleKind {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  return (HUBBOT_ROUTINE_SCHEDULE_KINDS as readonly string[]).includes(raw)
    ? raw as HubBotRoutineScheduleKind
    : "interval";
}

export function normalizeNotifyPolicy(value: unknown): HubBotRoutineNotifyPolicy {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  return (HUBBOT_ROUTINE_NOTIFY_POLICIES as readonly string[]).includes(raw)
    ? raw as HubBotRoutineNotifyPolicy
    : "changes_only";
}

export function clampRoutineIntervalMinutes(value: unknown): number {
  if (value === undefined || value === null || value === "") return HUBBOT_ROUTINE_INTERVAL_DEFAULT_MINUTES;
  const num = typeof value === "number" ? value : Number(value);
  if (!Number.isFinite(num)) return HUBBOT_ROUTINE_INTERVAL_DEFAULT_MINUTES;
  return Math.min(
    HUBBOT_ROUTINE_INTERVAL_MAX_MINUTES,
    Math.max(HUBBOT_ROUTINE_INTERVAL_MIN_MINUTES, Math.round(num)),
  );
}

const WEEKDAY_ALIASES: Record<string, number> = {
  sun: 0, sunday: 0, 일: 0, 일요일: 0,
  mon: 1, monday: 1, 월: 1, 월요일: 1,
  tue: 2, tues: 2, tuesday: 2, 화: 2, 화요일: 2,
  wed: 3, wednesday: 3, 수: 3, 수요일: 3,
  thu: 4, thur: 4, thurs: 4, thursday: 4, 목: 4, 목요일: 4,
  fri: 5, friday: 5, 금: 5, 금요일: 5,
  sat: 6, saturday: 6, 토: 6, 토요일: 6,
};

/**
 * Lenient weekday parsing: numbers (`0..6`, Sunday = 0), English names
 * (`mon`), Korean names (`월`) and numeric strings (`"1"`) all work. Returns a
 * sorted, unique array. `null` means "not provided".
 */
export function parseDaysOfWeekInput(value: unknown): number[] | null {
  if (value === undefined || value === null) return null;
  const tokens: unknown[] = Array.isArray(value)
    ? value
    : typeof value === "string"
      ? value.split(/[\s,;/|]+/).filter(Boolean)
      : typeof value === "number"
        ? [value]
        : [];
  if (!tokens.length) return null;
  const out = new Set<number>();
  for (const token of tokens) {
    if (typeof token === "number" && Number.isInteger(token) && token >= 0 && token <= 6) {
      out.add(token);
      continue;
    }
    const raw = typeof token === "string" ? token.trim().toLowerCase() : String(token ?? "").trim();
    if (!raw) continue;
    if (/^[0-6]$/.test(raw)) {
      out.add(Number(raw));
      continue;
    }
    const alias = WEEKDAY_ALIASES[raw] ?? WEEKDAY_ALIASES[raw.replace(/요일$/, "")];
    if (alias !== undefined) {
      out.add(alias);
      continue;
    }
    throw new HubBotRoutinesError(
      `days_of_week 항목을 해석할 수 없습니다: ${clipText(raw, 40)}`,
      400,
      "invalid_days_of_week",
    );
  }
  return out.size ? [...out].sort((a, b) => a - b) : null;
}

/** Stored/API form: numbers only, sorted + unique, default Mon–Fri. */
export function normalizeDaysOfWeek(value: unknown, fallback: number[] = [...HUBBOT_ROUTINE_DEFAULT_WEEKDAYS]): number[] {
  try {
    return parseDaysOfWeekInput(value) ?? [...fallback];
  } catch {
    return [...fallback];
  }
}

// ---------------------------------------------------------------------------
// IANA timezone schedule math (pure + deterministic)
// ---------------------------------------------------------------------------

const WEEKDAY_INDEX: Record<string, number> = { Sun: 0, Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6 };
const formatterCache = new Map<string, Intl.DateTimeFormat>();

function formatterFor(timeZone: string): Intl.DateTimeFormat {
  const cached = formatterCache.get(timeZone);
  if (cached) return cached;
  const created = new Intl.DateTimeFormat("en-US", {
    timeZone,
    hourCycle: "h23",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    weekday: "short",
  });
  formatterCache.set(timeZone, created);
  return created;
}

interface ZonedParts {
  year: number;
  month: number;
  day: number;
  hour: number;
  minute: number;
  second: number;
  weekday: number;
}

function zonedParts(ms: number, timeZone: string): ZonedParts {
  const parts = formatterFor(timeZone).formatToParts(new Date(ms));
  const map: Record<string, string> = {};
  for (const part of parts) map[part.type] = part.value;
  return {
    year: Number(map.year),
    month: Number(map.month),
    day: Number(map.day),
    hour: Number(map.hour) % 24,
    minute: Number(map.minute),
    second: Number(map.second),
    weekday: WEEKDAY_INDEX[map.weekday ?? ""] ?? 0,
  };
}

/** Offset (ms) of the zone's wall clock versus UTC at instant `ms`. */
function zoneOffsetMs(ms: number, timeZone: string): number {
  const parts = zonedParts(ms, timeZone);
  const wallAsUtc = Date.UTC(parts.year, parts.month - 1, parts.day, parts.hour, parts.minute, parts.second);
  return wallAsUtc - Math.floor(ms / 1000) * 1000;
}

/** Local calendar wall clock (`y-m-d hh:mm`) → the UTC instant it denotes. */
function wallClockToUtcMs(
  year: number,
  month: number,
  day: number,
  hour: number,
  minute: number,
  timeZone: string,
): number {
  const guess = Date.UTC(year, month - 1, day, hour, minute, 0);
  // Two passes converge even across a DST transition.
  let candidate = guess - zoneOffsetMs(guess, timeZone);
  candidate = guess - zoneOffsetMs(candidate, timeZone);
  return candidate;
}

function localDatePlusDays(parts: ZonedParts, days: number): { year: number; month: number; day: number } {
  const shifted = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + days, 12, 0, 0));
  return {
    year: shifted.getUTCFullYear(),
    month: shifted.getUTCMonth() + 1,
    day: shifted.getUTCDate(),
  };
}

function minutesOfDay(parts: ZonedParts): number {
  return parts.hour * 60 + parts.minute;
}

/**
 * Next execution instant strictly after `fromMs`.
 *  - `interval`: `fromMs + interval_minutes * 60_000`
 *  - `daily`: next upcoming `time_of_day` in `timezone`
 *  - `weekly`: next upcoming weekday in `days_of_week` at `time_of_day`
 */
export function computeNextRunAt(spec: HubBotRoutineScheduleSpec, fromMs: number): number {
  const from = Number.isFinite(fromMs) ? fromMs : Date.now();
  const kind = normalizeScheduleKind(spec?.schedule_kind);
  const timeZone = normalizeTimeZone(spec?.timezone);
  if (kind === "interval") {
    return from + clampRoutineIntervalMinutes(spec?.interval_minutes) * 60_000;
  }
  const time = parseTimeOfDay(spec?.time_of_day) ?? parseTimeOfDay(HUBBOT_ROUTINE_DEFAULT_TIME_OF_DAY)!;
  const days = kind === "weekly"
    ? normalizeDaysOfWeek(spec?.days_of_week)
    : [];
  const base = zonedParts(from, timeZone);
  for (let offset = 0; offset <= 14; offset += 1) {
    const date = localDatePlusDays(base, offset);
    const weekday = new Date(Date.UTC(date.year, date.month - 1, date.day)).getUTCDay();
    if (kind === "weekly" && !days.includes(weekday)) continue;
    const candidate = wallClockToUtcMs(date.year, date.month, date.day, time.hour, time.minute, timeZone);
    if (candidate > from) return candidate;
  }
  // Unreachable for valid kinds; keep the scheduler forward-moving regardless.
  return from + 24 * 60 * 60_000;
}

/**
 * True when `nowMs` falls inside the local quiet window. Both bounds must be
 * valid `HH:MM` and different. Wrap-around windows (`23:00` → `07:00`) and
 * midnight anchors (`00:00` → `07:00`) are both supported.
 */
export function isInQuietHours(
  nowMs: number,
  startHHMM: string,
  endHHMM: string,
  timeZone: string,
): boolean {
  const start = parseTimeOfDay(startHHMM);
  const end = parseTimeOfDay(endHHMM);
  if (!start || !end) return false;
  const startMinutes = start.hour * 60 + start.minute;
  const endMinutes = end.hour * 60 + end.minute;
  if (startMinutes === endMinutes) return false;
  const now = minutesOfDay(zonedParts(Number.isFinite(nowMs) ? nowMs : Date.now(), normalizeTimeZone(timeZone)));
  if (startMinutes < endMinutes) return now >= startMinutes && now < endMinutes;
  // Overnight window: [... start → 24:00) ∪ [00:00 → end ...)
  return now >= startMinutes || now < endMinutes;
}

/** Next instant the quiet window closes (strictly after `nowMs`). */
export function nextQuietHoursEnd(nowMs: number, endHHMM: string, timeZone: string): number {
  const from = Number.isFinite(nowMs) ? nowMs : Date.now();
  const end = parseTimeOfDay(endHHMM);
  if (!end) return from;
  const tz = normalizeTimeZone(timeZone);
  const base = zonedParts(from, tz);
  for (let offset = 0; offset <= 3; offset += 1) {
    const date = localDatePlusDays(base, offset);
    const candidate = wallClockToUtcMs(date.year, date.month, date.day, end.hour, end.minute, tz);
    if (candidate > from) return candidate;
  }
  return from;
}

/** Korean schedule label: `2시간마다`, `매일 09:00 (Asia/Seoul)`, `매주 월·수 09:00`. */
export function describeRoutineSchedule(spec: HubBotRoutineScheduleSpec): string {
  const kind = normalizeScheduleKind(spec?.schedule_kind);
  const timeZone = normalizeTimeZone(spec?.timezone);
  if (kind === "interval") {
    const minutes = clampRoutineIntervalMinutes(spec?.interval_minutes);
    if (minutes % 1440 === 0) return `${minutes / 1440}일마다`;
    if (minutes % 60 === 0) return `${minutes / 60}시간마다`;
    return `${minutes}분마다`;
  }
  const time = normalizeTimeOfDay(spec?.time_of_day) ?? HUBBOT_ROUTINE_DEFAULT_TIME_OF_DAY;
  if (kind === "daily") return `매일 ${time} (${timeZone})`;
  const days = normalizeDaysOfWeek(spec?.days_of_week);
  const labels = ["일", "월", "화", "수", "목", "금", "토"];
  return `매주 ${days.map((day) => labels[day] ?? "?").join("·")} ${time} (${timeZone})`;
}

/** Human-readable `next_run_at` in the routine's own timezone. */
export function formatRoutineNextRun(nextRunAt: number, timeZone: string): string {
  const ms = Number(nextRunAt);
  if (!Number.isFinite(ms) || ms <= 0) return "대기 없음 (중지됨)";
  try {
    return new Intl.DateTimeFormat("ko-KR", {
      timeZone: normalizeTimeZone(timeZone),
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      hourCycle: "h23",
    }).format(new Date(ms));
  } catch {
    return new Date(ms).toISOString();
  }
}

// ---------------------------------------------------------------------------
// Store
// ---------------------------------------------------------------------------

function asBoolean(value: unknown, fallback: boolean): boolean {
  if (typeof value === "boolean") return value;
  if (typeof value === "number") return value !== 0;
  if (typeof value === "string") {
    const raw = value.trim().toLowerCase();
    if (["1", "true", "yes", "on", "y"].includes(raw)) return true;
    if (["0", "false", "no", "off", "n"].includes(raw)) return false;
  }
  return fallback;
}

function requireText(value: unknown, field: string, max: number): string {
  const text = typeof value === "string" ? value.trim() : "";
  if (!text) throw new HubBotRoutinesError(`${field} 값이 필요합니다.`, 400, "invalid_input");
  if (text.length > max) {
    throw new HubBotRoutinesError(`${field} 값은 ${max}자 이내여야 합니다.`, 400, "invalid_input");
  }
  return text;
}

function requireQuietHours(value: unknown): string {
  if (value === undefined || value === null) return "";
  if (typeof value !== "string") {
    throw new HubBotRoutinesError("quiet_hours 값은 HH:MM 형식이어야 합니다.", 400, "invalid_quiet_hours");
  }
  const raw = value.trim();
  if (!raw) return "";
  const normalized = normalizeTimeOfDay(raw);
  if (!normalized) {
    throw new HubBotRoutinesError(`quiet_hours 값이 올바르지 않습니다: ${clipText(raw, 20)}`, 400, "invalid_quiet_hours");
  }
  return normalized;
}

function requireScheduleKind(value: unknown): HubBotRoutineScheduleKind {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  if (!raw) return "interval";
  if (!(HUBBOT_ROUTINE_SCHEDULE_KINDS as readonly string[]).includes(raw)) {
    throw new HubBotRoutinesError(
      `schedule_kind는 interval, daily, weekly 중 하나여야 합니다.`,
      400,
      "invalid_schedule_kind",
    );
  }
  return raw as HubBotRoutineScheduleKind;
}

function requireNotifyPolicy(value: unknown): HubBotRoutineNotifyPolicy {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  if (!raw) return "changes_only";
  if (!(HUBBOT_ROUTINE_NOTIFY_POLICIES as readonly string[]).includes(raw)) {
    throw new HubBotRoutinesError(
      "notify_policy는 changes_only, always, on_blocker 중 하나여야 합니다.",
      400,
      "invalid_notify_policy",
    );
  }
  return raw as HubBotRoutineNotifyPolicy;
}

function requireTimeOfDay(value: unknown): string {
  if (value === undefined || value === null || value === "") return HUBBOT_ROUTINE_DEFAULT_TIME_OF_DAY;
  const normalized = normalizeTimeOfDay(value);
  if (!normalized) {
    throw new HubBotRoutinesError("time_of_day 값은 HH:MM (00:00~23:59) 형식이어야 합니다.", 400, "invalid_time_of_day");
  }
  return normalized;
}

function parseStoredDays(raw: string): number[] {
  try {
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed
      .map((value) => Number(value))
      .filter((value) => Number.isInteger(value) && value >= 0 && value <= 6)
      .sort((a, b) => a - b);
  } catch {
    return [];
  }
}

function parseStoredActions(raw: string): string[] {
  try {
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed.filter((entry): entry is string => typeof entry === "string");
  } catch {
    return [];
  }
}

function rowToRunPublic(row: HubBotRoutineRunRow): HubBotRoutineRunPublic {
  return {
    id: row.id,
    routine_id: row.routine_id,
    trigger: row.trigger === "manual" ? "manual" : "schedule",
    status: (["ok", "silent", "error"] as readonly string[]).includes(row.status)
      ? row.status as HubBotRoutineRunStatus
      : "error",
    notified: Boolean(row.notified),
    actions: parseStoredActions(row.actions_json),
    summary: row.summary ?? "",
    started_at: Number(row.started_at) || 0,
    finished_at: Number(row.finished_at) || 0,
  };
}

export interface ListRoutinesOptions {
  includeRuns?: boolean;
  runsLimit?: number;
  enabledOnly?: boolean;
}

export class HubBotRoutinesStore {
  constructor(private readonly db: Database) {
    ensureHubBotRoutinesSchema(db);
  }

  // -- reads -------------------------------------------------------------

  private runRows(routineId: number, limit: number): HubBotRoutineRunPublic[] {
    const safeLimit = Math.min(
      HUBBOT_ROUTINE_MAX_RUNS_LIMIT,
      Math.max(1, Math.round(Number.isFinite(limit) ? limit : HUBBOT_ROUTINE_KEEP_RUNS)),
    );
    const rows = this.db.query(
      `SELECT id, routine_id, trigger, status, notified, actions_json, summary, started_at, finished_at
       FROM hubbot_routine_runs WHERE routine_id = ?
       ORDER BY finished_at DESC, id DESC LIMIT ?`,
    ).all(routineId, safeLimit) as HubBotRoutineRunRow[];
    return rows.map(rowToRunPublic);
  }

  private rowToPublic(row: HubBotRoutineRow, runs: HubBotRoutineRunPublic[]): HubBotRoutinePublic {
    const days = parseStoredDays(row.days_of_week_json);
    return {
      id: row.id,
      title: row.title,
      prompt: row.prompt,
      schedule_kind: normalizeScheduleKind(row.schedule_kind),
      interval_minutes: clampRoutineIntervalMinutes(row.interval_minutes),
      time_of_day: normalizeTimeOfDay(row.time_of_day) ?? HUBBOT_ROUTINE_DEFAULT_TIME_OF_DAY,
      days_of_week: days,
      timezone: normalizeTimeZone(row.timezone),
      notify_policy: normalizeNotifyPolicy(row.notify_policy),
      allow_bot_outreach: Boolean(row.allow_bot_outreach),
      quiet_hours_start: normalizeTimeOfDay(row.quiet_hours_start) ?? "",
      quiet_hours_end: normalizeTimeOfDay(row.quiet_hours_end) ?? "",
      enabled: Boolean(row.enabled),
      next_run_at: Number(row.next_run_at) || 0,
      last_run_at: Number(row.last_run_at) || 0,
      last_status: (["idle", "running", "ok", "silent", "error"] as readonly string[]).includes(row.last_status)
        ? row.last_status as HubBotRoutineLastStatus
        : "idle",
      last_summary: row.last_summary ?? "",
      run_count: Number(row.run_count) || 0,
      consecutive_failures: Number(row.consecutive_failures) || 0,
      created_at: Number(row.created_at) || 0,
      updated_at: Number(row.updated_at) || 0,
      recent_runs: runs,
    };
  }

  private getRow(id: number): HubBotRoutineRow | null {
    const row = this.db.query(
      `SELECT * FROM hubbot_routines WHERE id = ?`,
    ).get(id) as HubBotRoutineRow | null;
    return row ?? null;
  }

  listRoutines(options: ListRoutinesOptions = {}): HubBotRoutinePublic[] {
    const includeRuns = options.includeRuns === true;
    const runsLimit = options.runsLimit ?? HUBBOT_ROUTINE_KEEP_RUNS;
    const where = options.enabledOnly === true ? "WHERE enabled = 1" : "";
    const rows = this.db.query(
      `SELECT * FROM hubbot_routines ${where} ORDER BY enabled DESC, next_run_at ASC, id ASC`,
    ).all() as HubBotRoutineRow[];
    return rows.map((row) => this.rowToPublic(row, includeRuns ? this.runRows(row.id, runsLimit) : []));
  }

  getRoutine(id: number, includeRuns = false): HubBotRoutinePublic | null {
    const row = this.getRow(Number(id));
    if (!row) return null;
    return this.rowToPublic(row, includeRuns ? this.runRows(row.id, HUBBOT_ROUTINE_KEEP_RUNS) : []);
  }

  // -- writes ------------------------------------------------------------

  createRoutine(input: CreateHubBotRoutineInput, now: number = Date.now()): HubBotRoutinePublic {
    const stamp = Number.isFinite(now) ? now : Date.now();
    const title = requireText(input.title, "title", HUBBOT_ROUTINE_TITLE_MAX);
    const prompt = requireText(input.prompt, "prompt", HUBBOT_ROUTINE_PROMPT_MAX);
    const scheduleKind = requireScheduleKind(input.schedule_kind);
    const intervalMinutes = clampRoutineIntervalMinutes(input.interval_minutes);
    const timeOfDay = requireTimeOfDay(input.time_of_day);
    const parsedDays = parseDaysOfWeekInput(input.days_of_week);
    const days = scheduleKind === "weekly"
      ? (parsedDays ?? [...HUBBOT_ROUTINE_DEFAULT_WEEKDAYS])
      : (parsedDays ?? []);
    const timezone = normalizeTimeZone(input.timezone);
    const notifyPolicy = requireNotifyPolicy(input.notify_policy);
    const allowOutreach = asBoolean(input.allow_bot_outreach, true);
    const quietStart = requireQuietHours(input.quiet_hours_start);
    const quietEnd = requireQuietHours(input.quiet_hours_end);
    const enabled = asBoolean(input.enabled, true);
    const schedule: HubBotRoutineScheduleSpec = {
      schedule_kind: scheduleKind,
      interval_minutes: intervalMinutes,
      time_of_day: timeOfDay,
      days_of_week: days,
      timezone,
      quiet_hours_start: quietStart,
      quiet_hours_end: quietEnd,
    };
    const nextRunAt = enabled ? computeNextRunAt(schedule, stamp) : 0;
    const result = this.db.run(
      `INSERT INTO hubbot_routines (
        title, prompt, schedule_kind, interval_minutes, time_of_day, days_of_week_json, timezone,
        notify_policy, allow_bot_outreach, quiet_hours_start, quiet_hours_end, enabled,
        next_run_at, last_run_at, last_status, last_summary, run_count, consecutive_failures,
        created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'idle', '', 0, 0, ?, ?)`,
      [
        title,
        prompt,
        scheduleKind,
        intervalMinutes,
        timeOfDay,
        JSON.stringify(days),
        timezone,
        notifyPolicy,
        allowOutreach ? 1 : 0,
        quietStart,
        quietEnd,
        enabled ? 1 : 0,
        nextRunAt,
        stamp,
        stamp,
      ],
    );
    const id = Number(result.lastInsertRowid);
    return this.getRoutine(id, true)!;
  }

  updateRoutine(id: number, patch: UpdateHubBotRoutineInput, now: number = Date.now()): HubBotRoutinePublic {
    const row = this.getRow(Number(id));
    if (!row) throw new HubBotRoutinesError(`루틴 #${id}을(를) 찾을 수 없습니다.`, 404, "not_found");
    const stamp = Number.isFinite(now) ? now : Date.now();

    const title = patch.title === undefined ? row.title : requireText(patch.title, "title", HUBBOT_ROUTINE_TITLE_MAX);
    const prompt = patch.prompt === undefined
      ? row.prompt
      : requireText(patch.prompt, "prompt", HUBBOT_ROUTINE_PROMPT_MAX);
    const scheduleKind = patch.schedule_kind === undefined
      ? normalizeScheduleKind(row.schedule_kind)
      : requireScheduleKind(patch.schedule_kind);
    const intervalMinutes = patch.interval_minutes === undefined
      ? clampRoutineIntervalMinutes(row.interval_minutes)
      : clampRoutineIntervalMinutes(patch.interval_minutes);
    const timeOfDay = patch.time_of_day === undefined
      ? (normalizeTimeOfDay(row.time_of_day) ?? HUBBOT_ROUTINE_DEFAULT_TIME_OF_DAY)
      : requireTimeOfDay(patch.time_of_day);
    const parsedDays = patch.days_of_week === undefined ? undefined : parseDaysOfWeekInput(patch.days_of_week);
    const storedDays = parseStoredDays(row.days_of_week_json);
    const baseDays = parsedDays ?? (storedDays.length ? storedDays : (scheduleKind === "weekly" ? [...HUBBOT_ROUTINE_DEFAULT_WEEKDAYS] : []));
    const days = scheduleKind === "weekly"
      ? (baseDays.length ? baseDays : [...HUBBOT_ROUTINE_DEFAULT_WEEKDAYS])
      : baseDays;
    const timezone = patch.timezone === undefined ? normalizeTimeZone(row.timezone) : normalizeTimeZone(patch.timezone);
    const notifyPolicy = patch.notify_policy === undefined
      ? normalizeNotifyPolicy(row.notify_policy)
      : requireNotifyPolicy(patch.notify_policy);
    const allowOutreach = patch.allow_bot_outreach === undefined
      ? Boolean(row.allow_bot_outreach)
      : asBoolean(patch.allow_bot_outreach, Boolean(row.allow_bot_outreach));
    const quietStart = patch.quiet_hours_start === undefined
      ? (normalizeTimeOfDay(row.quiet_hours_start) ?? "")
      : requireQuietHours(patch.quiet_hours_start);
    const quietEnd = patch.quiet_hours_end === undefined
      ? (normalizeTimeOfDay(row.quiet_hours_end) ?? "")
      : requireQuietHours(patch.quiet_hours_end);
    const enabled = patch.enabled === undefined ? Boolean(row.enabled) : asBoolean(patch.enabled, Boolean(row.enabled));

    const schedule: HubBotRoutineScheduleSpec = {
      schedule_kind: scheduleKind,
      interval_minutes: intervalMinutes,
      time_of_day: timeOfDay,
      days_of_week: days,
      timezone,
      quiet_hours_start: quietStart,
      quiet_hours_end: quietEnd,
    };
    let nextRunAt: number;
    const explicitNext = Number(patch.next_run_at);
    if (patch.next_run_at !== undefined && Number.isFinite(explicitNext) && explicitNext >= 0) {
      nextRunAt = enabled ? Math.round(explicitNext) : 0;
    } else if (!enabled) {
      nextRunAt = 0;
    } else if (!Boolean(row.enabled) || Number(row.next_run_at) <= 0) {
      // Resuming a paused routine always schedules a fresh future run.
      nextRunAt = computeNextRunAt(schedule, stamp);
    } else {
      nextRunAt = computeNextRunAt(schedule, stamp);
    }

    this.db.run(
      `UPDATE hubbot_routines SET
        title = ?, prompt = ?, schedule_kind = ?, interval_minutes = ?, time_of_day = ?,
        days_of_week_json = ?, timezone = ?, notify_policy = ?, allow_bot_outreach = ?,
        quiet_hours_start = ?, quiet_hours_end = ?, enabled = ?, next_run_at = ?, updated_at = ?
       WHERE id = ?`,
      [
        title,
        prompt,
        scheduleKind,
        intervalMinutes,
        timeOfDay,
        JSON.stringify(days),
        timezone,
        notifyPolicy,
        allowOutreach ? 1 : 0,
        quietStart,
        quietEnd,
        enabled ? 1 : 0,
        nextRunAt,
        stamp,
        Number(id),
      ],
    );
    return this.getRoutine(Number(id), true)!;
  }

  deleteRoutine(id: number): boolean {
    const numericId = Number(id);
    if (!Number.isInteger(numericId) || numericId <= 0) return false;
    const existing = this.getRow(numericId);
    if (!existing) return false;
    this.db.run("DELETE FROM hubbot_routine_runs WHERE routine_id = ?", [numericId]);
    this.db.run("DELETE FROM hubbot_routines WHERE id = ?", [numericId]);
    return true;
  }

  /**
   * Atomically claims due routines.
   *
   * The claim immediately advances `next_run_at` and stamps `last_status =
   * 'running'` BEFORE the caller executes anything, so a slow run, a broker
   * restart or an overlapping tick can never double-fire the same routine.
   * Rows inside a quiet window are skipped and rescheduled to the window end.
   */
  claimDueRoutines(now: number = Date.now(), limit = 5): HubBotRoutinePublic[] {
    const stamp = Number.isFinite(now) ? now : Date.now();
    const safeLimit = Math.max(1, Math.min(20, Math.round(Number.isFinite(limit) ? limit : 5)));
    const due = this.db.query(
      `SELECT * FROM hubbot_routines
       WHERE enabled = 1 AND next_run_at > 0 AND next_run_at <= ?
       ORDER BY next_run_at ASC, id ASC LIMIT ?`,
    ).all(stamp, safeLimit) as HubBotRoutineRow[];
    if (!due.length) return [];
    const claimed: HubBotRoutinePublic[] = [];
    for (const row of due) {
      const quietStart = normalizeTimeOfDay(row.quiet_hours_start) ?? "";
      const quietEnd = normalizeTimeOfDay(row.quiet_hours_end) ?? "";
      if (quietStart && quietEnd && quietStart !== quietEnd
        && isInQuietHours(stamp, quietStart, quietEnd, normalizeTimeZone(row.timezone))) {
        const resumeAt = Math.max(nextQuietHoursEnd(stamp, quietEnd, row.timezone), stamp + 60_000);
        this.db.run(
          "UPDATE hubbot_routines SET next_run_at = ?, updated_at = ? WHERE id = ?",
          [resumeAt, stamp, row.id],
        );
        continue;
      }
      const spec: HubBotRoutineScheduleSpec = {
        schedule_kind: normalizeScheduleKind(row.schedule_kind),
        interval_minutes: clampRoutineIntervalMinutes(row.interval_minutes),
        time_of_day: normalizeTimeOfDay(row.time_of_day) ?? HUBBOT_ROUTINE_DEFAULT_TIME_OF_DAY,
        days_of_week: parseStoredDays(row.days_of_week_json),
        timezone: normalizeTimeZone(row.timezone),
        quiet_hours_start: quietStart,
        quiet_hours_end: quietEnd,
      };
      const nextRunAt = computeNextRunAt(spec, stamp);
      this.db.run(
        "UPDATE hubbot_routines SET next_run_at = ?, last_status = 'running', updated_at = ? WHERE id = ?",
        [nextRunAt, stamp, row.id],
      );
      // Preserve the pre-claim schedule so the caller sees the row it claimed.
      claimed.push(this.rowToPublic({ ...row, next_run_at: nextRunAt, last_status: "running", updated_at: stamp }, []));
    }
    return claimed;
  }

  /** Records one finished run, prunes history and updates the routine counters. */
  recordRunResult(
    id: number,
    run: RecordRoutineRunInput,
  ): { routine: HubBotRoutinePublic; run: HubBotRoutineRunPublic } {
    const numericId = Number(id);
    const row = this.getRow(numericId);
    if (!row) throw new HubBotRoutinesError(`루틴 #${id}을(를) 찾을 수 없습니다.`, 404, "not_found");
    const status: HubBotRoutineRunStatus = run.status === "ok" || run.status === "silent" ? run.status : "error";
    const trigger: HubBotRoutineTrigger = run.trigger === "manual" ? "manual" : "schedule";
    const now = Date.now();
    const startedAt = Number.isFinite(Number(run.started_at)) && Number(run.started_at) > 0
      ? Math.round(Number(run.started_at))
      : now;
    const finishedAt = Number.isFinite(Number(run.finished_at)) && Number(run.finished_at) > 0
      ? Math.round(Number(run.finished_at))
      : now;
    const summary = clipText(typeof run.summary === "string" ? run.summary : "", HUBBOT_ROUTINE_SUMMARY_MAX);
    const actions = Array.isArray(run.actions)
      ? run.actions.filter((entry): entry is string => typeof entry === "string").slice(0, 20)
      : [];
    const inserted = this.db.run(
      `INSERT INTO hubbot_routine_runs (routine_id, trigger, status, notified, actions_json, summary, started_at, finished_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        numericId,
        trigger,
        status,
        run.notified === true ? 1 : 0,
        JSON.stringify(actions),
        summary,
        startedAt,
        finishedAt,
      ],
    );
    const runId = Number(inserted.lastInsertRowid);
    // Keep the newest HUBBOT_ROUTINE_KEEP_RUNS rows per routine.
    this.db.run(
      `DELETE FROM hubbot_routine_runs
       WHERE routine_id = ? AND id NOT IN (
         SELECT id FROM hubbot_routine_runs WHERE routine_id = ?
         ORDER BY finished_at DESC, id DESC LIMIT ?
       )`,
      [numericId, numericId, HUBBOT_ROUTINE_KEEP_RUNS],
    );
    const failures = status === "error" ? Number(row.consecutive_failures || 0) + 1 : 0;
    this.db.run(
      `UPDATE hubbot_routines SET
        last_run_at = ?, last_status = ?, last_summary = ?, run_count = run_count + 1,
        consecutive_failures = ?, updated_at = ?
       WHERE id = ?`,
      [finishedAt, status, summary, failures, finishedAt, numericId],
    );
    const runRow = this.db.query(
      `SELECT id, routine_id, trigger, status, notified, actions_json, summary, started_at, finished_at
       FROM hubbot_routine_runs WHERE id = ?`,
    ).get(runId) as HubBotRoutineRunRow;
    return {
      routine: this.getRoutine(numericId, true)!,
      run: rowToRunPublic(runRow),
    };
  }
}
