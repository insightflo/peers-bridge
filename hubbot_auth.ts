/**
 * HubBot dual-auth & credential store.
 *
 * Design inspired by milind-soni/OpenMausBot (Apache-2.0):
 *   https://github.com/milind-soni/OpenMausBot
 * Copyright (c) 2026 OpenMausBot contributors — Apache License 2.0.
 * See THIRD_PARTY_LICENSES.md for the full attribution.
 *
 * This module only ever launches the *official* vendor CLIs
 * (`codex login --device-auth`, `claude auth login`, `grok login --device-auth`)
 * and parses their allow-listed authorization URLs / user codes. It never
 * scrapes browser cookies or proprietary OAuth intermediates.
 *
 * Licensed under AGPL-3.0 (see LICENSE); the Apache-2.0 design-derived portions
 * remain available under Apache-2.0 as described in THIRD_PARTY_LICENSES.md.
 */

import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomBytes } from "node:crypto";

export type HubBotAuthType = "none" | "api_key" | "subscription";
export type HubBotMode = "autonomous" | "builtin_stage1";
export type HubBotApiStyle = "openai" | "anthropic" | "gemini" | "cli" | "none";

export interface HubBotProviderSpec {
  id: string;
  label: string;
  auth_type: HubBotAuthType;
  api_style: HubBotApiStyle;
  default_base_url: string;
  default_model: string;
  requires_api_key: boolean;
  cli?: string;
  cli_args?: string[];
  supports_paste_code?: boolean;
  allow_hosts?: string[];
  allow_private_http?: boolean;
}

export const HUBBOT_PROVIDERS: readonly HubBotProviderSpec[] = [
  // --- API key & custom providers -----------------------------------------
  {
    id: "openai",
    label: "OpenAI",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.openai.com/v1",
    default_model: "gpt-4.1-mini",
    requires_api_key: true,
  },
  {
    id: "anthropic",
    label: "Anthropic (Claude)",
    auth_type: "api_key",
    api_style: "anthropic",
    default_base_url: "https://api.anthropic.com",
    default_model: "claude-sonnet-4-5",
    requires_api_key: true,
  },
  {
    id: "gemini",
    label: "Google Gemini",
    auth_type: "api_key",
    api_style: "gemini",
    default_base_url: "https://generativelanguage.googleapis.com",
    default_model: "gemini-2.5-flash",
    requires_api_key: true,
  },
  {
    id: "zai",
    label: "Z.AI · GLM Coding Plan",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.z.ai/api/coding/paas/v4",
    default_model: "glm-5.3",
    requires_api_key: true,
  },
  {
    id: "zhipu-bigmodel",
    label: "Zhipu BigModel (CN)",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://open.bigmodel.cn/api/coding/paas/v4",
    default_model: "glm-5.3",
    requires_api_key: true,
  },
  {
    id: "xai",
    label: "xAI (Grok API)",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.x.ai/v1",
    default_model: "grok-4",
    requires_api_key: true,
  },
  {
    id: "deepseek",
    label: "DeepSeek",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.deepseek.com",
    default_model: "deepseek-chat",
    requires_api_key: true,
  },
  {
    id: "moonshot",
    label: "Moonshot (Kimi API)",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.moonshot.ai/v1",
    default_model: "kimi-k2",
    requires_api_key: true,
  },
  {
    id: "kimi-coding",
    label: "Kimi Coding Plan",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.kimi.com/coding/v1",
    default_model: "kimi-for-coding",
    requires_api_key: true,
  },
  {
    id: "qwen-cloud",
    label: "Qwen · DashScope",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
    default_model: "qwen3-coder-plus",
    requires_api_key: true,
  },
  {
    id: "minimax",
    label: "MiniMax",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.minimax.io/v1",
    default_model: "MiniMax-M1",
    requires_api_key: true,
  },
  {
    id: "groq",
    label: "Groq",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.groq.com/openai/v1",
    default_model: "llama-3.3-70b-versatile",
    requires_api_key: true,
  },
  {
    id: "cerebras",
    label: "Cerebras",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://api.cerebras.ai/v1",
    default_model: "llama-3.3-70b",
    requires_api_key: true,
  },
  {
    id: "openrouter",
    label: "OpenRouter",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "https://openrouter.ai/api/v1",
    default_model: "openai/gpt-4.1-mini",
    requires_api_key: true,
  },
  {
    id: "ollama",
    label: "Ollama / Custom OpenAI 호환",
    auth_type: "api_key",
    api_style: "openai",
    default_base_url: "http://127.0.0.1:11434/v1",
    default_model: "llama3.1",
    requires_api_key: false,
    allow_private_http: true,
  },
  {
    id: "anthropic-compat",
    label: "Custom Anthropic 호환",
    auth_type: "api_key",
    api_style: "anthropic",
    default_base_url: "https://api.anthropic.com",
    default_model: "claude-sonnet-4-5",
    requires_api_key: false,
    allow_private_http: true,
  },
  // --- Subscription / OAuth / CLI & OpenCodex gateway providers -----------
  {
    id: "chatgpt-sub",
    label: "ChatGPT 구독 (Codex Device Auth)",
    auth_type: "subscription",
    api_style: "cli",
    default_base_url: "",
    default_model: "gpt-5-codex",
    requires_api_key: false,
    cli: "codex",
    cli_args: ["login", "--device-auth"],
    allow_hosts: ["auth.openai.com", "chatgpt.com"],
  },
  {
    id: "claude-sub",
    label: "Claude 구독 (공식 CLI 로그인)",
    auth_type: "subscription",
    api_style: "cli",
    default_base_url: "",
    default_model: "claude-sonnet-4-5",
    requires_api_key: false,
    cli: "claude",
    cli_args: ["auth", "login"],
    supports_paste_code: true,
    allow_hosts: ["claude.com", "claude.ai", "console.anthropic.com", "platform.claude.com"],
  },
  {
    id: "grok-sub",
    label: "Grok 구독 (Device Auth)",
    auth_type: "subscription",
    api_style: "cli",
    default_base_url: "",
    default_model: "grok-4",
    requires_api_key: false,
    cli: "grok",
    cli_args: ["login", "--device-auth"],
    allow_hosts: ["x.ai", "grok.com", "accounts.x.ai"],
  },
  {
    id: "gemini-sub",
    label: "Gemini 구독 (공식 CLI 로그인)",
    auth_type: "subscription",
    api_style: "cli",
    default_base_url: "",
    default_model: "gemini-2.5-flash",
    requires_api_key: false,
    cli: "gemini",
    allow_hosts: ["accounts.google.com", "oauth2.googleapis.com"],
  },
  {
    id: "ocx-proxy",
    label: "OpenCodex (ocx) 로컬 게이트웨이 (Codex·Claude·Kiro·ZCode·Copilot·Kimi·Antigravity 통합)",
    auth_type: "subscription",
    api_style: "openai",
    default_base_url: "http://127.0.0.1:8080/v1",
    default_model: "glm-zcode/glm-5.3",
    requires_api_key: false,
    allow_private_http: true,
  },
  {
    id: "oauth-bearer",
    label: "OAuth / 구독 토큰 직접 연결 (OpenAI·Z.AI·Kimi·Copilot 등)",
    auth_type: "subscription",
    api_style: "openai",
    default_base_url: "https://api.openai.com/v1",
    default_model: "gpt-4.1-mini",
    requires_api_key: false,
    allow_private_http: true,
  },
];

const PROVIDER_BY_ID = new Map(HUBBOT_PROVIDERS.map((p) => [p.id, p]));

/**
 * Canonical provider ID resolution (opencodex-inspired alias table).
 * UIs, mobile clients and old configs have historically used several spellings;
 * every one of them must resolve to a single canonical catalog entry.
 */
export const HUBBOT_PROVIDER_ALIASES: Readonly<Record<string, string>> = Object.freeze({
  "openai-compat": "ollama",
  "ollama-compat": "ollama",
  custom: "ollama",
  "custom-openai": "ollama",
  litellm: "ollama",
  vllm: "ollama",
  "custom-anthropic": "anthropic-compat",
  "z.ai": "zai",
  glm: "zai",
  "glm-coding": "zai",
  grok: "xai",
  kimi: "kimi-coding",
  qwen: "qwen-cloud",
  dashscope: "qwen-cloud",
  ocx: "ocx-proxy",
  opencodex: "ocx-proxy",
});

export function normalizeHubBotProviderId(id: string): string {
  const raw = (id ?? "").trim();
  if (!raw) return "none";
  const lower = raw.toLowerCase();
  return HUBBOT_PROVIDER_ALIASES[lower] ?? lower;
}

// ---------------------------------------------------------------------------
// Decision model (2-tier router) config primitives
// ---------------------------------------------------------------------------

/**
 * Canonical decision-model modes. `off` is the only default: a hub that never
 * opted in must behave byte-identically to a hub without the feature.
 */
