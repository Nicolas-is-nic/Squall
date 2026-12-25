import type { Translate } from "./L10n";
import { diagnosticSummary } from "./SshDiagnostics";
import type { SshDiagnostic } from "./types";

/// 事件信封版本（契约 2）：当前核心发 5；不匹配只记日志，不硬拒。
export const CONTRACT_VER = 5;

/// SSH 私钥错误与 session_closed 处理：纯逻辑层，供 TerminalPane 调用并离线单测。
/// 同步建连失败与既有私钥路径错误映射，仅精确匹配 RSA 2001 与宿主 6002。
export function keyErrorText(error: string, t: Translate): string | undefined {
  // 宿主配置错误只有角色与原因。核心的 2001 还包含其他认证失败，须精确匹配消息。
  if (error === "2001: 服务器不支持 RSA SHA-2 签名") return t("ssh.rsaSha2Unsupported");
  const match = /^6002: private_key:(target|hop):(empty|directory|notFound|permission|unreadable)$/.exec(error);
  if (match) return t(`ssh.privateKey.${match[2]}`, t(`ssh.privateKey.${match[1]}`));
  return undefined;
}

/// 新增 2002-2004 仅来自异步 error 关闭事件，直接按整数码取专用文案。
function asyncPrivateKeyErrorText(
  reason: string,
  code: number,
  connectionKind: "local" | "ssh",
  t: Translate,
): string | undefined {
  if (reason !== "error" || connectionKind !== "ssh") return undefined;
  if (code === 2002) return t("ssh.privateKey.formatUnsupported");
  if (code === 2003) return t("ssh.privateKey.passphraseRequired");
  if (code === 2004) return t("ssh.privateKey.decryptFailed");
  return undefined;
}

export type SessionClosedInput = {
  reason: string;
  code: number;
  message: string;
  /// 第 5 版可选诊断；旧载荷缺省时沿用原提示与重试判定。
  diagnostic?: SshDiagnostic;
  /// 私钥错误判定沿用窗格初始连接的链路类型（与原实现一致）。
  keyConnectionKind: "local" | "ssh";
  /// 重连调度判定读取当前连接引用。
  retryConnectionKind: "local" | "ssh";
  autoReconnect: boolean;
  inFlight: boolean;
  attempt: number;
  t: Translate;
};

export type SessionClosedDeps = {
  reportClosed: (detail?: string) => void;
  cleanup: () => void;
  abandon: (toastText?: string) => void;
  scheduleReconnect: (attempt: number) => void;
};

/// 处理 SSH 会话自身关闭事件：清理会话、映射私钥错误并决定停止或调度重连。
export function handleSessionClosed(input: SessionClosedInput, deps: SessionClosedDeps): void {
  const {
    reason,
    code,
    message,
    diagnostic,
    keyConnectionKind,
    retryConnectionKind,
    autoReconnect,
    inFlight,
    attempt,
    t,
  } = input;
  // reason=normal 时 code 是远端退出码，诊断不参与显示与重试。
  const activeDiagnostic = reason === "error" && keyConnectionKind === "ssh" ? diagnostic : undefined;
  const diagSummary = activeDiagnostic ? diagnosticSummary(activeDiagnostic, t) : undefined;
  const privateKeyError = asyncPrivateKeyErrorText(reason, code, keyConnectionKind, t);
  const keyError =
    privateKeyError ??
    (reason !== "normal" && keyConnectionKind === "ssh"
      ? keyErrorText(`${code}: ${message}`, t)
      : undefined);
  const detail =
    reason === "normal"
      ? undefined
      : message
        ? t("pane.closedWith", reason, message)
        : reason
          ? t("pane.closed", reason)
          : undefined;
  const authFailedText = diagSummary
    ? t("ssh.reconnect.authFailedReason", diagSummary)
    : t("ssh.reconnect.authFailed");
  // 新增 2002-2004 只经 abandon 弹出一次提示，侧栏明细留空避免重复；
  // 2001/6002 保留原有「明细 + 提示」行为。
  deps.reportClosed(privateKeyError ? undefined : (keyError ?? diagSummary ?? detail));
  deps.cleanup();
  if (keyError) {
    deps.abandon(keyError);
    return;
  }

  const retryable = ["error", "peer_closed", "buffer_overflow"].includes(reason);
  // normal 下 code 是远端退出码（exit 2001 不是认证失败）
  const authFailed = reason !== "normal" && code >= 2000 && code < 3000;
  if (inFlight) {
    // 这次断开的是「重连尝试新建的会话」：推进下一次
    if (authFailed) {
      deps.abandon(authFailedText);
      return;
    }
    if (retryable && autoReconnect) {
      deps.scheduleReconnect(attempt + 1);
    } else {
      deps.abandon(reason === "normal" ? undefined : (diagSummary ?? t("ssh.reconnect.failed")));
    }
    return;
  }
  if (
    reason !== "normal" &&
    retryable &&
    !authFailed &&
    retryConnectionKind === "ssh" &&
    autoReconnect
  ) {
    deps.scheduleReconnect(1);
    return;
  }
  deps.abandon(
    authFailed
      ? authFailedText
      : reason === "error"
        ? (diagSummary ?? (message || undefined))
        : undefined,
  );
}
