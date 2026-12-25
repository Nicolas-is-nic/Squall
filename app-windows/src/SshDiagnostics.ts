import type { Translate } from "./L10n";
import type {
  SshAgentReason,
  SshDiagnostic,
  SshDiagnosticRole,
  SshKeyReason,
  SshKnownKind,
} from "./types";

/// 第 5 版 SSH 建连诊断的共享分类与安全文本。
/// 测试结果、复制文本与正式连接关闭提示共用同一份映射，禁止在这里拼接原始配置或凭据。

const AGENT_REASONS: SshAgentReason[] = ["unavailable", "enumeration", "no_identity", "sign_failed"];
const KEY_REASONS: SshKeyReason[] = ["empty", "directory", "notFound", "permission", "unreadable"];
const KNOWN_KINDS: SshKnownKind[] = ["unknown", "changed", "conflict"];
const ROLES: SshDiagnosticRole[] = ["target", "hop", "proxy"];

/// 清除控制字符并限制长度：复制与界面只展示经过清理的安全字段。
export function sanitizeText(value: string): string {
  return value
    .replace(/[\u0000-\u001f\u007f-\u009f]/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 240);
}

function isAgentReason(value: unknown): value is SshAgentReason {
  return typeof value === "string" && (AGENT_REASONS as string[]).includes(value);
}

function isKeyReason(value: unknown): value is SshKeyReason {
  return typeof value === "string" && (KEY_REASONS as string[]).includes(value);
}

function isKnownKind(value: unknown): value is SshKnownKind {
  return typeof value === "string" && (KNOWN_KINDS as string[]).includes(value);
}

function isRole(value: unknown): value is SshDiagnosticRole {
  return typeof value === "string" && (ROLES as string[]).includes(value);
}

/// 校验宿主/核心送来的诊断对象；缺少必要字段时返回 undefined，由调用方回退。
export function normalizeDiagnostic(raw: unknown): SshDiagnostic | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const value = raw as Record<string, unknown>;
  const code =
    typeof value.code === "number" && Number.isFinite(value.code) ? Math.trunc(value.code) : undefined;
  const kind = typeof value.kind === "string" && value.kind ? value.kind : undefined;
  const stage = typeof value.stage === "string" && value.stage ? value.stage : undefined;
  const role = isRole(value.role) ? value.role : undefined;
  if (code === undefined || !kind || !stage || !role) return undefined;
  const diagnostic: SshDiagnostic = { code, kind, stage, role };
  if (
    typeof value.hop_index === "number" &&
    Number.isInteger(value.hop_index) &&
    value.hop_index >= 1
  ) {
    diagnostic.hop_index = value.hop_index;
  }
  if (typeof value.host === "string" && value.host) diagnostic.host = sanitizeText(value.host);
  if (
    typeof value.port === "number" &&
    Number.isInteger(value.port) &&
    value.port >= 1 &&
    value.port <= 65535
  ) {
    diagnostic.port = value.port;
  }
  if (typeof value.auth_method === "string" && value.auth_method) {
    diagnostic.auth_method = sanitizeText(value.auth_method);
  }
  if (isAgentReason(value.agent_reason)) diagnostic.agent_reason = value.agent_reason;
  if (isKeyReason(value.key_reason)) diagnostic.key_reason = value.key_reason;
  if (isKnownKind(value.known_kind)) diagnostic.known_kind = value.known_kind;
  if (typeof value.rejected === "boolean") diagnostic.rejected = value.rejected;
  if (typeof value.detail === "string" && value.detail) {
    diagnostic.detail = sanitizeText(value.detail);
  }
  return diagnostic;
}

export function stageLabel(stage: string, t: Translate): string {
  const key = `sshTest.stage.${stage}`;
  const text = t(key);
  return text === key ? t("sshTest.stage.other") : text;
}

export function nodeLabel(node: { role?: string; hop_index?: number }, t: Translate): string {
  if (node.role === "hop") {
    return node.hop_index ? t("sshTest.node.hop", node.hop_index) : t("sshTest.node.hopGeneric");
  }
  if (node.role === "proxy") return t("sshTest.node.proxy");
  return t("sshTest.node.target");
}