export const HUBBOT_DECISION_MODES = ["off", "shadow", "on"] as const;
export type HubBotDecisionMode = (typeof HUBBOT_DECISION_MODES)[number];
export const HUBBOT_DECISION_MODE_DEFAULT: HubBotDecisionMode = "off";
export const HUBBOT_DECISION_CONFIDENCE_MIN = 0.4;
export const HUBBOT_DECISION_CONFIDENCE_MAX = 0.95;
export const HUBBOT_DECISION_CONFIDENCE_DEFAULT = 0.7;

/** Never throws: unknown/empty values degrade to `"off"`. */
export function normalizeDecisionMode(value: unknown): HubBotDecisionMode {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  return (HUBBOT_DECISION_MODES as readonly string[]).includes(raw)
    ? (raw as HubBotDecisionMode)
    : HUBBOT_DECISION_MODE_DEFAULT;
}

/** Clamps the code-side fast-path threshold into the canonical 0.40..0.95 band. */
export function clampDecisionConfidenceThreshold(value: unknown): number {
  const num = typeof value === "number" ? value : Number(value);
  if (!Number.isFinite(num)) return HUBBOT_DECISION_CONFIDENCE_DEFAULT;
  const rounded = Math.round(num * 100) / 100;
  return Math.min(HUBBOT_DECISION_CONFIDENCE_MAX, Math.max(HUBBOT_DECISION_CONFIDENCE_MIN, rounded));
}

/**
 * Persistence-level slug for a decision provider id. Alias resolution lives in
 * `hubbot_decision.ts` (the catalog owner) so this module never imports it.
 */
export function normalizeDecisionProviderSlug(value: unknown): string {
  const raw = typeof value === "string" ? value.trim().toLowerCase() : "";
  return raw || "none";
}

export const HUBBOT_CONFIG_SETTING_KEY = "hubbot_config";
export const HUBBOT_CREDENTIALS_FILENAME = "hubbot-credentials.json";
export const HUBBOT_AUTH_FLOW_TTL_MS = 10 * 60_000;
// How long /auth/start waits for the CLI to emit its authorization URL / user code.
export const HUBBOT_AUTH_SIGNAL_WAIT_MS = 1_500;
/** Subscription CLI probe results are reusable for 60s (config reads stay fast). */
export const HUBBOT_CLI_PROBE_CACHE_TTL_MS = 60_000;
export const HUBBOT_STALL_THRESHOLD_DEFAULT = 15;
export const HUBBOT_STALL_THRESHOLD_MIN = 5;
export const HUBBOT_STALL_THRESHOLD_MAX = 240;
const REFRESH_MARGIN_MS = 2 * 60_000;

/** Clamps the stall watchdog threshold into the canonical 5..240 minute band. */
export function clampStallThresholdMinutes(value: unknown): number {
  const num = typeof value === "number" ? value : Number(value);
  if (!Number.isFinite(num)) return HUBBOT_STALL_THRESHOLD_DEFAULT;
  return Math.min(HUBBOT_STALL_THRESHOLD_MAX, Math.max(HUBBOT_STALL_THRESHOLD_MIN, Math.round(num)));
}

export function getHubBotProvider(id: string): HubBotProviderSpec | null {
  return PROVIDER_BY_ID.get(normalizeHubBotProviderId(id)) ?? null;
}

export function isSubscriptionProvider(provider: string): boolean {
  const spec = getHubBotProvider(provider);
  return spec?.auth_type === "subscription";
}

export function providerDefaultBaseUrl(provider: string): string {
  return getHubBotProvider(provider)?.default_base_url ?? "";
}

export function providerDefaultModel(provider: string): string {
  return getHubBotProvider(provider)?.default_model ?? "";
}

export interface HubBotSettingStore {
  getSetting(key: string): string | null;
  setSetting(key: string, value: string): void;
  deleteSetting(key: string): void;
  dbPath?: string;
  credentialsPath?: string;
}

export interface HubBotConfig {
  provider: string;
  auth_type: HubBotAuthType;
  model: string;
  base_url: string;
  api_key: string;
  oauth_token: string;
  oauth_refresh_token: string;
  oauth_refresh_url: string;
  confirm_before_action: boolean;
  auto_welcome: boolean;
  proactive_watchdog: boolean;
  stall_threshold_minutes: number;
  system_prompt_extra: string;
  /** 2-tier decision model (additive; `off` by default). */
  decision_mode: HubBotDecisionMode;
  decision_provider: string;
  decision_model: string;
  decision_base_url: string;
  decision_api_key: string;
  decision_confidence_threshold: number;
}

export interface HubBotPublicConfig {
  mode: HubBotMode;
  provider: string;
  auth_type: HubBotAuthType;
  model: string;
  base_url: string;
  has_api_key: boolean;
  api_key_hint: string;
  has_oauth_token: boolean;
  oauth_token_hint: string;
  oauth_refresh_url: string;
  confirm_before_action: boolean;
  auto_welcome: boolean;
  proactive_watchdog: boolean;
  stall_threshold_minutes: number;
  system_prompt_extra: string;
  configured: boolean;
  decision_mode: HubBotDecisionMode;
  /** Always synchronized with `decision_mode !== "off"`. */
  decision_enabled: boolean;
  decision_provider: string;
  decision_model: string;
  decision_base_url: string;
  has_decision_api_key: boolean;
  decision_api_key_hint: string;
  decision_confidence_threshold: number;
}

interface StoredHubBotConfig {
  provider?: string;
  auth_type?: HubBotAuthType;
  model?: string;
  base_url?: string;
  api_key?: string;
  oauth_refresh_url?: string;
  confirm_before_action?: boolean;
  auto_welcome?: boolean;
  proactive_watchdog?: boolean;
  stall_threshold_minutes?: number;
  system_prompt_extra?: string;
  decision_mode?: string;
  decision_provider?: string;
  decision_model?: string;
  decision_base_url?: string;
  decision_api_key?: string;
  decision_confidence_threshold?: number;
}

interface HubBotCredentialsFile {
  version: 1;
  providers: Record<string, {
    oauth_token?: string;
    oauth_refresh_token?: string;
    oauth_refresh_url?: string;
    updated_at?: string;
  }>;
}

const API_KEY_RE = /\b(?:sk|rk|pk|ak|gsk|xai|or)-[A-Za-z0-9_\-]{8,}\b/g;
const BEARER_RE = /\bBearer\s+[A-Za-z0-9._\-]{8,}/gi;

export function maskSecret(secret: string): string {
  const value = (secret ?? "").trim();
  if (!value) return "";
  if (value.length <= 8) return "••••";
  return `${value.slice(0, 4)}••••${value.slice(-4)}`;
}

export function redactSecrets(input: unknown, extraSecrets: string[] = []): string {
  let text = typeof input === "string" ? input : (() => {
    try {
      return JSON.stringify(input);
    } catch {
      return String(input);
    }
  })();
  for (const secret of extraSecrets) {
    const value = (secret ?? "").trim();
    if (value.length >= 4) {
      text = text.split(value).join("***");
    }
  }
  text = text.replace(API_KEY_RE, "***");
  text = text.replace(BEARER_RE, "Bearer ***");
  return text;
}

function credentialsPath(host: HubBotSettingStore): string {
  if (host.credentialsPath) return host.credentialsPath;
  const dbPath = host.dbPath ?? process.env.CLAUDE_PEERS_DB ?? join(process.env.HOME ?? ".", ".claude-peers.db");
  return join(dirname(dbPath), HUBBOT_CREDENTIALS_FILENAME);
}

/**
 * Structured 503-mapped failure for credential/setting persistence.
 * Routes translate this into `{ ok: false, error: code, message }` so clients
 * see a retryable "store unavailable" state instead of an opaque 500.
 */
export class HubBotStoreError extends Error {
  readonly code = "hubbot_store_unavailable";
  readonly status = 503;

  constructor(message: string) {
    super(message);
    this.name = "HubBotStoreError";
  }
}

/**
 * Defensive string coercion for values hydrated from SQLite/JSON storage:
 * a corrupted (non-string) field must never throw on `.trim()`.
 */
export function asTrimmedString(value: unknown, fallback = ""): string {
  return typeof value === "string" ? value.trim() : fallback;
}

export class HubBotCredentialStore {
  // mtime+size cache (same pattern as broker bundleHashCache): repeated
  // loadHubBotConfig() calls during snapshots avoid readFileSync + JSON.parse.
  private cache: { exists: boolean; mtimeMs: number; size: number; at: number; data: HubBotCredentialsFile } | null = null;

  constructor(private readonly path: string) {}

  private static empty(): HubBotCredentialsFile {
    return { version: 1, providers: {} };
  }

