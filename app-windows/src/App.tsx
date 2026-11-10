import { useEffect, useRef, useState } from "react";
import TerminalPane from "./TerminalPane";
import type { Tab } from "./types";
import "./styles.css";

export default function App() {
  const [tabs, setTabs] = useState<Tab[]>([]);
  const [activeId, setActiveId] = useState<string | null>(null);
  const [showSsh, setShowSsh] = useState(false);
  const [sshHost, setSshHost] = useState("");
  const [sshPort, setSshPort] = useState("22");
  const [sshUser, setSshUser] = useState("");
  const [sshPassword, setSshPassword] = useState("");
  const [modalError, setModalError] = useState("");
  const localSeq = useRef(0);

  const activeTab = tabs.find((tab) => tab.id === activeId) ?? null;

  function addTab(connection: Tab["connection"], title: string) {
    const id = crypto.randomUUID();
    setTabs((prev) => [...prev, { id, title, connection, status: "正在连接..." }]);
    setActiveId(id);
  }

  function createLocal() {
    localSeq.current += 1;
    addTab({ kind: "local" }, `本地终端 ${localSeq.current}`);
  }

  function createSsh() {
    const host = sshHost.trim();
    const username = sshUser.trim();
    if (!host || !username) {
      setModalError("主机与用户名不能为空");
      return;
    }
    const port = Number(sshPort) || 22;
    addTab(
      { kind: "ssh", host, port, username, password: sshPassword },
      `${username}@${host}`,
    );
    setShowSsh(false);
    setSshPassword("");
    setModalError("");
  }

  function closeTab(id: string) {
    const index = tabs.findIndex((tab) => tab.id === id);
    const next = tabs.filter((tab) => tab.id !== id);
    setTabs(next);
    if (activeId === id) {
      setActiveId(next[Math.min(index, next.length - 1)]?.id ?? null);
    }
  }

  function setStatus(tabId: string, status: string) {
    setTabs((prev) => prev.map((tab) => (tab.id === tabId ? { ...tab, status } : tab)));
  }

  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (!(event.ctrlKey || event.metaKey)) return;
      if (event.key.toLowerCase() === "t" && !event.shiftKey) {
        event.preventDefault();
        createLocal();
      }
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [tabs]);

  return (
    <div className="app">
      <div className="titlebar">
        <span className="brand">SQUALL</span>
        <span className="sub">疾风终端 / Windows Phase 0</span>
        <span className="spacer" />
        <span className="status">{activeTab?.status ?? "等待连接"}</span>
        <button onClick={createLocal}>本地终端</button>
        <button
          onClick={() => {
            setModalError("");
            setShowSsh(true);
          }}
        >
          SSH 连接
        </button>
        <button className="ghost" disabled={!activeTab} onClick={() => activeTab && closeTab(activeTab.id)}>
          关闭
        </button>
      </div>

      {tabs.length > 0 && (
        <div className="tabbar">
          {tabs.map((tab) => (
            <div
              key={tab.id}
              className={`tab ${tab.id === activeId ? "active" : ""}`}
              onClick={() => setActiveId(tab.id)}
            >
              <span className="tab-title">{tab.title}</span>
              <span
                className="tab-close"
                role="button"
                aria-label="关闭标签"
                onClick={(event) => {
                  event.stopPropagation();
                  closeTab(tab.id);
                }}
              >
                ×
              </span>
            </div>
          ))}
        </div>
      )}

      <div className="panes">
        {tabs.map((tab) => (
          <div key={tab.id} className={`pane ${tab.id === activeId ? "active" : ""}`}>
            <div className="pane-inner">
              <TerminalPane
                tabId={tab.id}
                connection={tab.connection}
                active={tab.id === activeId}
                onStatus={setStatus}
              />
            </div>
          </div>
        ))}

        {tabs.length === 0 && (
          <div className="empty">
            <div className="empty-brand">SQUALL</div>
            <div className="empty-title">疾风终端</div>
            <div className="empty-hint">新建本地终端，或连接一台 SSH 主机。</div>
            <div className="empty-actions">
              <button className="primary" onClick={createLocal}>
                本地终端
              </button>
              <button onClick={() => setShowSsh(true)}>SSH 连接</button>
            </div>
          </div>
        )}
      </div>

      {showSsh && (
        <div className="modal-backdrop">
          <form
            className="modal"
            onSubmit={(event) => {
              event.preventDefault();
              createSsh();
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
                <input
                  value={sshPort}
                  onChange={(event) => setSshPort(event.target.value)}
                  inputMode="numeric"
                />
              </label>
              <label>
                用户名
                <input
                  value={sshUser}
                  onChange={(event) => setSshUser(event.target.value)}
                  placeholder="root"
                />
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
    </div>
  );
}
