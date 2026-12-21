import { invoke } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useMemo, useRef, useState } from "react";
import RailView, { type RailTarget } from "./RailView";
import HomeView from "./HomeView";
import ManagerView from "./ManagerView";
import SettingsDrawer from "./SettingsDrawer";
import { ExportDialog, ImportDialog } from "./BookmarkTransfer";
import SftpPanel from "./SftpPanel";
import { clearEditSession, removeSessionStaging } from "./ExternalEdit";
import TerminalPane from "./TerminalPane";
import QuickCommandSidebar, {
  BroadcastSheet,
  CommandEditorDialog,
  DeleteFolderDialog,
  FolderEditorDialog,
  QuickCommandFab,
  loadExpandedFolders,
  migrateLegacyQuickCommands,
  saveExpandedFolders,
} from "./QuickCommands";
import CloneConfirmLayer from "./CloneConfirmLayer";
import TransferFloat from "./TransferFloat";
import TunnelPanel from "./TunnelPanel";
import { useTransferQueue } from "./useTransferQueue";
import SplitLayout, { updateRatio } from "./SplitLayout";
import { LanguageContext, makeT, resolveLanguage } from "./L10n";
import { SplitCloseMarks, SplitPresetPicker, presetCount, presetNode } from "./SplitChrome";
import type {
  AppSettings,
  Bookmark,
  Connection,
  PanePhase,
  QuickCommand,
  QuickCommandFolder,
  QuickData,
  SplitPresetKey,
  Tab,
  TunnelConfig,
  TunnelRun,
} from "./types";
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
  keepaliveCount: 3,
  localShell: "cmd.exe",
  language: "system",
  sftpShowHidden: false,
  dragDrop: "ask",
  externalEditor: "",
  startDirectoryLocal: "",
  sftpAutoRefresh: true,
  sftpDblClickTransfer: false,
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

function dotClass(phase: PanePhase): string {
  if (phase === "connected") return "connected";
  if (phase === "connecting") return "connecting";
  return "";
}

function sftpSessionReady(tab: Tab): boolean {
  const pane = tab.panes[tab.focusedPane];
  return pane?.connection?.kind === "ssh" && pane.sessionId !== null && pane.phase === "connected"
    && (tab.view !== "sftp" || tab.sftpSessionId === pane.sessionId);
}

/// 隧道终态：失败/关闭都从运行表移除
function tunnelEnded(state: string): boolean {
  return state === "closed" || state === "failed";
}