  read(): HubBotCredentialsFile {
    const cached = this.cache;
    try {
      const stat = statSync(this.path);
      if (cached && cached.exists && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size) {
        return cached.data;
      }
      const parsed = JSON.parse(readFileSync(this.path, "utf-8")) as HubBotCredentialsFile;
      const data = !parsed || typeof parsed !== "object" || !parsed.providers
        ? HubBotCredentialStore.empty()
        : { version: 1, providers: parsed.providers };
      this.cache = { exists: true, mtimeMs: stat.mtimeMs, size: stat.size, at: Date.now(), data };
      return data;
    } catch {
      // Missing/unreadable file: keep a 1s negative cache so snapshot reads are
      // cheap, but never hide a file created out-of-band for long.
      if (cached && !cached.exists && Date.now() - cached.at < 1000) return cached.data;
      const data = HubBotCredentialStore.empty();
      this.cache = { exists: false, mtimeMs: 0, size: 0, at: Date.now(), data };
      return data;
    }
  }

  write(data: HubBotCredentialsFile): void {
    const dir = dirname(this.path);
    try {
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      chmodSync(dir, 0o700);
    } catch { /* Best effort: some PaaS mounts reject chmod. */ }
    const tmp = `${this.path}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
    try {
      writeFileSync(tmp, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600 });
      try { chmodSync(tmp, 0o600); } catch { /* ignore */ }
      renameSync(tmp, this.path);
      try { chmodSync(this.path, 0o600); } catch { /* ignore */ }
    } catch {
      try { if (existsSync(tmp)) unlinkSync(tmp); } catch { /* best effort */ }
      throw new HubBotStoreError("허브봇 인증 정보 저장에 실패했습니다.");
    }
    this.cache = null;
  }

  getProvider(provider: string): { oauth_token?: string; oauth_refresh_token?: string; oauth_refresh_url?: string } {
    return this.read().providers[provider] ?? {};
  }

  setProvider(provider: string, value: { oauth_token?: string; oauth_refresh_token?: string; oauth_refresh_url?: string }): void {
    const data = this.read();
    data.providers[provider] = {
      ...(value.oauth_token ? { oauth_token: value.oauth_token } : {}),
      ...(value.oauth_refresh_token ? { oauth_refresh_token: value.oauth_refresh_token } : {}),
      ...(value.oauth_refresh_url ? { oauth_refresh_url: value.oauth_refresh_url } : {}),
      updated_at: new Date().toISOString(),
    };
    this.write(data);
  }

  deleteProvider(provider: string): void {
    const data = this.read();
    if (!(provider in data.providers)) return;
    delete data.providers[provider];
    this.write(data);
  }

  clear(): void {
    this.cache = null;
    try {
      if (existsSync(this.path)) unlinkSync(this.path);
    } catch { /* ignore */ }
  }
}

export function hubBotCredentialStoreFor(host: HubBotSettingStore): HubBotCredentialStore {
  return new HubBotCredentialStore(credentialsPath(host));
}

function readStoredConfig(host: HubBotSettingStore): StoredHubBotConfig {
  try {
    const raw = host.getSetting(HUBBOT_CONFIG_SETTING_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as StoredHubBotConfig;
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

function normalizeAuthType(value: unknown): HubBotAuthType | null {
  return value === "none" || value === "api_key" || value === "subscription" ? value : null;
}

export function loadHubBotConfig(host: HubBotSettingStore): HubBotConfig {
  const env = process.env;
  const stored = readStoredConfig(host);
  const storedCreds = hubBotCredentialStoreFor(host).read().providers;
  const provider = normalizeHubBotProviderId(
    asTrimmedString(stored.provider ?? env.HUBBOT_PROVIDER, "none") || "none",
  );
  const spec = getHubBotProvider(provider);
  const authType = normalizeAuthType(stored.auth_type)
    ?? normalizeAuthType(env.HUBBOT_AUTH_TYPE)
    ?? spec?.auth_type
    ?? "none";
  const defaultBase = spec?.default_base_url ?? "";
  const defaultModel = spec?.default_model ?? "";
  const cred = storedCreds[provider] ?? {};
  const oauthToken = asTrimmedString(
    cred.oauth_token ?? (provider === "oauth-bearer" ? env.HUBBOT_OAUTH_TOKEN : ""),
  );
  const oauthRefreshToken = asTrimmedString(
    cred.oauth_refresh_token ?? (provider === "oauth-bearer" ? env.HUBBOT_OAUTH_REFRESH_TOKEN : ""),
  );
  return {
    provider,
    auth_type: provider === "none" ? "none" : authType,
    model: asTrimmedString(stored.model ?? env.HUBBOT_MODEL, defaultModel),
    base_url: normalizeHubBotBaseUrl(asTrimmedString(stored.base_url ?? env.HUBBOT_BASE_URL, defaultBase)),
    api_key: asTrimmedString(stored.api_key ?? env.HUBBOT_API_KEY),
    oauth_token: oauthToken,
    oauth_refresh_token: oauthRefreshToken,
    oauth_refresh_url: asTrimmedString(stored.oauth_refresh_url ?? cred.oauth_refresh_url),
    confirm_before_action: stored.confirm_before_action !== false,
    auto_welcome: stored.auto_welcome !== false,
    proactive_watchdog: stored.proactive_watchdog !== false,
    stall_threshold_minutes: clampStallThresholdMinutes(
      stored.stall_threshold_minutes ?? env.HUBBOT_STALL_THRESHOLD_MINUTES,
    ),
    system_prompt_extra: asTrimmedString(stored.system_prompt_extra).slice(0, 4000),
    decision_mode: normalizeDecisionMode(stored.decision_mode),
    decision_provider: normalizeDecisionProviderSlug(stored.decision_provider),
    decision_model: asTrimmedString(stored.decision_model).slice(0, 120),
    decision_base_url: normalizeHubBotBaseUrl(asTrimmedString(stored.decision_base_url)),
    decision_api_key: asTrimmedString(stored.decision_api_key),
    decision_confidence_threshold: clampDecisionConfidenceThreshold(stored.decision_confidence_threshold),
  };
}

export function saveHubBotConfig(host: HubBotSettingStore, patch: Partial<HubBotConfig> & {
  clear_api_key?: boolean;
  clear_oauth_token?: boolean;
  clear_decision_api_key?: boolean;
}): HubBotConfig {
  const current = loadHubBotConfig(host);
  const next: HubBotConfig = {
    ...current,
    ...(typeof patch.provider === "string" ? { provider: normalizeHubBotProviderId(patch.provider) } : {}),
    ...(typeof patch.auth_type === "string" ? { auth_type: patch.auth_type } : {}),
    ...(typeof patch.model === "string" ? { model: patch.model.trim() } : {}),
    ...(typeof patch.base_url === "string" ? { base_url: normalizeHubBotBaseUrl(patch.base_url) } : {}),
    ...(typeof patch.oauth_refresh_url === "string" ? { oauth_refresh_url: patch.oauth_refresh_url.trim() } : {}),
    ...(typeof patch.confirm_before_action === "boolean" ? { confirm_before_action: patch.confirm_before_action } : {}),
    ...(typeof patch.auto_welcome === "boolean" ? { auto_welcome: patch.auto_welcome } : {}),
    ...(typeof patch.proactive_watchdog === "boolean" ? { proactive_watchdog: patch.proactive_watchdog } : {}),
    ...(patch.stall_threshold_minutes !== undefined
      ? { stall_threshold_minutes: clampStallThresholdMinutes(patch.stall_threshold_minutes) }
      : {}),
    ...(typeof patch.system_prompt_extra === "string"
      ? { system_prompt_extra: patch.system_prompt_extra.trim().slice(0, 4000) }
      : {}),
    // Additive 2-tier decision model fields (independent of the main brain).
    ...(patch.decision_mode !== undefined ? { decision_mode: normalizeDecisionMode(patch.decision_mode) } : {}),
    ...(typeof patch.decision_provider === "string"
      ? { decision_provider: normalizeDecisionProviderSlug(patch.decision_provider) }
      : {}),
    ...(typeof patch.decision_model === "string" ? { decision_model: patch.decision_model.trim().slice(0, 120) } : {}),
    ...(typeof patch.decision_base_url === "string"
      ? { decision_base_url: normalizeHubBotBaseUrl(patch.decision_base_url) }
      : {}),
    ...(patch.decision_confidence_threshold !== undefined
      ? { decision_confidence_threshold: clampDecisionConfidenceThreshold(patch.decision_confidence_threshold) }
      : {}),
  };
  if (typeof patch.decision_api_key === "string" && patch.decision_api_key.trim()) {
    next.decision_api_key = patch.decision_api_key.trim();
  }
  if (patch.clear_decision_api_key) next.decision_api_key = "";
  // Switching decision providers must never forward the previous provider's key
  // (a stale cloud key sent to a local endpoint would be a credential leak).
  const requestedDecisionProvider = typeof patch.decision_provider === "string"
    ? normalizeDecisionProviderSlug(patch.decision_provider)
    : "";
  if (
    requestedDecisionProvider
    && requestedDecisionProvider !== current.decision_provider
    && !(typeof patch.decision_api_key === "string" && patch.decision_api_key.trim())
  ) {
    next.decision_api_key = "";
  }
  if (next.decision_provider === "none") {
    // A disabled decision tier keeps no stale model/base/key material.
    next.decision_provider = "none";
    next.decision_model = "";
    next.decision_base_url = "";
    next.decision_api_key = "";
  }
  const spec = getHubBotProvider(next.provider);
  if (!spec || next.provider === "none") {
    next.provider = "none";
    next.auth_type = "none";
    next.model = "";
    next.base_url = "";
    next.api_key = "";
  } else {
    next.auth_type = spec.auth_type;
    if (!next.model) next.model = spec.default_model;
    if (!next.base_url) next.base_url = spec.default_base_url;
    next.base_url = normalizeHubBotBaseUrl(next.base_url);
    if (typeof patch.api_key === "string" && patch.api_key.trim()) {
      next.api_key = patch.api_key.trim();
    }
    if (patch.clear_api_key) next.api_key = "";
  }
  if (next.auth_type !== "subscription") {
    // API-key providers still keep their key in hub_settings, but never stale OAuth material.
    if (patch.clear_oauth_token) next.oauth_token = "";
  }
  const store = hubBotCredentialStoreFor(host);
  if (next.auth_type === "subscription") {
    const existing = store.getProvider(next.provider);
    const oauthToken = patch.clear_oauth_token
      ? ""
      : (typeof patch.oauth_token === "string" && patch.oauth_token.trim()
        ? patch.oauth_token.trim()
        : (patch.provider && patch.provider !== current.provider ? "" : existing.oauth_token ?? current.oauth_token));
    const refreshToken = patch.clear_oauth_token
      ? ""
      : (typeof patch.oauth_refresh_token === "string" && patch.oauth_refresh_token.trim()
        ? patch.oauth_refresh_token.trim()
        : existing.oauth_refresh_token ?? current.oauth_refresh_token);
    if (oauthToken || refreshToken) {
      store.setProvider(next.provider, {
        oauth_token: oauthToken,
        oauth_refresh_token: refreshToken,
        oauth_refresh_url: next.oauth_refresh_url,
      });
    }
    next.oauth_token = oauthToken;
    next.oauth_refresh_token = refreshToken;
  } else {
    store.deleteProvider(next.provider);
    next.oauth_token = "";
    next.oauth_refresh_token = "";
    next.oauth_refresh_url = "";
  }
  const stored: StoredHubBotConfig = {
    provider: next.provider,
    auth_type: next.auth_type,
    model: next.model,
    base_url: next.base_url,
    ...(next.auth_type === "api_key" && next.api_key ? { api_key: next.api_key } : {}),
    oauth_refresh_url: next.oauth_refresh_url,
    confirm_before_action: next.confirm_before_action,
    auto_welcome: next.auto_welcome,
    proactive_watchdog: next.proactive_watchdog,
    stall_threshold_minutes: clampStallThresholdMinutes(next.stall_threshold_minutes),
    system_prompt_extra: next.system_prompt_extra,
    decision_mode: normalizeDecisionMode(next.decision_mode),
    decision_provider: normalizeDecisionProviderSlug(next.decision_provider),
    decision_model: next.decision_model,
    decision_base_url: normalizeHubBotBaseUrl(next.decision_base_url),
    ...(next.decision_api_key ? { decision_api_key: next.decision_api_key } : {}),
    decision_confidence_threshold: clampDecisionConfidenceThreshold(next.decision_confidence_threshold),
  };
  host.setSetting(HUBBOT_CONFIG_SETTING_KEY, JSON.stringify(stored));
  return next;
}

export function deleteHubBotConfig(host: HubBotSettingStore): void {
  const current = loadHubBotConfig(host);
  // Removing the config blob also clears the additive decision-model fields
  // (mode/provider/model/base/key), so `DELETE` is a clean, fully reversible reset.
  host.deleteSetting(HUBBOT_CONFIG_SETTING_KEY);
  const store = hubBotCredentialStoreFor(host);
  if (current.provider && current.provider !== "none") store.deleteProvider(current.provider);
  store.deleteProvider("oauth-bearer");
}

export function deriveHubBotMode(config: HubBotConfig): HubBotMode {
  if (!config.provider || config.provider === "none") return "builtin_stage1";
  const spec = getHubBotProvider(config.provider);
  if (!spec) return "builtin_stage1";
  if (spec.auth_type === "subscription") {
    // Keyless local gateways (ocx-proxy) and OAuth-bearer endpoints authenticate
    // through their base_url/token, so a pasted base_url alone is autonomous.
    if (spec.api_style === "cli") return "autonomous";
    if (!spec.requires_api_key) return (config.oauth_token || config.base_url) ? "autonomous" : "builtin_stage1";
    return config.oauth_token ? "autonomous" : "builtin_stage1";
  }
  if (spec.auth_type === "api_key") {
    if (spec.requires_api_key) return config.api_key ? "autonomous" : "builtin_stage1";
    return config.api_key || config.base_url ? "autonomous" : "builtin_stage1";
  }
  return "builtin_stage1";
}

export function publicHubBotConfig(host: HubBotSettingStore): HubBotPublicConfig {
  const config = loadHubBotConfig(host);
  const mode = deriveHubBotMode(config);
  // `configured` must mean "actually usable right now". An auto-populated
  // default base_url is NOT a credential (e.g. zai without an api_key).
  const configured = mode === "autonomous";
  return {
    mode,
    provider: config.provider,
    auth_type: config.auth_type,
    model: config.model,
    base_url: config.base_url,
    has_api_key: Boolean(config.api_key),
    api_key_hint: maskSecret(config.api_key),
    has_oauth_token: Boolean(config.oauth_token),
    oauth_token_hint: maskSecret(config.oauth_token),
    oauth_refresh_url: config.oauth_refresh_url,
    confirm_before_action: config.confirm_before_action,
    auto_welcome: config.auto_welcome,
    proactive_watchdog: config.proactive_watchdog,
    stall_threshold_minutes: config.stall_threshold_minutes,
    system_prompt_extra: config.system_prompt_extra,
    configured,
    decision_mode: config.decision_mode,
    decision_enabled: config.decision_mode !== "off",
    decision_provider: config.decision_provider,
    decision_model: config.decision_model,
    decision_base_url: config.decision_base_url,
    has_decision_api_key: Boolean(config.decision_api_key),
    decision_api_key_hint: maskSecret(config.decision_api_key),
    decision_confidence_threshold: config.decision_confidence_threshold,
  };
}

export function publicHubBotProviders(): Array<Record<string, unknown>> {
  return HUBBOT_PROVIDERS.map((p) => ({
    id: p.id,
    label: p.label,
    auth_type: p.auth_type,
    api_style: p.api_style,
    default_base_url: p.default_base_url,
    default_model: p.default_model,
    requires_api_key: p.requires_api_key,
    cli: p.cli ?? null,
    supports_paste_code: Boolean(p.supports_paste_code),
    allow_hosts: p.allow_hosts ?? [],
    allow_private_http: Boolean(p.allow_private_http),
  }));
}

// ---------------------------------------------------------------------------
// SSRF-safe URL validation
// ---------------------------------------------------------------------------

/**
 * Normalizes a HubBot base URL without ever touching the hostname:
 * - trims whitespace and trailing slashes
 * - strips an exact trailing `/chat/completions` or `/messages` path suffix
 *   (users routinely paste the full endpoint instead of the API base)
 * - preserves `/v1`, `/v4`, `/v3`, `/coding/v1`, ... exactly as entered.
 */
export function normalizeHubBotBaseUrl(raw: string): string {
  let value = (raw ?? "").trim();
  if (!value) return "";
  value = value.replace(/\/+$/, "");
  value = value.replace(/\/(chat\/completions|messages)$/i, "");
  value = value.replace(/\/+$/, "");
  return value;
}

function isLoopbackHostname(hostname: string): boolean {
  const h = hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");
  return h === "127.0.0.1" || h === "localhost" || h === "::1" || /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(h);
}

function isCloudMetadataOrLinkLocalHost(hostname: string): boolean {
  const h = hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (!h) return false;
  if (h === "metadata" || h === "metadata.google.internal") return true;
  if (h === "0.0.0.0" || h === "::") return true;
  if (h === "fd00:ec2::254") return true;
  if (/^fe80:/.test(h)) return true;
  if (/^169\.254\./.test(h)) return true;
  return false;
}

function isPrivateIPv4(host: string): boolean {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
  if (!m) return false;
  const octets = m.slice(1).map(Number);
  if (octets.some((n) => n < 0 || n > 255)) return true;
  const [a, b] = octets;
  if (a === 10 || a === 0) return true;
  if (a === 127) return false; // explicit loopback is handled separately
  if (a === 169 && b === 254) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  if (a === 100 && b >= 64 && b <= 127) return true;
  return false;
}

function isPrivateLanHost(host: string): boolean {
  if (isPrivateIPv4(host)) return true;
  return host === "host.docker.internal" || host.endsWith(".local");
}

export interface HubBotUrlValidation {
  ok: boolean;
  url?: string;
  error?: string;
}

export function validateHubBotUrl(
  raw: string,
  opts: { optional?: boolean; provider?: string; allow_private_http?: boolean } = {},
): HubBotUrlValidation {
  const value = normalizeHubBotBaseUrl(raw);
  if (!value) return opts.optional ? { ok: true, url: "" } : { ok: false, error: "base_url is required" };
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    return { ok: false, error: "base_url must be a valid URL" };
  }
  if (parsed.username || parsed.password) return { ok: false, error: "base_url must not contain credentials" };
  // SECURITY (ordering matters): scheme + cloud metadata / link-local / unspecified
  // hosts are rejected FIRST and unconditionally, BEFORE any allow_private_http
  // evaluation, so no provider flag can ever whitelist a metadata endpoint.
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return { ok: false, error: "base_url scheme is not allowed" };
  }
  const host = parsed.hostname.trim().toLowerCase();
  if (!host) return { ok: false, error: "base_url must include a host" };
  if (isCloudMetadataOrLinkLocalHost(host)) {
    return { ok: false, error: "base_url must not target a cloud metadata or link-local endpoint" };
  }
  if (parsed.protocol === "https:") {
    if (isPrivateIPv4(host) || host === "0.0.0.0") {
      return { ok: false, error: "base_url must not target a private network address" };
    }
    return { ok: true, url: value };
  }
  // http:// — loopback is always fine for local development, everything else
  // requires an explicit provider opt-in (`allow_private_http: true`).
  if (isLoopbackHostname(host)) return { ok: true, url: value };
  const spec = getHubBotProvider(opts.provider ?? "");
  const allowPrivate = opts.allow_private_http ?? Boolean(spec?.allow_private_http);
  if (!allowPrivate) {
    return { ok: false, error: "http:// base_url is only allowed for loopback (127.0.0.1 / localhost / [::1]) or local/compatible providers" };
  }
  if (isPrivateLanHost(host)) return { ok: true, url: value };
  return { ok: false, error: "http:// base_url must target a loopback, private LAN or Docker host" };
}

// ---------------------------------------------------------------------------
// CLI probing and subscription auth flows
// ---------------------------------------------------------------------------

export interface HubBotCliStatus {
  installed: boolean;
  logged_in: boolean;
  detail: string;
}

export interface HubBotSubscriptionClis {
  codex: HubBotCliStatus;
  claude: HubBotCliStatus;
  grok: HubBotCliStatus;
}

export type HubBotFlowPhase = "waiting" | "succeeded" | "failed" | "cancelled" | "expired";

export interface HubBotAuthFlow {
  flow_id: string;
  provider: string;
  phase: HubBotFlowPhase;
  authorization_url: string | null;
  user_code: string | null;
  accepts_code_paste: boolean;
  cli_installed: boolean;
  message: string;
  started_at: string;
  expires_at: string;
}

interface ActiveFlow extends HubBotAuthFlow {
  process?: ReturnType<typeof Bun.spawn>;
  stdin?: { write(data: string): void; flush?: () => void; end?: () => void };
  timer?: ReturnType<typeof setTimeout>;
  done: boolean;
}

function stripAnsi(line: string): string {
  return line
    .replace(/\x1B\[[0-?]*[ -/]*[@-~]/g, "")
    .replace(/\x1B\][^\x07]*(?:\x07|\x1B\\)/g, "")
    .replace(/\r/g, "");
}

function extractAllowListedUrl(text: string, allowHosts: string[]): string | null {
  const matches = text.match(/https?:\/\/[^\s<>"'`]+/g) ?? [];
  for (const raw of matches) {
    const cleaned = raw.replace(/[),.;\]]+$/g, "");
    try {
      const parsed = new URL(cleaned);
      if (parsed.protocol !== "https:") continue;
      const host = parsed.hostname.toLowerCase();
      const allowed = allowHosts.some((entry) => {
        const h = entry.toLowerCase();
        return host === h || host.endsWith(`.${h}`);
      });
      if (allowed) return cleaned;
    } catch { /* ignore malformed URL */ }
  }
  return null;
}