export function nodeAddress(node: { host?: string; port?: number }): string {
  if (!node.host) return "";
  const host = sanitizeText(node.host);
  return node.port ? `${host}:${node.port}` : host;
}

/// 节点与地址合并为一行安全文本（无地址时只显示节点）。
export function nodeLine(node: { role?: string; hop_index?: number; host?: string; port?: number }, t: Translate): string {
  const label = nodeLabel(node, t);
  const address = nodeAddress(node);
  return address ? t("sshTest.progress", label, address) : label;
}

export function hostKeyKnownText(knownKind: string, t: Translate): string {
  if (knownKind === "changed") return t("sshTest.hostKey.changed");
  if (knownKind === "conflict") return t("sshTest.hostKey.conflict");
  return t("sshTest.hostKey.unknown");
}

export function hostKeyStateLabel(knownKind: string, t: Translate): string {
  if (knownKind === "changed") return t("sshTest.hostKeyState.changed");
  if (knownKind === "conflict") return t("sshTest.hostKeyState.conflict");
  return t("sshTest.hostKeyState.unknown");
}

export function keyReasonLabel(reason: SshKeyReason, t: Translate): string {
  return t(`sshTest.keyReason.${reason}`);
}

export function agentReasonLabel(reason: SshAgentReason, t: Translate): string {
  return t(`sshTest.agent.${reason}`);
}

function keyReadSummary(d: SshDiagnostic, t: Translate): string {
  const role = d.role === "hop" ? "hop" : "target";
  if (d.key_reason) return t(`ssh.privateKey.${d.key_reason}`, t(`ssh.privateKey.${role}`));
  return t("sshTest.reason.key_read");
}

function credentialReadSummary(d: SshDiagnostic, t: Translate): string {
  if (d.role === "hop" && d.hop_index) return t("sshTest.credentialReadFailedHop", d.hop_index);
  return t("sshTest.credentialReadFailed");
}

function hostKeySummary(d: SshDiagnostic, t: Translate): string {
  if (d.rejected) return t("sshTest.reason.host_key_rejected");
  switch (d.known_kind) {
    case "unknown":
      return t("sshTest.reason.host_key_unknown");
    case "changed":
      return t("sshTest.reason.host_key_changed");
    case "conflict":
      return t("sshTest.reason.host_key_conflict");
    default:
      return t("sshTest.reason.host_key");
  }
}

function agentSummary(d: SshDiagnostic, t: Translate): string {
  if (d.agent_reason) return agentReasonLabel(d.agent_reason, t);
  return t("sshTest.reason.agent");
}

/// 失败原因摘要：只依据 kind 与已确认的子原因，不推断服务器未披露的信息。
export function diagnosticSummary(d: SshDiagnostic, t: Translate): string {
  switch (d.kind) {
    case "invalid_port":
      return t("sshTest.reason.invalid_port");
    case "invalid_config":
      return t("sshTest.reason.invalid_config");
    case "key_read":
      return keyReadSummary(d, t);
    case "credential_read":
      return credentialReadSummary(d, t);
    case "dns":
      return t("sshTest.reason.dns");
    case "refused":
      return t("sshTest.reason.refused");
    case "unreachable":
      return t("sshTest.reason.unreachable");
    case "timeout":
      return d.stage
        ? t("sshTest.reason.timeoutStage", stageLabel(d.stage, t))
        : t("sshTest.reason.timeout");
    case "proxy":
      return t("sshTest.reason.proxy");
    case "forward":
      return t("sshTest.reason.forward");
    case "key_exchange":
      return t("sshTest.reason.key_exchange");
    case "handshake":
      return t("sshTest.reason.handshake");
    case "host_key":
      return hostKeySummary(d, t);
    case "auth_rejected":
      return t("sshTest.reason.auth_rejected");
    case "agent":
      return agentSummary(d, t);
    case "rsa_sha2":
      return t("ssh.rsaSha2Unsupported");
    case "auth_failed":
      return t("sshTest.reason.auth_failed");
    case "key_format":
      return t("ssh.privateKey.formatUnsupported");
    case "key_passphrase_required":
      return t("ssh.privateKey.passphraseRequired");
    case "key_decrypt":
      return t("ssh.privateKey.decryptFailed");
    case "start_failed":
      return t("sshTest.startFailed");
    default:
      return t("sshTest.reason.other");
  }
}

