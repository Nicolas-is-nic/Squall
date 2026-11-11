import { invoke } from "@tauri-apps/api/core";
import { useEffect, useRef, useState } from "react";
import RailView, { type RailTarget } from "./RailView";
import HomeView from "./HomeView";
import ManagerView from "./ManagerView";
import SftpDialog from "./SftpDialog";
import TerminalPane from "./TerminalPane";
import type { AppSettings, Bookmark, Tab } from "./types";
import "./styles.css";

const DEFAULT_SETTINGS: AppSettings = { fontSize: 14, scrollback: 3000, theme: "dark" };

function emptyBookmark(): Bookmark {
  return { id: "", title: "", host: "", port: 22, username: "", category: "", tags: [] };
}

function dotClass(status: string): string {
  if (status === "已连接") return "connected";
  if (status.startsWith("正在")) return "connecting";
  return "";
}

export default function App() {
  const [tabs, setTabs] = useState<Tab[]>([]);
  const [activeId, setActiveId] = useState<string | null>(null);
  const [showSsh, setShowSsh] = useState(false);
  const [sshHost, setSshHost] = useState("");
  const [sshPort, setSshPort] = useState("22");
  const [sshUser, setSshUser] = useState("");
  const [sshPassword, setSshPassword] = useState("");
  const [modalError, setModalError] = useState("");
  const [bookmarks, setBookmarks] = useState<Bookmark[]>([]);
  const [settings, setSettings] = useState<AppSettings>(DEFAULT_SETTINGS);
  const [showManager, setShowManager] = useState(false);
  const [showSettings, setShowSettings] = useState(false);
  const [managerDraft, setManagerDraft] = useState<Bookmark>(emptyBookmark);
  const [managerError, setManagerError] = useState("");
  const localSeq = useRef(0);

  const activeTab = tabs.find((tab) => tab.id === activeId) ?? null;
  const showHome = activeTab === null;
  const showSftp = activeTab?.view === "sftp";
  const railTarget: RailTarget | null = activeTab
    ? {
        username: activeTab.connection.kind === "ssh" ? activeTab.connection.username : "local",
        host: activeTab.connection.kind === "ssh" ? activeTab.connection.host : "本地",
        port: activeTab.connection.kind === "ssh" ? activeTab.connection.port : 0,
        isLocal: activeTab.connection.kind === "local",
        status: activeTab.status,
      }
    : null;
  const telemetry =
    activeTab?.connection.kind === "ssh" && activeTab.sessionId !== null
      ? { sessionId: activeTab.sessionId, clientKey: activeTab.clientKey }
      : null;

  useEffect(() => {
    void invoke<Bookmark[]>("list_bookmarks").then(setBookmarks).catch(() => {});
    void invoke<AppSettings>("load_settings").then(setSettings).catch(() => {});
  }, []);

  function addTab(connection: Tab["connection"], title: string) {
    const id = crypto.randomUUID();
    const clientKey = crypto.randomUUID();
    setTabs((prev) => [
      ...prev,
      { id, clientKey, title, connection, status: "正在连接...", sessionId: null, view: "terminal" },
    ]);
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
    addTab({ kind: "ssh", host, port, username, password: sshPassword }, host);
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

  function setSession(tabId: string, sessionId: number | null) {
    setTabs((prev) => prev.map((tab) => (tab.id === tabId ? { ...tab, sessionId } : tab)));
  }

  function toggleSftp(tabId: string) {
    setTabs((prev) =>
      prev.map((tab) =>
        tab.id === tabId ? { ...tab, view: tab.view === "sftp" ? "terminal" : "sftp" } : tab,
      ),
    );
  }

  async function saveBookmark() {
    try {
      const saved = await invoke<Bookmark>("save_bookmark", { bookmark: managerDraft });
      setBookmarks((prev) => {
        const index = prev.findIndex((item) => item.id === saved.id);
        if (index < 0) return [...prev, saved];
        const next = [...prev];
        next[index] = saved;
        return next;
      });
      setManagerDraft(emptyBookmark());
      setManagerError("");
    } catch (error) {
      setManagerError(String(error));
    }
  }

  async function removeBookmark(id: string) {
    try {
      await invoke("delete_bookmark", { id });
      setBookmarks((prev) => prev.filter((item) => item.id !== id));
      if (managerDraft.id === id) setManagerDraft(emptyBookmark());
    } catch (error) {
      setManagerError(String(error));
    }
  }

  function connectBookmark(bookmark: Bookmark) {
    setSshHost(bookmark.host);
    setSshPort(String(bookmark.port || 22));
    setSshUser(bookmark.username);
    setSshPassword("");
    setShowManager(false);
    setModalError("");
    setShowSsh(true);
  }

  async function persistSettings() {
    try {
      const saved = await invoke<AppSettings>("save_settings", { settings });
      setSettings(saved);
      setShowSettings(false);
    } catch (error) {
      setModalError(String(error));
    }
  }

  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (!(event.ctrlKey || event.metaKey) || !event.shiftKey) return;
      if (event.key.toLowerCase() === "t") {
        event.preventDefault();
        createLocal();
      }
    }
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [tabs]);

  return (
    <div className="app">
      <div className="titlebar">
        <span className="brand">Squall</span>
        <span className="sub">疾风终端</span>
        <span className="spacer" />
      </div>

      <div className="body">
        <RailView target={railTarget} telemetry={telemetry} onOpenSettings={() => setShowSettings(true)} />

        <div className="main">
          <div className="tabbar">
            <button
              className="tabbar-btn manager-btn"
              onClick={() => {
                setManagerError("");
                setShowManager(true);
              }}
            >
              连接管理器
            </button>
            <div className="tabs-strip">
              {tabs.map((tab) => (
                <div
                  key={tab.id}
                  className={`tab ${tab.id === activeId ? "active" : ""}`}
                  onClick={() => setActiveId(tab.id)}
                >
                  <span className={`tab-dot ${dotClass(tab.status)}`} />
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
            <span className="spacer" />
            <button className="tabbar-btn icon-btn" onClick={() => setActiveId(null)} title="新建会话">
              +
            </button>
            <button
              className={`tabbar-btn pill ${showSftp ? "active" : ""}`}
              disabled={activeTab?.connection.kind !== "ssh" || activeTab?.sessionId == null}
              onClick={() => activeTab && toggleSftp(activeTab.id)}
            >
              SFTP
            </button>
            <button className="tabbar-btn pill" disabled>L/R/D 隧道</button>
            <button className="tabbar-btn pill" disabled>分屏</button>
            <button className="tabbar-btn pill" disabled>白天</button>
          </div>

          <div className="content">
            <div className={`panes ${showHome || showSftp ? "hidden" : ""}`}>
              {tabs.map((tab) => (
                <div
                  key={tab.id}
                  className={`pane ${tab.id === activeId && tab.view === "terminal" ? "active" : ""}`}
                >
                  <div className="pane-inner">
                    <TerminalPane
                      tabId={tab.id}
                      connection={tab.connection}
                      active={tab.id === activeId && tab.view === "terminal"}
                      fontSize={settings.fontSize}
                      scrollback={settings.scrollback}
                      clientKey={tab.clientKey}
                      onStatus={setStatus}
                      onSession={setSession}
                    />
                  </div>
                </div>
              ))}
            </div>

            {showHome && (
              <HomeView
                bookmarks={bookmarks}
                onConnect={connectBookmark}
                onLocal={createLocal}
                onOpenManager={() => {
                  setManagerError("");
                  setShowManager(true);
                }}
                onNewHost={() => {
                  setManagerDraft(emptyBookmark());
                  setManagerError("");
                  setShowManager(true);
                }}
                onQuickConnect={(target) => {
                  setSshHost(target.host);
                  setSshPort(String(target.port));
                  setSshUser(target.username);
                  setSshPassword("");
                  setModalError("");
                  setShowSsh(true);
                }}
              />
            )}

            {!showHome && showSftp && activeTab && activeTab.connection.kind === "ssh" && activeTab.sessionId !== null && (
              <SftpDialog
                embedded
                sessionId={activeTab.sessionId}
                clientKey={activeTab.clientKey}
                title={activeTab.title}
                onClose={() => toggleSftp(activeTab.id)}
              />
            )}

            {showManager && (
              <ManagerView
                bookmarks={bookmarks}
                draft={managerDraft}
                error={managerError}
                onDraft={setManagerDraft}
                onSave={() => void saveBookmark()}
                onDelete={(id) => void removeBookmark(id)}
                onConnect={connectBookmark}
                onClose={() => setShowManager(false)}
                onNewHost={() => setManagerDraft(emptyBookmark())}
              />
            )}
          </div>
        </div>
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

      {showSettings && (
        <div className="drawer-backdrop">
          <div className="drawer">
            <div className="drawer-head">
              <h2>设置</h2>
              <button onClick={() => setShowSettings(false)}>关闭</button>
            </div>
            <label>
              字体大小
              <input
                type="number"
                value={settings.fontSize}
                onChange={(event) =>
                  setSettings({ ...settings, fontSize: Number(event.target.value) || 14 })
                }
              />
            </label>
            <label>
              回滚行数
              <input
                type="number"
                value={settings.scrollback}
                onChange={(event) =>
                  setSettings({ ...settings, scrollback: Number(event.target.value) || 3000 })
                }
              />
            </label>
            {modalError && <div className="modal-error">{modalError}</div>}
            <div className="modal-actions">
              <button onClick={() => setShowSettings(false)}>取消</button>
              <button className="primary" onClick={() => void persistSettings()}>
                保存
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