function extractUserCode(text: string): string | null {
  const patterns = [
    /(?:enter|use|submit)?\s*(?:the\s+)?(?:user\s*)?code[^A-Za-z0-9]{0,8}([A-Z0-9]{4,}(?:-[A-Z0-9]{4,})*)/i,
    /\b([A-Z0-9]{4,8}-[A-Z0-9]{4,8})\b/,
    /(?:코드)[^A-Za-z0-9]{0,8}([A-Za-z0-9-]{4,})/,
  ];
  for (const re of patterns) {
    const m = re.exec(text);
    if (m && m[1]) return m[1].trim();
  }
  return null;
}

function sanitizePastedCode(code: string): string {
  return (code ?? "")
    .replace(/[\x00-\x1f\x7f]+/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 512);
}

async function collectProcess(proc: ReturnType<typeof Bun.spawn>, timeoutMs: number, signal?: AbortSignal): Promise<{
  code: number | null;
  stdout: string;
  stderr: string;
  timedOut: boolean;
}> {
  let timedOut = false;
  const stdoutPromise = (async () => {
    try { return await new Response(proc.stdout as ReadableStream<Uint8Array>).text(); } catch { return ""; }
  })();
  const stderrPromise = (async () => {
    try { return await new Response(proc.stderr as ReadableStream<Uint8Array>).text(); } catch { return ""; }
  })();
  const timer = setTimeout(() => {
    timedOut = true;
    try { proc.kill("SIGKILL"); } catch { /* ignore */ }
  }, timeoutMs);
  const onAbort = () => {
    try { proc.kill("SIGKILL"); } catch { /* ignore */ }
  };
  if (signal) {
    if (signal.aborted) onAbort();
    else signal.addEventListener("abort", onAbort, { once: true });
  }
  let code: number | null = null;
  try {
    code = await proc.exited;
  } catch {
    code = null;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", onAbort);
  }
  const [stdout, stderr] = await Promise.all([stdoutPromise, stderrPromise]);
  return { code, stdout, stderr, timedOut };
}

