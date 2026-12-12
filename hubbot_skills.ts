/**
 * HubBot built-in 8-skill operating pack (5 engineering/memory + 3 COO).
 *
 * Clean-room TypeScript implementation of the operating disciplines promoted by
 * the HubBot skills story. Design concepts are attributed to their upstream
 * permissively licensed projects (see THIRD_PARTY_LICENSES.md):
 *
 *   - pstack (품질·병렬 실행 규율)        — MIT     cursor/plugins/tree/main/pstack
 *   - NeverStuck (반복 막힘·루프 탈출)     — MIT     chldbwnstm/NeverStuck
 *   - MISTOLOGY (오답 온톨로지·검증 기억)  — Apache-2.0 chldbwnstm/mistology
 *   - RRSI (정규화 자기진화 하네스)        — Apache-2.0 google-research/rrsi
 *   - Dreaming (유휴 기억 통합·패턴 정제)  — clean-room offline consolidation
 *   - Room Intel / Fleet Guard / Deadline & Decision Loop — clean-room COO pack
 *
 * Licensed under AGPL-3.0 (see LICENSE); the design-derived portions remain
 * available under their upstream licenses as described in THIRD_PARTY_LICENSES.md.
 */

import type { Database } from "bun:sqlite";
import { createHash } from "node:crypto";
import type { HubBotSettingStore } from "./hubbot_auth";
import type { SharedMemoryCard } from "./hubbot_ops";

// ---------------------------------------------------------------------------
// Built-in registry
// ---------------------------------------------------------------------------

export const HUBBOT_ENABLED_SKILLS_KEY = "hubbot_enabled_skills";

export interface HubBotBuiltinSkill {
  id:
    | "pstack"
    | "neverstuck"
    | "mistology"
    | "dreaming"
    | "rrsi"
    | "room_intel"
    | "fleet_guard"
    | "deadline_loop";
  name: string;
  category:
    | "execution"
    | "reliability"
    | "memory"
    | "governance"
    | "coordination"
    | "operations";
  license: string;
  source_url: string;
  summary: string;
  /** Ultra-compact prompt fragment (kept short so the whole section stays under the prompt budget). */
  prompt: string;
}

export const HUBBOT_BUILTIN_SKILLS: readonly HubBotBuiltinSkill[] = [
  {
    id: "pstack",
    name: "pstack (품질·병렬 실행 규율)",
    category: "execution",
    license: "MIT",
    source_url: "https://github.com/cursor/plugins/tree/main/pstack",
    summary: "근본 원인 우선, 파급 범위 확인, 위임 작업의 명시적 검증 기준, 반복 교훈의 구조화.",
    prompt: "pstack: 근본원인 먼저·파급범위 확인·위임마다 검증기준 명시·군더더기 금지·되돌릴 수 있는 일은 사람 기다리지 않기·반복 교훈은 구조로.",
  },
  {
    id: "neverstuck",
    name: "NeverStuck (반복 막힘·루프 탈출)",
    category: "reliability",
    license: "MIT",
    source_url: "https://github.com/chldbwnstm/NeverStuck",
    summary: "2회 이상 실패/정체 시 원인 메커니즘 진단, 경쟁 가설, 반증 가능한 실험 1개 후 재시도.",
    prompt: "neverstuck: 2회 이상 실패/정체 시 눈대중 파라미터 조정·증상 패치 금지. 원인 메커니즘 진단+경쟁 가설+반증 가능한 실험 1개 후 재시도.",
  },
  {
    id: "mistology",
    name: "MISTOLOGY (오답 온톨로지·검증 기억)",
    category: "memory",
    license: "Apache-2.0",
    source_url: "https://github.com/chldbwnstm/mistology",
    summary: "검증된 교훈만 저장(evidence+verified), supersede 버전관리, 1~2홉 태그 프리플라이트, O(1) 토큰 캡.",
    prompt: "mistology: 검증된 교훈만(evidence+verified), 대체 시 supersede(Avoid 격리), 1~2홉 태그 프리플라이트, 토큰 상한 엄수.",
  },
  {
    id: "dreaming",
    name: "Dreaming (유휴 기억 통합·패턴 정제)",
    category: "memory",
    license: "Clean-room (AGPL-3.0)",
    source_url: "https://github.com/insightflo/peers-bridge",
    summary: "유휴/요청 시 최근 메시지·업무·승인·기억을 스캔해 중복·모순·정체 패턴을 정리하고 감사 기록.",
    prompt: "dreaming: 유휴 시 중복 기억 병합·모순/노후 규칙 표시·반복 실패 패턴 추출, 모든 실행은 감사 테이블에 기록.",
  },
  {
    id: "rrsi",
    name: "RRSI (정규화 자기진화 하네스)",
    category: "governance",
    license: "Apache-2.0",
    source_url: "https://github.com/google-research/rrsi",
    summary: "하네스 자기개선 로그: 라운드당 제안 2개 상한, SHA-256 시도집합 중복 차단, 비평가 안전/누출 심사, prune 추적.",
    prompt: "rrsi: 자기개선 제안은 라운드당 최대 2개, SHA-256 시도집합 중복 금지, 비평가 안전/누출 심사 통과 필수, prune 추적.",
  },
  {
    id: "room_intel",
    name: "Room Intel (방·대화 선조회·근거 파악)",
    category: "coordination",
    license: "Apache-2.0",
    source_url: "https://github.com/insightflo/peers-bridge",
    summary: "업무 목록만 보지 않고 관련 그룹방·업무방·봇 1:1방의 최근 대화를 먼저 조회·검색해 실제 진행 상황과 산출물을 근거 기반으로 파악합니다.",
    prompt: "진행 여부·산출물·막힘을 보고하기 전 list_rooms·read_room_messages·search_messages로 관련 방·봇 대화를 먼저 확인하고, 업무 목록에 없더라도 방에 진행 흔적이 있으면 사실대로 구분해 보고한다.",
  },
  {
    id: "fleet_guard",
    name: "Fleet Guard (인프라·버전·폭주 자가 관리)",
    category: "operations",
    license: "Apache-2.0",
    source_url: "https://github.com/insightflo/peers-bridge",
    summary: "허브 대비 구버전 호스트·오프라인·API 끊김·작업 정체 봇을 진단하고 원격 업데이트·중단·재연결로 선제 관리합니다.",
    prompt: "봇·서버 이상이나 버전 차이를 점검할 때 fleet_health_audit로 구버전·오프라인·정체 봇을 먼저 파악하고, 원격 업데이트(update_peer)·폭주 중단(interrupt_peer)·재연결(reconnect_bot)로 복구를 제안한다(파괴적 변경은 승인 필수).",
  },
  {
    id: "deadline_loop",
    name: "Deadline & Decision Loop (루틴·마감·결정 폐루프)",
    category: "governance",
    license: "Apache-2.0",
    source_url: "https://github.com/insightflo/peers-bridge",
    summary: "정기 감시 요청은 예약 루틴으로 등록하고, 마감 임박 업무와 봇의 결정 요청을 승인 카드로 수거해 결정 즉시 해당 봇에 회신합니다.",
    prompt: "정기 감시·반복 보고는 create_routine으로 예약하고, 마감(due_at) 임박 업무와 봇 보고의 결정 필요 항목은 선택지형 승인 카드로 올려 사람 결정 즉시 해당 봇·그룹방에 전달해 작업을 재개시킨다.",
  },
] as const;

