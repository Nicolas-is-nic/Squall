import { normalizeDiagnostic, sanitizeText } from "./SshDiagnostics";
import type {
  Bookmark,
  BookmarkAuthKind,
  Envelope,
  SshDiagnostic,
  SshDiagnosticRole,
} from "./types";

/// SSH 连接测试的纯逻辑层：端口校验、凭据编辑/保存规则、测试事件归约。
/// 组件只负责把结果渲染出来，规则在这里可离线单测。

export type PortParse = { ok: true; port: number } | { ok: false };

/// 测试端口严格校验：空沿用 22；非空必须是 1 至 65535 的十进制整数。
export function parseTestPort(text: string): PortParse {
  const trimmed = text.trim();
  if (!trimmed) return { ok: true, port: 22 };
  if (!/^\d+$/.test(trimmed)) return { ok: false };
  const value = Number(trimmed);
  if (!Number.isSafeInteger(value) || value < 1 || value > 65535) return { ok: false };
  return { ok: true, port: value };
}

export function parseErrorCode(error: unknown): number | undefined {
  const text =
    typeof error === "string"
      ? error
      : error instanceof Error
        ? error.message
        : String(error ?? "");
  const match = /^(\d+):/.exec(text.trim());
  if (!match) return undefined;
  const code = Number(match[1]);
  return Number.isSafeInteger(code) ? code : undefined;
}

// MARK: - 目标凭据状态（R02、R03）

export type CredentialStatus = "idle" | "loading" | "loaded" | "unsaved" | "error" | "edited";

export type CredentialDraft = {
  value: string;
  edited: boolean;
  status: CredentialStatus;
  errorCode?: number;
};

export type CredentialState = {
  /// 书签保存时的认证方式；新建草稿为 null
  originalAuthKind: BookmarkAuthKind | null;
  password: CredentialDraft;
  passphrase: CredentialDraft;
};

function emptyDraft(): CredentialDraft {
  return { value: "", edited: false, status: "idle" };
}

export function initialCredentialState(bookmark: Bookmark | null): CredentialState {
  return {
    originalAuthKind: bookmark && bookmark.id ? bookmark.authKind : null,
    password: bookmark?.id ? emptyDraft() : { ...emptyDraft(), status: "unsaved" },
    passphrase: bookmark?.id ? emptyDraft() : { ...emptyDraft(), status: "unsaved" },
  };
}

export function credentialDraftFor(state: CredentialState, kind: BookmarkAuthKind): CredentialDraft {
  if (kind === "password") return state.password;
  if (kind === "key") return state.passphrase;
  return { value: "", edited: false, status: "unsaved" };
}

function withDraft(
  state: CredentialState,
  kind: BookmarkAuthKind,
  draft: CredentialDraft,
): CredentialState {
  if (kind === "password") return { ...state, password: draft };
  if (kind === "key") return { ...state, passphrase: draft };
  return state;
}

/// 切换认证方式：旧方式的在途读取失效；切回原方式且尚未加载时重新读取。
export function activateAuthKind(
  state: CredentialState,
  prevKind: BookmarkAuthKind | null,
  nextKind: BookmarkAuthKind,
  bookmark: Bookmark | null,
): { state: CredentialState; load: boolean } {
  let next = state;
  if (prevKind && prevKind !== nextKind) {
    const old = credentialDraftFor(next, prevKind);
    if (old.status === "loading") {
      next = withDraft(next, prevKind, emptyDraft());
    }
  }
  if (nextKind === "agent") return { state: next, load: false };
  const draft = credentialDraftFor(next, nextKind);
  if (draft.status === "idle") {
    const hasSaved =
      !!bookmark &&
      !!bookmark.id &&
      next.originalAuthKind === nextKind &&
      bookmark.hasPassword !== false;
    if (hasSaved) {
      next = withDraft(next, nextKind, { value: "", edited: false, status: "loading" });
      return { state: next, load: true };
    }
    next = withDraft(next, nextKind, { value: "", edited: false, status: "unsaved" });
    return { state: next, load: false };
  }
  return { state: next, load: false };
}

/// 应用异步读取结果：迟到、已切换或用户已编辑时丢弃。
export function applyCredentialLoad(
  state: CredentialState,
  kind: BookmarkAuthKind,
  outcome: { ok: true; value: string } | { ok: false; errorCode?: number },
  stillValid: boolean,
): CredentialState {
  if (!stillValid) return state;
  const draft = credentialDraftFor(state, kind);
  if (draft.edited) return state;
  if (outcome.ok) {
    if (!outcome.value) {
      return withDraft(state, kind, { value: "", edited: false, status: "unsaved" });
    }
    return withDraft(state, kind, { value: outcome.value, edited: false, status: "loaded" });
  }
  return withDraft(state, kind, {
    value: "",
    edited: false,
    status: "error",
    errorCode: outcome.errorCode,
  });
}

/// 用户输入或主动清空：表单值优先，清空不回退，迟到读取结果作废。
export function editCredential(
  state: CredentialState,
  kind: BookmarkAuthKind,
  value: string,
): CredentialState {
  if (kind === "agent") return state;
  return withDraft(state, kind, { value, edited: true, status: "edited" });
}