function mockCliStatuses(): HubBotSubscriptionClis | null {
  const raw = (process.env.HUBBOT_CLI_PROBE_MOCK ?? "").trim();
  if (!raw) return null;
  if (raw === "1" || raw === "true") {
    const missing = { installed: false, logged_in: false, detail: "CLI 미설치" };
    return { codex: { ...missing }, claude: { ...missing }, grok: { ...missing } };
  }
  try {
    const parsed = JSON.parse(raw) as Partial<HubBotSubscriptionClis>;
    const fallback = { installed: false, logged_in: false, detail: "CLI 미설치" };
    return {
      codex: { ...fallback, ...(parsed.codex ?? {}) },
      claude: { ...fallback, ...(parsed.claude ?? {}) },
      grok: { ...fallback, ...(parsed.grok ?? {}) },
    };
  } catch {
    return null;
  }
}

function authFileExists(...candidates: string[]): boolean {
  const home = process.env.HOME ?? "";
  return candidates.some((name) => {
    try { return existsSync(join(home, name)); } catch { return false; }
  });
}

export class HubBotAuthController {
  readonly store: HubBotCredentialStore;
  private flows = new Map<string, ActiveFlow>();
  private probeCache: { at: number; value: HubBotSubscriptionClis } | null = null;

  constructor(private readonly host: HubBotSettingStore) {
    this.store = hubBotCredentialStoreFor(host);
  }

  private nowIso(): string {
    return new Date().toISOString();
  }

  private publicFlow(flow: ActiveFlow): HubBotAuthFlow {
    return {
      flow_id: flow.flow_id,
      provider: flow.provider,
      phase: flow.phase,
      authorization_url: flow.authorization_url,
      user_code: flow.user_code,
      accepts_code_paste: flow.accepts_code_paste,
      cli_installed: flow.cli_installed,
      message: flow.message,
      started_at: flow.started_at,
      expires_at: flow.expires_at,
    };
  }

  private expireStale(): void {
    const now = Date.now();
    for (const flow of this.flows.values()) {
      if (flow.done) continue;
      if (Date.parse(flow.expires_at) <= now) {
        this.finishFlow(flow, "expired", "인증 대기 시간(10분)이 만료되었습니다. 다시 시작해 주세요.");
      }
    }
  }

  private finishFlow(flow: ActiveFlow, phase: HubBotFlowPhase, message: string): void {
    if (flow.done) return;
    flow.done = true;
    flow.phase = phase;
    flow.message = message;
    if (flow.timer) {
      clearTimeout(flow.timer);
      flow.timer = undefined;
    }
    if (phase !== "waiting") {
      try { flow.process?.kill("SIGTERM"); } catch { /* ignore */ }
    }
  }

