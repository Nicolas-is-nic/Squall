import { invoke } from "@tauri-apps/api/core";
import { useEffect, useRef, useState } from "react";
import RailView, { type RailTarget } from "./RailView";
import HomeView from "./HomeView";
import ManagerView from "./ManagerView";
import SettingsDrawer from "./SettingsDrawer";
import { ExportDialog, ImportDialog } from "./BookmarkTransfer";
import SftpPanel from "./SftpPanel";
import TerminalPane from "./TerminalPane";
import type { AppSettings, Bookmark, Tab } from "./types";
import "./styles.css";

const DEFAULT_SETTINGS: AppSettings = {
  fontSize: 14,
  scrollback: 3000,
  theme: "dark",
  cursorStyle: "block",
  cursorBlink: false,
  terminalType: "xterm-256color",
  sshReadyTimeout: 50000,
  keepaliveInterval: 10000,
  keepaliveCount: 10,
  localShell: "cmd.exe",
  language: "system",
  sftpShowHidden: false,
  dragDrop: "ask",
  externalEditor: "",
  startDirectoryLocal: "",
  sftpAutoRefresh: true,
  showSize: true,
  showMtime: true,
  globalProxy: false,
  defaultProxy: "",
  autoReconnect: true,
};

function emptyBookmark(): Bookmark {
  return {
    id: "",
    title: "",
    host: "",
    port: 22,
    username: "",
    authKind: "password",
    category: "",
    tags: [],
    hops: [],
    proxy: "",
    createdAt: 0,
  };
}