export function credentialReady(draft: CredentialDraft): boolean {
  return draft.status === "loaded" || draft.status === "unsaved" || draft.status === "edited";
}

export type TestCredential =
  | { ready: true; value: string }
  | { ready: false; reason: "loading" }
  | { ready: false; reason: "error"; code: number };

/// 测试取值：Agent 不携带表单秘密；加载中等待；读取失败阻止拨号。
export function testCredential(state: CredentialState, kind: BookmarkAuthKind): TestCredential {
  const draft = credentialDraftFor(state, kind);
  return testCredentialFromForm(kind, draft.value, draft.status, draft.errorCode);
}

/// 表单侧测试取值：按当前认证方式与凭据状态判断是否可发起测试。
export function testCredentialFromForm(
  kind: BookmarkAuthKind,
  value: string,
  status: CredentialStatus,
  errorCode?: number,
): TestCredential {
  if (kind === "agent") return { ready: true, value: "" };
  if (status === "loaded" || status === "unsaved" || status === "edited") {
    return { ready: true, value };
  }
  if (status === "error") return { ready: false, reason: "error", code: errorCode ?? 7001 };
  return { ready: false, reason: "loading" };
}

/// 保存时传给宿主的 password 参数：null 保留原凭据，空串清除旧值。
export function savePasswordArg(
  state: CredentialState,
  bookmark: Bookmark,
  currentKind: BookmarkAuthKind,
): string | null {
  if (currentKind === "agent") return "";
  const draft = credentialDraftFor(state, currentKind);
  if (bookmark.id && state.originalAuthKind === currentKind && !draft.edited) return null;
  return draft.value;
}

// MARK: - 测试事件状态

export type TestStatus = "idle" | "running" | "prompt" | "success" | "failure" | "stopped";

export type TestNode = {
  role?: SshDiagnosticRole;
  hop_index?: number;
  host?: string;
  port?: number;
  stage?: string;
};

export type SshTestPrompt =
  | {
      kind: "host_key";
      requestId: string;
      promptId: number;
      host: string;
      port: number;
      keyType: string;
      fingerprint: string;
      knownKind: string;
      node: TestNode;
    }
  | {
      kind: "auth";
      requestId: string;
      promptId: number;
      name: string;
      instruction: string;
      prompts: { prompt: string; echo: boolean }[];
      node: TestNode;
    };

export type TestResult =
  | { ok: true; elapsedMs: number }
  | { ok: false; diagnostic: SshDiagnostic };

export type TestViewState = {
  status: TestStatus;
  stage: string | null;
  node: TestNode | null;
  prompt: SshTestPrompt | null;
  lastPromptId: number;
  result: TestResult | null;
  notice: string | null;
};

export function initialTestView(): TestViewState {
  return { status: "idle", stage: null, node: null, prompt: null, lastPromptId: 0, result: null, notice: null };
}

export function isTestingStatus(status: TestStatus): boolean {
  return status === "running" || status === "prompt";
}

/// 本地装配失败直接生成与核心一致的失败展示模型。
export function makeDiagnostic(input: {
  code: number;
  kind: string;
  stage: string;
  role: SshDiagnosticRole;
  hop_index?: number;
  host?: string;
  port?: number;
  auth_method?: string;
  agent_reason?: SshDiagnostic["agent_reason"];
  key_reason?: SshDiagnostic["key_reason"];
  known_kind?: SshDiagnostic["known_kind"];
  rejected?: boolean;
  detail?: string;
}): SshDiagnostic {
  return { ...input };
}

function numberOrUndefined(value: unknown): number | undefined {
  return typeof value === "number" && Number.isInteger(value) && value >= 1 ? value : undefined;
}

function nodeFromPayload(payload: Record<string, unknown>): TestNode {
  const node: TestNode = {};
  if (payload.role === "target" || payload.role === "hop" || payload.role === "proxy") {
    node.role = payload.role;
  }
  const hopIndex = numberOrUndefined(payload.hop_index);
  if (hopIndex) node.hop_index = hopIndex;
  if (typeof payload.host === "string" && payload.host) node.host = sanitizeText(payload.host);
  const port = numberOrUndefined(payload.port);
  if (port && port <= 65535) node.port = port;
  if (typeof payload.stage === "string" && payload.stage) node.stage = payload.stage;
  return node;
}

function mergeNode(prev: TestNode | null, next: TestNode): TestNode {
  const sameRole = !next.role || !prev?.role || next.role === prev.role;
  const sameHost = !next.host || !prev?.host || next.host === prev.host;
  return {
    role: next.role ?? prev?.role,
    hop_index: next.hop_index ?? (sameRole ? prev?.hop_index : undefined),
    host: next.host ?? prev?.host,
    port: next.port ?? (sameHost ? prev?.port : undefined),
    stage: next.stage ?? prev?.stage,
  };
}

export type TestEnvelopeOutcome = {
  state: TestViewState;
  changed: boolean;
  promptChanged: boolean;
};

