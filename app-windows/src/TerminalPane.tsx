import { open } from "@tauri-apps/plugin-dialog";
import { useT } from "./L10n";
import { Channel, invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { FitAddon } from "@xterm/addon-fit";
import { WebLinksAddon } from "@xterm/addon-web-links";
import { WebglAddon } from "@xterm/addon-webgl";
import { Terminal } from "@xterm/xterm";
import { useEffect, useRef, useState } from "react";
import type { AuthPrompt, Connection, Envelope, HostKeyPrompt } from "./types";
import "@xterm/xterm/css/xterm.css";

/// 终端主题两套（取值对齐 macOS TerminalTheme：琥珀暗 / 纸白，勿手改数值）
const TERMINAL_THEMES: Record<string, { [key: string]: string }> = {
  dark: {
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
  light: {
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

function terminalThemeFor(theme: string): { [key: string]: string } {
  return TERMINAL_THEMES[theme] ?? TERMINAL_THEMES.dark;
}

type Props = {
  tabId: string;
  connection: Connection;
  active: boolean;
  fontSize: number;
  scrollback: number;
  cursorBlink: boolean;
  theme: string;
  cursorStyle: "block" | "underline" | "bar";
  terminalType: string;
  sshReadyTimeout: number;
  keepaliveInterval: number;
  keepaliveCount: number;
  localShell: string;
  clientKey: string;
  onToast: (kind: "ok" | "err" | "info", text: string) => void;
  onOpenQuickCommands: (broadcast: boolean) => void;
  onStatus: (tabId: string, status: string) => void;
  onSession: (tabId: string, sessionId: number | null) => void;
};

export default function TerminalPane({
  tabId,
  connection,
  active,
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
  onStatus,
  onSession,
  onToast,
  onOpenQuickCommands,
}: Props) {
  const hostRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const sessionRef = useRef<number | null>(null);
  const dataDisposableRef = useRef<{ dispose: () => void } | null>(null);
  const activeRef = useRef(active);
  const onStatusRef = useRef(onStatus);
  const connectionRef = useRef(connection);
  const [hostKeyPrompt, setHostKeyPrompt] = useState<HostKeyPrompt | null>(null);
  const [authPrompt, setAuthPrompt] = useState<AuthPrompt | null>(null);
  const [ctxMenu, setCtxMenu] = useState<{ x: number; y: number } | null>(null);
  const t = useT();
  const [authAnswers, setAuthAnswers] = useState<string[]>([]);

  activeRef.current = active;
  onStatusRef.current = onStatus;
  const themeRef = useRef(theme);
  themeRef.current = theme;

  const onToastRef = useRef(onToast);
  onToastRef.current = onToast;
  function report(status: string) {
    onStatusRef.current(tabId, status);
  }

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;
    let disposed = false;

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
    fit.fit();
    // Windows 惯例快捷键：Ctrl+Shift+C 复制（有选区时）、Ctrl+Shift+V 粘贴、Ctrl+Shift+K 清屏
    // 返回 false 阻止 xterm 把按键写入终端
    term.attachCustomKeyEventHandler((event) => {
      if (event.type !== "keydown") return true;
      if (!event.ctrlKey || !event.shiftKey) return true;
      if (event.code === "KeyC" && term.hasSelection()) {
        void navigator.clipboard.writeText(term.getSelection()).catch(() => {});
        return false;
      }
      if (event.code === "KeyV") {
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
    fitRef.current = fit;

    const connection = connectionRef.current;
    const label =
      connection.kind === "local"
        ? "本地终端"
        : `${connection.username}@${connection.host}:${connection.port}`;
    term.writeln(`Squall 疾风终端 / ${label}`);
    term.writeln("");

    const channel = new Channel<ArrayBuffer>();
    channel.onmessage = (data) => term.write(new Uint8Array(data));

    const dataDisposable = term.onData((data) => {
      const id = sessionRef.current;
      if (id !== null) {
        void invoke("write_session", { sessionId: id, data }).catch((error) => {
          report(`写入失败：${String(error)}`);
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
      if (!activeRef.current) return;
      try {
        fit.fit();
      } catch {
        // 容器尚未布局时忽略。
      }
    });
    observer.observe(host);

    let unlisten: (() => void) | undefined;

    const start = () => {
      let create: Promise<number>;
      if (connection.kind === "local") {
        create = invoke<number>("create_local_session", {
          cols: term.cols,
          rows: term.rows,
          command: localShell,
          clientKey,
          onData: channel,
        });
      } else if (connection.bookmarkId) {
        // 书签连接：跳板链与凭据由后端解析
        create = invoke<number>("create_ssh_session_for_bookmark", {
          cols: term.cols,
          rows: term.rows,
          clientKey,
          bookmarkId: connection.bookmarkId,
          onData: channel,
        });
      } else if (connection.sshConfig) {
        // ssh config 条目：key/agent 认证 + 后端预展开的跳板链
        const entry = connection.sshConfig;
        create = invoke<number>("create_ssh_session", {
          cols: term.cols,
          rows: term.rows,
          clientKey,
          cfgJson: JSON.stringify({
            kind: "ssh",
            cols: term.cols,
            rows: term.rows,
            ssh_ready_timeout: sshReadyTimeout,
            keepalive_interval_ms: keepaliveInterval,
            keepalive_count_max: keepaliveCount,
            ssh: {
              host: entry.host_name || entry.alias,
              port: entry.port || 22,
              username: entry.user || "",
              term: terminalType,
              auth: entry.identity_key
                ? { Key: { private_key: entry.identity_key } }
                : "Agent",
              hops: entry.hops,
            },
          }),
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
            ssh_ready_timeout: sshReadyTimeout,
            keepalive_interval_ms: keepaliveInterval,
            keepalive_count_max: keepaliveCount,
            ssh: {
              host: connection.host,
              port: connection.port,
              username: connection.username,
              term: terminalType,
              auth: { Password: { password: connection.password } },
            },
          }),
          onData: channel,
        });
      }

      report(connection.kind === "local" ? "正在启动本地终端..." : "正在连接...");
      void create
        .then((id) => {
          if (disposed) {
            void invoke("close_session", { sessionId: id }).catch(() => {});
            return;
          }
          sessionRef.current = id;
          onSession(tabId, id);
        })
        .catch((error) => {
          term.writeln(`连接失败：${String(error)}`);
          report(`连接失败：${String(error)}`);
          onSession(tabId, null);
        });
    };

    void listen<{ session_id: number; client_key: string; event: string }>(
      "squall://event",
      (event) => {
        if (event.payload.client_key !== clientKey) return;
        try {
          const envelope = JSON.parse(event.payload.event) as Envelope;
          const payload = envelope.payload ?? {};
          const sessionId = event.payload.session_id;
          if (envelope.type === "session_opened") {
            report("已连接");
          } else if (envelope.type === "session_closed") {
            setHostKeyPrompt(null);
            setAuthPrompt(null);
            const message = envelope.message ? `：${envelope.message}` : "";
            report(`已断开${envelope.reason ? `（${envelope.reason}）` : ""}${message}`);
            sessionRef.current = null;
            onSession(tabId, null);
          } else if (envelope.type === "host_key_prompt") {
            setHostKeyPrompt({
              ...(payload as unknown as Omit<HostKeyPrompt, "session_id">),
              session_id: sessionId,
            });
          } else if (envelope.type === "auth_prompt") {
            const prompt = payload as unknown as Omit<AuthPrompt, "session_id">;
            setAuthPrompt({ ...prompt, session_id: sessionId });
            setAuthAnswers(new Array(prompt.prompts?.length ?? 0).fill(""));
          } else if (envelope.type === "zmodem_start") {
            onToastRef.current("info", t("xfer.zmodem.start"));
          } else if (envelope.type === "zmodem_end") {
            if (payload.ok === true) {
              const file = typeof payload.file === "string" ? payload.file : "";
              onToastRef.current("ok", file ? `${t("xfer.saved")} ${file}` : t("xfer.zmodem.done"));
            } else {
              const text =
                typeof payload.message === "string" && payload.message
                  ? payload.message
                  : t("xfer.zmodem.failed");
              onToastRef.current("err", text);
            }
          } else if (envelope.type === "trzsz_start") {
            onToastRef.current("info", t("xfer.trzsz.start"));
          } else if (envelope.type === "trzsz_end") {
            if (payload.ok === true) {
              onToastRef.current("ok", t("xfer.trzsz.done"));
            } else {
              const text =
                typeof payload.message === "string" && payload.message
                  ? payload.message
                  : t("xfer.trzsz.failed");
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
          start();
        }
      })
      .catch((error) => report(`事件订阅失败：${String(error)}`));

    return () => {
      disposed = true;
      observer.disconnect();
      resizeDisposable.dispose();
      dataDisposable.dispose();
      dataDisposableRef.current = null;
      unlisten?.();
      const id = sessionRef.current;
      sessionRef.current = null;
      onSession(tabId, null);
      if (id !== null) {
        void invoke("close_session", { sessionId: id }).catch(() => {});
      }
      term.dispose();
      termRef.current = null;
      fitRef.current = null;
    };
  }, []);



  // 字号热应用（快捷键与设置抽屉即时生效，对齐 macOS updateNSView）
  useEffect(() => {
    const term = termRef.current;
    if (!term) return;
    term.options.fontSize = fontSize;
    try {
      fitRef.current?.fit();
    } catch {
      // 忽略未布局
    }
  }, [fontSize]);
  // 主题热切换：UI 与终端配色同时换（勿需重建终端）
  useEffect(() => {
    if (termRef.current) termRef.current.options.theme = terminalThemeFor(theme);
  }, [theme]);
  useEffect(() => {
    if (!active) return;
    requestAnimationFrame(() => {
      try {
        fitRef.current?.fit();
      } catch {
        // 忽略未布局。
      }
      termRef.current?.focus();
    });
  }, [active]);

  function respondHostKey(accept: boolean, writeKnownHosts: boolean) {
    const prompt = hostKeyPrompt;
    if (!prompt) return;
    setHostKeyPrompt(null);
    void invoke("confirm_host_key", {
      sessionId: prompt.session_id,
      accept,
      writeKnownHosts,
    }).catch((error) => report(`host key 应答失败：${String(error)}`));
  }

  function respondAuth() {
    const prompt = authPrompt;
    if (!prompt) return;
    setAuthPrompt(null);
    void invoke("answer_auth_prompt", {
      sessionId: prompt.session_id,
      answers: authAnswers,
    }).catch((error) => report(`认证应答失败：${String(error)}`));
  }


  /// 文件选择并发起 zmodem/trzsz 发送（远端需先运行 rz/trz）
  async function pickAndSend(zmodem: boolean) {
    const id = sessionRef.current;
    if (id === null) return;
    const picked = await open({ multiple: true, directory: false }).catch(() => null);
    if (!picked || picked.length === 0) return;
    const paths = Array.isArray(picked) ? picked : [picked];
    await invoke(zmodem ? "zmodem_send" : "trzsz_send", { sessionId: id, paths }).catch((error) => {
      onToastRef.current("err", `${t("xfer.sendFailed")}: ${String(error)}`);
    });
  }
  return (
    <>
      <div
        className="terminal-host"
        ref={hostRef}
        onContextMenu={(event) => {
          // 终端右键菜单：复制/粘贴/清屏（对齐 macOS baseEntries，搜索与快速命令后续批次）
          event.preventDefault();
          setCtxMenu({ x: event.clientX, y: event.clientY });
        }}
      />

      {ctxMenu && (
        <>
          <div
            className="menu-backdrop"
            onClick={() => setCtxMenu(null)}
            onContextMenu={(event) => {
              event.preventDefault();
              setCtxMenu(null);
            }}
          />
          <div className="context-menu" style={{ left: ctxMenu.x, top: ctxMenu.y }}>
            <button
              disabled={!termRef.current?.hasSelection()}
              onClick={() => {
                const term = termRef.current;
                const selection = term?.getSelection() ?? "";
                if (selection) void navigator.clipboard.writeText(selection).catch(() => {});
                setCtxMenu(null);
              }}
            >
              {t("ctx.copy")}
            </button>
            <button
              onClick={() => {
                const term = termRef.current;
                setCtxMenu(null);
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
                setCtxMenu(null);
              }}
            >
              {t("ctx.clear")}
            </button>
            <button
              onClick={() => {
                setCtxMenu(null);
                void pickAndSend(true);
              }}
            >
              {t("ctx.zmodemSend")}
            </button>
            <button
              onClick={() => {
                setCtxMenu(null);
                void pickAndSend(false);
              }}
            >
              {t("ctx.trzszSend")}
            </button>
            <button
              onClick={() => {
                setCtxMenu(null);
                onOpenQuickCommands(false);
              }}
            >
              {t("ctx.quickCmd")}
            </button>
            <button
              onClick={() => {
                setCtxMenu(null);
                onOpenQuickCommands(true);
              }}
            >
              {t("ctx.broadcast")}
            </button>
            <button
              onClick={() => {
                setCtxMenu(null);
                const id = sessionRef.current;
                if (id === null) return;
                void invoke("xfer_cancel", { sessionId: id, zmodem: true }).catch(() => {});
                void invoke("xfer_cancel", { sessionId: id, zmodem: false }).catch(() => {});
              }}
            >
              {t("ctx.cancelXfer")}
            </button>
          </div>
        </>
      )}

      {hostKeyPrompt && (
        <div className="modal-backdrop">
          <div className="modal">
            <h2>主机密钥确认</h2>
            <p className="hint">
              {hostKeyPrompt.known_kind === "unknown"
                ? "首次连接此主机"
                : hostKeyPrompt.known_kind === "changed"
                  ? "主机密钥与已知记录不一致"
                  : "与其他记录冲突"}
            </p>
            <pre className="fingerprint">
              {hostKeyPrompt.host}:{hostKeyPrompt.port}
              {"\n"}
              {hostKeyPrompt.key_type}
              {"\n"}
              {hostKeyPrompt.fingerprint}
            </pre>
            <div className="modal-actions">
              <button onClick={() => respondHostKey(false, false)}>拒绝</button>
              <button onClick={() => respondHostKey(true, false)}>仅本次接受</button>
              <button className="primary" onClick={() => respondHostKey(true, true)}>
                接受并写入
              </button>
            </div>
          </div>
        </div>
      )}

      {authPrompt && (
        <div className="modal-backdrop">
          <div className="modal">
            <h2>{authPrompt.name || "身份验证"}</h2>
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
            <div className="modal-actions">
              <button onClick={() => setAuthPrompt(null)}>取消</button>
              <button className="primary" onClick={respondAuth}>
                提交
              </button>
            </div>
          </div>
        </div>
      )}
    </>
  );
}