  async probeSubscriptionClis(force = false): Promise<HubBotSubscriptionClis> {
    const mocked = mockCliStatuses();
    if (mocked) return mocked;
    if (!force && this.probeCache && Date.now() - this.probeCache.at < HUBBOT_CLI_PROBE_CACHE_TTL_MS) return this.probeCache.value;
    const [codex, claude, grok] = await Promise.all([
      this.probeOne("codex", ["--version"], ["login", "status", "--json"], [".codex/auth.json"]),
      this.probeOne("claude", ["--version"], ["auth", "status", "--json"], [".claude/.credentials.json", ".claude.json"]),
      this.probeOne("grok", ["--version"], ["auth", "status", "--json"], [".grok/auth.json", ".config/grok/auth.json"]),
    ]);
    const value: HubBotSubscriptionClis = { codex, claude, grok };
    this.probeCache = { at: Date.now(), value };
    return value;
  }

  private async probeOne(
    binary: string,
    versionArgs: string[],
    loginArgs: string[],
    authFiles: string[],
  ): Promise<HubBotCliStatus> {
    let installed = false;
    let detail = "CLI 미설치";
    try {
      const proc = Bun.spawn([binary, ...versionArgs], { stdout: "pipe", stderr: "pipe", env: process.env });
      const result = await collectProcess(proc, 2500);
      installed = result.code === 0 && !result.timedOut;
      if (installed) detail = "CLI 설치됨 · 로그인 확인 필요";
    } catch {
      return { installed: false, logged_in: false, detail: "CLI 미설치" };
    }
    if (!installed) return { installed: false, logged_in: false, detail };
    if (authFileExists(...authFiles)) {
      return { installed: true, logged_in: true, detail: "설치됨 · 로그인됨" };
    }
    try {
      const proc = Bun.spawn([binary, ...loginArgs], { stdout: "pipe", stderr: "pipe", env: process.env });
      const result = await collectProcess(proc, 2500);
      const combined = stripAnsi(`${result.stdout}\n${result.stderr}`).trim();
      let loggedIn = result.code === 0 && !result.timedOut;
      try {
        const parsed = JSON.parse(result.stdout.trim()) as Record<string, unknown>;
        const flag = parsed.logged_in ?? parsed.loggedIn ?? parsed.authenticated;
        if (typeof flag === "boolean") loggedIn = flag;
        const status = String(parsed.status ?? "").toLowerCase();
        if (status) loggedIn = status === "logged_in" || status === "authenticated" || status === "ok";
      } catch { /* non-JSON CLI output */ }
      if (/not logged in|로그인 필요|unauthenticated/i.test(combined)) loggedIn = false;
      return {
        installed: true,
        logged_in: loggedIn,
        detail: loggedIn ? "설치됨 · 로그인됨" : `설치됨 · 로그인 필요${combined ? ` (${combined.slice(0, 80)})` : ""}`,
      };
    } catch {
      return { installed: true, logged_in: false, detail: "설치됨 · 로그인 확인 실패" };
    }
  }

  async startAuthFlow(provider: string): Promise<{ ok: boolean; flow: HubBotAuthFlow | null; subscription_clis?: HubBotSubscriptionClis; error?: string }> {
    this.expireStale();
    const spec = getHubBotProvider(provider);
    if (!spec || spec.auth_type !== "subscription" || spec.api_style !== "cli" || !spec.cli) {
      return { ok: false, flow: null, error: "이 제공업체는 구독 CLI 로그인을 지원하지 않습니다." };
    }
    for (const existing of this.flows.values()) {
      if (existing.provider === provider && !existing.done) {
        this.finishFlow(existing, "cancelled", "새 로그인을 시작해 기존 흐름을 종료했습니다.");
      }
    }
    const started = Date.now();
    const flow: ActiveFlow = {
      flow_id: randomBytes(12).toString("hex"),
      provider,
      phase: "waiting",
      authorization_url: null,
      user_code: null,
      accepts_code_paste: Boolean(spec.supports_paste_code),
      cli_installed: true,
      message: `${spec.label} 로그인을 시작하는 중…`,
      started_at: new Date(started).toISOString(),
      expires_at: new Date(started + HUBBOT_AUTH_FLOW_TTL_MS).toISOString(),
      done: false,
    };
    this.flows.set(flow.flow_id, flow);

    let proc: ReturnType<typeof Bun.spawn>;
    try {
      proc = Bun.spawn([spec.cli, ...(spec.cli_args ?? [])], {
        stdin: "pipe",
        stdout: "pipe",
        stderr: "pipe",
        env: { ...process.env, CI: process.env.CI ?? "1", NO_COLOR: "1" },
      });
    } catch (error) {
      flow.cli_installed = false;
      this.finishFlow(flow, "failed", `${spec.cli} CLI를 찾을 수 없습니다. 먼저 공식 CLI를 설치해 주세요.`);
      return { ok: false, flow: this.publicFlow(flow), error: flow.message };
    }
    flow.process = proc;
    const stdin = (proc.stdin ?? null) as ActiveFlow["stdin"];
    if (stdin && typeof (stdin as unknown as { write?: unknown }).write === "function") flow.stdin = stdin;

    const allowHosts = spec.allow_hosts ?? [];
    const consume = (stream: ReadableStream<Uint8Array> | number | undefined) => {
      if (!stream || typeof stream === "number") return;
      const reader = stream.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      const pump = async () => {
        try {
          while (true) {
            const { value, done } = await reader.read();
            if (done) break;
            buffer += decoder.decode(value, { stream: true });
            const lines = buffer.split("\n");
            buffer = lines.pop() ?? "";
            for (const rawLine of lines) {
              const line = stripAnsi(rawLine).trim();
              if (!line) continue;
              if (!flow.authorization_url) {
                const url = extractAllowListedUrl(line, allowHosts);
                if (url) flow.authorization_url = url;
              }
              if (!flow.user_code) {
                const code = extractUserCode(line);
                if (code) flow.user_code = code;
              }
              if (flow.authorization_url || flow.user_code) {
                flow.message = flow.accepts_code_paste
                  ? "브라우저에서 로그인한 뒤 표시되는 코드를 붙여넣어 주세요."
                  : "브라우저에서 표시된 코드를 입력해 로그인을 완료해 주세요.";
              }
            }
          }
          const tail = stripAnsi(buffer).trim();
          if (tail) {
            if (!flow.authorization_url) {
              const url = extractAllowListedUrl(tail, allowHosts);
              if (url) flow.authorization_url = url;
            }
            if (!flow.user_code) {
              const code = extractUserCode(tail);
              if (code) flow.user_code = code;
            }
          }
        } catch { /* stream closed */ }
      };
      void pump();
    };
    consume(proc.stdout as ReadableStream<Uint8Array>);
    consume(proc.stderr as ReadableStream<Uint8Array>);

    // Give the CLI a brief moment to print the authorization URL / user code so
    // the initial /auth/start response already carries them.
    const signalDeadline = Date.now() + HUBBOT_AUTH_SIGNAL_WAIT_MS;
    while (Date.now() < signalDeadline) {
      if (flow.done) break;
      const hasUrl = Boolean(flow.authorization_url);
      const hasCode = Boolean(flow.user_code) || flow.accepts_code_paste;
      if (hasUrl && hasCode) break;
      await Bun.sleep(25);
    }

    void (async () => {
      let code: number | null = null;
      try { code = await proc.exited; } catch { code = null; }
      if (flow.done) return;
      if (code === 0) {
        this.finishFlow(flow, "succeeded", `${spec.label} 로그인 완료! HubBot이 AI 자율 모드로 전환됩니다.`);
        const config = loadHubBotConfig(this.host);
        const nextModel = config.model || spec.default_model;
        hostSetConfig(this.host, {
          provider,
          auth_type: "subscription",
          model: nextModel,
          base_url: config.base_url || spec.default_base_url,
          confirm_before_action: config.confirm_before_action,
          auto_welcome: config.auto_welcome,
          system_prompt_extra: config.system_prompt_extra,
        });
        this.probeCache = null;
      } else {
        this.finishFlow(flow, "failed", `${spec.label} 로그인이 완료되지 않았습니다 (exit ${code ?? "?"}).`);
      }
    })();

    return { ok: true, flow: this.publicFlow(flow) };
  }

  async getAuthStatus(flowId?: string, forceProbe = false): Promise<{
    flow: HubBotAuthFlow | null;
    subscription_clis: HubBotSubscriptionClis;
    active_flows: HubBotAuthFlow[];
  }> {
    this.expireStale();
    // Reads reuse the cached probe unless the caller explicitly asks to refresh.
    const clis = await this.probeSubscriptionClis(forceProbe);
    const all = Array.from(this.flows.values())
      .sort((a, b) => Date.parse(b.started_at) - Date.parse(a.started_at))
      .map((flow) => this.publicFlow(flow));
    let flow: HubBotAuthFlow | null = null;
    if (flowId) {
      const found = this.flows.get(flowId);
      flow = found ? this.publicFlow(found) : null;
    } else {
      flow = all.find((f) => f.phase === "waiting") ?? all[0] ?? null;
    }
    return { flow, subscription_clis: clis, active_flows: all.filter((f) => f.phase === "waiting") };
  }

