import { Channel, invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { FitAddon } from "@xterm/addon-fit";
import { WebLinksAddon } from "@xterm/addon-web-links";
import { WebglAddon } from "@xterm/addon-webgl";
import { Terminal } from "@xterm/xterm";
import { useEffect, useRef, useState } from "react";
import "@xterm/xterm/css/xterm.css";

const TERMINAL_THEME = {
  background: "#0b0e14",
  foreground: "#d7dae0",
  cursor: "#f5a623",
  cursorAccent: "#0b0e14",
  selectionBackground: "#2a3140",
  black: "#11151d",
  red: "#e06c75",
  green: "#98c379",
  yellow: "#e5c07b",
  blue: "#61afef",
  magenta: "#c678dd",
  cyan: "#56b6c2",
  white: "#d7dae0",
  brightBlack: "#5c6370",
  brightRed: "#ef7b85",
  brightGreen: "#a9d48a",
  brightYellow: "#f0cf8c",
  brightBlue: "#7cc2f5",
  brightMagenta: "#d79ae6",
  brightCyan: "#6fc7d2",
  brightWhite: "#ffffff",
};

type HostKeyPrompt = {
  session_id: number;
  host: string;
  port: number;
  key_type: string;
  fingerprint: string;
  known_kind: string;
};

type AuthPrompt = {
  session_id: number;
  name: string;
  instruction: string;
  prompts: { prompt: string; echo: boolean }[];
};

type Envelope = {
  type?: string;
  payload?: Record<string, unknown>;
  reason?: string;
  message?: string;
};

export default function App() {
  const hostRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const sessionRef = useRef<number | null>(null);
  const dataDisposableRef = useRef<{ dispose: () => void } | null>(null);
  const [status, setStatus] = useState("等待连接");
  const [showSsh, setShowSsh] = useState(false);
  const [sshHost, setSshHost] = useState("");
  const [sshPort, setSshPort] = useState("22");
  const [sshUser, setSshUser] = useState("");
  const [sshPassword, setSshPassword] = useState("");
  const [hostKeyPrompt, setHostKeyPrompt] = useState<HostKeyPrompt | null>(null);
  const [authPrompt, setAuthPrompt] = useState<AuthPrompt | null>(null);
  const [authAnswers, setAuthAnswers] = useState<string[]>([]);
  const [modalError, setModalError] = useState("");

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;

    const term = new Terminal({
      fontFamily: '"Maple Mono", "Cascadia Mono", monospace',
      fontSize: 14,
      lineHeight: 1.18,
      cursorBlink: true,
      scrollback: 3000,
      theme: TERMINAL_THEME,
      allowProposedApi: true,
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    term.loadAddon(new WebLinksAddon());
    term.open(host);
    try {
      term.loadAddon(new WebglAddon());
    } catch {
      // WebGL 不可用时退回 xterm 默认渲染，不影响功能。
    }
    fit.fit();
    termRef.current = term;
    term.writeln("Squall 疾风终端 / Windows Phase 0");
    term.writeln("可用：本地终端、SSH 密码连接、host key 确认、2FA。");
    term.writeln("");

    term.onResize(({ cols, rows }) => {
      const id = sessionRef.current;
      if (id !== null) {
        void invoke("resize_session", { sessionId: id, cols, rows }).catch(() => {});
      }
    });

    const observer = new ResizeObserver(() => {
      try {
        fit.fit();
      } catch {
        // 容器尚未布局时忽略。
      }
    });
    observer.observe(host);

    return () => {
      observer.disconnect();
      dataDisposableRef.current?.dispose();
      dataDisposableRef.current = null;
      const id = sessionRef.current;
      sessionRef.current = null;
      if (id !== null) {
        void invoke("close_session", { sessionId: id }).catch(() => {});
      }
      term.dispose();
      termRef.current = null;
    };
  }, []);

  useEffect(() => {
    let unlisten: (() => void) | undefined;
    void listen<{ session_id: number; event: string }>("squall://event", (event) => {
      try {
        const envelope = JSON.parse(event.payload.event) as Envelope;
        const payload = envelope.payload ?? {};
        const sessionId = event.payload.session_id;
        if (envelope.type === "session_opened") {
          if (sessionRef.current === sessionId) setStatus("会话已打开");
        } else if (envelope.type === "session_closed") {
          if (sessionRef.current === sessionId) {
            setStatus(
              `会话已关闭${envelope.reason ? `（${envelope.reason}）` : ""}${
                envelope.message ? `：${envelope.message}` : ""
              }`,
            );
            sessionRef.current = null;
          }
        } else if (envelope.type === "host_key_prompt") {
          setHostKeyPrompt({
            ...(payload as unknown as Omit<HostKeyPrompt, "session_id">),
            session_id: sessionId,
          });
        } else if (envelope.type === "auth_prompt") {
          const prompt = payload as unknown as Omit<AuthPrompt, "session_id">;
          setAuthPrompt({ ...prompt, session_id: sessionId });
          setAuthAnswers(new Array(prompt.prompts?.length ?? 0).fill(""));
        }
      } catch {
        // 事件格式异常时只忽略，不影响终端数据通路。
      }
    }).then((fn) => {
      unlisten = fn;
    });
    return () => {
      unlisten?.();
    };
  }, []);

  function closeCurrent(updateStatus = true) {
    const id = sessionRef.current;
    if (id === null) return;
    sessionRef.current = null;
    dataDisposableRef.current?.dispose();
    dataDisposableRef.current = null;
    void invoke("close_session", { sessionId: id }).catch(() => {});
    if (updateStatus) setStatus("等待连接");
  }

  async function startSession(
    create: (channel: Channel<ArrayBuffer>, term: Terminal) => Promise<number>,
    label: string,
  ) {
    const term = termRef.current;
    if (!term) return;
    closeCurrent(false);
    term.reset();
    setModalError("");
    setStatus(label);
    const channel = new Channel<ArrayBuffer>();
    channel.onmessage = (data) => {
      term.write(new Uint8Array(data));
    };
    try {
      const id = await create(channel, term);
      sessionRef.current = id;
      dataDisposableRef.current?.dispose();
      dataDisposableRef.current = term.onData((data) => {
        void invoke("write_session", { sessionId: id, data }).catch((error) => {
          setStatus(`写入失败：${String(error)}`);
        });
      });
      term.focus();
    } catch (error) {
      setStatus(`连接失败：${String(error)}`);
      setModalError(String(error));
    }
  }

  function connectLocal() {
    void startSession(
      (channel, term) =>
        invoke<number>("create_local_session", {
          cols: term.cols,
          rows: term.rows,
          onData: channel,
        }),
      "正在启动本地终端...",
    );
  }

  function connectSsh() {
    const host = sshHost.trim();
    const username = sshUser.trim();
    if (!host || !username) {
      setModalError("主机与用户名不能为空");
      return;
    }
    const port = Number(sshPort) || 22;
    const cfg = {
      kind: "ssh",
      cols: termRef.current?.cols ?? 80,
      rows: termRef.current?.rows ?? 24,
      ssh: {
        host,
        port,
        username,
        auth: { Password: { password: sshPassword } },
      },
    };
    setShowSsh(false);
    setSshPassword("");
    void startSession(
      (channel, term) =>
        invoke<number>("create_ssh_session", {
          cols: term.cols,
          rows: term.rows,
          cfgJson: JSON.stringify(cfg),
          onData: channel,
        }),
      `正在连接 ${username}@${host}:${port}...`,
    );
  }

  function respondHostKey(accept: boolean, writeKnownHosts: boolean) {
    const prompt = hostKeyPrompt;
    if (!prompt) return;
    setHostKeyPrompt(null);
    void invoke("confirm_host_key", {
      sessionId: prompt.session_id,
      accept,
      writeKnownHosts,
    }).catch((error) => setStatus(`host key 应答失败：${String(error)}`));
  }

  function respondAuth() {
    const prompt = authPrompt;
    if (!prompt) return;
    setAuthPrompt(null);
    void invoke("answer_auth_prompt", {
      sessionId: prompt.session_id,
      answers: authAnswers,
    }).catch((error) => setStatus(`认证应答失败：${String(error)}`));
  }

  return (
    <div className="app">
      <div className="titlebar">
        <span className="brand">SQUALL</span>
        <span className="sub">疾风终端 / Windows Phase 0</span>
        <span className="spacer" />
        <span className="status">{status}</span>
        <button onClick={connectLocal}>本地终端</button>
        <button
          onClick={() => {
            setModalError("");
            setShowSsh(true);
          }}
        >
          SSH 连接
        </button>
        <button className="ghost" onClick={() => closeCurrent()}>
          关闭
        </button>
      </div>

      <div className="terminal-wrap">
        <div className="terminal-host" ref={hostRef} />
      </div>

      {showSsh && (
        <div className="modal-backdrop">
          <form
            className="modal"
            onSubmit={(event) => {
              event.preventDefault();
              connectSsh();
            }}
          >
            <h2>SSH 连接</h2>
            <label>
              主机
              <input
                autoFocus
                value={sshHost}
                onChange={(event) => setSshHost(event.target.value)}
                placeholder="192.168.1.10 或 example.com"
              />
            </label>
            <div className="split">
              <label>
                端口
                <input value={sshPort} onChange={(event) => setSshPort(event.target.value)} inputMode="numeric" />
              </label>
              <label>
                用户名
                <input value={sshUser} onChange={(event) => setSshUser(event.target.value)} placeholder="root" />
              </label>
            </div>
            <label>
              密码
              <input
                type="password"
                value={sshPassword}
                onChange={(event) => setSshPassword(event.target.value)}
              />
            </label>
            {modalError && <div className="modal-error">{modalError}</div>}
            <div className="modal-actions">
              <button type="button" onClick={() => setShowSsh(false)}>
                取消
              </button>
              <button type="submit" className="primary">
                连接
              </button>
            </div>
          </form>
        </div>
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
    </div>
  );
}