/// 归约一条测试通道事件：只接受当前请求标识，终态后忽略迟到事件。
export function applyTestEnvelope(
  state: TestViewState,
  requestId: string,
  prepMs: number,
  envelope: Envelope,
): TestEnvelopeOutcome {
  const unchanged: TestEnvelopeOutcome = { state, changed: false, promptChanged: false };
  if (!isTestingStatus(state.status)) return unchanged;
  const payload = envelope.payload ?? {};
  if (payload.request_id !== requestId) return unchanged;
  const type = envelope.type;
  if (type === "ssh_test_progress") {
    const node = nodeFromPayload(payload);
    const stage = typeof payload.stage === "string" && payload.stage ? payload.stage : state.stage;
    return {
      state: { ...state, stage, node: mergeNode(state.node, node) },
      changed: true,
      promptChanged: false,
    };
  }
  if (type === "host_key_prompt") {
    const promptId = numberOrUndefined(payload.prompt_id);
    const host = typeof payload.host === "string" ? sanitizeText(payload.host) : "";
    const port = numberOrUndefined(payload.port);
    const fingerprint =
      typeof payload.fingerprint === "string" ? sanitizeText(payload.fingerprint) : "";
    if (!promptId || promptId <= state.lastPromptId || !host || !port || port > 65535 || !fingerprint) return unchanged;
    const keyType = typeof payload.key_type === "string" ? sanitizeText(payload.key_type) : "";
    const knownKind = typeof payload.known_kind === "string" ? payload.known_kind : "unknown";
    const node = mergeNode(state.node, { ...nodeFromPayload(payload), host, port });
    const prompt: SshTestPrompt = {
      kind: "host_key",
      requestId,
      promptId,
      host,
      port,
      keyType,
      fingerprint,
      knownKind,
      node,
    };
    return {
      state: {
        ...state,
        status: "prompt",
        prompt,
        lastPromptId: promptId,
        node,
        stage: node.stage ?? state.stage,
      },
      changed: true,
      promptChanged: true,
    };
  }
  if (type === "auth_prompt") {
    const promptId = numberOrUndefined(payload.prompt_id);
    if (!promptId || promptId <= state.lastPromptId || !Array.isArray(payload.prompts)) return unchanged;
    const prompts = payload.prompts.map((item) => {
      const entry = (item ?? {}) as Record<string, unknown>;
      return {
        prompt: typeof entry.prompt === "string" ? sanitizeText(entry.prompt) : "",
        echo: entry.echo === true,
      };
    });
    const name = typeof payload.name === "string" ? sanitizeText(payload.name) : "";
    const instruction =
      typeof payload.instruction === "string" ? sanitizeText(payload.instruction) : "";
    const node = mergeNode(state.node, nodeFromPayload(payload));
    const prompt: SshTestPrompt = {
      kind: "auth",
      requestId,
      promptId,
      name,
      instruction,
      prompts,
      node,
    };
    return {
      state: {
        ...state,
        status: "prompt",
        prompt,
        lastPromptId: promptId,
        node,
        stage: node.stage ?? state.stage,
      },
      changed: true,
      promptChanged: true,
    };
  }
  if (type === "ssh_test_result") {
    const ok = payload.ok === true;
    if (ok) {
      const elapsed =
        typeof payload.elapsed_ms === "number" && Number.isFinite(payload.elapsed_ms)
          ? Math.max(0, Math.trunc(payload.elapsed_ms))
          : 0;
      return {
        state: {
          ...state,
          status: "success",
          prompt: null,
          result: { ok: true, elapsedMs: Math.max(0, prepMs) + elapsed },
        },
        changed: true,
        promptChanged: state.prompt !== null,
      };
    }
    const diagnostic = normalizeDiagnostic(payload.diagnostic) ?? {
      code: 9001,
      kind: "other",
      stage: "config",
      role: "target",
    };
    return {
      state: {
        ...state,
        status: "failure",
        prompt: null,
        result: { ok: false, diagnostic },
      },
      changed: true,
      promptChanged: state.prompt !== null,
    };
  }
  return unchanged;
}

/// 应答前核对提示归属：请求标识、轮次与提示类型必须同时匹配。
export function promptMatches(
  prompt: SshTestPrompt | null,
  requestId: string,
  promptId: number,
  type: "host_key_prompt" | "auth_prompt",
): boolean {
  if (!prompt) return false;
  if (prompt.requestId !== requestId || prompt.promptId !== promptId) return false;
  return type === "host_key_prompt" ? prompt.kind === "host_key" : prompt.kind === "auth";
}

let requestCounter = 0;

/// 每次测试使用不可复用的字符串请求标识。
export function newTestRequestId(): string {
  const cryptoObj = globalThis.crypto as Crypto | undefined;
  if (cryptoObj && typeof cryptoObj.randomUUID === "function") return cryptoObj.randomUUID();
  requestCounter += 1;
  return `ssh-test-${Date.now().toString(36)}-${requestCounter}`;
}

/// 测试书签：端口取本次严格校验结果，跳板保留未过滤的原始选择。
export function buildTestBookmark(draft: Bookmark, port: number): Bookmark {
  return { ...draft, port, hops: [...draft.hops] };
}