  submitAuthCode(flowId: string, code: string): { ok: boolean; flow: HubBotAuthFlow | null; error?: string } {
    this.expireStale();
    const flow = this.flows.get((flowId ?? "").trim());
    if (!flow) return { ok: false, flow: null, error: "인증 흐름을 찾을 수 없습니다." };
    if (flow.phase !== "waiting") return { ok: false, flow: this.publicFlow(flow), error: "대기 중인 인증 흐름이 아닙니다." };
    if (!flow.accepts_code_paste || !flow.stdin) {
      return { ok: false, flow: this.publicFlow(flow), error: "이 인증 방식은 코드 붙여넣기를 지원하지 않습니다." };
    }
    const sanitized = sanitizePastedCode(code);
    if (!sanitized) return { ok: false, flow: this.publicFlow(flow), error: "코드가 비어 있습니다." };
    try {
      flow.stdin.write(`${sanitized}\n`);
      flow.stdin.flush?.();
      flow.message = "코드를 제출했습니다. 로그인 결과를 기다리는 중…";
      this.probeCache = null;
      return { ok: true, flow: this.publicFlow(flow) };
    } catch {
      return { ok: false, flow: this.publicFlow(flow), error: "코드 제출에 실패했습니다." };
    }
  }

  cancelAuthFlow(flowId: string): { ok: boolean; flow: HubBotAuthFlow | null; error?: string } {
    const flow = this.flows.get((flowId ?? "").trim());
    if (!flow) return { ok: false, flow: null, error: "인증 흐름을 찾을 수 없습니다." };
    this.finishFlow(flow, "cancelled", "로그인을 취소했습니다.");
    this.probeCache = null;
    try { flow.process?.kill("SIGTERM"); } catch { /* ignore */ }
    setTimeout(() => {
      try { flow.process?.kill("SIGKILL"); } catch { /* ignore */ }
    }, 1500).unref?.();
    return { ok: true, flow: this.publicFlow(flow) };
  }

  signOutSubscription(provider: string): { ok: boolean } {
    for (const flow of this.flows.values()) {
      if (flow.provider === provider && !flow.done) {
        this.finishFlow(flow, "cancelled", "로그아웃으로 인증 흐름을 종료했습니다.");
        try { flow.process?.kill("SIGTERM"); } catch { /* ignore */ }
      }
    }
    this.store.deleteProvider(provider);
    const config = loadHubBotConfig(this.host);
    if (config.provider === provider) {
      saveHubBotConfig(this.host, { provider: "none", auth_type: "none", model: "", clear_oauth_token: true });
    }
    this.probeCache = null;
    return { ok: true };
  }
}

function hostSetConfig(host: HubBotSettingStore, patch: Record<string, unknown>): void {
  // Persist without touching any secret material.
  const current = loadHubBotConfig(host);
  const next = {
    provider: typeof patch.provider === "string" ? patch.provider : current.provider,
    auth_type: typeof patch.auth_type === "string" ? patch.auth_type : current.auth_type,
    model: typeof patch.model === "string" ? patch.model : current.model,
    base_url: typeof patch.base_url === "string" ? patch.base_url : current.base_url,
    oauth_refresh_url: current.oauth_refresh_url,
    confirm_before_action: current.confirm_before_action,
    auto_welcome: current.auto_welcome,
    system_prompt_extra: current.system_prompt_extra,
  };
  host.setSetting(HUBBOT_CONFIG_SETTING_KEY, JSON.stringify(next));
}

// ---------------------------------------------------------------------------
// Unified completion client
// ---------------------------------------------------------------------------

export interface HubBotToolCall {
  id: string;
  name: string;
  arguments: string;
}

export interface HubBotToolSpec {
  name: string;
  description: string;
  parameters: Record<string, unknown>;
}

export interface HubBotLLMMessage {
  role: "system" | "user" | "assistant" | "tool";
  content: string;
  tool_calls?: HubBotToolCall[];
  tool_call_id?: string;
  name?: string;
}

export interface HubBotLLMResult {
  ok: boolean;
  content: string;
  tool_calls: HubBotToolCall[];
  latency_ms: number;
  error?: string;
}

export interface HubBotLLMOptions {
  timeoutMs?: number;
  fetchImpl?: typeof fetch;
  /**
   * Per-turn cancellation. A superseded HubBot turn aborts this signal so the
   * in-flight provider request is cancelled immediately instead of lingering
   * for the full timeout and posting a stale reply later.
   */
  signal?: AbortSignal;
}

// Long generations (e.g. SVG/story requests) routinely exceed 45s while the
// provider connection itself is healthy, so the default budget is 120s.
export const HUBBOT_LLM_TIMEOUT_DEFAULT_MS = 120_000;
// Voice calls are conversational: a brisk 30s budget keeps spoken turns snappy
// and guarantees a stalled generation never freezes the call for two minutes.
export const HUBBOT_VOICE_LLM_TIMEOUT_MS = 30_000;

function configSecrets(config: HubBotConfig): string[] {
  return [config.api_key, config.oauth_token, config.oauth_refresh_token].filter(Boolean);
}

async function fetchWithTimeout(
  url: string,
  init: RequestInit,
  timeoutMs: number,
  fetchImpl: typeof fetch,
  signal?: AbortSignal,
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort("timeout"), timeoutMs);
  const onExternalAbort = () => {
    try { controller.abort(signal?.reason ?? "superseded"); } catch { /* already aborted */ }
  };
  if (signal) {
    if (signal.aborted) onExternalAbort();
    else signal.addEventListener("abort", onExternalAbort, { once: true });
  }
  try {
    return await fetchImpl(url, { ...init, signal: controller.signal });
  } catch (error) {
    // A superseded turn is not a timeout: surface it distinctly so the engine
    // can exit silently instead of posting a stale fallback notice.
    if (signal?.aborted) {
      throw new Error("LLM request aborted: superseded");
    }
    const name = error instanceof Error ? error.name : "";
    const message = error instanceof Error ? error.message : String(error);
    if (controller.signal.aborted || name === "AbortError" || /aborted/i.test(message)) {
      throw new Error(`LLM request timed out after ${Math.round(timeoutMs / 1000)}s (timeout)`);
    }
    throw error;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", onExternalAbort);
  }
}

function joinUrl(base: string, path: string): string {
  return `${base.replace(/\/+$/, "")}/${path.replace(/^\/+/, "")}`;
}

function parseOpenAIToolCalls(raw: unknown): HubBotToolCall[] {
  if (!Array.isArray(raw)) return [];
  return raw.map((entry, index) => {
    const item = (entry ?? {}) as Record<string, unknown>;
    const fn = (item.function ?? {}) as Record<string, unknown>;
    const args = fn.arguments;
    return {
      id: typeof item.id === "string" && item.id ? item.id : `call_${index}`,
      name: typeof fn.name === "string" ? fn.name : "",
      arguments: typeof args === "string" ? args : JSON.stringify(args ?? {}),
    };
  }).filter((call) => call.name);
}

function toOpenAIMessages(messages: HubBotLLMMessage[]): Array<Record<string, unknown>> {
  return messages.map((message) => {
    if (message.role === "tool") {
      return {
        role: "tool",
        tool_call_id: message.tool_call_id ?? "",
        content: message.content,
      };
    }
    if (message.role === "assistant" && message.tool_calls?.length) {
      return {
        role: "assistant",
        content: message.content || null,
        tool_calls: message.tool_calls.map((call) => ({
          id: call.id,
          type: "function",
          function: { name: call.name, arguments: call.arguments },
        })),
      };
    }
    return { role: message.role, content: message.content };
  });
}

function toAnthropicRequest(messages: HubBotLLMMessage[], tools: HubBotToolSpec[]): Record<string, unknown> {
  const system = messages.filter((m) => m.role === "system").map((m) => m.content).join("\n\n");
  const converted: Array<Record<string, unknown>> = [];
  for (const message of messages) {
    if (message.role === "system") continue;
    if (message.role === "tool") {
      converted.push({
        role: "user",
        content: [{
          type: "tool_result",
          tool_use_id: message.tool_call_id ?? "",
          content: message.content,
        }],
      });
      continue;
    }
    if (message.role === "assistant" && message.tool_calls?.length) {
      const content: Array<Record<string, unknown>> = [];
      if (message.content) content.push({ type: "text", text: message.content });
      for (const call of message.tool_calls) {
        let input: unknown = {};
        try { input = JSON.parse(call.arguments || "{}"); } catch { input = {}; }
        content.push({ type: "tool_use", id: call.id, name: call.name, input });
      }
      converted.push({ role: "assistant", content });
      continue;
    }
    converted.push({ role: message.role, content: message.content });
  }
  return {
    ...(system ? { system } : {}),
    messages: converted,
    tools: tools.map((tool) => ({
      name: tool.name,
      description: tool.description,
      input_schema: tool.parameters,
    })),
  };
}