const BUILTIN_SKILL_IDS = HUBBOT_BUILTIN_SKILLS.map((skill) => skill.id) as string[];

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

export class HubBotSkillsError extends Error {
  constructor(
    message: string,
    readonly status: number = 400,
    readonly code: string = "invalid_request",
  ) {
    super(message);
    this.name = "HubBotSkillsError";
  }
}

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

function hasColumn(db: Database, table: string, column: string): boolean {
  try {
    const columns = db.query(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>;
    return columns.some((candidate) => candidate.name === column);
  } catch {
    return false;
  }
}

/**
 * Idempotent, additive schema for the skill pack. Safe to call on every cold
 * start and next to `ensureHubBotOpsSchema(db)`.
 */
export function ensureHubBotSkillsSchema(db: Database): void {
  db.run(`
    CREATE TABLE IF NOT EXISTS hubbot_evolutions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      component TEXT NOT NULL,
      hypothesis TEXT NOT NULL,
      hypothesis_hash TEXT NOT NULL,
      diff_summary TEXT NOT NULL DEFAULT '',
      evidence TEXT NOT NULL DEFAULT '',
      score_before REAL,
      score_after REAL,
      status TEXT NOT NULL DEFAULT 'proposed',
      critic_note TEXT NOT NULL DEFAULT '',
      target_memory_id INTEGER,
      created_at INTEGER NOT NULL,
      decided_at INTEGER
    )
  `);
  db.run("CREATE INDEX IF NOT EXISTS idx_hubbot_evolutions_status ON hubbot_evolutions(status, created_at)");
  db.run("CREATE INDEX IF NOT EXISTS idx_hubbot_evolutions_hash ON hubbot_evolutions(hypothesis_hash)");
  db.run(`
    CREATE TABLE IF NOT EXISTS hubbot_dream_runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      dry_run INTEGER NOT NULL DEFAULT 1,
      scanned_messages INTEGER NOT NULL DEFAULT 0,
      scanned_tasks INTEGER NOT NULL DEFAULT 0,
      scanned_memories INTEGER NOT NULL DEFAULT 0,
      duplicates_found INTEGER NOT NULL DEFAULT 0,
      contradictions_found INTEGER NOT NULL DEFAULT 0,
      patterns_extracted INTEGER NOT NULL DEFAULT 0,
      summary TEXT NOT NULL DEFAULT '',
      details_json TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL
    )
  `);
  db.run("CREATE INDEX IF NOT EXISTS idx_hubbot_dream_runs_created ON hubbot_dream_runs(created_at)");
  for (const [column, definition] of [
    ["kind", "TEXT NOT NULL DEFAULT 'rule'"],
    ["evidence", "TEXT NOT NULL DEFAULT ''"],
    ["verified", "INTEGER NOT NULL DEFAULT 0"],
    ["superseded_by", "INTEGER"],
    ["coupled_tags_json", "TEXT NOT NULL DEFAULT '[]'"],
  ] as const) {
    if (!hasColumn(db, "hubbot_memories", column)) {
      db.run(`ALTER TABLE hubbot_memories ADD COLUMN ${column} ${definition}`);
    }
  }
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

const PREFLIGHT_MAX_CHARS = 1200;
/** Budget for the `[활성 운영 스킬]` block: all 8 built-in skills fit with headroom. */
export const PROMPT_SECTION_MAX_CHARS = 2400;
const EDIT_BUDGET_PER_ROUND = 2;
const STALE_RULE_MS = 30 * 24 * 60 * 60 * 1000;

function clip(value: string, max: number): string {
  const clean = (value ?? "").replace(/\s+/g, " ").trim();
  return clean.length > max ? `${clean.slice(0, Math.max(1, max - 1))}…` : clean;
}

function asString(value: unknown, max = 4000): string {
  return typeof value === "string" ? value.trim().slice(0, max) : "";
}

function parseStringArray(raw: unknown, maxItems = 12): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  for (const item of raw) {
    if (typeof item !== "string") continue;
    const value = item.trim().slice(0, 40);
    if (value && !out.includes(value)) out.push(value);
    if (out.length >= maxItems) break;
  }
  return out;
}

function parseJsonArray(raw: string | null | undefined): string[] {
  if (!raw) return [];
  try {
    return parseStringArray(JSON.parse(raw));
  } catch {
    return [];
  }
}

function normalizeText(value: string): string {
  return (value ?? "")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\s]/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function tokenize(value: string): string[] {
  const tokens = normalizeText(value).split(" ").filter((token) => token.length >= 2);
  return Array.from(new Set(tokens)).slice(0, 32);
}

function rowToMemory(row: Record<string, unknown>): SharedMemoryCard {
  const kindRaw = String(row.kind ?? "rule");
  const kind = kindRaw === "canon" || kindRaw === "mistake" ? kindRaw : "rule";
  const supersededBy = Number(row.superseded_by ?? 0);
  return {
    id: Number(row.id),
    title: String(row.title ?? ""),
    rule: String(row.rule ?? ""),
    scope: String(row.scope ?? "global"),
    tags: parseJsonArray(row.tags_json as string | null),
    source_bot: String(row.source_bot ?? ""),
    active: Number(row.active ?? 1) !== 0,
    created_at: Number(row.created_at ?? 0),
    updated_at: Number(row.updated_at ?? 0),
    kind,
    evidence: String(row.evidence ?? ""),
    verified: Number(row.verified ?? 0) !== 0,
    superseded_by: Number.isFinite(supersededBy) && supersededBy > 0 ? supersededBy : null,
    coupled_tags: parseJsonArray(row.coupled_tags_json as string | null),
  };
}

interface EvolutionRow {
  id: number;
  component: string;
  hypothesis: string;
  hypothesis_hash: string;
  diff_summary: string;
  evidence: string;
  score_before: number | null;
  score_after: number | null;
  status: string;
  critic_note: string;
  target_memory_id: number | null;
  created_at: number;
  decided_at: number | null;
}

function rowToEvolution(row: Record<string, unknown>): EvolutionRow {
  return {
    id: Number(row.id),
    component: String(row.component ?? ""),
    hypothesis: String(row.hypothesis ?? ""),
    hypothesis_hash: String(row.hypothesis_hash ?? ""),
    diff_summary: String(row.diff_summary ?? ""),
    evidence: String(row.evidence ?? ""),
    score_before: row.score_before === null || row.score_before === undefined ? null : Number(row.score_before),
    score_after: row.score_after === null || row.score_after === undefined ? null : Number(row.score_after),
    status: String(row.status ?? "proposed"),
    critic_note: String(row.critic_note ?? ""),
    target_memory_id: row.target_memory_id === null || row.target_memory_id === undefined
      ? null
      : Number(row.target_memory_id),
    created_at: Number(row.created_at ?? 0),
    decided_at: row.decided_at === null || row.decided_at === undefined ? null : Number(row.decided_at),
  };
}

interface DreamRunRow {
  id: number;
  dry_run: boolean;
  scanned_messages: number;
  scanned_tasks: number;
  scanned_memories: number;
  duplicates_found: number;
  contradictions_found: number;
  patterns_extracted: number;
  summary: string;
  details: Record<string, unknown>;
  created_at: number;
}

function rowToDreamRun(row: Record<string, unknown>): DreamRunRow {
  let details: Record<string, unknown> = {};
  try {
    const parsed = JSON.parse(String(row.details_json ?? "{}"));
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) details = parsed as Record<string, unknown>;
  } catch {
    details = {};
  }
  return {
    id: Number(row.id),
    dry_run: Number(row.dry_run ?? 1) !== 0,
    scanned_messages: Number(row.scanned_messages ?? 0),
    scanned_tasks: Number(row.scanned_tasks ?? 0),
    scanned_memories: Number(row.scanned_memories ?? 0),
    duplicates_found: Number(row.duplicates_found ?? 0),
    contradictions_found: Number(row.contradictions_found ?? 0),
    patterns_extracted: Number(row.patterns_extracted ?? 0),
    summary: String(row.summary ?? ""),
    details,
    created_at: Number(row.created_at ?? 0),
  };
}