/// 可操作建议：按原因给出排查方向，不包含原始配置。
export function diagnosticSuggestion(d: SshDiagnostic, t: Translate): string {
  switch (d.kind) {
    case "invalid_port":
      return t("sshTest.suggestion.invalid_port");
    case "invalid_config":
      return t("sshTest.suggestion.invalid_config");
    case "key_read":
      return t("sshTest.suggestion.key_read");
    case "credential_read":
      return d.role === "hop"
        ? t("sshTest.suggestion.credential_read_hop")
        : t("sshTest.suggestion.credential_read");
    case "dns":
      return t("sshTest.suggestion.dns");
    case "refused":
      return t("sshTest.suggestion.refused");
    case "unreachable":
      return t("sshTest.suggestion.unreachable");
    case "timeout":
      return t("sshTest.suggestion.timeout");
    case "proxy":
      return t("sshTest.suggestion.proxy");
    case "forward":
      return t("sshTest.suggestion.forward");
    case "key_exchange":
      return t("sshTest.suggestion.key_exchange");
    case "handshake":
      return t("sshTest.suggestion.handshake");
    case "host_key":
      return t("sshTest.suggestion.host_key");
    case "auth_rejected":
    case "auth_failed":
      return t("sshTest.suggestion.auth");
    case "agent":
      return t("sshTest.suggestion.agent");
    case "rsa_sha2":
      return t("sshTest.suggestion.rsa_sha2");
    case "key_format":
      return t("sshTest.suggestion.key_format");
    case "key_passphrase_required":
      return t("sshTest.suggestion.key_passphrase_required");
    case "key_decrypt":
      return t("sshTest.suggestion.key_decrypt");
    case "start_failed":
      return t("sshTest.suggestion.start_failed");
    default:
      return t("sshTest.suggestion.other");
  }
}

/// 详情字段：只输出实际存在的安全字段，缺失字段不伪造。
export function diagnosticDetailLines(d: SshDiagnostic, t: Translate): [string, string][] {
  const lines: [string, string][] = [];
  lines.push([t("sshTest.detail.stage"), stageLabel(d.stage, t)]);
  lines.push([t("sshTest.detail.node"), nodeLabel(d, t)]);
  if (d.host) lines.push([t("sshTest.detail.host"), sanitizeText(d.host)]);
  if (d.port) lines.push([t("sshTest.detail.port"), String(d.port)]);
  lines.push([t("sshTest.detail.code"), String(d.code)]);
  if (d.auth_method) {
    lines.push([t("sshTest.detail.authMethod"), sanitizeText(d.auth_method)]);
  }
  if (d.key_reason) lines.push([t("sshTest.detail.keyReason"), keyReasonLabel(d.key_reason, t)]);
  if (d.agent_reason) {
    lines.push([t("sshTest.detail.agentReason"), agentReasonLabel(d.agent_reason, t)]);
  }
  if (d.known_kind) lines.push([t("sshTest.detail.hostKey"), hostKeyStateLabel(d.known_kind, t)]);
  if (d.rejected) lines.push([t("sshTest.detail.rejected"), t("sshTest.detail.yes")]);
  if (d.detail) lines.push([t("sshTest.detail.detail"), sanitizeText(d.detail)]);
  return lines;
}

/// 复制文本与界面详情同源，仅包含已清理的安全字段。
export function diagnosticCopyText(d: SshDiagnostic, t: Translate): string {
  const lines = [diagnosticSummary(d, t), diagnosticSuggestion(d, t)];
  for (const [label, value] of diagnosticDetailLines(d, t)) {
    lines.push(`${label}: ${value}`);
  }
  return lines.join("\n");
}

export function formatElapsed(ms: number, t: Translate): string {
  const value = Math.max(0, Math.round(ms));
  if (value < 1000) return t("sshTest.ms", value);
  return t("sshTest.seconds", (value / 1000).toFixed(2));
}