export default function App() {
  const [tabs, setTabs] = useState<Tab[]>([]);
  const [activeId, setActiveId] = useState<string | null>(null);
  const [bookmarks, setBookmarks] = useState<Bookmark[]>([]);
  const [settings, setSettings] = useState<AppSettings>(DEFAULT_SETTINGS);
  // 语言与翻译函数提前声明：railTarget 等渲染派生值需要 t（语言切换热生效）
  const lang = resolveLanguage(settings.language);
  const t = useMemo(() => makeT(lang), [lang]);
  const [showManager, setShowManager] = useState(false);
  const [showSettings, setShowSettings] = useState(false);
  const [managerDraft, setManagerDraft] = useState<Bookmark>(emptyBookmark);
  const [managerPassword, setManagerPassword] = useState("");
  const [managerError, setManagerError] = useState("");
  const [folders, setFolders] = useState<string[]>([]);
  const [managerStartNew, setManagerStartNew] = useState(false);
  const [showExport, setShowExport] = useState(false);
  const [showImport, setShowImport] = useState(false);
  /// 窗口级传输队列：SFTP 各 tab 派发任务，浮窗跨 tab 常驻
  const transfers = useTransferQueue(lang);
  /// 隧道：配置持久化在 tunnels.json，运行表按 (sessionId, tunnelId) 匹配事件
  const [tunnelConfigs, setTunnelConfigs] = useState<TunnelConfig[]>([]);
  const [tunnelRuns, setTunnelRuns] = useState<TunnelRun[]>([]);
  const startingTunnels = useRef(new Map<string, number>());
  /// tunnel_new 返回前到达的隧道状态，按 (sessionId, tunnelId) 暂存，创建结束后清理
  const earlyTunnelStates = useRef(new Map<string, { state: string; message: string }>());
  const [showTunnel, setShowTunnel] = useState(false);
  /// 快速命令侧栏（1.3.0：窗口级作用域，切 tab 保持，不跨启动记忆）
  const [quickSidebarOpen, setQuickSidebarOpen] = useState(false);
  const [quickBroadcast, setQuickBroadcast] = useState(false);
  const [quickData, setQuickData] = useState<QuickData>({ commands: [], folders: [] });
  const [quickExpanded, setQuickExpanded] = useState<Set<string>>(() => loadExpandedFolders());
  const [cmdEditorOpen, setCmdEditorOpen] = useState(false);
  const [cmdEditing, setCmdEditing] = useState<QuickCommand | null>(null);
  const [cmdPresetFolder, setCmdPresetFolder] = useState<string | null>(null);
  const [folderEditorOpen, setFolderEditorOpen] = useState(false);
  const [folderEditing, setFolderEditing] = useState<QuickCommandFolder | null>(null);
  const [folderDeleting, setFolderDeleting] = useState<QuickCommandFolder | null>(null);
  const [showBroadcast, setShowBroadcast] = useState(false);
  /// 克隆确认层目标（多窗格标签克隆前确认聚焦窗格）
  const [cloneTabId, setCloneTabId] = useState<string | null>(null);
  const [splitMenu, setSplitMenu] = useState(false);
  const [pendingSplit, setPendingSplit] = useState<{
    tabId: string;
    preset: SplitPresetKey;
  } | null>(null);
  const [splitArea, setSplitArea] = useState<{
    x: number;
    y: number;
    w: number;
    h: number;
  } | null>(null);
  const splitHostRef = useRef<HTMLDivElement | null>(null);
  const contentRef = useRef<HTMLDivElement | null>(null);

  // 收缩/克隆确认层：按活动分屏宿主实测矩形定位标记（侧栏挤压后宿主自动缩窄，天然重合）；窗口变化时重测
  useEffect(() => {
    if (!pendingSplit && !cloneTabId) return;
    function measure() {
      const rect = splitHostRef.current?.getBoundingClientRect();
      if (rect && rect.width > 0 && rect.height > 0) {
        setSplitArea({ x: rect.left, y: rect.top, w: rect.width, h: rect.height });
        return;
      }
      // SFTP 视图下分屏宿主隐藏时，退到内容区近似矩形（10px padding + 1px 边框）
      const content = contentRef.current?.getBoundingClientRect();
      if (!content) {
        setSplitArea(null);
        return;
      }
      setSplitArea({
        x: content.left + 11,
        y: content.top + 11,
        w: Math.max(0, content.width - 22),
        h: Math.max(0, content.height - 22),
      });
    }
    measure();
    window.addEventListener("resize", measure);
    return () => window.removeEventListener("resize", measure);
  }, [pendingSplit, cloneTabId, activeId]);

  // Esc 取消：capture 阶段截断，避免按键继续传给终端
  useEffect(() => {
    if (!pendingSplit) return;
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      event.preventDefault();
      event.stopPropagation();
      setPendingSplit(null);
    }
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [pendingSplit]);

  // 预设选择器 Esc 关闭
  useEffect(() => {
    if (!splitMenu) return;
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      event.preventDefault();
      event.stopPropagation();
      setSplitMenu(false);
    }
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [splitMenu]);

  // 扁平层互斥：克隆确认层 Esc 关闭（capture 截断，避免按键继续传给终端）
  useEffect(() => {
    if (!cloneTabId) return;
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      event.preventDefault();
      event.stopPropagation();
      setCloneTabId(null);
    }
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [cloneTabId]);

  // 目标 tab 被关闭时收起确认层（收缩与克隆同规格）
  useEffect(() => {
    if (pendingSplit && !tabs.some((tab) => tab.id === pendingSplit.tabId)) {
      setPendingSplit(null);
    }
    if (cloneTabId && !tabs.some((tab) => tab.id === cloneTabId)) {
      setCloneTabId(null);
    }
  }, [tabs, pendingSplit, cloneTabId]);
  const localSeq = useRef(0);
  const [toast, setToast] = useState<{ kind: "ok" | "err" | "info"; text: string } | null>(null);
  /// 全屏状态（1.3.1）：F11 显式切换，不查询后端状态取反（避免 isFullscreen 与实际不一致导致反向）；
  /// onResized 校正覆盖系统级窗口操作（Win+↑、任务栏）
  const [isFullscreen, setIsFullscreen] = useState(false);
  const fullscreenRef = useRef(false);
  const showToastRef = useRef<(kind: "ok" | "err" | "info", text: string) => void>(() => {});
  const toastTimer = useRef<number | undefined>(undefined);
  /// 编辑装载序号：防止快速切换主机时旧密码回填到新表单
  const editSeq = useRef(0);

  /// 标签拖动排序与右键重命名

  /// 标签拖动会话（pointer 自实现；dragStartRef 记录起点）
  const tabDragRef = useRef<{ startX: number; startY: number; id: string; active: boolean } | null>(
    null,
  );

  useEffect(() => {
    function tabAt(x: number, y: number): string | null {
      const el = document.elementFromPoint(x, y);
      return (el?.closest(".tab") as HTMLElement | null)?.dataset.tabId ?? null;
    }
    function onMove(event: PointerEvent) {
      const drag = tabDragRef.current;
      if (!drag) return;
      if (!drag.active && Math.hypot(event.clientX - drag.startX, event.clientY - drag.startY) < 4) {
        return;
      }
      drag.active = true;
      const target = tabAt(event.clientX, event.clientY);
      setDragOverId(target && target !== drag.id ? target : null);
    }
    function onUp(event: PointerEvent) {
      const drag = tabDragRef.current;
      tabDragRef.current = null;
      setDragOverId(null);
      if (!drag?.active) return;
      const target = tabAt(event.clientX, event.clientY);
      if (target && target !== drag.id) reorderTabs(drag.id, target);
    }
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
    return () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  const [dragOverId, setDragOverId] = useState<string | null>(null);
  const [renamingId, setRenamingId] = useState<string | null>(null);
  const [tabMenu, setTabMenu] = useState<{ x: number; y: number; id: string } | null>(null);

  const activeTab = tabs.find((tab) => tab.id === activeId) ?? null;
  /// 聚焦窗格（SFTP/遥测/发送以它为准）
  const activePane = activeTab?.panes[activeTab.focusedPane] ?? null;
  const activeConnection = activePane?.connection ?? null;
  const showHome = activeTab === null;
  const showSftp = activeTab?.view === "sftp";
  const railTarget: RailTarget | null = activeConnection
    ? {
        username: activeConnection.kind === "ssh" ? activeConnection.username : "local",
        host: activeConnection.kind === "ssh" ? activeConnection.host : t("rail.local"),
        port: activeConnection.kind === "ssh" ? activeConnection.port : 0,
        isLocal: activeConnection.kind === "local",
        phase: activePane?.phase ?? "closed",
        detail: activePane?.detail,
        hopCount: activeConnection.kind === "ssh" && activeConnection.bookmarkId
          ? hopCountOf(bookmarks, activeConnection.bookmarkId, new Set())
          : 0,
      }
    : null;
  const telemetry =
    activeConnection?.kind === "ssh" &&
    activePane &&
    activePane.sessionId !== null &&
    activePane.phase === "connected"
      ? { sessionId: activePane.sessionId, clientKey: activePane.clientKey }
      : null;

  // 面板只跟随焦点 SSH；失效后保留终端和槽位的重连入口。
  useEffect(() => {
    if (!tabs.some((tab) => tab.view === "sftp" && !sftpSessionReady(tab))) return;
    setTabs((prev) => prev.map((tab) =>
      tab.view === "sftp" && !sftpSessionReady(tab) ? { ...tab, view: "terminal" } : tab,
    ));
  }, [tabs]);

  function hasStartingTunnel(sessionId: number): boolean {
    for (const owner of startingTunnels.current.values()) {
      if (owner === sessionId) return true;
    }
    return false;
  }

  function clearEarlyTunnelStates(sessionId: number) {
    const prefix = `${sessionId}:`;
    for (const key of earlyTunnelStates.current.keys()) {
      if (key.startsWith(prefix)) earlyTunnelStates.current.delete(key);
    }
  }

  // 仅在本会话创建期间暂存状态，最后一项返回或会话结束时清理。
  function rememberEarlyTunnelState(sessionId: number, tunnelId: number, state: string, message: string) {
    if (!hasStartingTunnel(sessionId)) return;
    const early = earlyTunnelStates.current;
    const key = `${sessionId}:${tunnelId}`;
    const previous = early.get(key);
    if (previous && tunnelEnded(previous.state)) return;
    early.set(key, { state, message });
  }

  function onSessionEnd(sessionId: number) {
    for (const [configId, owner] of startingTunnels.current) {
      if (owner === sessionId) startingTunnels.current.delete(configId);
    }
    clearEarlyTunnelStates(sessionId);
    setTunnelRuns((prev) => prev.filter((run) => run.sessionId !== sessionId));
    transfers.dropSession(sessionId);
    clearEditSession(sessionId);
    void removeSessionStaging(sessionId);
  }
  const onSessionEndRef = useRef(onSessionEnd);
  onSessionEndRef.current = onSessionEnd;
  useEffect(() => {
    void invoke<Bookmark[]>("list_bookmarks").then(setBookmarks).catch(() => {});
    void invoke<AppSettings>("load_settings").then(setSettings).catch(() => {});
    void invoke<string[]>("list_folders").then(setFolders).catch(() => {});
  }, []);
  useEffect(() => {
    // 快速命令：先迁移旧 localStorage（全部成功才清键），再读 Rust 库
    void (async () => {
      await migrateLegacyQuickCommands();
      try {
        setQuickData(await invoke<QuickData>("list_quick_commands"));
      } catch {
        // 首次运行无文件：保持空库
      }
    })();
  }, []);
  useEffect(() => {
    void invoke<TunnelConfig[]>("list_tunnels").then(setTunnelConfigs).catch(() => {});
  }, []);


  // 主题令牌挂到根元素：styles.css 变量按 data-theme 切换
  useEffect(() => {
    document.documentElement.dataset.theme = settings.theme === "light" ? "light" : "dark";
  }, [settings.theme]);
  // 窗口标题随界面语言（main.tsx 的系统语言占位在设置加载后被覆盖）
  useEffect(() => {
    document.title = t("app.title");
  }, [t]);


  // 全局拦截 WebView2 默认右键菜单（返回/刷新/另存为/打印）：刷新会重载页面清空全部会话
  // 输入框与文本域保留系统菜单（复制粘贴需要）；终端/SFTP/标签等自有菜单由各自 preventDefault 后接管
  useEffect(() => {
    function onContextMenu(event: MouseEvent) {
      const target = event.target as HTMLElement | null;
      if (target?.closest("input, textarea")) return;
      event.preventDefault();
    }
    document.addEventListener("contextmenu", onContextMenu);
    return () => document.removeEventListener("contextmenu", onContextMenu);
  }, []);
  // 隧道状态事件回流：active/failed 更新或移除运行表；会话断开清空其运行表
  useEffect(() => {
    let unlisten: (() => void) | undefined;
    let disposed = false;
    void listen<{ session_id: number; client_key: string; event: string }>("squall://event", (event) => {
      try {
        const envelope = JSON.parse(event.payload.event) as {
          type?: string;
          payload?: Record<string, unknown>;
        };
        const payload = envelope.payload ?? {};
        if (envelope.type === "tunnel_state") {
          const tunnelId = payload.tunnel_id as number | undefined;
          if (typeof tunnelId !== "number") return;
          const state = (payload.state as string) ?? "";
          const message = (payload.message as string) ?? "";
          const sessionId = event.payload.session_id;
          setTunnelRuns((prev) => {
            const idx = prev.findIndex(
              (run) => run.tunnelId === tunnelId && run.sessionId === sessionId,
            );
            if (idx < 0) return prev;
            const next = [...prev];
            if (tunnelEnded(state)) {
              next.splice(idx, 1);
            } else {
              next[idx] = { ...next[idx], state, message };
            }
            return next;
          });
          rememberEarlyTunnelState(sessionId, tunnelId, state, message);
        } else if (envelope.type === "session_closed") {
          onSessionEndRef.current(event.payload.session_id);
        }
      } catch {
        // 事件格式异常时忽略
      }
    }).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    });
    return () => {
      disposed = true;
      unlisten?.();
    };
    // 仅挂载一次
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  function addTab(connection: Connection, title: string, hopCount = 0) {
    const id = crypto.randomUUID();
    setTabs((prev) => [
      ...prev,
      {
        id,
        title,
        panes: [
          {
            id: crypto.randomUUID(),
            clientKey: crypto.randomUUID(),
            connection,
            phase: "connecting" as PanePhase,
            sessionId: null,
          },
        ],
        split: { kind: "pane", index: 0 },
        focusedPane: 0,
        phase: "connecting" as PanePhase,
        view: "terminal",
        sftpOpened: false,
        hopCount,
      },
    ]);
    setActiveId(id);
  }

  /// 窗格级相位更新（paneId 由 TerminalPane 上报；detail 为已翻译明细）
  function setPhase(paneId: string, phase: PanePhase, detail?: string) {
    setTabs((prev) =>
      prev.map((tab) => {
        if (!tab.panes.some((pane) => pane.id === paneId)) return tab;
        const panes = tab.panes.map((pane) => (pane.id === paneId ? { ...pane, phase, detail } : pane));
        return { ...tab, panes, phase: panes[0]?.phase ?? tab.phase };
      }),
    );
  }

  function createLocal() {
    localSeq.current += 1;
    addTab({ kind: "local" }, t("ssh.form.localTab", localSeq.current));
  }

  /// RECENT 回填：连接成功（session_opened，含重连成功）后记录书签连接时间
  function markBookmarkConnected(bookmarkId: string) {
    void invoke("mark_bookmark_connected", { id: bookmarkId }).catch(() => {});
    const now = Date.now() / 1000;
    setBookmarks((prev) =>
      prev.map((item) => (item.id === bookmarkId ? { ...item, lastConnectedAt: now } : item)),
    );
  }

  /// 快速命令：发送到当前聚焦窗格（拼接归属统一在发送函数，appendNL 来自行内勾选）
  function sendToFocused(text: string, appendNL: boolean) {
    const pane = activePane;
    if (!pane || pane.sessionId === null) return; // 空槽静默忽略，不发送
    void invoke("write_session", {
      sessionId: pane.sessionId,
      data: text + (appendNL ? "\n" : ""),
    }).catch((error) => showToast("err", String(error)));
  }

  /// 广播输入：发送到当前 tab 全部已连接窗格（不跨 tab，对齐 macOS）
  function broadcastToTab(text: string, appendNL: boolean) {
    const tab = activeTab;
    if (!tab) return;
    const payload = text + (appendNL ? "\n" : "");
    for (const pane of tab.panes) {
      if (pane.sessionId === null) continue;
      void invoke("write_session", { sessionId: pane.sessionId, data: payload }).catch(() => {});
    }
  }

  /// 快速命令库刷新：命令/文件夹 CRUD 统一回写 Rust 快照
  function applyQuickData(next: QuickData) {
    setQuickData(next);
  }

  function submitCommandEditor(
    name: string,
    command: string,
    folderId: string | null,
    appendNL: boolean,
  ) {
    const item: QuickCommand = cmdEditing
      ? { ...cmdEditing, name, command, folderId, appendNL }
      : { id: "", name, command, folderId, appendNL };
    setCmdEditorOpen(false);
    void invoke<QuickData>("save_quick_command", { item })
      .then(applyQuickData)
      .catch((error) => showToast("err", String(error)));
  }

  function submitFolderEditor(name: string) {
    const folder: QuickCommandFolder = folderEditing
      ? { ...folderEditing, name }
      : { id: "", name };
    setFolderEditorOpen(false);
    void invoke<QuickData>("save_quick_folder", { folder })
      .then(applyQuickData)
      .catch((error) => showToast("err", String(error)));
  }

  function confirmDeleteFolder() {
    if (!folderDeleting) return;
    const id = folderDeleting.id;
    setFolderDeleting(null);
    void invoke<QuickData>("delete_quick_folder", { id })
      .then(applyQuickData)
      .catch((error) => showToast("err", String(error)));
  }

  function toggleQuickFolder(id: string) {
    setQuickExpanded((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      saveExpandedFolders(next);
      return next;
    });
  }

  function updateQuickCommand(item: QuickCommand) {
    void invoke<QuickData>("save_quick_command", { item })
      .then(applyQuickData)
      .catch((error) => showToast("err", String(error)));
  }

  function deleteQuickCommand(item: QuickCommand) {
    void invoke<QuickData>("delete_quick_command", { id: item.id })
      .then(applyQuickData)
      .catch((error) => showToast("err", String(error)));
  }

  /// 轻提示：3 秒自动消失
  function showToast(kind: "ok" | "err" | "info", text: string) {
    setToast({ kind, text });
    window.clearTimeout(toastTimer.current);
    toastTimer.current = window.setTimeout(() => setToast(null), 3000);
  }
  showToastRef.current = showToast;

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
    // 标签关闭后预设面板的定位基准已不存在，一并收起
    setSplitMenu(false);
    if (activeId === id) {
      setActiveId(next[Math.min(index, next.length - 1)]?.id ?? null);
    }
  }

  function renameTab(id: string, title: string) {
    setTabs((prev) => prev.map((tab) => (tab.id === id ? { ...tab, title } : tab)));
  }

  /// 拖动排序：把源标签移动到目标标签的位置
  function reorderTabs(sourceId: string, targetId: string) {
    setTabs((prev) => {
      const from = prev.findIndex((tab) => tab.id === sourceId);
      const to = prev.findIndex((tab) => tab.id === targetId);
      if (from < 0 || to < 0 || from === to) return prev;
      const next = [...prev];
      const [moved] = next.splice(from, 1);
      next.splice(to, 0, moved);
      return next;
    });
  }

  function setSession(paneId: string, sessionId: number | null) {
    // TerminalPane 卸载时上报 null：仅清对应窗格，不动其他窗格
    setTabs((prev) =>
      prev.map((tab) => {
        if (!tab.panes.some((pane) => pane.id === paneId)) return tab;
        const panes = tab.panes.map((pane) => (pane.id === paneId ? { ...pane, sessionId } : pane));
        return { ...tab, panes };
      }),
    );
  }
  /// 放弃窗格：重连失败/取消/正常退出时清连接，槽位保留并回到引导页
  function abandonPane(paneId: string) {
    setTabs((prev) =>
      prev.map((tab) => {
        if (!tab.panes.some((pane) => pane.id === paneId)) return tab;
        const panes = tab.panes.map((pane) =>
          pane.id === paneId
            ? { ...pane, connection: null, phase: "closed" as PanePhase, detail: undefined, sessionId: null }
            : pane,
        );
        return { ...tab, panes, phase: panes[0]?.phase ?? "closed" };
      }),
    );
  }

  function toggleSftp(tabId: string) {
    setTabs((prev) =>
      prev.map((tab) =>
        tab.id === tabId && (tab.view === "sftp" || sftpSessionReady(tab))
          ? {
              ...tab,
              view: tab.view === "sftp" ? "terminal" : "sftp",
              sftpOpened: true,
              sftpSessionId: tab.panes[tab.focusedPane]?.sessionId ?? undefined,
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
    const connection: Connection = {
      kind: "ssh",
      host: bookmark.host,
      port: bookmark.port || 22,
      username: bookmark.username,
      password: "",
      bookmarkId: bookmark.id,
    };
    const hopCount = hopCountOf(bookmarks, bookmark.id, new Set());
    // 空窗格引导页发起的连接：填入目标窗格而非新开 tab
    const pending = pendingPaneRef.current;
    pendingPaneRef.current = null;
    const target = pending && tabs.find((tab) => tab.id === pending.tabId)?.panes.find(
      (pane) => pane.id === pending.paneId && pane.connection === null,
    );
    if (pending && target) {
      fillPane(pending.tabId, pending.paneId, connection, bookmark.title || bookmark.host);
    } else {
      addTab(connection, bookmark.title || bookmark.host, hopCount);
    }
    setManagerError("");
    setShowManager(false);
  }


  // MARK: 隧道启停（运行表按 (sessionId, tunnelId) 与 tunnel_state 事件匹配）

  async function startTunnel(config: TunnelConfig) {
    const tab = activeTab;
    if (!tab) return;
    const pane = tab.panes[tab.focusedPane];
    if (!pane || pane.connection?.kind !== "ssh" || pane.sessionId === null) return;
    const sessionId = pane.sessionId;
    const pending = startingTunnels.current;
    if (pending.has(config.id) || tunnelRuns.some((run) => run.configId === config.id)) return;
    pending.set(config.id, sessionId);
    try {
      const tunnelId = await invoke<number>("tunnel_new", {
        sessionId,
        cfgJson: JSON.stringify({
          kind: config.kind,
          bind_host: config.bind_host,
          bind_port: config.bind_port,
          dest_host: config.dest_host,
          dest_port: config.dest_port,
        }),
      });
      if (pending.get(config.id) !== sessionId) return;
      const key = `${sessionId}:${tunnelId}`;
      const early = earlyTunnelStates.current.get(key);
      earlyTunnelStates.current.delete(key);
      if (early?.state === "failed") showToast("err", t("tunnel.startFailed", early.message));
      if (!early || !tunnelEnded(early.state)) {
        setTunnelRuns((prev) => [
          ...prev,
          {
            configId: config.id,
            sessionId,
            tunnelId,
            state: early?.state ?? "starting",
            message: early?.message ?? "",
          },
        ]);
      }
    } catch (error) {
      if (pending.get(config.id) === sessionId) showToast("err", t("tunnel.startFailed", String(error)));
    } finally {
      if (pending.get(config.id) === sessionId) {
        pending.delete(config.id);
        if (!hasStartingTunnel(sessionId)) clearEarlyTunnelStates(sessionId);
      }
    }
  }

  async function stopTunnel(run: TunnelRun) {
    if (run.tunnelId <= 0) return;
    await invoke("tunnel_close", { sessionId: run.sessionId, tunnelId: run.tunnelId }).catch((error) =>
      showToast("err", t("tunnel.stopFailed", String(error))),
    );
    setTunnelRuns((prev) => prev.filter((item) =>
      item.sessionId !== run.sessionId || item.tunnelId !== run.tunnelId,
    ));
  }

  async function removeTunnel(config: TunnelConfig) {
    const run = tunnelRuns.find((item) => item.configId === config.id);
    if (run) await stopTunnel(run);
    const next = await invoke<TunnelConfig[]>("delete_tunnel", { id: config.id });
    setTunnelConfigs(next);
  }


  // MARK: 分屏窗格操作（预设布局 + 空窗格引导 + 焦格切换）

  function closeManager() {
    pendingPaneRef.current = null;
    setShowManager(false);
  }

  /// 管理器「连接主机」的目标窗格（空窗格引导页打开管理器时记录）
  const pendingPaneRef = useRef<{ tabId: string; paneId: string } | null>(null);




  /// 收缩时先弹自绘确认层；扩张直接应用
  function requestSplitPreset(tabId: string, preset: SplitPresetKey) {
    // 浮层互斥：克隆确认层打开时忽略分屏入口（避免叠开多层）
    if (cloneTabId) return;
    const current = tabs.find((item) => item.id === tabId);
    const count = presetCount(preset);
    if (!current) return;
    if (current.panes.length > count) {
      setPendingSplit({ tabId, preset });
      setSplitMenu(false);
      return;
    }
    applySplitPresetNow(tabId, preset);
  }

  /// 应用预设：窗格不足补空槽，超出保留前 N 个（与标记范围同为尾部）
  function applySplitPresetNow(tabId: string, preset: SplitPresetKey) {
    const count = presetCount(preset);
    setTabs((prev) =>
      prev.map((tab) => {
        if (tab.id !== tabId) return tab;
        let panes = [...tab.panes];
        while (panes.length < count) {
          panes.push({
            id: crypto.randomUUID(),
            clientKey: crypto.randomUUID(),
            connection: null,
            phase: "closed" as PanePhase,
            sessionId: null,
          });
        }
        panes = panes.slice(0, count);
        return {
          ...tab,
          panes,
          split: presetNode(preset),
          focusedPane: Math.min(tab.focusedPane, count - 1),
        };
      }),
    );
  }

  /// 空窗格填入连接（本地终端或书签/快速连接）
  function fillPane(tabId: string, paneId: string, connection: Connection, title?: string) {
    setTabs((prev) =>
      prev.map((tab) => {
        if (tab.id !== tabId) return tab;
        const paneIndex = tab.panes.findIndex((pane) => pane.id === paneId && pane.connection === null);
        if (paneIndex < 0) return tab;
        const panes = tab.panes.map((pane, index) =>
          index === paneIndex
            ? {
                ...pane,
                connection,
                phase: "connecting" as PanePhase,
                sessionId: null,
                clientKey: crypto.randomUUID(),
              }
            : pane,
        );
        return {
          ...tab,
          panes,
          focusedPane: paneIndex,
          title: title ?? tab.title,
          hopCount: tab.hopCount,
        };
      }),
    );
  }

  /// 关闭窗格：断开（TerminalPane 卸载自清理）+ 移除槽位 + 布局收缩
  function closePane(tabId: string, paneIndex: number) {
    setTabs((prev) =>
      prev.map((tab) => {
        if (tab.id !== tabId || tab.panes.length <= 1) return tab;
        const focusedId = tab.panes[tab.focusedPane]?.id;
        const panes = tab.panes
          .filter((_, index) => index !== paneIndex)
          .map((pane) => ({ ...pane }));
        const count = panes.length;
        const preset: SplitPresetKey =
          count === 1 ? "single" : count === 2 ? "twoColumns" : "threeColumns";
        return {
          ...tab,
          panes,
          split: presetNode(preset),
          focusedPane: panes.some((pane) => pane.id === focusedId)
            ? panes.findIndex((pane) => pane.id === focusedId)
            : Math.min(paneIndex, count - 1),
        };
      }),
    );
  }

  /// 空窗格引导页打开管理器：记录目标窗格，连接时填入
  function openManagerForPane(tabId: string, paneIndex: number) {
    const pane = tabs.find((tab) => tab.id === tabId)?.panes[paneIndex];
    if (!pane || pane.connection !== null) return;
    pendingPaneRef.current = { tabId, paneId: pane.id };
    setManagerDraft(emptyBookmark());
    setManagerPassword("");
    setManagerError("");
    setManagerStartNew(false);
    setShowManager(true);
  }

  /// 标签克隆：聚焦窗格有活动会话才可克隆（空槽/断线槽置灰）
  function canCloneTab(tabId: string): boolean {
    const tab = tabs.find((item) => item.id === tabId);
    if (!tab) return false;
    const pane = tab.panes[tab.focusedPane];
    return !!pane && pane.sessionId !== null && pane.connection !== null;
  }

  /// 克隆入口（tab 右键）：浮层互斥 + 单窗格直克隆 / 多窗格弹确认层
  function requestClone(tabId: string) {
    if (pendingSplit || renamingId || cloneTabId) return;
    const tab = tabs.find((item) => item.id === tabId);
    if (!tab || !canCloneTab(tabId)) return;
    if (tab.panes.length > 1) setCloneTabId(tabId);
    else performClone(tabId);
  }

  /// 执行克隆：聚焦窗格连接 → 新标签单窗格；远端 cwd 不跟随（协议限制，预期行为）
  function performClone(tabId: string) {
    setCloneTabId(null);
    const tab = tabs.find((item) => item.id === tabId);
    if (!tab) return;
    const pane = tab.panes[tab.focusedPane];
    if (!pane?.connection) return;
    const hopCount =
      pane.connection.kind === "ssh" && pane.connection.bookmarkId
        ? hopCountOf(bookmarks, pane.connection.bookmarkId, new Set())
        : 0;
    addTab(pane.connection, tab.title, hopCount);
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

  // 全屏状态校正：系统级窗口操作（Win+↑、任务栏）也会改变全屏态，统一以实际状态为准。
  // 防抖 200ms：setFullscreen 是异步 IPC（tao 在独立线程应用），resize 事件可能先于
  // 内部全屏状态更新到达，立即读取会把刚切好的 state 回滚（表现为标题栏闪一下又回来）。
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    let timer: number | null = null;
    const win = getCurrentWindow();
    const sync = () => {
      if (timer !== null) window.clearTimeout(timer);
      timer = window.setTimeout(() => {
        timer = null;
        void win
          .isFullscreen()
          .then((full) => {
            if (disposed || fullscreenRef.current === full) return;
            fullscreenRef.current = full;
            setIsFullscreen(full);
          })
          .catch(() => {});
      }, 200);
    };
    void win.onResized(sync).then((fn) => {
      if (disposed) fn();
      else {
        unlisten = fn;
        sync();
      }
    });
    return () => {
      disposed = true;
      if (timer !== null) window.clearTimeout(timer);
      unlisten?.();
    };
  }, []);

  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      // 收缩/克隆确认层是模态：确认期间不响应全局快捷键，避免切标签后标记错位
      if (pendingSplit || cloneTabId) return;
      // F11 全屏切换（Windows 无绿钮，键盘为唯一全屏入口）
      if (event.key === "F11") {
        event.preventDefault();
        const next = !fullscreenRef.current;
        void getCurrentWindow()
          .setFullscreen(next)
          .then(() => {
            fullscreenRef.current = next;
            setIsFullscreen(next);
          })
          .catch((error) => showToastRef.current("err", String(error)));
        return;
      }
      const ctrl = event.ctrlKey || event.metaKey;
      if (!ctrl) return;
      const key = event.key.toLowerCase();
      // Ctrl+Shift 系：T 新标签 / W 关标签 / M 管理器 / 1..9 切标签
      if (event.shiftKey) {
        if (key === "t") {
          event.preventDefault();
          createLocal();
          return;
        }
        if (key === "w") {
          event.preventDefault();
          if (activeId) closeTab(activeId);
          return;
        }
        if (key === "m") {
          event.preventDefault();
          setManagerDraft(emptyBookmark());
          setManagerPassword("");
          setManagerError("");
          setManagerStartNew(false);
          pendingPaneRef.current = null;
          setShowManager(true);
          return;
        }
        const digit = /^Digit([1-9])$/.exec(event.code);
        if (digit) {
          const target = tabs[Number(digit[1]) - 1];
          if (target) {
            event.preventDefault();
            setActiveId(target.id);
          }
          return;
        }
        return;
      }
      // 字号缩放：Ctrl+= 放大 / Ctrl+- 缩小 / Ctrl+0 重置（范围与设置抽屉一致 12..24）
      const clamp = (value: number) => Math.min(24, Math.max(12, value));
      if (key === "=" || key === "+") {
        event.preventDefault();
        settingsDirty.current = true;
        setSettings((prev) => ({ ...prev, fontSize: clamp(prev.fontSize + 1) }));
      } else if (key === "-") {
        event.preventDefault();
        settingsDirty.current = true;
        setSettings((prev) => ({ ...prev, fontSize: clamp(prev.fontSize - 1) }));
      } else if (key === "0") {
        event.preventDefault();
        settingsDirty.current = true;
        setSettings((prev) => ({ ...prev, fontSize: DEFAULT_SETTINGS.fontSize }));
      }
    }
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [tabs, activeId, pendingSplit, cloneTabId]);

  const pendingTab = pendingSplit
    ? tabs.find((tab) => tab.id === pendingSplit.tabId) ?? null
    : null;
  const pendingNeed = pendingSplit ? presetCount(pendingSplit.preset) : 0;
  const pendingClosing = pendingTab
    ? Array.from(
        { length: Math.max(0, pendingTab.panes.length - pendingNeed) },
        (_, index) => pendingNeed + index,
      )
    : [];
  /// 克隆确认层：目标标签 / 聚焦窗格 / 标记矩形 / 连接目标展示
  const cloneTab = cloneTabId ? tabs.find((tab) => tab.id === cloneTabId) ?? null : null;
  const clonePane = cloneTab ? cloneTab.panes[cloneTab.focusedPane] : null;
  const cloneHostLabel =
    clonePane?.connection?.kind === "ssh" ? clonePane.connection.host : cloneTab?.title ?? "";
  /// 窗格数 > 1 时可见关闭钮，FAB 需下移避让（R4）
  const activePaneCount = activeTab?.panes.length ?? 0;
  const quickFabVisible = activeTab !== null && !showSftp && !quickSidebarOpen;
  /// 广播输入目标窗格数（当前 tab 已连接窗格）
  const broadcastPaneCount = activeTab
    ? activeTab.panes.filter((pane) => pane.sessionId !== null).length
    : 0;

  return (
    <LanguageContext.Provider value={lang}>
    <div className="app" data-fullscreen={isFullscreen ? "1" : undefined}>
      <div className="titlebar">
        <span className="brand">Squall</span>
        <span className="sub">{t("app.brand")}</span>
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
                pendingPaneRef.current = null;
                setShowManager(true);
              }}
            >
              {t("tab.manager")}
            </button>
            <div className="tabs-strip">
              {tabs.map((tab) => (
                <div
                  key={tab.id}
                  className={`tab ${tab.id === activeId ? "active" : ""} ${
                    tab.id === dragOverId ? "drag-over" : ""
                  }`}
                  onPointerDown={(event) => {
                    // 标签拖动排序（pointer 自实现：原生拖放开启后 HTML5 dragstart 被拦截）
                    if (event.button !== 0 || renamingId === tab.id) return;
                    tabDragRef.current = {
                      startX: event.clientX,
                      startY: event.clientY,
                      id: tab.id,
                      active: false,
                    };
                  }}
                  data-tab-id={tab.id}
                  onClick={() => setActiveId(tab.id)}
                  onContextMenu={(event) => {
                    // 标签右键：重命名 / 关闭
                    event.preventDefault();
                    setTabMenu({ x: event.clientX, y: event.clientY, id: tab.id });
                  }}
                >
                  <span className={`tab-dot ${dotClass(tab.phase)}`} />
                  {renamingId === tab.id ? (
                    <input
                      className="tab-rename-input"
                      autoFocus
                      defaultValue={tab.title}
                      onClick={(event) => event.stopPropagation()}
                      onDoubleClick={(event) => event.stopPropagation()}
                      onKeyDown={(event) => {
                        if (event.key === "Enter") {
                          const value = event.currentTarget.value.trim();
                          if (value) renameTab(tab.id, value);
                          setRenamingId(null);
                        } else if (event.key === "Escape") {
                          setRenamingId(null);
                        }
                      }}
                      onBlur={(event) => {
                        const value = event.currentTarget.value.trim();
                        if (value) renameTab(tab.id, value);
                        setRenamingId(null);
                      }}
                    />
                  ) : (
                    <span className="tab-title">{tab.title}</span>
                  )}
                  <span
                    className="tab-close"
                    role="button"
                    aria-label={t("common.closeTab")}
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
            <button className="tabbar-btn icon-btn" onClick={() => setActiveId(null)} title={t("tab.newSession")}>
              +
            </button>
            <button
              className={`tabbar-btn pill ${showSftp ? "active" : ""}`}
              disabled={
                activeConnection?.kind !== "ssh" ||
                activePane?.sessionId == null ||
                activePane.phase !== "connected"
              }
              onClick={() => activeTab && toggleSftp(activeTab.id)}
            >
              SFTP
            </button>
            <button
              className="tabbar-btn pill"
              disabled={
                activeConnection?.kind !== "ssh" ||
                activePane?.sessionId == null ||
                activePane.phase !== "connected"
              }
              onClick={() => setShowTunnel(true)}
            >
              {t("tab.tunnel")}
            </button>
            <button
              className={`tabbar-btn pill ${settings.theme === "light" ? "active" : ""}`}
              onClick={() =>
                updateSettings({ ...settings, theme: settings.theme === "light" ? "dark" : "light" })
              }
            >
              {settings.theme === "light" ? t("tab.theme.light") : t("tab.theme.dark")}
            </button>
            <button
              className="tabbar-btn pill"
              disabled={!activeTab}
              onClick={() => setSplitMenu((value) => !value)}
            >
              {t("tab.split")}
            </button>
          </div>

          <div className="content" ref={contentRef}>
            {/* 侧栏挤压式停靠：与终端并排的 flex 行，不进分屏布局树（契约 21 零改动） */}
            <div className="content-row">
            <div className={`panes ${showHome || showSftp ? "hidden" : ""}`}>
              {tabs.map((tab) => (
                <div
                  key={tab.id}
                  className={`pane ${tab.id === activeId && tab.view === "terminal" ? "active" : ""}`}
                >
                  <div className="pane-inner">
                    <SplitLayout
                      paneKey={(index) => tab.panes[index]?.id ?? String(index)}
                      node={tab.split}
                      hostRef={tab.id === activeId ? splitHostRef : undefined}
                      onRatio={(path, ratio) =>
                        setTabs((prev) =>
                          prev.map((item) =>
                            item.id === tab.id ? { ...item, split: updateRatio(item.split, path, ratio) } : item,
                          ),
                        )
                      }
                      renderPane={(index) => {
                        const pane = tab.panes[index];
                        if (!pane) return null;
                        if (!pane.connection) {
                          // 空窗格引导页（对齐 macOS PaneGuideView）
                          return (
                            <div className="pane-guide">
                              <p>{t("guide.title")}</p>
                              <button
                                className="primary"
                                onClick={() => {
                                  localSeq.current += 1;
                                  fillPane(tab.id, pane.id, { kind: "local" }, t("ssh.form.localTab", localSeq.current));
                                }}
                              >
                                {t("guide.local")}
                              </button>
                              <button onClick={() => openManagerForPane(tab.id, index)}>{t("guide.connect")}</button>
                              {tab.panes.length > 1 && (
                                <button
                                  className="danger-text"
                                  onMouseDown={(event) => event.preventDefault()}
                                  onClick={() => closePane(tab.id, index)}
                                >
                                  {t("guide.closePane")}
                                </button>
                              )}
                            </div>
                          );
                        }
                        return (
                          <div
                            className={`pane-term ${
                              tab.panes.length > 1 && tab.focusedPane === index ? "focused" : ""
                            }`}
                            onClick={() =>
                              setTabs((prev) =>
                                prev.map((item) =>
                                  item.id === tab.id ? { ...item, focusedPane: index } : item,
                                ),
                              )
                            }
                          >
                            <TerminalPane
                              key={pane.id}
                              tabId={pane.id}
                              connection={pane.connection}
                              active={
                                tab.id === activeId &&
                                tab.view === "terminal" &&
                                tab.focusedPane === index
                              }
                              visible={tab.id === activeId && tab.view === "terminal"}
                              fontSize={settings.fontSize}
                              scrollback={settings.scrollback}
                              cursorBlink={settings.cursorBlink}
                              cursorStyle={settings.cursorStyle as "block" | "underline" | "bar"}
                              terminalType={settings.terminalType}
                              sshReadyTimeout={settings.sshReadyTimeout}
                              keepaliveInterval={settings.keepaliveInterval}
                              keepaliveCount={settings.keepaliveCount}
                              autoReconnect={settings.autoReconnect}
                              localShell={settings.localShell}
                              clientKey={pane.clientKey}
                              onPhase={setPhase}
                              onSession={setSession}
                              onSessionEnd={onSessionEnd}
                              onAbandon={abandonPane}
                              onToast={showToast}
                              onToggleQuickSidebar={() => setQuickSidebarOpen((value) => !value)}
                              onOpenBroadcast={() => setShowBroadcast(true)}
                              onConnected={markBookmarkConnected}
                              theme={settings.theme}
                            />
                            {tab.panes.length > 1 && (
                              <button
                                className="pane-close"
                                aria-label={t("app.closePane")}
                                onMouseDown={(event) => event.preventDefault()}
                                onClick={(event) => {
                                  event.stopPropagation();
                                  closePane(tab.id, index);
                                }}
                              >
                                ×
                              </button>
                            )}
                          </div>
                        );
                      }}
                    />
                  </div>
                </div>
              ))}
            </div>
            {/* 快速命令侧栏：右停靠 300px 全高列，挤压终端让位（宽度变化触发 xterm fit + SIGWINCH） */}
            {activeTab && quickSidebarOpen && (
              <QuickCommandSidebar
                data={quickData}
                broadcast={quickBroadcast}
                expanded={quickExpanded}
                onToggleFolder={toggleQuickFolder}
                onSend={(text, appendNL) =>
                  quickBroadcast ? broadcastToTab(text, appendNL) : sendToFocused(text, appendNL)
                }
                onToggleBroadcast={() => setQuickBroadcast((value) => !value)}
                onClose={() => setQuickSidebarOpen(false)}
                onEditCommand={(command, presetFolderId) => {
                  setCmdEditing(command);
                  setCmdPresetFolder(presetFolderId);
                  setCmdEditorOpen(true);
                }}
                onEditFolder={(folder) => {
                  setFolderEditing(folder);
                  setFolderEditorOpen(true);
                }}
                onDeleteFolder={setFolderDeleting}
                onUpdateCommand={updateQuickCommand}
                onDeleteCommand={deleteQuickCommand}
              />
            )}
            </div>
            {/* 终端区右上悬浮钮：窗口级一颗不随分屏走；分屏时下移避让窗格关闭钮（R3/R4） */}
            {quickFabVisible && (
              <div
                className="qcmd-fab-slot"
                style={{ top: activePaneCount > 1 ? 56 : 16 }}
              >
                <QuickCommandFab onOpen={() => setQuickSidebarOpen(true)} />
              </div>
            )}

            {splitMenu && activeTab && (
              <SplitPresetPicker
                currentLayout={activeTab.split}
                onPick={(preset) => {
                  requestSplitPreset(activeTab.id, preset);
                  setSplitMenu(false);
                }}
                onClose={() => setSplitMenu(false)}
              />
            )}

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
                  pendingPaneRef.current = null;
                  setShowManager(true);
                }}
                onNewHost={() => {
                  setManagerDraft(emptyBookmark());
                  setManagerPassword("");
                  setManagerError("");
                  setManagerStartNew(true);
                  pendingPaneRef.current = null;
                  setShowManager(true);
                }}
              />
            )}

            {tabs.map((tab) => {
              /// SFTP 挂聚焦窗格的 SSH 会话（分屏后每窗格独立会话）
              const sftpPane = tab.panes[tab.focusedPane];
              const sftpSessionId = sftpPane?.sessionId ?? null;
              const sftpReady = tab.sftpOpened && sftpSessionReady(tab);
              return sftpReady && sftpPane && sftpSessionId !== null ? (
                <div
                  key={`sftp-${tab.id}`}
                  className={`sftp-layer ${
                    tab.id === activeId && tab.view === "sftp" ? "" : "hidden"
                  }`}
                >
                  <SftpPanel
                    key={sftpSessionId}
                    sessionId={sftpSessionId}
                    clientKey={sftpPane.clientKey}
                    visible={tab.id === activeId && tab.view === "sftp"}
                    settings={settings}
                    onSettingsChange={updateSettings}
                    transfers={transfers}
                    onToast={showToast}
                  />
                </div>
              ) : null;
            })}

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
                onClose={closeManager}
                startInNewMode={managerStartNew}
              />
            )}
          </div>
        </div>
      </div>

      {/* 快速命令：三个弹窗（命令编辑/文件夹命名/删文件夹）挂窗口级，避免侧栏 300px 内居中向右溢出被裁（R1） */}
      {cmdEditorOpen && (
        <CommandEditorDialog
          editing={cmdEditing}
          presetFolderId={cmdPresetFolder}
          folders={quickData.folders}
          onCancel={() => setCmdEditorOpen(false)}
          onSave={submitCommandEditor}
        />
      )}
      {folderEditorOpen && (
        <FolderEditorDialog
          folder={folderEditing}
          onCancel={() => setFolderEditorOpen(false)}
          onSave={submitFolderEditor}
        />
      )}
      {folderDeleting && (
        <DeleteFolderDialog
          folder={folderDeleting}
          onCancel={() => setFolderDeleting(null)}
          onConfirm={confirmDeleteFolder}
        />
      )}
      {showBroadcast && (
        <BroadcastSheet
          paneCount={broadcastPaneCount}
          onSend={(text) => broadcastToTab(text, true)}
          onClose={() => setShowBroadcast(false)}
        />
      )}

      {showTunnel &&
        activeTab &&
        activeConnection?.kind === "ssh" &&
        activePane &&
        activePane.sessionId !== null && (
          <TunnelPanel
            sessionId={activePane.sessionId}
            configs={tunnelConfigs}
            runs={tunnelRuns}
            onStart={(config) => void startTunnel(config)}
            onStop={(run) => void stopTunnel(run)}
            onRemove={(config) => void removeTunnel(config)}
            onConfigs={setTunnelConfigs}
            onClose={() => setShowTunnel(false)}
          />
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

      <TransferFloat
        items={transfers.visibleItems}
        history={transfers.history}
        onClearHistory={transfers.clearHistory}
        onPause={(item) => void transfers.pauseTransfer(item)}
        onResume={(item) => void transfers.resumeTransfer(item)}
        onCancel={(item) => void transfers.cancelTransfer(item)}
        onCancelQueued={transfers.cancelQueued}
      />

      {pendingSplit && (
        <div className="split-confirm-layer">
          <div className="split-confirm-scrim" onClick={() => setPendingSplit(null)} />
          {pendingTab && splitArea && (
            <SplitCloseMarks
              layout={pendingTab.split}
              closing={pendingClosing}
              area={splitArea}
              markColor="var(--alert)"
              markLabel={t("split.confirm.marked")}
              hatched
            />
          )}
          <div className="modal split-confirm-card" role="dialog" aria-modal="true">
            <h2>{t("split.confirm.title")}</h2>
            <p className="split-confirm-text">
              {t("split.confirm.message", t(`split.${pendingSplit.preset}`))}
            </p>
            <div className="modal-actions">
              <button onClick={() => setPendingSplit(null)}>{t("common.cancel")}</button>
              <button
                className="danger"
                onClick={() => {
                  applySplitPresetNow(pendingSplit.tabId, pendingSplit.preset);
                  setPendingSplit(null);
                }}
              >
                {t("split.confirm.ok")}
              </button>
            </div>
          </div>
        </div>
      )}
      {/* 标签克隆确认层（多窗格）：聚焦窗格 signal 绿标记（z-index 与收缩确认同级，互斥保证不并存） */}
      {cloneTab && splitArea && (
        <CloneConfirmLayer
          layout={cloneTab.split}
          focusedPane={cloneTab.focusedPane}
          hostLabel={cloneHostLabel}
          area={splitArea}
          onCancel={() => setCloneTabId(null)}
          onConfirm={() => performClone(cloneTab.id)}
        />
      )}
      {toast && <div className={`toast ${toast.kind}`}>{toast.text}</div>}
      {tabMenu && (
        <>
          <div
            className="menu-backdrop"
            onClick={() => setTabMenu(null)}
            onContextMenu={(event) => {
              event.preventDefault();
              setTabMenu(null);
            }}
          />
          <div className="context-menu" style={{ left: tabMenu.x, top: tabMenu.y }}>
            <button
              onClick={() => {
                // 浮层互斥：克隆/收缩确认层打开时不叠开重命名
                if (cloneTabId || pendingSplit) return;
                setRenamingId(tabMenu.id);
                setTabMenu(null);
              }}
            >
              {t("common.rename")}
            </button>
            <button
              // 空槽/断线槽聚焦时置灰（对齐 macOS canCloneTab）
              disabled={!canCloneTab(tabMenu.id)}
              onClick={() => {
                const id = tabMenu.id;
                setTabMenu(null);
                requestClone(id);
              }}
            >
              {t("ctx.cloneTab")}
            </button>
            <button
              onClick={() => {
                closeTab(tabMenu.id);
                setTabMenu(null);
              }}
            >
              {t("common.closeTab")}
            </button>
          </div>
        </>
      )}

    </div>
    </LanguageContext.Provider>
  );
}
