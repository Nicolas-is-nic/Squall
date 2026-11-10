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

export default function App() {
  const hostRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const sessionRef = useRef<number | null>(null);
  const dataDisposableRef = useRef<{ dispose: () => void } | null>(null);
  const [status, setStatus] = useState("等待连接");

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
    fitRef.current = fit;
    term.writeln("Squall 疾风终端 / Windows Phase 0");
    term.writeln("点击“新建本地终端”启动 PowerShell 或 cmd。");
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
      fitRef.current = null;
    };
  }, []);

  useEffect(() => {
    let unlisten: (() => void) | undefined;
    void listen<{ session_id: number; event: string }>("squall://event", (event) => {
      try {
        const envelope = JSON.parse(event.payload.event) as { type?: string; reason?: string };
        if (envelope.type === "session_opened") setStatus("会话已打开");
        if (envelope.type === "session_closed") {
          setStatus(`会话已关闭${envelope.reason ? `（${envelope.reason}）` : ""}`);
          sessionRef.current = null;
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

  async function createLocal() {
    const term = termRef.current;
    if (!term || sessionRef.current !== null) return;
    setStatus("正在启动本地终端...");
    const channel = new Channel<ArrayBuffer>();
    channel.onmessage = (data) => {
      term.write(new Uint8Array(data));
    };
    try {
      const id = await invoke<number>("create_local_session", {
        cols: term.cols,
        rows: term.rows,
        onData: channel,
      });
      sessionRef.current = id;
      dataDisposableRef.current?.dispose();
      dataDisposableRef.current = term.onData((data) => {
        void invoke("write_session", { sessionId: id, data }).catch((error) => {
          setStatus(`写入失败：${String(error)}`);
        });
      });
      setStatus("本地终端已连接");
      term.focus();
    } catch (error) {
      setStatus(`启动失败：${String(error)}`);
    }
  }

  function closeLocal() {
    const id = sessionRef.current;
    if (id === null) return;
    sessionRef.current = null;
    dataDisposableRef.current?.dispose();
    dataDisposableRef.current = null;
    void invoke("close_session", { sessionId: id }).catch(() => {});
    setStatus("等待连接");
  }

  return (
    <div className="app">
      <div className="titlebar">
        <span className="brand">SQUALL</span>
        <span className="sub">疾风终端 / Windows Phase 0</span>
        <span className="spacer" />
        <span className="status">{status}</span>
        <button onClick={createLocal} disabled={status === "本地终端已连接"}>
          新建本地终端
        </button>
        <button className="ghost" onClick={closeLocal}>
          关闭
        </button>
      </div>
      <div className="terminal-wrap">
        <div className="terminal-host" ref={hostRef} />
      </div>
    </div>
  );
}