export async function callHubBotLLM(
  config: HubBotConfig,
  messages: HubBotLLMMessage[],
  tools: HubBotToolSpec[] = [],
  opts: HubBotLLMOptions = {},
): Promise<HubBotLLMResult> {
  const started = Date.now();
  const timeoutMs = opts.timeoutMs ?? HUBBOT_LLM_TIMEOUT_DEFAULT_MS;
  const fetchImpl = opts.fetchImpl ?? fetch;
  const spec = getHubBotProvider(config.provider);
  const secrets = configSecrets(config);
  const fail = (error: string): HubBotLLMResult => ({
    ok: false,
    content: "",
    tool_calls: [],
    latency_ms: Date.now() - started,
    error: redactSecrets(error, secrets),
  });
  if (!spec || config.provider === "none") return fail("HubBot AI가 설정되지 않았습니다.");
  try {
    if (spec.api_style === "cli") {
      return await callCliRunner(config, spec, messages, started, timeoutMs, opts.signal);
    }
    if (spec.api_style === "anthropic") {
      const validation = validateHubBotUrl(config.base_url || spec.default_base_url, { provider: spec.id });
      if (!validation.ok) return fail(validation.error ?? "invalid base_url");
      const headers: Record<string, string> = {
        "Content-Type": "application/json",
        "anthropic-version": "2023-06-01",
      };
      // Anthropic accepts x-api-key for API keys; OAuth subscriptions use Bearer.
      if (config.api_key) headers["x-api-key"] = config.api_key;
      else if (config.oauth_token) headers.Authorization = `Bearer ${config.oauth_token}`;
      const response = await fetchWithTimeout(
        joinUrl(validation.url!, "messages"),
        {
          method: "POST",
          headers,
          body: JSON.stringify({
            model: config.model || spec.default_model,
            max_tokens: 2048,
            ...toAnthropicRequest(messages, tools),
          }),
        },
        timeoutMs,
        fetchImpl,
        opts.signal,
      );
      if (!response.ok) {
        const text = await response.text().catch(() => "");
        return fail(`Anthropic HTTP ${response.status}${text ? `: ${text.slice(0, 400)}` : ""}`);
      }
      const payload = await response.json() as Record<string, unknown>;
      const blocks = Array.isArray(payload.content) ? payload.content as Array<Record<string, unknown>> : [];
      const text = blocks.filter((b) => b.type === "text").map((b) => String(b.text ?? "")).join("\n").trim();
      const toolCalls = blocks.filter((b) => b.type === "tool_use").map((b, index) => ({
        id: typeof b.id === "string" && b.id ? b.id : `tool_${index}`,
        name: typeof b.name === "string" ? b.name : "",
        arguments: JSON.stringify(b.input ?? {}),
      })).filter((call) => call.name);
      return { ok: true, content: text, tool_calls: toolCalls, latency_ms: Date.now() - started };
    }
    // OpenAI-compatible providers, including ollama, zai, ocx-proxy and oauth-bearer.
    const validation = validateHubBotUrl(config.base_url || spec.default_base_url, { provider: spec.id });
    if (!validation.ok) return fail(validation.error ?? "invalid base_url");
    const token = config.oauth_token || config.api_key;
    const headers: Record<string, string> = { "Content-Type": "application/json" };
    if (token) headers.Authorization = `Bearer ${token}`;
    const body: Record<string, unknown> = {
      model: config.model || spec.default_model,
      messages: toOpenAIMessages(messages),
    };
    if (tools.length) {
      body.tools = tools.map((tool) => ({
        type: "function",
        function: { name: tool.name, description: tool.description, parameters: tool.parameters },
      }));
    }
    const response = await fetchWithTimeout(
      joinUrl(validation.url!, "chat/completions"),
      { method: "POST", headers, body: JSON.stringify(body) },
      timeoutMs,
      fetchImpl,
      opts.signal,
    );
    if (!response.ok) {
      const text = await response.text().catch(() => "");
      return fail(`LLM HTTP ${response.status}${text ? `: ${text.slice(0, 400)}` : ""}`);
    }
    const payload = await response.json() as Record<string, unknown>;
    const choices = Array.isArray(payload.choices) ? payload.choices as Array<Record<string, unknown>> : [];
    const message = (choices[0]?.message ?? {}) as Record<string, unknown>;
    return {
      ok: true,
      content: typeof message.content === "string" ? message.content.trim() : "",
      tool_calls: parseOpenAIToolCalls(message.tool_calls),
      latency_ms: Date.now() - started,
    };
  } catch (error) {
    return fail(error instanceof Error ? error.message : String(error));
  }
}

async function callCliRunner(
  config: HubBotConfig,
  spec: HubBotProviderSpec,
  messages: HubBotLLMMessage[],
  started: number,
  timeoutMs: number,
  signal?: AbortSignal,
): Promise<HubBotLLMResult> {
  if (!spec.cli) {
    return { ok: false, content: "", tool_calls: [], latency_ms: Date.now() - started, error: "CLI provider missing" };
  }
  if (signal?.aborted) {
    return { ok: false, content: "", tool_calls: [], latency_ms: Date.now() - started, error: "LLM request aborted: superseded" };
  }
  const prompt = messages.map((message) => {
    const role = message.role === "tool" ? `tool:${message.name ?? ""}` : message.role;
    return `### ${role.toUpperCase()}\n${message.content}`;
  }).join("\n\n");
  const args = spec.id === "claude-sub"
    ? [spec.cli, "-p", "--output-format", "json"]
    : spec.id === "chatgpt-sub"
      ? [spec.cli, "exec", "--json"]
      : [spec.cli, "-p", "--output-format", "json"];  let proc: ReturnType<typeof Bun.spawn>;
  try {
    proc = Bun.spawn(args, {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, NO_COLOR: "1" },
    });
  } catch (error) {
    return {
      ok: false, content: "", tool_calls: [], latency_ms: Date.now() - started,
      error: redactSecrets(error instanceof Error ? error.message : String(error), configSecrets(config)),
    };
  }
  try {
    (proc.stdin as { write?: (data: string) => void } | undefined)?.write?.(`${prompt}\n`);
    (proc.stdin as { end?: () => void } | undefined)?.end?.();
  } catch { /* ignore */ }
  const result = await collectProcess(proc, timeoutMs, signal);
  if (result.code !== 0) {
    return {
      ok: false, content: "", tool_calls: [], latency_ms: Date.now() - started,
      error: redactSecrets(`CLI exit ${result.code ?? "?"}: ${(result.stderr || result.stdout).slice(0, 400)}`, configSecrets(config)),
    };
  }
  const raw = stripAnsi(result.stdout).trim();
  let content = raw;
  try {
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    if (typeof parsed.result === "string") content = parsed.result;
    else if (typeof parsed.text === "string") content = parsed.text;
    else if (typeof parsed.response === "string") content = parsed.response;
    else if (typeof parsed.content === "string") content = parsed.content;
    else if (Array.isArray(parsed.content)) {
      content = (parsed.content as Array<Record<string, unknown>>)
        .map((entry) => (typeof entry.text === "string" ? entry.text : ""))
        .join("\n");
    }
  } catch { /* plain text CLI response */ }
  return { ok: true, content: content.trim(), tool_calls: [], latency_ms: Date.now() - started };
}

export async function testHubBotConnection(
  host: HubBotSettingStore,
  opts: HubBotLLMOptions & { overrideConfig?: Partial<HubBotConfig> } = {},
): Promise<{
  ok: boolean;
  mode: HubBotMode;
  provider: string;
  auth_type: HubBotAuthType;
  model: string;
  latency_ms: number;
  message: string;
}> {
  const loaded = loadHubBotConfig(host);
  const override = opts.overrideConfig ?? {};
  const config: HubBotConfig = {
    ...loaded,
    ...override,
    provider: normalizeHubBotProviderId(override.provider ?? loaded.provider),
    base_url: normalizeHubBotBaseUrl(override.base_url ?? loaded.base_url),
  };
  const spec = getHubBotProvider(config.provider);
  if (spec) config.auth_type = spec.auth_type;
  const mode = deriveHubBotMode(config);
  const started = Date.now();
  if (mode === "builtin_stage1") {
    return {
      ok: true,
      mode,
      provider: config.provider,
      auth_type: config.auth_type,
      model: config.model,
      latency_ms: 0,
      message: "기본 1단계 모드로 동작 중입니다. AI 두뇌를 연결하면 자유 대화가 가능합니다.",
    };
  }
  const result = await callHubBotLLM(
    config,
    [
      { role: "system", content: "You are a connectivity probe. Reply with exactly: OK" },
      { role: "user", content: "ping" },
    ],
    [],
    { timeoutMs: 20_000, ...opts },
  );
  return {
    ok: result.ok,
    mode,
    provider: config.provider,
    auth_type: config.auth_type,
    model: config.model,
    latency_ms: result.latency_ms || Date.now() - started,
    message: result.ok
      ? `연결 성공 (${result.latency_ms || Date.now() - started}ms)`
      : `연결 실패: ${result.error ?? "unknown error"}`,
  };
}