/// 跳板层数：沿书签 hops 递归累加（成环即停，仅用于 TARGET 展示）
function hopCountOf(bookmarks: Bookmark[], id: string, seen: Set<string>): number {
  if (seen.has(id)) return 0;
  const bookmark = bookmarks.find((item) => item.id === id);
  if (!bookmark) return 0;
  seen.add(id);
  return bookmark.hops.reduce(
    (sum, hopId) => sum + 1 + hopCountOf(bookmarks, hopId, seen),
    0,
  );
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
  const [managerPassword, setManagerPassword] = useState("");
  const [managerError, setManagerError] = useState("");
  const [folders, setFolders] = useState<string[]>([]);
  const [managerStartNew, setManagerStartNew] = useState(false);
  const [showExport, setShowExport] = useState(false);
  const [showImport, setShowImport] = useState(false);
  const localSeq = useRef(0);
  const [toast, setToast] = useState<{ kind: "ok" | "err"; text: string } | null>(null);
  const toastTimer = useRef<number | undefined>(undefined);
  /// 编辑装载序号：防止快速切换主机时旧密码回填到新表单
  const editSeq = useRef(0);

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
        hopCount: activeTab.hopCount,
      }
    : null;
  const telemetry =
    activeTab?.connection.kind === "ssh" &&
    activeTab.sessionId !== null &&
    activeTab.status === "已连接"
      ? { sessionId: activeTab.sessionId, clientKey: activeTab.clientKey }
      : null;

  useEffect(() => {
    void invoke<Bookmark[]>("list_bookmarks").then(setBookmarks).catch(() => {});
    void invoke<AppSettings>("load_settings").then(setSettings).catch(() => {});
    void invoke<string[]>("list_folders").then(setFolders).catch(() => {});
  }, []);

  function addTab(connection: Tab["connection"], title: string, hopCount = 0) {
    const id = crypto.randomUUID();
    const clientKey = crypto.randomUUID();
    setTabs((prev) => [
      ...prev,
      {
        id,
        clientKey,
        title,
        connection,
        status: "正在连接...",
        sessionId: null,
        view: "terminal",
        sftpOpened: false,
        hopCount,
      },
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

  /// 轻提示：3 秒自动消失
  function showToast(kind: "ok" | "err", text: string) {
    setToast({ kind, text });
    window.clearTimeout(toastTimer.current);
    toastTimer.current = window.setTimeout(() => setToast(null), 3000);
  }

  async function reloadBookmarks() {
    try {
      setBookmarks(await invoke<Bookmark[]>("list_bookmarks"));
      setFolders(await invoke<string[]>("list_folders"));
    } catch (error) {
      showToast("err", String(error));
    }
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
        tab.id === tabId
          ? {
              ...tab,
              view: tab.view === "sftp" ? "terminal" : "sftp",
              sftpOpened: true,
            }
          : tab,
      ),
    );
  }

  async function saveBookmark(bookmark: Bookmark): Promise<boolean> {
    try {
      const saved = await invoke<Bookmark>("save_bookmark", {
        bookmark,
        password: managerPassword,
      });
      setBookmarks((prev) => {
        const index = prev.findIndex((item) => item.id === saved.id);
        if (index < 0) return [saved, ...prev];
        const next = [...prev];
        next[index] = saved;
        return next;
      });
      setManagerDraft(emptyBookmark());
      setManagerPassword("");
      setManagerError("");
      return true;
    } catch (error) {
      setManagerError(String(error));
      return false;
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

  /// 编辑主机：装载草稿并读取已保存的密码/口令
  async function editBookmark(bookmark: Bookmark) {
    const seq = ++editSeq.current;
    setManagerDraft({ ...bookmark, tags: [...bookmark.tags], hops: [...bookmark.hops] });
    setManagerError("");
    setManagerPassword("");
    if (!bookmark.hasPassword) return;
    try {
      const plain = await invoke<string>("get_bookmark_password", { id: bookmark.id });
      if (editSeq.current === seq) setManagerPassword(plain);
    } catch {
      // 未保存密码/口令时保持空值，不打扰用户
      if (editSeq.current === seq) setManagerPassword("");
    }
  }

  async function addFolder(name: string) {
    try {
      setFolders(await invoke<string[]>("add_folder", { name }));
    } catch (error) {
      setManagerError(String(error));
    }
  }

  async function removeFolder(name: string) {
    try {
      setFolders(await invoke<string[]>("remove_folder", { name }));
    } catch (error) {
      setManagerError(String(error));
    }
  }

  async function deleteFolderCascade(name: string) {
    try {
      await invoke("delete_folder_cascade", { name });
      setFolders(await invoke<string[]>("list_folders"));
      setBookmarks(await invoke<Bookmark[]>("list_bookmarks"));
      setManagerDraft(emptyBookmark());
    } catch (error) {
      setManagerError(String(error));
    }
  }

  function connectBookmark(bookmark: Bookmark) {
    // 凭据与跳板由后端按书签解析，密码不经过前端
    addTab(
      {
        kind: "ssh",
        host: bookmark.host,
        port: bookmark.port || 22,
        username: bookmark.username,
        password: "",
        bookmarkId: bookmark.id,
      },
      bookmark.title || bookmark.host,
      hopCountOf(bookmarks, bookmark.id, new Set()),
    );
    setManagerError("");
    setModalError("");
    setShowManager(false);
  }

  /// 设置即时生效（对齐 macOS）：字段变更后防抖落盘，不再有保存按钮
  const settingsDirty = useRef(false);

  function updateSettings(next: AppSettings) {
    settingsDirty.current = true;
    setSettings(next);
  }

  useEffect(() => {
    if (!settingsDirty.current) return;
    const timer = window.setTimeout(() => {
      void invoke("save_settings", { settings }).catch(() => {});
    }, 300);
    return () => window.clearTimeout(timer);
  }, [settings]);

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
                setManagerDraft(emptyBookmark());
                setManagerPassword("");
                setManagerError("");
                setManagerStartNew(false);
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
              disabled={
                activeTab?.connection.kind !== "ssh" ||
                activeTab?.sessionId == null ||
                activeTab.status !== "已连接"
              }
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
                      cursorBlink={settings.cursorBlink}
                      cursorStyle={settings.cursorStyle as "block" | "underline" | "bar"}
                      terminalType={settings.terminalType}
                      sshReadyTimeout={settings.sshReadyTimeout}
                      keepaliveInterval={settings.keepaliveInterval}
                      keepaliveCount={settings.keepaliveCount}
                      localShell={settings.localShell}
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
                  setManagerDraft(emptyBookmark());
                  setManagerPassword("");
                  setManagerError("");
                  setManagerStartNew(false);
                  setShowManager(true);
                }}
                onNewHost={() => {
                  setManagerDraft(emptyBookmark());
                  setManagerPassword("");
                  setManagerError("");
                  setManagerStartNew(true);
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

            {tabs.map((tab) =>
              tab.sftpOpened && tab.connection.kind === "ssh" && tab.sessionId !== null ? (
                <div
                  key={`sftp-${tab.id}`}
                  className={`sftp-layer ${
                    tab.id === activeId && tab.view === "sftp" ? "" : "hidden"
                  }`}
                >
                  <SftpPanel
                    sessionId={tab.sessionId}
                    clientKey={tab.clientKey}
                    visible={tab.id === activeId && tab.view === "sftp"}
                    settings={settings}
                    onToast={showToast}
                  />
                </div>
              ) : null,
            )}

            {showManager && (
              <ManagerView
                bookmarks={bookmarks}
                folders={folders}
                draft={managerDraft}
                password={managerPassword}
                error={managerError}
                onDraft={(bookmark) => {
                  setManagerDraft(bookmark);
                  setManagerError("");
                }}
                onPassword={setManagerPassword}
                onSave={saveBookmark}
                onDelete={(id) => void removeBookmark(id)}
                onEdit={(bookmark) => void editBookmark(bookmark)}
                onConnect={(bookmark) => connectBookmark(bookmark)}
                onAddFolder={addFolder}
                onRemoveFolder={removeFolder}
                onDeleteFolder={deleteFolderCascade}
                onNewHost={(category) => {
                  editSeq.current += 1;
                  setManagerDraft({ ...emptyBookmark(), category: category ?? "" });
                  setManagerPassword("");
                  setManagerError("");
                }}
                onExport={() => setShowExport(true)}
                escSuspended={showExport || showImport}
                onImport={() => setShowImport(true)}
                onClose={() => setShowManager(false)}
                startInNewMode={managerStartNew}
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
        <SettingsDrawer
          settings={settings}
          onChange={updateSettings}
          onClose={() => {
            // 关闭抽屉时立即落盘，避免防抖窗口内退出丢失最后一次修改
            void invoke("save_settings", { settings }).catch(() => {});
            setShowSettings(false);
          }}
        />
      )}

      {showExport && (
        <ExportDialog
          onClose={() => setShowExport(false)}
          onImported={reloadBookmarks}
          onToast={showToast}
        />
      )}
      {showImport && (
        <ImportDialog
          onClose={() => setShowImport(false)}
          onImported={reloadBookmarks}
          onToast={showToast}
        />
      )}

      {toast && <div className={`toast ${toast.kind}`}>{toast.text}</div>}
    </div>
  );
}