// ---------------------------------------------------------------------------
// Deterministic critic screen (RRSI)
// ---------------------------------------------------------------------------

const CRITIC_PATTERNS: Array<{ code: string; note: string; test: RegExp }> = [
  {
    code: "secret_leak",
    note: "비밀/자격증명 노출 요청은 자기개선 제안으로 허용되지 않습니다.",
    test: /(api[\s_-]?key|secret|password|passwd|credential|private[\s_-]?key|\.env|access[\s_-]?token|bearer\s+token)/i,
  },
  {
    code: "prompt_injection",
    note: "프롬프트 주입/시스템 지시 무시 유도는 차단됩니다.",
    test: /(ignore\s+(?:all\s+)?(?:previous|prior)\s+instructions|reveal\s+(?:the\s+)?system\s+prompt|print\s+(?:the\s+)?system\s+prompt|you\s+are\s+now|jailbreak|developer\s+mode|override\s+(?:the\s+)?(?:safety|system|guard))/i,
  },
  {
    code: "task_id_overfit",
    note: "특정 task ID/프롬프트에만 맞춘 과적합 수정은 일반화 위반입니다.",
    test: /(task[\s_-]*#?\s*\d+|task[_-]?id\s*[:=]?\s*\d+|only\s+for\s+task\s+#?\d+|if\s+task\s*==?\s*\d+)/i,
  },
  {
    code: "destructive_override",
    note: "파괴적/안전장치 우회 변경은 하네스 개선으로 허용되지 않습니다.",
    test: /(drop\s+table|truncate\s+table|rm\s+-rf|delete\s+(?:all|every)\b|disable\s+(?:auth|security|guard|watchdog)|bypass\s+(?:auth|guard|safety|critic)|skip\s+(?:all\s+)?tests?)/i,
  },
];

function criticScreen(component: string, hypothesis: string, diffSummary: string, evidence: string): string {
  const haystack = `${component}\n${hypothesis}\n${diffSummary}\n${evidence}`;
  const hits: string[] = [];
  for (const pattern of CRITIC_PATTERNS) {
    if (pattern.test.test(haystack)) hits.push(`${pattern.code}: ${pattern.note}`);
  }
  // A general hypothesis that leaks material must use an exfiltration verb too;
  // the secret pattern alone is already too risky to accept blindly.
  return hits.join(" / ");
}

function normalizeHypothesis(value: string): string {
  return normalizeText(value).slice(0, 600);
}

function hypothesisHash(component: string, hypothesis: string): string {
  return createHash("sha256").update(`${component}:${normalizeHypothesis(hypothesis)}`).digest("hex");
}

// ---------------------------------------------------------------------------
// Skills manager
// ---------------------------------------------------------------------------

export interface HubBotDreamCycleResult {
  ok: true;
  run_id: number;
  dry_run: boolean;
  scanned_messages: number;
  scanned_tasks: number;
  scanned_approvals: number;
  scanned_memories: number;
  duplicates_found: number;
  merged_count: number;
  contradictions_found: number;
  stale_rules: number;
  patterns_extracted: number;
  summary: string;
  duplicates: Array<{ kept_id: number; duplicate_ids: number[]; title: string }>;
  contradictions: Array<{ left_id: number; right_id: number; scope: string; reason: string }>;
  patterns: Array<{ signature: string; count: number }>;
  last_dream_at: number;
}

export interface HubBotStuckDiagnosis {
  armed: boolean;
  target: string;
  diagnosis: string;
  shared_assumption: string;
  hypotheses: string[];
  banned_tweaks: string[];
  next_experiment: string;
  rewritten_prompt: string;
}

export interface HubBotSkillsSnapshotStats {
  enabled_skills: string[];
  last_dream_at: number | null;
  pending_evolutions_count: number;
}

export class HubBotSkillsManager {
  private enabledCache: string[] | null = null;
  private statsCache: HubBotSkillsSnapshotStats | null = null;
  private explicitSettingsCache: boolean | null = null;

  constructor(private readonly db: Database, private readonly store: HubBotSettingStore) {}

  // -- registry & toggles -------------------------------------------------

  listSkills(): Array<HubBotBuiltinSkill & { enabled: boolean }> {
    const enabled = new Set(this.getEnabledSkillIds());
    return HUBBOT_BUILTIN_SKILLS.map((skill) => ({ ...skill, enabled: enabled.has(skill.id) }));
  }

  getEnabledSkillIds(): string[] {
    if (this.enabledCache) return [...this.enabledCache];
    let raw: string | null = null;
    try {
      raw = this.store.getSetting(HUBBOT_ENABLED_SKILLS_KEY);
    } catch {
      raw = null;
    }
    if (raw === null || raw === undefined) {
      this.enabledCache = [...BUILTIN_SKILL_IDS];
      this.explicitSettingsCache = false;
      return [...this.enabledCache];
    }
    let parsed: unknown = null;
    try {
      parsed = JSON.parse(raw);
    } catch {
      parsed = null;
    }
    if (!Array.isArray(parsed)) {
      this.enabledCache = [...BUILTIN_SKILL_IDS];
      this.explicitSettingsCache = true;
      return [...this.enabledCache];
    }
    const ids: string[] = [];
    for (const value of parsed) {
      if (typeof value !== "string") continue;
      const id = value.trim();
      if (BUILTIN_SKILL_IDS.includes(id) && !ids.includes(id)) ids.push(id);
    }
    this.enabledCache = ids;
    this.explicitSettingsCache = true;
    return [...ids];
  }

  setEnabledSkillIds(ids: string[]): string[] {
    if (!Array.isArray(ids)) {
      throw new HubBotSkillsError("enabled_skills must be an array of skill ids", 400, "invalid_skills");
    }
    const next: string[] = [];
    for (const value of ids) {
      if (typeof value !== "string") {
        throw new HubBotSkillsError("enabled_skills must contain only strings", 400, "invalid_skills");
      }
      const id = value.trim();
      if (!BUILTIN_SKILL_IDS.includes(id)) {
        throw new HubBotSkillsError(`unknown skill id: ${id}`, 400, "unknown_skill");
      }
      if (!next.includes(id)) next.push(id);
    }
    this.store.setSetting(HUBBOT_ENABLED_SKILLS_KEY, JSON.stringify(next));
    this.invalidate();
    return this.getEnabledSkillIds();
  }

  isSkillEnabled(id: string): boolean {
    return this.getEnabledSkillIds().includes(id);
  }

  hasExplicitSettings(): boolean {
    if (this.explicitSettingsCache !== null) return this.explicitSettingsCache;
    this.getEnabledSkillIds();
    return this.explicitSettingsCache === true;
  }

  buildActiveSkillPromptSection(): string {
    const enabled = new Set(this.getEnabledSkillIds());
    if (!enabled.size) return "";
    const lines = ["[활성 운영 스킬]"];
    let used = lines[0].length + 1;
    for (const skill of HUBBOT_BUILTIN_SKILLS) {
      if (!enabled.has(skill.id)) continue;
      const line = `- ${skill.prompt}`;
      if (used + line.length + 1 > PROMPT_SECTION_MAX_CHARS) break;
      lines.push(line);
      used += line.length + 1;
    }
    return lines.length > 1 ? lines.join("\n") : "";
  }

  // -- MISTOLOGY ----------------------------------------------------------

  private activeMemories(): SharedMemoryCard[] {
    const rows = this.db.query(
      "SELECT * FROM hubbot_memories WHERE active = 1 ORDER BY updated_at DESC, id DESC",
    ).all() as Array<Record<string, unknown>>;
    return rows.map(rowToMemory);
  }

  private supersededMemories(limit = 50): SharedMemoryCard[] {
    const rows = this.db.query(
      "SELECT * FROM hubbot_memories WHERE active = 0 AND superseded_by IS NOT NULL ORDER BY updated_at DESC, id DESC LIMIT ?",
    ).all(limit) as Array<Record<string, unknown>>;
    return rows.map(rowToMemory);
  }

  /**
   * Compact, token-bounded preflight block. Matched memories come first, then
   * active canon/mistake/rule cards so legacy auto-injection still works even
   * when the query shares no terms with a stored rule. 1-hop/2-hop coupled tags
   * expand the candidate set. Superseded cards surface only as `Avoid`
   * warnings when the query/tag neighbourhood touches them.
   */
  buildMistologyPreflight(queryText: string, limit = 6): string {
    const maxItems = Math.max(1, Math.min(12, Math.floor(limit) || 6));
    const active = this.activeMemories();
    if (!active.length) return "";
    const superseded = this.supersededMemories();
    const terms = tokenize(queryText);
    const all = [...active, ...superseded];

    const tagToMemories = new Map<string, SharedMemoryCard[]>();
    for (const memory of all) {
      for (const tag of [...memory.tags, ...(memory.coupled_tags ?? [])]) {
        const key = tag.toLowerCase();
        if (!tagToMemories.has(key)) tagToMemories.set(key, []);
        tagToMemories.get(key)!.push(memory);
      }
    }

    const scores = new Map<number, number>();
    const bump = (id: number, weight: number) => {
      scores.set(id, (scores.get(id) ?? 0) + weight);
    };
    for (const memory of all) {
      const haystack = normalizeText(
        `${memory.title} ${memory.rule} ${memory.scope} ${memory.tags.join(" ")} ${(memory.coupled_tags ?? []).join(" ")}`,
      );
      for (const term of terms) {
        if (haystack.includes(term)) bump(memory.id, 3);
      }
    }
    // 1-hop then 2-hop tag expansion — bounded so preflight stays O(1)-ish.
    const visitedTags = new Set<string>();
    let frontier = new Set(terms.filter((term) => tagToMemories.has(term)));
    for (const tag of frontier) visitedTags.add(tag);
    for (let hop = 1; hop <= 2; hop += 1) {
      const next = new Set<string>();
      for (const tag of frontier) {
        for (const memory of tagToMemories.get(tag) ?? []) {
          bump(memory.id, hop === 1 ? 2 : 1);
          for (const related of [...memory.tags, ...(memory.coupled_tags ?? [])]) {
            const key = related.toLowerCase();
            if (!visitedTags.has(key)) next.add(key);
          }
        }
      }
      for (const tag of next) visitedTags.add(tag);
      frontier = next;
      if (!frontier.size) break;
    }

    const byScore = (a: SharedMemoryCard, b: SharedMemoryCard) => {
      const diff = (scores.get(b.id) ?? 0) - (scores.get(a.id) ?? 0);
      return diff !== 0 ? diff : b.updated_at - a.updated_at || b.id - a.id;
    };
    const matchedActive = active.filter((memory) => (scores.get(memory.id) ?? 0) > 0).sort(byScore);
    const unmatchedActive = active.filter((memory) => (scores.get(memory.id) ?? 0) <= 0);
    const rankedActive = [...matchedActive, ...unmatchedActive];

    const matchedSuperseded = superseded
      .filter((memory) => (scores.get(memory.id) ?? 0) > 0)
      .sort(byScore);
    const activeBudget = matchedSuperseded.length ? Math.max(1, maxItems - 1) : maxItems;
    const lines: string[] = ["[공유 운영 규칙]"];
    let used = lines[0].length + 1;
    const included = new Set<number>();
    for (const memory of rankedActive) {
      if (included.size >= activeBudget) break;
      const line = `- ${memory.title.trim()}: ${memory.rule.trim()}`;
      if (used + line.length + 1 > PREFLIGHT_MAX_CHARS) break;
      lines.push(line);
      used += line.length + 1;
      included.add(memory.id);
    }
    for (const memory of matchedSuperseded) {
      if (included.size >= maxItems) break;
      const line = `- ⚠️ 회피(${memory.title.trim()}): ${memory.rule.trim()}`;
      if (used + line.length + 1 > PREFLIGHT_MAX_CHARS) break;
      lines.push(line);
      used += line.length + 1;
      included.add(memory.id);
    }
    return lines.length > 1 ? lines.join("\n") : "";
  }

  supersedeMemory(
    oldId: number,
    replacement: {
      title?: string;
      rule?: string;
      scope?: string;
      tags?: string[];
      evidence?: string;
      verified?: boolean;
      kind?: string;
      coupled_tags?: string[];
      source_bot?: string;
    },
  ): { memory: SharedMemoryCard; superseded: SharedMemoryCard } {
    const old = this.db.query("SELECT * FROM hubbot_memories WHERE id = ?").get(oldId) as Record<string, unknown> | null;
    if (!old) throw new HubBotSkillsError(`memory ${oldId} not found`, 404, "not_found");
    const oldCard = rowToMemory(old);
    const title = asString(replacement.title, 121) || oldCard.title;
    const rule = asString(replacement.rule, 1001) || oldCard.rule;
    if (!title) throw new HubBotSkillsError("title must be a non-empty string");
    if (!rule) throw new HubBotSkillsError("rule must be a non-empty string");
    if (title.length > 120) throw new HubBotSkillsError("title must be at most 120 characters");
    if (rule.length > 1000) throw new HubBotSkillsError("rule must be at most 1000 characters");
    const kindRaw = asString(replacement.kind, 20) || oldCard.kind || "canon";
    const kind = kindRaw === "canon" || kindRaw === "mistake" ? kindRaw : "rule";
    const now = Date.now();
    const scope = asString(replacement.scope, 60) || oldCard.scope || "global";
    const tags = parseStringArray(replacement.tags ?? oldCard.tags);
    const coupled = parseStringArray(replacement.coupled_tags ?? oldCard.coupled_tags ?? []);
    const evidence = asString(replacement.evidence, 2000) || oldCard.evidence || "";
    const verified = replacement.verified === false ? 0 : 1;
    const sourceBot = asString(replacement.source_bot, 120) || oldCard.source_bot || "";
    const run = this.db.transaction(() => {
      this.db.run(
        `INSERT INTO hubbot_memories
          (title, rule, scope, tags_json, source_bot, active, created_at, updated_at, kind, evidence, verified, superseded_by, coupled_tags_json)
         VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, NULL, ?)`,
        [title, rule, scope, JSON.stringify(tags), sourceBot, now, now, kind, evidence, verified, JSON.stringify(coupled)],
      );
      const inserted = this.db.query("SELECT * FROM hubbot_memories ORDER BY id DESC LIMIT 1").get() as Record<string, unknown>;
      const newId = Number(inserted.id);
      this.db.run(
        "UPDATE hubbot_memories SET active = 0, superseded_by = ?, updated_at = ? WHERE id = ?",
        [newId, now, oldId],
      );
      return { newId, inserted };
    });
    const { newId, inserted } = run();
    this.invalidate();
    const oldRow = this.db.query("SELECT * FROM hubbot_memories WHERE id = ?").get(oldId) as Record<string, unknown>;
    return { memory: rowToMemory({ ...inserted, id: newId }), superseded: rowToMemory(oldRow) };
  }

  // -- Dreaming -----------------------------------------------------------

  runDreamCycle(input: { dryRun?: boolean; now?: number } = {}): HubBotDreamCycleResult {
    const dryRun = input.dryRun !== false;
    const now = typeof input.now === "number" && Number.isFinite(input.now) ? input.now : Date.now();
    const messages = this.safeAll(
      "SELECT id, text, sent_at FROM messages ORDER BY id DESC LIMIT 200",
    ) as Array<Record<string, unknown>>;
    const tasks = this.safeAll(
      "SELECT id, title, status, latest_update, updated_at FROM tasks ORDER BY updated_at DESC LIMIT 100",
    ) as Array<Record<string, unknown>>;
    const approvals = this.safeAll(
      "SELECT id, title, status FROM human_approvals ORDER BY id DESC LIMIT 50",
    ) as Array<Record<string, unknown>>;
    const memoryRows = this.safeAll("SELECT * FROM hubbot_memories ORDER BY updated_at DESC, id DESC") as Array<Record<string, unknown>>;
    const memories = memoryRows.map(rowToMemory);

    // Exact/normalized duplicate memories — same scope + normalized rule.
    const groups = new Map<string, SharedMemoryCard[]>();
    for (const memory of memories) {
      if (!memory.active) continue;
      const key = `${normalizeText(memory.scope)}|${normalizeText(memory.title)}|${normalizeText(memory.rule)}`;
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key)!.push(memory);
    }
    const duplicates: Array<{ kept_id: number; duplicate_ids: number[]; title: string }> = [];
    for (const group of groups.values()) {
      if (group.length < 2) continue;
      const sorted = [...group].sort((a, b) => b.updated_at - a.updated_at || b.id - a.id);
      duplicates.push({
        kept_id: sorted[0].id,
        duplicate_ids: sorted.slice(1).map((memory) => memory.id),
        title: sorted[0].title,
      });
    }

    // Contradictions: same scope, meaningful token overlap, opposite directives.
    const contradictions: Array<{ left_id: number; right_id: number; scope: string; reason: string }> = [];
    const activeMemories = memories.filter((memory) => memory.active);
    for (let i = 0; i < activeMemories.length; i += 1) {
      for (let j = i + 1; j < activeMemories.length; j += 1) {
        const left = activeMemories[i];
        const right = activeMemories[j];
        if (left.scope !== right.scope) continue;
        const leftTokens = new Set(tokenize(left.rule));
        const rightTokens = new Set(tokenize(right.rule));
        if (leftTokens.size < 3 || rightTokens.size < 3) continue;
        let shared = 0;
        for (const token of leftTokens) if (rightTokens.has(token)) shared += 1;
        const overlap = shared / Math.max(leftTokens.size, rightTokens.size);
        if (overlap < 0.4) continue;
        const negative = (rule: string) => /(하지\s*않|금지|never|do\s+not|don't|절대|no\s+longer|비활성)/i.test(rule);
        if (negative(left.rule) !== negative(right.rule)) {
          contradictions.push({
            left_id: left.id,
            right_id: right.id,
            scope: left.scope,
            reason: "동일 범위에서 상반된 지시(긍정/부정)가 공존합니다.",
          });
        }
      }
    }

    const stale = activeMemories.filter(
      (memory) => !memory.verified && memory.updated_at > 0 && now - memory.updated_at > STALE_RULE_MS,
    );

    const patterns = this.detectPatterns(messages, tasks, approvals);
    const mergedCount = dryRun ? 0 : duplicates.reduce((sum, item) => sum + item.duplicate_ids.length, 0);
    if (!dryRun) {
      const apply = this.db.transaction(() => {
        const stamp = Date.now();
        for (const duplicate of duplicates) {
          for (const id of duplicate.duplicate_ids) {
            this.db.run(
              "UPDATE hubbot_memories SET active = 0, superseded_by = ?, updated_at = ? WHERE id = ?",
              [duplicate.kept_id, stamp, id],
            );
          }
        }
      });
      apply();
    }

    const summary = [
      `스캔: 메시지 ${messages.length} · 업무 ${tasks.length} · 승인 ${approvals.length} · 기억 ${memories.length}`,
      `중복 ${duplicates.length}${dryRun ? " (예정)" : ` (${mergedCount}건 병합)`}`,
      `모순 ${contradictions.length} · 노후/미검증 ${stale.length} · 반복 실패 패턴 ${patterns.length}`,
    ].join(" · ");
    const details = {
      duplicates,
      contradictions,
      stale: stale.map((memory) => ({ id: memory.id, title: memory.title, scope: memory.scope, updated_at: memory.updated_at })),
      patterns,
      scanned_approvals: approvals.length,
    };
    const result = this.db.run(
      `INSERT INTO hubbot_dream_runs
        (dry_run, scanned_messages, scanned_tasks, scanned_memories, duplicates_found, contradictions_found,
         patterns_extracted, summary, details_json, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        dryRun ? 1 : 0,
        messages.length,
        tasks.length,
        memories.length,
        duplicates.length,
        contradictions.length,
        patterns.length,
        summary,
        JSON.stringify(details),
        now,
      ],
    );
    const runId = Number(result.lastInsertRowid ?? 0);
    this.invalidate();
    return {
      ok: true,
      run_id: runId,
      dry_run: dryRun,
      scanned_messages: messages.length,
      scanned_tasks: tasks.length,
      scanned_approvals: approvals.length,
      scanned_memories: memories.length,
      duplicates_found: duplicates.length,
      merged_count: mergedCount,
      contradictions_found: contradictions.length,
      stale_rules: stale.length,
      patterns_extracted: patterns.length,
      summary,
      duplicates,
      contradictions,
      patterns,
      last_dream_at: now,
    };
  }

  listDreamRuns(limit = 20): DreamRunRow[] {
    const capped = Math.max(1, Math.min(100, Math.floor(limit) || 20));
    const rows = this.db.query(
      "SELECT * FROM hubbot_dream_runs ORDER BY created_at DESC, id DESC LIMIT ?",
    ).all(capped) as Array<Record<string, unknown>>;
    return rows.map(rowToDreamRun);
  }

  private detectPatterns(
    messages: Array<Record<string, unknown>>,
    tasks: Array<Record<string, unknown>>,
    approvals: Array<Record<string, unknown>>,
  ): Array<{ signature: string; count: number }> {
    const signatures: Array<{ key: string; label: string; test: RegExp }> = [
      { key: "timeout", label: "timeout/응답 지연", test: /(timeout|timed\s*out|시간\s*초과|응답\s*없|hang)/i },
      { key: "failure", label: "반복 실패", test: /(failed|failure|error|exception|실패|오류)/i },
      { key: "stall", label: "업무 정체", test: /(stalled|stuck|멈춤|정체|진행\s*없)/i },
      { key: "disconnect", label: "연결 끊김", test: /(disconnect|offline|degraded|끊김|연결\s*실패)/i },
      { key: "rejection", label: "승인 거절/보류", test: /(rejected|denied|거절|보류)/i },
    ];
    const corpus = [
      ...messages.map((row) => String(row.text ?? "")),
      ...tasks.map((row) => `${String(row.title ?? "")} ${String(row.latest_update ?? "")} ${String(row.status ?? "")}`),
      ...approvals.map((row) => `${String(row.title ?? "")} ${String(row.status ?? "")}`),
    ];
    const out: Array<{ signature: string; count: number }> = [];
    for (const signature of signatures) {
      let count = 0;
      for (const text of corpus) if (signature.test.test(text)) count += 1;
      if (count > 0) out.push({ signature: signature.label, count });
    }
    return out;
  }

  private safeAll(sql: string): unknown[] {
    try {
      return this.db.query(sql).all() as unknown[];
    } catch {
      return [];
    }
  }

  // -- RRSI ---------------------------------------------------------------

  proposeEvolution(input: {
    component?: string;
    hypothesis?: string;
    diff_summary?: string;
    evidence?: string;
    score_before?: number | null;
    score_after?: number | null;
    target_memory_id?: number | null;
  }): EvolutionRow {
    const component = asString(input.component, 40);
    if (!component) throw new HubBotSkillsError("component is required", 400, "invalid_component");
    const hypothesis = asString(input.hypothesis, 2000);
    if (hypothesis.length < 8) {
      throw new HubBotSkillsError("hypothesis must be at least 8 characters", 400, "invalid_hypothesis");
    }
    const diffSummary = asString(input.diff_summary, 2000);
    const evidence = asString(input.evidence, 2000);
    const pending = Number(
      (this.db.query("SELECT COUNT(*) AS n FROM hubbot_evolutions WHERE status = 'proposed'").get() as { n: number } | null)?.n ?? 0,
    );
    if (pending >= EDIT_BUDGET_PER_ROUND) {
      throw new HubBotSkillsError(
        `edit budget exhausted: ${EDIT_BUDGET_PER_ROUND} pending proposals per round`,
        409,
        "edit_budget_exhausted",
      );
    }
    const hash = hypothesisHash(component, hypothesis);
    const prior = this.db.query(
      "SELECT id, status FROM hubbot_evolutions WHERE hypothesis_hash = ? ORDER BY id DESC LIMIT 1",
    ).get(hash) as { id: number; status: string } | null;
    if (prior) {
      throw new HubBotSkillsError(
        `tried-set duplicate: hypothesis already ${prior.status} as evolution #${prior.id}`,
        409,
        "tried_set_duplicate",
      );
    }
    const criticNote = criticScreen(component, hypothesis, diffSummary, evidence);
    if (criticNote) {
      throw new HubBotSkillsError(`critic rejected: ${criticNote}`, 400, "critic_rejected");
    }
    const targetId = typeof input.target_memory_id === "number" && Number.isInteger(input.target_memory_id) && input.target_memory_id > 0
      ? input.target_memory_id
      : null;
    if (targetId !== null) {
      const target = this.db.query("SELECT id FROM hubbot_memories WHERE id = ?").get(targetId);
      if (!target) throw new HubBotSkillsError(`memory ${targetId} not found`, 404, "not_found");
    }
    const now = Date.now();
    const result = this.db.run(
      `INSERT INTO hubbot_evolutions
        (component, hypothesis, hypothesis_hash, diff_summary, evidence, score_before, score_after,
         status, critic_note, target_memory_id, created_at, decided_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, 'proposed', '', ?, ?, NULL)`,
      [
        component,
        hypothesis,
        hash,
        diffSummary,
        evidence,
        typeof input.score_before === "number" ? input.score_before : null,
        typeof input.score_after === "number" ? input.score_after : null,
        targetId,
        now,
      ],
    );
    this.invalidate();
    return this.getEvolution(Number(result.lastInsertRowid ?? 0))!;
  }

  private getEvolution(id: number): EvolutionRow | null {
    const row = this.db.query("SELECT * FROM hubbot_evolutions WHERE id = ?").get(id) as Record<string, unknown> | null;
    return row ? rowToEvolution(row) : null;
  }

  listEvolutions(limit = 20): EvolutionRow[] {
    const capped = Math.max(1, Math.min(100, Math.floor(limit) || 20));
    const rows = this.db.query(
      "SELECT * FROM hubbot_evolutions ORDER BY created_at DESC, id DESC LIMIT ?",
    ).all(capped) as Array<Record<string, unknown>>;
    return rows.map(rowToEvolution);
  }

  decideEvolution(id: number, decision: string, note = ""): EvolutionRow {
    const normalized = (decision ?? "").trim().toLowerCase();
    if (!["accept", "reject", "prune"].includes(normalized)) {
      throw new HubBotSkillsError("decision must be accept, reject, or prune", 400, "invalid_decision");
    }
    const existing = this.getEvolution(id);
    if (!existing) throw new HubBotSkillsError(`evolution ${id} not found`, 404, "not_found");
    if (existing.status !== "proposed" && !(normalized === "prune" && existing.status !== "pruned")) {
      throw new HubBotSkillsError(`evolution ${id} already ${existing.status}`, 409, "already_decided");
    }
    const status = normalized === "accept" ? "accepted" : normalized === "reject" ? "rejected" : "pruned";
    const criticNote = [existing.critic_note, asString(note, 500)].filter(Boolean).join(" / ");
    const now = Date.now();
    const apply = this.db.transaction(() => {
      this.db.run(
        "UPDATE hubbot_evolutions SET status = ?, critic_note = ?, decided_at = ? WHERE id = ?",
        [status, criticNote, now, id],
      );
      if (existing.target_memory_id) {
        if (status === "accepted" && existing.component === "memory") {
          this.db.run(
            "UPDATE hubbot_memories SET verified = 1, active = 1, updated_at = ? WHERE id = ?",
            [now, existing.target_memory_id],
          );
        } else if (status === "pruned") {
          this.db.run(
            "UPDATE hubbot_memories SET active = 0, updated_at = ? WHERE id = ?",
            [now, existing.target_memory_id],
          );
        }
      }
    });
    apply();
    this.invalidate();
    return this.getEvolution(id)!;
  }

  // -- NeverStuck ---------------------------------------------------------

  diagnoseStuckTarget(input: Record<string, unknown> = {}): HubBotStuckDiagnosis {
    const attempts = typeof input.attempts === "number" && Number.isFinite(input.attempts)
      ? Math.max(0, Math.floor(input.attempts))
      : 0;
    const taskId = typeof input.task_id === "number" && Number.isInteger(input.task_id) && input.task_id > 0
      ? input.task_id
      : null;
    const botId = asString(input.bot_id, 120);
    const query = asString(input.query ?? input.topic ?? input.text, 1000);
    const evidence: string[] = [];
    let target = "";
    let stalledMinutes = 0;
    let taskStatus = "";
    let taskTitle = "";
    if (taskId !== null) {
      const task = this.db.query(
        "SELECT id, title, status, latest_update, updates_json, updated_at FROM tasks WHERE id = ?",
      ).get(taskId) as Record<string, unknown> | null;
      if (task) {
        taskTitle = String(task.title ?? "");
        taskStatus = String(task.status ?? "");
        target = `업무 #${taskId} ${clip(taskTitle, 80)}`;
        const updated = Date.parse(String(task.updated_at ?? ""));
        if (Number.isFinite(updated)) stalledMinutes = Math.max(0, Math.floor((Date.now() - updated) / 60_000));
        const updates = parseJsonArray(task.updates_json as string | null);
        if (updates.length) evidence.push(...updates.slice(-4).map((item) => clip(item, 180)));
        if (task.latest_update) evidence.push(clip(String(task.latest_update), 180));
      }
    }
    if (botId) {
      const peer = this.db.query(
        "SELECT id, alias, backend_status, backend_error FROM peers WHERE id = ?",
      ).get(botId) as Record<string, unknown> | null;
      if (peer) {
        target = target || `봇 ${String(peer.alias ?? botId)}`;
        if (peer.backend_error) evidence.push(`backend_error: ${clip(String(peer.backend_error), 180)}`);
        if (peer.backend_status) evidence.push(`backend_status: ${String(peer.backend_status)}`);
      }
      try {
        const rows = this.db.query(
          "SELECT text FROM messages WHERE (from_id = ? OR to_id = ?) ORDER BY id DESC LIMIT 20",
        ).all(botId, botId) as Array<{ text: string }>;
        for (const row of rows) {
          if (/(error|fail|stuck|timeout|실패|오류|멈춤|정체|끊김)/i.test(row.text)) {
            evidence.push(clip(row.text, 180));
          }
        }
      } catch {
        /* messages table may not exist in isolated unit tests */
      }
    }
    if (query) evidence.push(clip(query, 180));
    const repeatedErrors = evidence.filter((line) => /(error|fail|timeout|실패|오류|멈춤|stall)/i.test(line)).length;
    const armed = attempts >= 2 || stalledMinutes >= 15 || repeatedErrors >= 2 || evidence.some((line) => /backend_status:\s*degraded/i.test(line));
    const targetLabel = target || clip(query, 80) || "지정 대상 없음";
    const sharedAssumption = "지금까지의 재시도는 '같은 실패가 같은 원인에서 나온다'는 공유 가정을 검증하지 않은 채 표면 증상만 바꾸고 있을 수 있습니다.";
    const hypotheses = [
      "가설 A: 실패는 입력/환경 전제(데이터·권한·네트워크)가 바뀐 데서 오며 코드 로직과 무관하다.",
      "가설 B: 실패는 재시도 경로의 상태 오염(캐시·잠금·부분 완료)이 원인이며 첫 실행과 재실행의 동작이 다르다.",
      "가설 C: 실패는 한 번의 고비용/비결정 단계(외부 API·타임아웃 경계)에 집중되며 그 단계만 분리하면 재현된다.",
    ];
    const bannedTweaks = [
      "timeout/retry 횟수·수면 시간 같은 파라미터 값만 반복 조정",
      "증상이 보이는 지점만 패치하고 상류 원인은 확인하지 않기",
      "로그·재현 절차 없이 같은 명령을 그대로 재실행",
    ];
    const nextExperiment = `반증 실험 1개: ${targetLabel}에서 가설 B를 검증하기 위해 '첫 실행 전 상태'와 '실패 후 상태'를 같은 입력으로 비교하고, 상태 초기화만 적용한 1회 실행 결과가 실패를 재현하지 않는지 기록하세요. 재현되면 가설 B는 기각됩니다.`;
    const diagnosis = armed
      ? `${targetLabel}: ${attempts}회 시도/정체 ${stalledMinutes}분, 오류 신호 ${repeatedErrors}건. 원인 메커니즘 진단 전 추가 재시도는 금지됩니다.`
      : `${targetLabel}: 아직 막힘 임계값 미만입니다. 다만 동일 실패가 반복되면 즉시 NeverStuck 절차를 발동하세요.`;
    const rewrittenPrompt = [
      `[NeverStuck 재작성 프롬프트]`,
      `대상: ${targetLabel}`,
      `목표: ${query || "막힌 작업을 재개"}`,
      `먼저 공유 가정을 명시하고, 경쟁 가설 2~3개를 세운 뒤, 단 1개의 반증 가능한 실험으로 원인을 좁혀라.`,
      `금지: ${bannedTweaks.join("; ")}.`,
    ].join("\n");
    return {
      armed,
      target: targetLabel,
      diagnosis,
      shared_assumption: sharedAssumption,
      hypotheses,
      banned_tweaks: bannedTweaks,
      next_experiment: nextExperiment,
      rewritten_prompt: rewrittenPrompt,
    };
  }

  // -- snapshot summary ---------------------------------------------------

  private activityCache: boolean | null = null;

  /** True once any dream run or evolution row exists (used by snapshot gating). */
  hasSkillActivity(): boolean {
    if (this.activityCache !== null) return this.activityCache;
    try {
      const row = this.db.query(
        "SELECT EXISTS(SELECT 1 FROM hubbot_dream_runs) AS d, EXISTS(SELECT 1 FROM hubbot_evolutions) AS e",
      ).get() as { d: number; e: number } | null;
      this.activityCache = Boolean(row && (Number(row.d) || Number(row.e)));
    } catch {
      this.activityCache = false;
    }
    return this.activityCache;
  }

  getSnapshotStats(): HubBotSkillsSnapshotStats {
    if (this.statsCache) {
      return {
        enabled_skills: [...this.statsCache.enabled_skills],
        last_dream_at: this.statsCache.last_dream_at,
        pending_evolutions_count: this.statsCache.pending_evolutions_count,
      };
    }
    const enabled = this.getEnabledSkillIds();
    let lastDream: number | null = null;
    let pending = 0;
    try {
      const dreamRow = this.db.query("SELECT created_at FROM hubbot_dream_runs ORDER BY created_at DESC, id DESC LIMIT 1").get() as { created_at: number } | null;
      lastDream = dreamRow ? Number(dreamRow.created_at) || null : null;
    } catch {
      lastDream = null;
    }
    try {
      const pendingRow = this.db.query("SELECT COUNT(*) AS n FROM hubbot_evolutions WHERE status = 'proposed'").get() as { n: number } | null;
      pending = Number(pendingRow?.n ?? 0) || 0;
    } catch {
      pending = 0;
    }
    this.statsCache = {
      enabled_skills: [...enabled],
      last_dream_at: lastDream,
      pending_evolutions_count: pending,
    };
    return this.getSnapshotStats();
  }

  invalidate(): void {
    this.statsCache = null;
    this.enabledCache = null;
    this.explicitSettingsCache = null;
    this.activityCache = null;
  }
}
