import { message, open } from "@tauri-apps/plugin-dialog";
import { type Translate, useT } from "./L10n";
import { Channel, invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { FitAddon } from "@xterm/addon-fit";
import { WebLinksAddon } from "@xterm/addon-web-links";
import { WebglAddon } from "@xterm/addon-webgl";
import { Terminal } from "@xterm/xterm";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { AuthPrompt, Connection, Envelope, HostKeyPrompt, PanePhase, TerminalThemeID } from "./types";
import "@xterm/xterm/css/xterm.css";

/// 终端主题两套（取值对齐 macOS TerminalTheme：琥珀暗 / 纸白，勿手改数值）
const TERMINAL_THEMES: Record<TerminalThemeID, { [key: string]: string }> = {
  amberDark: {
    background: "#0f141d",
    foreground: "#dce1f0",
    cursor: "#ffb454",
    cursorAccent: "#0f141d",
    selectionBackground: "rgba(255,180,84,0.48)",
    black: "#3a3d52",
    red: "#ff6b6b",
    green: "#3fd68f",
    yellow: "#ffd483",
    blue: "#5c8dff",
    magenta: "#c792ea",
    cyan: "#7fdbca",
    white: "#e8ebf4",
    brightBlack: "#565a7a",
    brightRed: "#ff8b8b",
    brightGreen: "#6ee7a8",
    brightYellow: "#ffe3a3",
    brightBlue: "#8ab4ff",
    brightMagenta: "#ddb3f5",
    brightCyan: "#a8e8d8",
    brightWhite: "#f5f7fc",
  },
  paperLight: {
    background: "#ffffff",
    foreground: "#1c2634",
    cursor: "#b26a00",
    cursorAccent: "#ffffff",
    selectionBackground: "rgba(178,106,0,0.45)",
    black: "#3a4356",
    red: "#c04343",
    green: "#177a4c",
    yellow: "#9a5b00",
    blue: "#20599e",
    magenta: "#7a3f9e",
    cyan: "#0c6a74",
    white: "#77839a",
    brightBlack: "#5d6b7e",
    brightRed: "#d43741",
    brightGreen: "#1e9e63",
    brightYellow: "#b26a00",
    brightBlue: "#2f6fc4",
    brightMagenta: "#9350bd",
    brightCyan: "#128391",
    brightWhite: "#4a5568",
  },
};

function terminalThemeFor(theme: TerminalThemeID): { [key: string]: string } {
  return TERMINAL_THEMES[theme];
}

/// 重连相位（与 Mac ReconnectPhase 对齐；键是窗格，不是会话）
type ReconnectPhase =
  | { kind: "waiting"; attempt: number; nextRetryAt: number }
  | { kind: "connecting"; attempt: number }
  | { kind: "authenticating"; attempt: number };

const MAX_ATTEMPTS = 5;
const RETRY_DELAYS = [1, 2, 4, 8, 16];
/// 事件信封版本：不匹配只记日志，不硬拒（契约 2）
const CONTRACT_VER = 4;

// 宿主配置错误只有角色与原因。核心的 2001 还包含其他认证失败，须精确匹配消息。
function keyErrorText(error: string, t: Translate): string | undefined {
  if (error === "2001: 服务器不支持 RSA SHA-2 签名") return t("ssh.rsaSha2Unsupported");
  const match = /^6002: private_key:(target|hop):(empty|directory|notFound|permission|unreadable)$/.exec(error);
  if (match) return t(`ssh.privateKey.${match[2]}`, t(`ssh.privateKey.${match[1]}`));
}

type Props = {
  tabId: string;
  connection: Connection;
  active: boolean;
  visible: boolean;
  /// 其他窗口浮层（管理器/设置/隧道/弹窗等）打开时，终端提示让出 Esc 与交互
  overlayOpen: boolean;
  foregroundPrompt: boolean;
  fontSize: number;
  scrollback: number;
  cursorBlink: boolean;
  theme: TerminalThemeID;
  cursorStyle: "block" | "underline" | "bar";
  terminalType: string;
  sshReadyTimeout: number;
  keepaliveInterval: number;
  keepaliveCount: number;
  localShell: string;
  clientKey: string;
  autoReconnect: boolean;
  onToast: (kind: "ok" | "err" | "info", text: string) => void;
  /// 右键「快速命令」：开关侧栏（1.3.0 侧栏化后不再打开旧面板）
  onToggleQuickSidebar: () => void;
  /// 右键「广播输入」：打开独立广播弹窗（当前 tab 全窗格）
  onOpenBroadcast: () => void;
  /// 连接成功（session_opened，含重连成功）：回报书签 id 供 RECENT 回填
  onConnected?: (bookmarkId: string) => void;
  /// 连接相位上报（行为判定走枚举，显示文案走 detail）
  onPhase: (tabId: string, phase: PanePhase, detail?: string) => void;
  onSession: (tabId: string, sessionId: number | null) => void;
  onSessionEnd: (sessionId: number) => void;
  /// 放弃窗格：重连失败/取消/正常退出时把窗格退回引导页
  /// 放弃窗格：重连失败/取消/正常退出时把窗格退回引导页
  onAbandon: (tabId: string) => void;
  /// 把本窗格切为前台焦点（后台等待提示的切换入口使用）
  onFocusPane?: () => void;
  /// 切到另一个等待提示的窗格（前台弹窗内的切换入口，支持键盘）
  onSwitchPromptPane?: () => void;
  /// 上报本窗格待处理提示类型，供窗口内其他窗格协调切换入口
  onPromptPending?: (paneId: string, pending: "auth" | "hostKey" | null) => void;
};

export default function TerminalPane({
  tabId,
  connection,
  active,
  visible,
  overlayOpen,
  foregroundPrompt,
  fontSize,
  scrollback,
  cursorBlink,
  theme,
  cursorStyle,
  terminalType,
  sshReadyTimeout,
  keepaliveInterval,
  keepaliveCount,
  localShell,
  clientKey,
  autoReconnect,
  onPhase,
  onSession,
  onSessionEnd,
  onToast,
  onToggleQuickSidebar,
  onOpenBroadcast,
  onConnected,
  onAbandon,
  onFocusPane,
  onSwitchPromptPane,
  onPromptPending,
}: Props) {
  const hostRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const sessionRef = useRef<number | null>(null);
  /// 最近一次建成的会话 id：关标签/关窗格时卸载清理用它删暂存目录
  const lastSessionRef = useRef<number | null>(null);
  const dataDisposableRef = useRef<{ dispose: () => void } | null>(null);
  const visibleRef = useRef(visible);
  visibleRef.current = visible;
  const onSessionEndRef = useRef(onSessionEnd);
  onSessionEndRef.current = onSessionEnd;
  const onPhaseRef = useRef(onPhase);
  const connectionRef = useRef(connection);
  const [hostKeyPrompt, setHostKeyPrompt] = useState<HostKeyPrompt | null>(null);
  const [authPrompt, setAuthPrompt] = useState<AuthPrompt | null>(null);
  const [ctxMenu, setCtxMenu] = useState<{ x: number; y: number } | null>(null);
  const [reconnect, setReconnect] = useState<ReconnectPhase | null>(null);
  const [unstable, setUnstable] = useState(false);
  const [now, setNow] = useState(() => Date.now());
  const t = useT();
  const [authAnswers, setAuthAnswers] = useState<string[]>([]);
  /// 语言热切换后挂载期闭包（事件回调/状态机）仍取最新翻译函数
  const tRef = useRef(t);
  tRef.current = t;
  /// 提示对象与会话核对：同步镜像当前提示、前台聚焦与窗口浮层（应答与 Esc 只认当前对象）
  const hostKeyPromptRef = useRef<HostKeyPrompt | null>(null);
  const authPromptRef = useRef<AuthPrompt | null>(null);
  hostKeyPromptRef.current = hostKeyPrompt;
  authPromptRef.current = authPrompt;
  const activeRef = useRef(active);
  activeRef.current = active;
  const overlayOpenRef = useRef(overlayOpen);
  overlayOpenRef.current = overlayOpen;
  const onPromptPendingRef = useRef(onPromptPending);
  onPromptPendingRef.current = onPromptPending;
  const hostKeyDialogRef = useRef<HTMLDivElement | null>(null);
  const authDialogRef = useRef<HTMLDivElement | null>(null);

  /// 统一更新提示状态与对象镜像：迟到点击/事件只能看到当前提示
  function applyHostKeyPrompt(next: HostKeyPrompt | null) {
    hostKeyPromptRef.current = next;
    setHostKeyPrompt(next);
  }
  function applyAuthPrompt(next: AuthPrompt | null) {
    authPromptRef.current = next;
    setAuthPrompt(next);
  }

  onPhaseRef.current = onPhase;
  const themeRef = useRef(theme);
  themeRef.current = theme;

  const onToastRef = useRef(onToast);
  onToastRef.current = onToast;

  /// 连接成功回调（RECENT 回填）：事件闭包一次性注册，须经 ref 取最新
  const onConnectedRef = useRef(onConnected);
  onConnectedRef.current = onConnected;

  /// 建连参数与开关每渲染刷新：事件回调是挂载时注册的一次性闭包，不能直接读 props
  const latestRef = useRef({
    autoReconnect,
    terminalType,
    sshReadyTimeout,
    keepaliveInterval,
    keepaliveCount,
    localShell,
    onAbandon,
  });
  latestRef.current = {
    autoReconnect,
    terminalType,
    sshReadyTimeout,
    keepaliveInterval,
    keepaliveCount,
    localShell,
    onAbandon,
  };

  /// 重连内部状态（state 只负责渲染，判定一律读 ref）
  const reconPhaseRef = useRef<ReconnectPhase | null>(null);
  const attemptsRef = useRef(0);
  const timerRef = useRef<number | null>(null);
  const disposedRef = useRef(false);
  const retryNowRef = useRef<() => void>(() => {});
  const cancelRef = useRef<() => void>(() => {});
  // 拒绝主机密钥与取消交互认证都终止本次会话并清除重试。
  const cancelAuthRef = useRef<(id: number) => void>(() => {});

  /// 当前连接相位镜像：瞬态失败（写入失败/应答失败）只换 detail、相位不回退
  const phaseRef = useRef<PanePhase>("connecting");

  function reportPhase(phase: PanePhase, detail?: string) {
    phaseRef.current = phase;
    onPhaseRef.current(tabId, phase, detail);
  }

  function reportDetail(detail: string) {
    onPhaseRef.current(tabId, phaseRef.current, detail);
  }

  /// 仅在宿主已有非零布局时适配：隐藏标签/分屏尚未测量时容器为 0×0，
  /// FitAddon 会按最小值 2×1 重排终端，破坏缓冲区历史并把光标压到左上角
  function fitIfMeasured() {
    const host = hostRef.current;
    const fit = fitRef.current;
    if (!host || !fit) return;
    if (host.clientWidth === 0 || host.clientHeight === 0) return;
    try {
      fit.fit();
    } catch {
      // 容器尚未布局时忽略。
    }
  }

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;
    let disposed = false;
    // 事件可能早于创建命令返回，已结束的编号不能重新挂回窗格。
    let endedThrough = 0;
    disposedRef.current = false;

    const term = new Terminal({
      fontFamily: '"Maple Mono", "Cascadia Mono", monospace',
      fontSize,
      lineHeight: 1.18,
      cursorBlink,
      cursorStyle,
      scrollback,
      theme: terminalThemeFor(themeRef.current),
      allowProposedApi: true,
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    term.loadAddon(new WebLinksAddon());
    term.open(host);
    try {
      term.loadAddon(new WebglAddon());
    } catch {
      // WebGL 不可用时退回 xterm 默认渲染。
    }
    fitRef.current = fit;
    fitIfMeasured();
    // Windows 惯例快捷键：Ctrl+Shift+C 复制（有选区时）、Ctrl+Shift+V 粘贴、Ctrl+Shift+K 清屏
    // 返回 false 只跳过 xterm 的按键处理，不阻止浏览器默认动作
    term.attachCustomKeyEventHandler((event) => {
      if (event.type !== "keydown") return true;
      if (!event.ctrlKey || !event.shiftKey) return true;
      if (event.code === "KeyC" && term.hasSelection()) {
        void navigator.clipboard.writeText(term.getSelection()).catch(() => {});
        return false;
      }
      if (event.code === "KeyV") {
        // 不阻止默认动作时 WebView2 仍会派发原生「纯文本粘贴」事件，被 xterm 再粘一次
        event.preventDefault();
        void navigator.clipboard
          .readText()
          .then((text) => {
            if (text) term.paste(text);
          })
          .catch(() => {});
        return false;
      }
      if (event.code === "KeyK") {
        term.clear();
        return false;
      }
      return true;
    });
    termRef.current = term;

    const connection = connectionRef.current;
    const label =
      connection.kind === "local"
        ? tRef.current("pane.localTerminal")
        : `${connection.username}@${connection.host}:${connection.port}`;
    term.writeln(tRef.current("pane.terminalBanner", label));
    term.writeln("");

    const dataDisposable = term.onData((data) => {
      const id = sessionRef.current;
      if (id !== null) {
        void invoke("write_session", { sessionId: id, data }).catch((error) => {
          reportDetail(tRef.current("pane.writeFailed", String(error)));
        });
      }
    });
    dataDisposableRef.current = dataDisposable;

    const resizeDisposable = term.onResize(({ cols, rows }) => {
      const id = sessionRef.current;
      if (id !== null) {
        void invoke("resize_session", { sessionId: id, cols, rows }).catch(() => {});
      }
    });

    const observer = new ResizeObserver(() => {
      if (!visibleRef.current) return;
      fitIfMeasured();
    });
    observer.observe(host);

    let unlisten: (() => void) | undefined;
    let warnedVer = false;

    function clearTimers() {
      if (timerRef.current !== null) window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }

    function setPhase(next: ReconnectPhase | null) {
      reconPhaseRef.current = next;
      setReconnect(next);
    }

    function clearReconnect() {
      clearTimers();
      attemptsRef.current = 0;
      setPhase(null);
    }

    /// 结束窗格：清状态并退回引导页；toastText 非空时先提示
    function abandon(toastText?: string) {
      clearReconnect();
      if (toastText) onToastRef.current("err", toastText);
      latestRef.current.onAbandon(tabId);
    }

    /// 单次尝试：新建 Channel 与会话，成功与否都由事件推进（禁止以调用返回当成功）
    function startSession(reconnectAttempt?: number) {
      const conn = connectionRef.current;
      const cfg = latestRef.current;
      const channel = new Channel<ArrayBuffer>();
      channel.onmessage = (data) => term.write(new Uint8Array(data));

      let create: Promise<number>;
      if (conn.kind === "local") {
        create = invoke<number>("create_local_session", {
          cols: term.cols,
          rows: term.rows,
          command: cfg.localShell,
          terminalType: cfg.terminalType,
          clientKey,
          onData: channel,
        });
      } else if (conn.bookmarkId) {
        // 书签连接：跳板链与凭据由后端解析
        create = invoke<number>("create_ssh_session_for_bookmark", {
          cols: term.cols,
          rows: term.rows,
          clientKey,
          bookmarkId: conn.bookmarkId,
          onData: channel,
        });
      } else {
        create = invoke<number>("create_ssh_session", {
          cols: term.cols,
          rows: term.rows,
          clientKey,
          cfgJson: JSON.stringify({
            kind: "ssh",
            cols: term.cols,
            rows: term.rows,
            ssh_ready_timeout: cfg.sshReadyTimeout,
            keepalive_interval_ms: cfg.keepaliveInterval,
            keepalive_count_max: cfg.keepaliveCount,
            ssh: {
              host: conn.host,
              port: conn.port,
              username: conn.username,
              term: cfg.terminalType,
              auth: { Password: { password: conn.password } },
            },
          }),
          onData: channel,
        });
      }

      reportPhase(
        "connecting",
        conn.kind === "local"
          ? tRef.current("pane.startingLocal")
          : reconnectAttempt
            ? tRef.current("pane.reconnecting", reconnectAttempt, MAX_ATTEMPTS)
            : tRef.current("pane.connecting"),
      );
      void create
        .then((id) => {
          if (disposed || id <= endedThrough) {
            onSessionEndRef.current(id);
            void invoke("close_session", { sessionId: id }).catch(() => {});
            return;
          }
          sessionRef.current = id;
          lastSessionRef.current = id;
          onSession(tabId, id);
        })
        .catch((error) => {
          if (disposed) return;
          const keyError = conn.kind === "ssh" && keyErrorText(String(error), tRef.current);
          if (keyError) {
            reportPhase("closed", keyError);
            onSession(tabId, null);
            abandon(keyError);
            return;
          }
          term.writeln(tRef.current("pane.connectFailed", String(error)));
          reportPhase("closed", tRef.current("pane.connectFailed", String(error)));
          onSession(tabId, null);
          if (reconnectAttempt !== undefined) {
            // 建连调用本身抛错（配置/句柄），认证类不再重试
            const code = Number(/(\b2\d{3}\b)/.exec(String(error))?.[1] ?? 0);
            if (code >= 2000 && code < 3000) {
              abandon(tRef.current("ssh.reconnect.authFailed"));
              return;
            }
            scheduleReconnect(reconnectAttempt + 1);
          }
        });
    }

    /// 排下一次尝试：n 超过上限即收尾
    function scheduleReconnect(n: number) {
      if (disposed) return;
      if (n > MAX_ATTEMPTS) {
        abandon(tRef.current("ssh.reconnect.failed"));
        return;
      }
      if (!latestRef.current.autoReconnect) {
        abandon();
        return;
      }
      const delay = RETRY_DELAYS[Math.min(n - 1, RETRY_DELAYS.length - 1)];
      attemptsRef.current = n;
      clearTimers();
      // 同步刷新时间基准：waiting 首帧倒计时不能用挂载时刻的陈旧值
      setNow(Date.now());
      setPhase({ kind: "waiting", attempt: n, nextRetryAt: Date.now() + delay * 1000 });
      timerRef.current = window.setTimeout(() => {
        timerRef.current = null;
        attemptReconnect(n);
      }, delay * 1000);
    }

    /// 发起第 n 次尝试：关旧会话、换新会话，成功由 session_opened 确认
    function attemptReconnect(n: number) {
      if (disposed) return;
      if (!latestRef.current.autoReconnect) {
        abandon();
        return;
      }
      clearTimers();
      setPhase({ kind: "connecting", attempt: n });
      const old = sessionRef.current;
      sessionRef.current = null;
      onSession(tabId, null);
      if (old !== null) {
        onSessionEndRef.current(old);
        // close 幂等；不关会漏句柄（每次尝试一个）
        void invoke("close_session", { sessionId: old }).catch(() => {});
      }
      startSession(n);
    }

    /// 立即重试：connecting/authenticating 态忽略，避免并起第二条建连
    retryNowRef.current = () => {
      const phase = reconPhaseRef.current;
      if (!phase || phase.kind !== "waiting") return;
      clearTimers();
      attemptReconnect(phase.attempt);
    };
    cancelRef.current = () => {
      if (!reconPhaseRef.current) return;
      abandon();
    };

    cancelAuthRef.current = (id) => {
      if (disposed || id <= endedThrough || (sessionRef.current !== null && sessionRef.current !== id)) return;
      endedThrough = id;
      // 已登记会话由这里清理，避免卸载时重复关闭。尚未登记的仍由创建返回路径兜底。
      sessionRef.current = null;
      lastSessionRef.current = null;
      applyAuthPrompt(null);
      setAuthAnswers([]);
      applyHostKeyPrompt(null);
      onSessionEndRef.current(id);
      void invoke("close_session", { sessionId: id }).catch(() => {});
      abandon();
    };
    void listen<{ session_id: number; client_key: string; event: string }>(
      "squall://event",
      (event) => {
        if (event.payload.client_key !== clientKey) return;
        try {
          const envelope = JSON.parse(event.payload.event) as Envelope;
          const payload = envelope.payload ?? {};
          const sessionId = event.payload.session_id;
          if (disposed || sessionId <= endedThrough || (sessionRef.current !== null && sessionRef.current !== sessionId)) return;
          if (typeof envelope.ver === "number" && envelope.ver !== CONTRACT_VER && !warnedVer) {
            warnedVer = true;
            // 契约版本不匹配只记日志，不硬拒（未知事件仍走忽略分支）
            console.warn(`[squall] 事件信封版本 ${envelope.ver} 与客户端 ${CONTRACT_VER} 不一致`);
          }
          if (envelope.type === "session_opened") {
            setUnstable(false);
            if (reconPhaseRef.current) {
              clearReconnect();
              onToastRef.current("ok", tRef.current("ssh.reconnect.ok"));
            }
            reportPhase("connected");
            // RECENT 回填：仅书签连接有 bookmarkId；重连成功同走本分支（同一次「成功」语义）
            {
              const conn = connectionRef.current;
              if (conn.kind === "ssh" && conn.bookmarkId) {
                onConnectedRef.current?.(conn.bookmarkId);
              }
            }
          } else if (envelope.type === "session_closed") {
            endedThrough = sessionId;
            setAuthAnswers([]);
            applyHostKeyPrompt(null);
            applyAuthPrompt(null);
            setUnstable(false);
            // reason/code/message 在 payload 内（信封只有 ver/type/payload）；顶层字段仅作旧读法兜底
            const reason = String(payload.reason ?? envelope.reason ?? "");
            const code = Number(payload.code ?? envelope.code ?? 0);
            const message = String(payload.message ?? envelope.message ?? "");
            const keyError = reason !== "normal" && connection.kind === "ssh"
              ? keyErrorText(`${code}: ${message}`, tRef.current)
              : undefined;
            const detail = reason === "normal"
              ? undefined
              : message
                ? tRef.current("pane.closedWith", reason, message)
                : reason ? tRef.current("pane.closed", reason) : undefined;
            reportPhase("closed", keyError ?? detail);
            sessionRef.current = null;
            onSession(tabId, null);
            void invoke("close_session", { sessionId }).catch(() => {});
            onSessionEndRef.current(sessionId);
            if (keyError) {
              abandon(keyError);
              return;
            }

            const retryable = ["error", "peer_closed", "buffer_overflow"].includes(reason);
            // normal 下 code 是远端退出码（exit 2001 不是认证失败）
            const authFailed = reason !== "normal" && code >= 2000 && code < 3000;
            const inFlight = reconPhaseRef.current !== null;
            if (inFlight) {
              // 这次断开的是「重连尝试新建的会话」：推进下一次
              if (authFailed) {
                abandon(tRef.current("ssh.reconnect.authFailed"));
                return;
              }
              if (retryable && latestRef.current.autoReconnect) {
                scheduleReconnect(attemptsRef.current + 1);
              } else {
                abandon(reason === "normal" ? undefined : tRef.current("ssh.reconnect.failed"));
              }
              return;
            }
            if (
              reason !== "normal" &&
              retryable &&
              !authFailed &&
              connectionRef.current.kind === "ssh" &&
              latestRef.current.autoReconnect
            ) {
              attemptsRef.current = 0;
              scheduleReconnect(1);
              return;
            }
            abandon(
              authFailed
                ? tRef.current("ssh.reconnect.authFailed")
                : reason === "error"
                  ? message || undefined
                  : undefined,
            );
          } else if (envelope.type === "session_unstable") {
            setUnstable(payload.unstable === true);
          } else if (envelope.type === "host_key_prompt") {
            if (reconPhaseRef.current) {
              setPhase({ kind: "authenticating", attempt: reconPhaseRef.current.attempt });
            }
            applyHostKeyPrompt({
              ...(payload as unknown as Omit<HostKeyPrompt, "session_id">),
              session_id: sessionId,
            });
          } else if (envelope.type === "auth_prompt") {
            if (reconPhaseRef.current) {
              setPhase({ kind: "authenticating", attempt: reconPhaseRef.current.attempt });
            }
            const prompt = payload as unknown as Omit<AuthPrompt, "session_id">;
            applyAuthPrompt({ ...prompt, session_id: sessionId });
            setAuthAnswers(new Array(prompt.prompts?.length ?? 0).fill(""));
          } else if (envelope.type === "zmodem_start") {
            onToastRef.current("info", tRef.current("xfer.zmodem.start"));
          } else if (envelope.type === "zmodem_end") {
            if (payload.ok === true) {
              const file = typeof payload.file === "string" ? payload.file : "";
              onToastRef.current("ok", file ? `${tRef.current("xfer.saved")} ${file}` : tRef.current("xfer.zmodem.done"));
            } else {
              const text =
                typeof payload.message === "string" && payload.message
                  ? payload.message
                  : tRef.current("xfer.zmodem.failed");
              onToastRef.current("err", text);
            }
          } else if (envelope.type === "trzsz_start") {
            onToastRef.current("info", tRef.current("xfer.trzsz.start"));
          } else if (envelope.type === "trzsz_end") {
            if (payload.ok === true) {
              onToastRef.current("ok", tRef.current("xfer.trzsz.done"));
            } else {
              const text =
                typeof payload.message === "string" && payload.message
                  ? payload.message
                  : tRef.current("xfer.trzsz.failed");
              onToastRef.current("err", text);
            }
          }
        } catch {
          // 事件格式异常时忽略。
        }
      },
    )
      .then((fn) => {
        if (disposed) {
          fn();
        } else {
          unlisten = fn;
          startSession();
        }
      })
      .catch((error) => reportDetail(tRef.current("pane.subscribeFailed", String(error))));

    return () => {
      disposed = true;
      disposedRef.current = true;
      clearTimers();
      observer.disconnect();
      resizeDisposable.dispose();
      dataDisposable.dispose();
      dataDisposableRef.current = null;
      unlisten?.();
      const id = sessionRef.current ?? lastSessionRef.current;
      sessionRef.current = null;
      onSession(tabId, null);
      if (id !== null) {
        void invoke("close_session", { sessionId: id }).catch(() => {});
        // 主动关闭的核心回调静默，由 App 统一清理会话资源。
        onSessionEndRef.current(id);
      }
      term.dispose();
      termRef.current = null;
      fitRef.current = null;
    };
  }, []);

  // 倒计时：仅在 waiting 态每秒刷新一次
  useEffect(() => {
    if (reconnect?.kind !== "waiting") return;
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [reconnect?.kind]);

  // 关掉设置开关：停掉在途重连（attemptReconnect 入口另有守卫）
  useEffect(() => {
    if (!autoReconnect) cancelRef.current();
  }, [autoReconnect]);

  // 字号热应用（快捷键与设置抽屉即时生效，对齐 macOS updateNSView）
  useEffect(() => {
    const term = termRef.current;
    if (!term) return;
    term.options.fontSize = fontSize;
    fitIfMeasured();
  }, [fontSize]);
  // 回滚行数热应用
  useEffect(() => {
    const term = termRef.current;
    if (!term) return;
    if (term.options.scrollback !== scrollback) term.options.scrollback = scrollback;
  }, [scrollback]);
  // 光标风格 + 闪烁热应用（xterm 改 options 会自行重绘）
  useEffect(() => {
    const term = termRef.current;
    if (!term) return;
    if (term.options.cursorStyle !== cursorStyle) term.options.cursorStyle = cursorStyle;
    if (term.options.cursorBlink !== cursorBlink) term.options.cursorBlink = cursorBlink;
  }, [cursorStyle, cursorBlink]);
  // 仅在生效的终端配色变化时原地更新。
  useLayoutEffect(() => {
    if (termRef.current) termRef.current.options.theme = terminalThemeFor(theme);
  }, [theme]);
  useEffect(() => {
    if (!visible) return;
    const frame = requestAnimationFrame(() => fitIfMeasured());
    return () => cancelAnimationFrame(frame);
  }, [visible]);
  // 焦点由下方提示/终端统一收口：提示交互中不抢焦点，提示关闭后再回焦终端

  /// 提示应答/取消前置核对：仍是本次提示对象、本窗格前台聚焦且无其他窗口浮层、所属会话未切换
  function promptTargetCurrent<T extends { session_id: number }>(
    prompt: T | null,
    expected: { session_id: number } | null,
  ): prompt is T {
    if (!prompt || expected !== prompt || disposedRef.current) return false;
    if (!activeRef.current || overlayOpenRef.current) return false;
    const current = sessionRef.current;
    if (current !== null && current !== prompt.session_id) return false;
    return true;
  }

  /// 拒绝主机密钥：沿用既有取消路径关闭会话并退出重连，不触发重试
  function dismissHostKey(prompt: HostKeyPrompt | null) {
    if (!promptTargetCurrent(prompt, hostKeyPromptRef.current)) return;
    hostKeyPromptRef.current = null;
    cancelAuthRef.current(prompt.session_id);
  }

  function respondHostKey(prompt: HostKeyPrompt | null, accept: boolean, writeKnownHosts: boolean) {
    if (!promptTargetCurrent(prompt, hostKeyPromptRef.current)) return;
    if (!accept) {
      dismissHostKey(prompt);
      return;
    }
    // 同步清空镜像，防止连点或迟到点击重复应答同一提示
    hostKeyPromptRef.current = null;
    setHostKeyPrompt(null);
    void invoke("confirm_host_key", {
      sessionId: prompt.session_id,
      accept,
      writeKnownHosts,
    }).catch((error) => {
      if (disposedRef.current) return;
      if (writeKnownHosts && String(error).startsWith("6002:")) {
        onToastRef.current("err", tRef.current("pane.hostKeySaveFailed"));
      } else {
        reportDetail(tRef.current("pane.hostKeyFailed", String(error)));
      }
    });
  }

  /// 交互认证取消：沿用既有取消路径结束本次连接，不提交空答复
  function dismissAuth(prompt: AuthPrompt | null) {
    if (!promptTargetCurrent(prompt, authPromptRef.current)) return;
    authPromptRef.current = null;
    cancelAuthRef.current(prompt.session_id);
  }

  function respondAuth(prompt: AuthPrompt | null) {
    if (!promptTargetCurrent(prompt, authPromptRef.current)) return;
    const answers = [...authAnswers];
    // 同步清空镜像与草稿，防止连点重复提交或串用到下一提示
    authPromptRef.current = null;
    setAuthPrompt(null);
    setAuthAnswers([]);
    void invoke("answer_auth_prompt", {
      sessionId: prompt.session_id,
      answers,
    }).catch((error) => reportDetail(tRef.current("pane.authSubmitFailed", String(error))));
  }

  /// 文件选择并发起 zmodem/trzsz 发送（远端需先运行 rz/trz）
  async function pickAndSend(zmodem: boolean) {
    const id = sessionRef.current;
    if (id === null) return;
    const picked = await open({ multiple: true, directory: false }).catch(() => null);
    if (!picked || picked.length === 0) return;
    const paths = Array.isArray(picked) ? picked : [picked];
    await invoke(zmodem ? "zmodem_send" : "trzsz_send", { sessionId: id, paths }).catch((error) => {
      const title = t("xfer.sendFailed");
      const detail = String(error);
      const showToast = () => onToastRef.current("err", `${title}: ${detail}`);
      // 多选失败清单可能较长，保留到用户读完并关闭。
      if (paths.length > 1) return message(detail, { title, kind: "error" }).catch(showToast);
      showToast();
    });
  }

  /// 收起右键菜单并把焦点还给终端：点击菜单项或遮罩会让焦点落到按钮或 body，
  /// xterm 的 textarea 失焦后光标变空心、后续按键进不了终端
  function closeCtxMenu(restoreFocus = true) {
    setCtxMenu(null);
    if (restoreFocus) termRef.current?.focus();
  }

  function reconnectHint(): string {
    if (!reconnect) return "";
    const total = `${reconnect.attempt}/${MAX_ATTEMPTS}`;
    if (reconnect.kind === "waiting") {
      const seconds = Math.max(0, Math.ceil((reconnect.nextRetryAt - now) / 1000));
      return t("ssh.reconnect.waiting", total, `${seconds}s`);
    }
    if (reconnect.kind === "authenticating") return t("ssh.reconnect.auth", total);
    return t("ssh.reconnect.connecting", total);
  }

  /// 当前待处理提示：同窗格同时出现时交互认证渲染在后、视为最上层
  const promptPending = hostKeyPrompt !== null || authPrompt !== null;
  const topPromptKind: "auth" | "hostKey" | null = authPrompt
    ? "auth"
    : hostKeyPrompt
      ? "hostKey"
      : null;
  /// 仅前台聚焦且无其他窗口浮层的窗格挂出可交互弹窗；后台窗格保留等待提示与切换入口
  const promptInteractive = topPromptKind !== null && active && !overlayOpen;


  // 上报本窗格待处理提示类型，供 App 汇总其他等待窗格的切换入口；卸载时注销
  useLayoutEffect(() => {
    onPromptPendingRef.current?.(tabId, topPromptKind);
  }, [tabId, topPromptKind]);
  useEffect(() => () => onPromptPendingRef.current?.(tabId, null), [tabId]);

  // 任一窗格出现前台提示时收起菜单，焦点交给提示所属的窗格。
  useLayoutEffect(() => {
    if (ctxMenu && (promptInteractive || foregroundPrompt)) closeCtxMenu(false);
  }, [ctxMenu, promptInteractive, foregroundPrompt]);

  // 提示获焦：认证聚焦输入框；主机确认聚焦对话框本身（Tab 首站为拒绝，不默认接受）
  useLayoutEffect(() => {
    if (!promptInteractive) return;
    if (topPromptKind === "hostKey") {
      hostKeyDialogRef.current?.focus();
      return;
    }
    if (topPromptKind === "auth") {
      authDialogRef.current?.querySelector<HTMLElement>("input, button")?.focus();
    }
  }, [promptInteractive, topPromptKind, hostKeyPrompt, authPrompt]);

  // 终端回焦：提示交互中不抢提示焦点；提示关闭后恢复终端焦点（含关闭后的正确回焦）
  useEffect(() => {
    // 窗口级浮层打开期间不抢其焦点
    if (!active || !visible || promptInteractive || overlayOpen) return;
    const frame = requestAnimationFrame(() => termRef.current?.focus());
    return () => cancelAnimationFrame(frame);
  }, [active, visible, promptInteractive, overlayOpen]);
  // 仅当前提示接管键盘，避免 Tab 跳到背景的终端和关闭按钮。
  useLayoutEffect(() => {
    if (!active || overlayOpen || topPromptKind === null) return;
    function onKey(event: KeyboardEvent) {
      if (event.key === "Tab") {
        const dialog = topPromptKind === "auth" ? authDialogRef.current : hostKeyDialogRef.current;
        const controls = dialog?.querySelectorAll<HTMLElement>("input:enabled, button:enabled");
        if (!controls?.length) return;
        event.preventDefault();
        event.stopPropagation();
        const index = Array.from(controls).findIndex((control) => control === document.activeElement);
        const next = event.shiftKey ? (index <= 0 ? controls.length - 1 : index - 1) : (index + 1) % controls.length;
        controls[next].focus();
        return;
      }
      if (event.key !== "Escape") return;
      if (topPromptKind === "auth") {
        const prompt = authPromptRef.current;
        if (!promptTargetCurrent(prompt, authPromptRef.current)) return;
        event.preventDefault();
        event.stopPropagation();
        dismissAuth(prompt);
        return;
      }
      const prompt = hostKeyPromptRef.current;
      if (!promptTargetCurrent(prompt, hostKeyPromptRef.current)) return;
      event.preventDefault();
      event.stopPropagation();
      dismissHostKey(prompt);
    }
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [active, overlayOpen, topPromptKind]);
  return (
    <>
      <div
        className="terminal-host"
        style={{ backgroundColor: terminalThemeFor(theme).background }}
        ref={hostRef}
        onContextMenu={(event) => {
          // 终端右键菜单：复制/粘贴/清屏（对齐 macOS baseEntries，搜索与快速命令后续批次）
          event.preventDefault();
          if (promptPending || foregroundPrompt) return;
          setCtxMenu({ x: event.clientX, y: event.clientY });
        }}
      />

      {unstable && <div className="pane-unstable">{t("ssh.unstable")}</div>}

      {reconnect && !promptPending && (
        <div className="pane-reconnect">
          <div className="reconnect-card">
            <div className="reconnect-title">{t("ssh.reconnect.title")}</div>
            <div className="reconnect-hint">{reconnectHint()}</div>
            <div className="reconnect-actions">
              <button
                className="primary"
                disabled={reconnect.kind !== "waiting"}
                onClick={() => retryNowRef.current()}
              >
                {t("ssh.reconnect.retry")}
              </button>
              <button onClick={() => cancelRef.current()}>{t("common.cancel")}</button>
            </div>
          </div>
        </div>
      )}

      {ctxMenu && (
        <>
          <div
            className="menu-backdrop"
            onClick={() => closeCtxMenu()}
            onContextMenu={(event) => {
              event.preventDefault();
              closeCtxMenu();
            }}
          />
          <div className="context-menu" style={{ left: ctxMenu.x, top: ctxMenu.y }}>
            <button
              disabled={!termRef.current?.hasSelection()}
              onClick={() => {
                const term = termRef.current;
                const selection = term?.getSelection() ?? "";
                if (selection) void navigator.clipboard.writeText(selection).catch(() => {});
                closeCtxMenu();
              }}
            >
              {t("ctx.copy")}
            </button>
            <button
              onClick={() => {
                const term = termRef.current;
                closeCtxMenu();
                if (!term) return;
                void navigator.clipboard
                  .readText()
                  .then((text) => {
                    if (text) term.paste(text);
                  })
                  .catch(() => {});
              }}
            >
              {t("ctx.paste")}
            </button>
            <button
              onClick={() => {
                termRef.current?.clear();
                closeCtxMenu();
              }}
            >
              {t("ctx.clear")}
            </button>
            <button
              onClick={() => {
                closeCtxMenu();
                void pickAndSend(true);
              }}
            >
              {t("ctx.zmodemSend")}
            </button>
            <button
              onClick={() => {
                closeCtxMenu();
                void pickAndSend(false);
              }}
            >
              {t("ctx.trzszSend")}
            </button>
            <button
              onClick={() => {
                closeCtxMenu();
                onToggleQuickSidebar();
              }}
            >
              {t("ctx.quickCmd")}
            </button>
            <button
              onClick={() => {
                closeCtxMenu();
                onOpenBroadcast();
              }}
            >
              {t("ctx.broadcast")}
            </button>
            <button
              onClick={() => {
                closeCtxMenu();
                const id = sessionRef.current;
                if (id === null) return;
                // 核心按当前协议选择中止序列，重复请求可能取消刚重发的任务。
                void invoke("xfer_cancel", { sessionId: id, zmodem: true }).catch(() => {});
              }}
            >
              {t("ctx.cancelXfer")}
            </button>
          </div>
        </>
      )}

      {promptPending && !promptInteractive && (
        <button
          type="button"
          className={`pane-prompt-wait${overlayOpen ? "" : " pane-prompt-wait-raised"}`}
          title={t("pane.promptSwitchTitle")}
          onClick={(event) => {
            // 显式切换：阻止冒泡，避免外层窗格点击把焦点改回原窗格
            event.stopPropagation();
            onFocusPane?.();
          }}
        >
          <span className="pane-prompt-wait-title">
            {topPromptKind === "auth" ? t("pane.authPending") : t("pane.hostKeyPending")}
          </span>
          <span className="pane-prompt-wait-action">{t("pane.promptSwitch")}</span>
        </button>
      )}

      {promptInteractive && topPromptKind === "hostKey" && hostKeyPrompt && (
        <>
          <div className="modal-backdrop" />
          <div className="prompt-dialog-layer">
          <div
            ref={hostKeyDialogRef}
            className="modal prompt-modal"
            role="dialog"
            aria-modal="true"
            aria-label={t("hostkey.title")}
            tabIndex={-1}
          >
            <h2>{t("hostkey.title")}</h2>
            <p className="hint">
              {hostKeyPrompt.known_kind === "unknown"
                ? t("hostkey.unknown")
                : hostKeyPrompt.known_kind === "changed"
                  ? t("hostkey.changed")
                  : t("hostkey.conflict")}
            </p>
            <pre className="fingerprint">
              {hostKeyPrompt.host}:{hostKeyPrompt.port}
              {"\n"}
              {hostKeyPrompt.key_type}
              {"\n"}
              {hostKeyPrompt.fingerprint}
            </pre>
            <div className="modal-actions">
              <button onClick={() => respondHostKey(hostKeyPrompt, false, false)}>
                {t("hostkey.reject")}
              </button>
              <button onClick={() => respondHostKey(hostKeyPrompt, true, false)}>
                {t("hostkey.acceptOnce")}
              </button>
              <button className="primary" onClick={() => respondHostKey(hostKeyPrompt, true, true)}>
                {t("hostkey.acceptWrite")}
              </button>
            </div>
            {onSwitchPromptPane && (
              <div className="prompt-switch-row">
                <button
                  type="button"
                  className="prompt-switch"
                  title={t("pane.promptSwitchOther")}
                  onClick={(event) => {
                    // 切换点击不得冒泡回当前窗格外层点击处理器
                    event.stopPropagation();
                    onSwitchPromptPane();
                  }}
                >
                  {t("pane.promptSwitchOther")}
                </button>
              </div>
            )}
          </div>
          </div>
        </>
      )}

      {promptInteractive && topPromptKind === "auth" && authPrompt && (
        <>
          <div className="modal-backdrop" />
          <div className="prompt-dialog-layer">
          <div
            ref={authDialogRef}
            className="modal prompt-modal"
            role="dialog"
            aria-modal="true"
            aria-label={authPrompt.name || t("auth.title")}
          >
            <h2>{authPrompt.name || t("auth.title")}</h2>
            {authPrompt.instruction && <p className="hint">{authPrompt.instruction}</p>}
            {authPrompt.prompts.map((item, index) => (
              <label key={index}>
                {item.prompt}
                <input
                  autoFocus={index === 0}
                  type={item.echo ? "text" : "password"}
                  value={authAnswers[index] ?? ""}
                  onChange={(event) => {
                    const next = [...authAnswers];
                    next[index] = event.target.value;
                    setAuthAnswers(next);
                  }}
                />
              </label>
            ))}
            <p className="hint prompt-cancel-hint">{t("auth.cancelHint")}</p>
            <div className="modal-actions">
              <button onClick={() => dismissAuth(authPrompt)} title={t("auth.cancelHint")}>
                {t("common.cancel")}
              </button>
              <button className="primary" onClick={() => respondAuth(authPrompt)}>
                {t("common.ok")}
              </button>
            </div>
            {onSwitchPromptPane && (
              <div className="prompt-switch-row">
                <button
                  type="button"
                  className="prompt-switch"
                  title={t("pane.promptSwitchOther")}
                  onClick={(event) => {
                    // 切换点击不得冒泡回当前窗格外层点击处理器
                    event.stopPropagation();
                    onSwitchPromptPane();
                  }}
                >
                  {t("pane.promptSwitchOther")}
                </button>
              </div>
            )}
          </div>
          </div>
        </>
      )}
    </>
  );
}
