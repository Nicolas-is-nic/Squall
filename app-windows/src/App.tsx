import { invoke } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import RailView, { type RailTarget } from "./RailView";
import WorkspaceDialog from "./WorkspaceDialog";
import { bookmarkConnection, restoreWorkspace } from "./Workspace";
import HomeView from "./HomeView";
import ManagerView, { type DeleteOutcome } from "./ManagerView";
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
import { colorModes } from "./types";
import {
  activateAuthKind,
  applyCredentialLoad,
  credentialDraftFor,
  editCredential,
  initialCredentialState,
  parseErrorCode,
  savePasswordArg,
  type CredentialState,
} from "./SshTest";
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
  theme: "system",
  lightTerminalTheme: "paperLight",
  darkTerminalTheme: "amberDark",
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

/// 快速命令目标：同一快照携带会话号与连接类型
type QuickTarget = { sessionId: number; kind: Connection["kind"] };

/// 快速命令可发送窗格：会话号已返回且连接已就绪（空槽、建连、认证、重连中排除）
function quickPaneTargetOf(pane: Tab["panes"][number] | undefined): QuickTarget | null {
  if (!pane || pane.sessionId === null || pane.phase !== "connected" || !pane.connection) {
    return null;
  }
  return { sessionId: pane.sessionId, kind: pane.connection.kind };
}

/// 快速命令目标快照：渲染计数、发送禁用与点击复核共用同一选择规则
function quickTargetsOf(tab: Tab | null, broadcast: boolean): QuickTarget[] {
  if (!tab || tab.view !== "terminal") return [];
  if (broadcast) {
    const targets: QuickTarget[] = [];
    for (const pane of tab.panes) {
      const target = quickPaneTargetOf(pane);
      if (target !== null) targets.push(target);
    }
    return targets;
  }
  const target = quickPaneTargetOf(tab.panes[tab.focusedPane]);
  return target === null ? [] : [target];
}

/// 目标签名：标签 + 范围 + 目标集合（含类型与顺序），点击时与所示目标核对
function quickTargetKeyOf(tab: Tab | null, broadcast: boolean, targets: QuickTarget[]): string {
  const keys = targets.map((target) => `${target.kind}:${target.sessionId}`).join(",");
  return `${tab?.id ?? ""}|${broadcast ? "b" : "p"}|${keys}`;
}

/// 回车字节：未勾选不追加，本地 cmd 追加 CR，SSH 追加 LF
function enterBytes(kind: Connection["kind"] | undefined, appendNL: boolean): string {
  if (!appendNL) return "";
  return kind === "local" ? "\r" : "\n";
}

/// 隧道终态：失败/关闭都从运行表移除
function tunnelEnded(state: string): boolean {
  return state === "closed" || state === "failed";
}

/// 隧道运行归属：按会话号遍历全部标签窗格查主机（不借用当前焦点）
function tunnelSessionHostsOf(tabs: Tab[], localLabel: string): Record<number, string> {
  const hosts: Record<number, string> = {};
  for (const tab of tabs) {
    for (const pane of tab.panes) {
      if (pane.sessionId === null) continue;
      if (pane.connection?.kind === "ssh") {
        const conn = pane.connection;
        hosts[pane.sessionId] = `${conn.username ? `${conn.username}@` : ""}${conn.host}:${conn.port}`;
      } else if (pane.connection?.kind === "local") {
        hosts[pane.sessionId] = localLabel;
      }
    }
  }
  return hosts;
}


const systemDark = window.matchMedia("(prefers-color-scheme: dark)");

function subscribeAppearance(refresh: () => void) {
  systemDark.addEventListener("change", refresh);
  return () => systemDark.removeEventListener("change", refresh);
}

export default function App() {
  const dark = useSyncExternalStore(subscribeAppearance, () => systemDark.matches);
  const [initial, setInitial] = useState<AppSettings | null>(null);
  useEffect(() => {
    void invoke<AppSettings>("load_settings").then(setInitial).catch(() => setInitial(DEFAULT_SETTINGS));
  }, []);
  if (!initial) return null;
  return <SquallWindow initial={initial} systemTheme={dark ? "dark" : "light"} />;
}

function SquallWindow({ initial, systemTheme }: { initial: AppSettings; systemTheme: "light" | "dark" }) {
  const [tabs, setTabs] = useState<Tab[]>([]);
  const [activeId, setActiveId] = useState<string | null>(null);
  /// 各窗格待处理的连接提示（paneId -> 提示类型），供前台弹窗与后台窗格协调切换入口
  const [pendingPrompts, setPendingPrompts] = useState<Record<string, "auth" | "hostKey">>({});
  const [bookmarks, setBookmarks] = useState<Bookmark[]>([]);
  const [settings, setSettings] = useState(initial);
  const effectiveTheme = settings.theme === "system" ? systemTheme : settings.theme;
  const terminalTheme = effectiveTheme === "light" ? settings.lightTerminalTheme : settings.darkTerminalTheme;
  const [themeMenu, setThemeMenu] = useState(false);
  const themeButton = useRef<HTMLButtonElement>(null);
  // 语言与翻译函数提前声明：railTarget 等渲染派生值需要 t（语言切换热生效）
  const lang = resolveLanguage(settings.language);
  const t = useMemo(() => makeT(lang), [lang]);
  const [showManager, setShowManager] = useState(false);
  const [showSettings, setShowSettings] = useState(false);
  const [showWorkspaces, setShowWorkspaces] = useState(false);
  const [managerDraft, setManagerDraft] = useState<Bookmark>(emptyBookmark);
  const [managerCredentials, setManagerCredentials] = useState<CredentialState>(() =>
    initialCredentialState(null),
  );
  const managerCredentialsRef = useRef(managerCredentials);
  useLayoutEffect(() => {
    managerCredentialsRef.current = managerCredentials;
  }, [managerCredentials]);
  const [managerError, setManagerError] = useState("");
  const [folders, setFolders] = useState<string[]>([]);
  const [managerStartNew, setManagerStartNew] = useState(false);
  const [pendingManagerRefresh, setPendingManagerRefresh] = useState<{
    ids: string[];
    folder?: string;
    failure?: string;
  } | null>(null);
  const frozenBookmarkIds = pendingManagerRefresh?.ids ?? [];
  // 记录最新编辑草稿，供异步返回后核对。
  const managerDraftRef = useRef(managerDraft);
  useLayoutEffect(() => {
    managerDraftRef.current = managerDraft;
  }, [managerDraft]);
  const [showExport, setShowExport] = useState(false);
  const [showImport, setShowImport] = useState(false);
  /// 窗口级传输队列：SFTP 各 tab 派发任务，浮窗跨 tab 常驻
  const transfers = useTransferQueue(lang);
  /// 隧道：配置持久化在 tunnels.json，运行表按 (sessionId, tunnelId) 匹配事件
  const [tunnelConfigs, setTunnelConfigs] = useState<TunnelConfig[]>([]);
  const [tunnelRuns, setTunnelRuns] = useState<TunnelRun[]>([]);
  /// 运行表同步镜像：异步停止/删除返回后核对最新实例，防止迟到结果误删
  const tunnelRunsRef = useRef<TunnelRun[]>([]);
  /// 创建中的配置 id（与 startingTunnels 同步，供面板禁用重入与删除）
  const [startingTunnelIds, setStartingTunnelIds] = useState<string[]>([]);
  const startingTunnels = useRef(new Map<string, number>());
  /// tunnel_new 返回前到达的隧道状态，按 (sessionId, tunnelId) 暂存，创建结束后清理
  const earlyTunnelStates = useRef(new Map<string, { state: string; message: string }>());
  const [showTunnel, setShowTunnel] = useState(false);
  /// 快速命令侧栏（1.3.0：窗口级作用域，切 tab 保持，不跨启动记忆）
  const [quickSidebarOpen, setQuickSidebarOpen] = useState(false);
  /// 范围绑定的活动标签 ID：等于当前标签时为广播，否则按「当前窗格」；切标签首帧即排除旧标签广播
  const [quickScopeTabId, setQuickScopeTabId] = useState<string | null>(null);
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
  const tRef = useRef(t);
  tRef.current = t;
  const toastTimer = useRef<number | undefined>(undefined);
  /// 编辑装载序号：防止快速切换主机时旧密码回填到新表单
  const editSeq = useRef(0);

  /// 目标凭据状态（R02、R03）：密码与私钥口令分开维护，异步读取按序号作废。
  function updateManagerCredentials(updater: (prev: CredentialState) => CredentialState) {
    const next = updater(managerCredentialsRef.current);
    managerCredentialsRef.current = next;
    setManagerCredentials(next);
  }

  function resetManagerCredentials() {
    editSeq.current += 1;
    const next = initialCredentialState(null);
    managerCredentialsRef.current = next;
    setManagerCredentials(next);
  }

  async function loadManagerCredential(id: string, kind: "password" | "key", seq: number) {
    try {
      const plain = await invoke<string>("get_bookmark_password", { id });
      if (editSeq.current !== seq) return;
      updateManagerCredentials((prev) =>
        applyCredentialLoad(prev, kind, { ok: true, value: plain }, true),
      );
    } catch (error) {
      if (editSeq.current !== seq) return;
      updateManagerCredentials((prev) =>
        applyCredentialLoad(prev, kind, { ok: false, errorCode: parseErrorCode(error) }, true),
      );
    }
  }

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
  const tabbarRef = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const bar = tabbarRef.current;
    if (!bar) return;
    // 按当前语言和字体的实际宽度逐级收起按钮，保留标签的滚动空间。
    const fit = () => {
      bar.dataset.compact = "";
      for (const name of ["tunnel", "theme", "quick", "manager"]) {
        if (bar.scrollWidth <= bar.clientWidth) break;
        bar.dataset.compact += ` ${name}`;
      }
      bar.querySelector<HTMLElement>(".tab.active")?.scrollIntoView({ block: "nearest", inline: "nearest" });
    };
    fit();
    const observer = new ResizeObserver(fit);
    observer.observe(bar);
    document.fonts.addEventListener("loadingdone", fit);
    return () => {
      observer.disconnect();
      document.fonts.removeEventListener("loadingdone", fit);
    };
  }, [activeId, tabs.length, lang, settings.theme, renamingId]);
  const [tabMenu, setTabMenu] = useState<{ x: number; y: number; id: string } | null>(null);

  // 活动标签变化（进入首页、关闭标签、快捷切换）立即恢复「当前窗格」，切回旧标签不恢复广播
  useEffect(() => {
    setQuickScopeTabId(null);
  }, [activeId]);
  const activeTab = tabs.find((tab) => tab.id === activeId) ?? null;
  /// 聚焦窗格（SFTP/遥测/发送以它为准）
  const activePane = activeTab?.panes[activeTab.focusedPane] ?? null;
  const activeConnection = activePane?.connection ?? null;
  const showHome = activeTab === null;
  const showSftp = activeTab?.view === "sftp";
  const railTarget: RailTarget | null = activeConnection
    ? {
        id: activePane?.id ?? "",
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

  /// 同步更新运行表与镜像：早期事件、会话断开、启停共用，保证异步回包能核对最新实例
  function updateTunnelRuns(update: (prev: TunnelRun[]) => TunnelRun[]) {
    const next = update(tunnelRunsRef.current);
    tunnelRunsRef.current = next;
    setTunnelRuns(next);
  }

  function syncStartingTunnels() {
    setStartingTunnelIds([...startingTunnels.current.keys()]);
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
    let startingChanged = false;
    for (const [configId, owner] of startingTunnels.current) {
      if (owner === sessionId) {
        startingTunnels.current.delete(configId);
        startingChanged = true;
      }
    }
    if (startingChanged) syncStartingTunnels();
    clearEarlyTunnelStates(sessionId);
    updateTunnelRuns((prev) => prev.filter((run) => run.sessionId !== sessionId));
    transfers.dropSession(sessionId);
    clearEditSession(sessionId);
    void removeSessionStaging(sessionId);
  }
  const onSessionEndRef = useRef(onSessionEnd);
  onSessionEndRef.current = onSessionEnd;
  useEffect(() => {
    void invoke<Bookmark[]>("list_bookmarks").then(setBookmarks).catch(() => {});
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
  useLayoutEffect(() => {
    document.documentElement.dataset.theme = effectiveTheme;
  }, [effectiveTheme]);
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
          updateTunnelRuns((prev) => {
            const idx = prev.findIndex(
              (run) => run.tunnelId === tunnelId && run.sessionId === sessionId,
            );
            if (idx < 0) return prev;
            const next = [...prev];
            if (tunnelEnded(state)) {
              if (state === "failed") showToastRef.current("err", tRef.current("tunnel.startFailed", message));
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

  /// 汇总窗口内各窗格的待处理提示，仅用于前台弹窗/后台等待入口的切换
  function reportPromptPending(paneId: string, pending: "auth" | "hostKey" | null) {
    setPendingPrompts((prev) => {
      if (pending === null) {
        if (!(paneId in prev)) return prev;
        const next = { ...prev };
        delete next[paneId];
        return next;
      }
      if (prev[paneId] === pending) return prev;
      return { ...prev, [paneId]: pending };
    });
  }

  /// 切换标签内聚焦窗格（提示切换入口只改焦点，不代答也不取消原提示）
  function focusPaneAt(tabId: string, index: number) {
    setTabs((prev) =>
      prev.map((item) => (item.id === tabId ? { ...item, focusedPane: index } : item)),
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

  /// 快速命令侧栏范围切换（显式选择、重复点击幂等）：选择广播时绑定当前标签
  function setQuickScope(broadcast: boolean) {
    if (!activeTab || showSftp) return;
    setQuickScopeTabId(broadcast ? activeTab.id : null);
  }

  /// 快速命令侧栏关闭：工具栏、右键与侧栏关闭钮共用，关闭后恢复「当前窗格」
  function closeQuickSidebar() {
    setQuickSidebarOpen(false);
    setQuickScopeTabId(null);
  }

  /// 快速命令侧栏开关：打开与关闭都复位范围，仅在终端页可用
  function toggleQuickSidebar() {
    if (!activeTab || showSftp) return;
    if (quickSidebarOpen) {
      closeQuickSidebar();
      return;
    }
    setQuickScopeTabId(null);
    setQuickSidebarOpen(true);
  }

  /// 侧栏发送：点击时按最新标签/范围/目标快照复核，与按下发送按钮时暂存的目标不一致则取消并提示；
  /// 派发按本次目标快照，不补发、不重试
  function sendQuickCommand(text: string, appendNL: boolean, pressedKey: string) {
    const broadcast = activeTab !== null && quickScopeTabId === activeTab.id;
    const targets = quickTargetsOf(activeTab, broadcast);
    const currentKey = quickTargetKeyOf(activeTab, broadcast, targets);
    if (currentKey !== pressedKey) {
      showToast("info", t("quickcmd.targetChanged"));
      return;
    }
    if (targets.length === 0) return;
    for (const target of targets) {
      // 混合广播按目标自身类型追加回车，不按焦点窗格统一处理
      const payload = text + enterBytes(target.kind, appendNL);
      void invoke("write_session", { sessionId: target.sessionId, data: payload }).catch((error) =>
        showToast("err", String(error)),
      );
    }
  }
  /// 广播输入：发送到当前 tab 全部已连接窗格（不跨 tab，对齐 macOS）
  function broadcastToTab(text: string, appendNL: boolean) {
    const tab = activeTab;
    if (!tab) return;
    for (const pane of tab.panes) {
      if (pane.sessionId === null) continue;
      const payload = text + enterBytes(pane.connection?.kind, appendNL);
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
            ? {
                ...pane, connection: null, phase: "closed" as PanePhase, sessionId: null,
                detail: pane.connection?.kind === "ssh" && pane.phase === "closed" ? pane.detail : undefined,
              }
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
              sftpSessions: tab.panes.flatMap((pane) => pane.sessionId !== null &&
                (pane === tab.panes[tab.focusedPane] || tab.sftpSessions?.includes(pane.sessionId)) ? [pane.sessionId] : []),
            }
          : tab,
      ),
    );
  }

  async function saveBookmark(bookmark: Bookmark): Promise<boolean> {
    // 对象已消失或刷新失败被冻结时阻止旧草稿写回
    if (bookmark.id && !bookmarks.some((item) => item.id === bookmark.id)) {
      setManagerError(t("manager.staleEdit"));
      return false;
    }
    if (bookmark.id && frozenBookmarkIds.includes(bookmark.id)) {
      setManagerError(t(pendingManagerRefresh?.failure !== undefined ? "manager.verifyFailed" : "manager.refreshFailed"));
      return false;
    }
    try {
      // R03：仅原认证方式未变且该方式凭据未编辑时传 null 保留原值；其余显式写入或清除。
      const passwordArg = savePasswordArg(managerCredentialsRef.current, bookmark, bookmark.authKind);
      const saved = await invoke<Bookmark>("save_bookmark", {
        bookmark,
        password: passwordArg,
      });
      setBookmarks((prev) => {
        const index = prev.findIndex((item) => item.id === saved.id);
        if (index < 0) return [saved, ...prev];
        const next = [...prev];
        next[index] = saved;
        return next;
      });
      editSeq.current += 1;
      setManagerDraft(emptyBookmark());
      resetManagerCredentials();
      setManagerError("");
      return true;
    } catch (error) {
      setManagerError(String(error));
      return false;
    }
  }

  async function removeBookmark(id: string): Promise<DeleteOutcome> {
    try {
      await invoke("delete_bookmark", { id });
      setBookmarks((prev) => prev.filter((item) => item.id !== id));
      // 仅命中当前编辑对象才清草稿、临时口令与错误，并使旧口令读取失效
      if (managerDraftRef.current.id === id) {
        editSeq.current += 1;
        setManagerDraft(emptyBookmark());
        resetManagerCredentials();
        setManagerError("");
      }
      return { ok: true, removedIds: [id] };
    } catch (error) {
      return reconcileDeletion([id], undefined, String(error));
    }
  }

  /// 编辑主机：装载草稿并按原认证方式读取已保存的凭据
  async function editBookmark(bookmark: Bookmark) {
    const seq = ++editSeq.current;
    setManagerDraft({ ...bookmark, tags: [...bookmark.tags], hops: [...bookmark.hops] });
    setManagerError("");
    const base = initialCredentialState(bookmark);
    const activation = activateAuthKind(base, null, bookmark.authKind, bookmark);
    managerCredentialsRef.current = activation.state;
    setManagerCredentials(activation.state);
    if (activation.load && (bookmark.authKind === "password" || bookmark.authKind === "key")) {
      void loadManagerCredential(bookmark.id, bookmark.authKind, seq);
    }
  }

  async function addFolder(name: string) {
    try {
      setFolders(await invoke<string[]>("add_folder", { name }));
    } catch (error) {
      setManagerError(String(error));
    }
  }

  async function removeFolder(name: string): Promise<DeleteOutcome> {
    try {
      setFolders(await invoke<string[]>("remove_folder", { name }));
      const draft = managerDraftRef.current;
      if (draft.category === name) setManagerDraft({ ...draft, category: "" });
      return { ok: true, removedIds: [] };
    } catch (error) {
      return { ok: false, error: String(error) };
    }
  }

  // 删除报错也须核对宿主内存列表。书签和文件夹分开落盘，失败时可能已有部分变更。
  async function reconcileDeletion(ids: string[], folder?: string, failure?: string): Promise<DeleteOutcome> {
    const failed = failure !== undefined;
    try {
      const nextFolders = folder === undefined ? undefined : await invoke<string[]>("list_folders");
      const nextBookmarks = await invoke<Bookmark[]>("list_bookmarks");
      const remaining = new Set(nextBookmarks.map((item) => item.id));
      const removedIds = ids.filter((id) => !remaining.has(id));
      if (nextFolders) setFolders(nextFolders);
      setBookmarks(nextBookmarks);
      setPendingManagerRefresh(null);
      const draft = managerDraftRef.current;
      if (draft.id && removedIds.includes(draft.id)) {
        editSeq.current += 1;
        if (!failed) {
          setManagerDraft(emptyBookmark());
          resetManagerCredentials();
          setManagerError("");
        }
      } else if (folder && draft.category === folder && !nextFolders?.includes(folder) &&
                 !nextBookmarks.some((item) => item.category === folder)) {
        setManagerDraft({ ...draft, category: "" });
      }
      return { ok: !failed, removedIds, error: failure };
    } catch {
      setPendingManagerRefresh({ ids, folder, failure });
      const message = t(failed ? "manager.verifyFailed" : "manager.refreshFailed");
      return { ok: false, refreshFailed: true, error: failure ? `${failure} ${message}` : message };
    }
  }

  async function deleteFolderCascade(name: string): Promise<DeleteOutcome> {
    const ids = bookmarks.filter((item) => item.category === name).map((item) => item.id);
    try {
      await invoke("delete_folder_cascade", { name });
    } catch (error) {
      return reconcileDeletion(ids, name, String(error));
    }
    return reconcileDeletion(ids, name);
  }

  async function retryManagerRefresh(): Promise<DeleteOutcome> {
    const pending = pendingManagerRefresh;
    if (!pending) return { ok: true, removedIds: [] };
    const result = await reconcileDeletion(pending.ids, pending.folder, pending.failure);
    if (result.refreshFailed) return result;
    // 命令失败时只完成核对，保留原草稿，已不存在的对象由表单禁止保存。
    return { ok: true, removedIds: pending.failure !== undefined ? [] : result.removedIds };
  }

  function connectBookmark(bookmark: Bookmark) {
    const connection = bookmarkConnection(bookmark);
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
    closeManager();
  }


  // MARK: 隧道启停（运行表按 (sessionId, tunnelId) 与 tunnel_state 事件匹配）

  async function startTunnel(config: TunnelConfig) {
    const tab = activeTab;
    if (!tab) return;
    const pane = tab.panes[tab.focusedPane];
    if (!pane || pane.connection?.kind !== "ssh" || pane.sessionId === null) return;
    const sessionId = pane.sessionId;
    const pending = startingTunnels.current;
    // 窗口内同一配置只允许一个运行/创建实例（跨标签同样防重）
    if (pending.has(config.id) || tunnelRunsRef.current.some((run) => run.configId === config.id)) return;
    pending.set(config.id, sessionId);
    syncStartingTunnels();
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
      // 终态（failed/closed）不登记运行行，终态后迟到的激活事件也不会复活
      if (!early || !tunnelEnded(early.state)) {
        updateTunnelRuns((prev) => [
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
        syncStartingTunnels();
        if (!hasStartingTunnel(sessionId)) clearEarlyTunnelStates(sessionId);
      }
    }
  }

  /// 停止指定运行实例：仅用该实例的 (sessionId, tunnelId) 双键，失败保留运行行
  async function stopTunnel(run: TunnelRun): Promise<boolean> {
    if (run.tunnelId <= 0) return false;
    try {
      await invoke("tunnel_close", { sessionId: run.sessionId, tunnelId: run.tunnelId });
    } catch (error) {
      showToast("err", t("tunnel.stopFailed", String(error)));
      return false;
    }
    updateTunnelRuns((prev) =>
      prev.filter((item) => item.sessionId !== run.sessionId || item.tunnelId !== run.tunnelId),
    );
    return true;
  }

  async function removeTunnel(config: TunnelConfig) {
    if (startingTunnels.current.has(config.id)) return;
    const run = tunnelRunsRef.current.find((item) => item.configId === config.id);
    if (run) {
      const stopped = await stopTunnel(run);
      if (!stopped) return; // 停止失败：保留运行行并中止关联删除
      // 停止返回后核对最新运行表：若同配置已有新实例，不得误删其配置
      const remaining = tunnelRunsRef.current.find((item) => item.configId === config.id);
      if (remaining) {
        showToast("err", t("tunnel.deleteAborted"));
        return;
      }
    }
    try {
      const next = await invoke<TunnelConfig[]>("delete_tunnel", { id: config.id });
      setTunnelConfigs(next);
    } catch (error) {
      showToast("err", t("tunnel.deleteFailed", String(error)));
    }
  }


  // MARK: 分屏窗格操作（预设布局 + 空窗格引导 + 焦格切换）

  function closeManager() {
    pendingPaneRef.current = null;
    editSeq.current += 1;
    setManagerDraft(emptyBookmark());
    resetManagerCredentials();
    setManagerError("");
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
                restored: false,
                phase: "connecting" as PanePhase,
                detail: undefined,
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
    resetManagerCredentials();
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
      if (showWorkspaces || pendingSplit || cloneTabId || themeMenu) return;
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
          if (showManager) return;
          setManagerDraft(emptyBookmark());
          resetManagerCredentials();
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
  }, [tabs, activeId, pendingSplit, cloneTabId, showManager, showWorkspaces, themeMenu]);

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
  function closeThemeMenu() {
    setThemeMenu(false);
    themeButton.current?.focus();
  }
  const themeTitle = t("theme." + settings.theme);
  const themeHint = settings.theme === "system" ? t("theme.current", t("theme." + systemTheme)) : themeTitle;
  const quickVisible = !!activeTab && !showSftp && quickSidebarOpen;
  /// 发送范围绑定当前标签：quickScopeTabId 等于活动标签即广播，否则为「当前窗格」
  const quickBroadcastActive = activeTab !== null && quickScopeTabId === activeTab.id;
  /// 当前范围的目标快照（计数、禁用与点击复核共用）
  const quickTargets = quickTargetsOf(activeTab, quickBroadcastActive);
  const quickTargetKey = quickTargetKeyOf(activeTab, quickBroadcastActive, quickTargets);
  /// 广播输入目标窗格数（当前 tab 已连接窗格）
  const broadcastPaneCount = activeTab
    ? activeTab.panes.filter((pane) => pane.sessionId !== null).length
    : 0;

  /// 窗口级浮层打开状态：终端提示在浮层期间让出 Esc 与交互，避免与管理器/设置/隧道/弹窗抢占
  const windowOverlayOpen =
    themeMenu ||
    showManager ||
    showSettings ||
    showWorkspaces ||
    showExport ||
    showImport ||
    (showTunnel &&
      activeTab !== null &&
      activeConnection?.kind === "ssh" &&
      activePane !== null &&
      activePane.sessionId !== null) ||
    cmdEditorOpen ||
    folderEditorOpen ||
    folderDeleting !== null ||
    showBroadcast ||
    cloneTabId !== null ||
    pendingSplit !== null ||
    (splitMenu && activeTab !== null) ||
    tabMenu !== null ||
    (renamingId !== null && tabs.some((tab) => tab.id === renamingId));

  const managerCredentialDraft = credentialDraftFor(managerCredentials, managerDraft.authKind);

  return (
    <LanguageContext.Provider value={lang}>
    <div className="app" data-fullscreen={isFullscreen ? "1" : undefined}>
      <div className="titlebar">
        <span className="brand">Squall</span>
        <span className="sub">{t("app.brand")}</span>
        <span className="spacer" />
      </div>

      <div className="body">
        <RailView
          target={railTarget}
          telemetry={telemetry}
          disconnected={!activeConnection && activePane?.detail ? activePane : null}
          onDismissDetail={() => activePane && setPhase(activePane.id, "closed")}
          onOpenWorkspaces={() => { if (!windowOverlayOpen) setShowWorkspaces(true); }}
          onOpenSettings={() => setShowSettings(true)}
        />

        <div className="main">
          <div className="tabbar" ref={tabbarRef}>
            <button
              className="tabbar-btn manager-btn"
              title={t("tab.manager")}
              aria-label={t("tab.manager")}
              disabled={showManager}
              onClick={() => {
                // 管理器已打开时不重复初始化，保留当前编辑身份与草稿（工具栏未被遮罩覆盖）
                if (showManager) return;
                setManagerDraft(emptyBookmark());
                resetManagerCredentials();
                setManagerError("");
                setManagerStartNew(false);
                pendingPaneRef.current = null;
                setShowManager(true);
              }}
            >
              <span className="manager-label">{t("tab.manager")}</span>
              <svg className="manager-icon" width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" aria-hidden="true">
                <rect x="1.5" y="2" width="13" height="9" rx="1.5" />
                <path d="M8 11v3M4 14h8" />
              </svg>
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
                    <span className="tab-title" title={tab.title}>{tab.title}</span>
                  )}
                  <button
                    className="tab-close"
                    onPointerDown={(event) => event.stopPropagation()}
                    onDoubleClick={(event) => event.stopPropagation()}
                    onContextMenu={(event) => {
                      event.preventDefault();
                      event.stopPropagation();
                    }}
                    aria-label={t("common.closeTab")}
                    onClick={(event) => {
                      event.stopPropagation();
                      closeTab(tab.id);
                    }}
                  >
                    ×
                  </button>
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
              {t("tab.sftp")}
            </button>
            <button
              className="tabbar-btn pill"
              title={t("tab.tunnel")}
              aria-label={t("tab.tunnel")}
              disabled={
                activeConnection?.kind !== "ssh" ||
                activePane?.sessionId == null ||
                activePane.phase !== "connected"
              }
              onClick={() => setShowTunnel(true)}
            >
              <span className="tunnel-label">{t("tab.tunnel")}</span>
              <span className="tunnel-short">{t("tab.tunnelShort")}</span>
            </button>
            <button
              className="tabbar-btn pill"
              disabled={!activeTab}
              onClick={() => setSplitMenu((value) => !value)}
            >
              {t("tab.split")}
            </button>
            <button
              className={`tabbar-btn quick-btn ${quickVisible ? "active" : ""}`}
              title={t("quickcmd.title")}
              aria-label={t("quickcmd.title")}
              aria-expanded={quickVisible}
              disabled={!activeTab || showSftp}
              onClick={toggleQuickSidebar}
            >
              <span className="quick-prompt" aria-hidden="true">{">_"}</span>
              <span className="quick-label">{t("quickcmd.title")}</span>
            </button>
            <button
              ref={themeButton}
              className={`tabbar-btn pill ${themeMenu ? "active" : ""}`}
              title={themeHint}
              aria-label={themeHint}
              aria-haspopup="menu"
              aria-expanded={themeMenu}
              disabled={windowOverlayOpen && !themeMenu}
              onClick={() => { if (!windowOverlayOpen) setThemeMenu(true); }}
            >
              <span className="theme-label">{themeTitle}</span>
              <svg className="theme-icon" width="14" height="14" viewBox="0 0 16 16" stroke="currentColor" fill="none" aria-hidden="true">
                {effectiveTheme === "dark" ? (
                  <path d="M6 1.5A6.7 6.7 0 1 0 14.5 10 7 7 0 0 1 6 1.5Z" />
                ) : (
                  <><circle cx="8" cy="8" r="3" /><path d="M8 0v3m0 10v3M0 8h3m10 0h3M2 2l2 2m8 8 2 2M2 14l2-2m8-8 2-2" /></>
                )}
              </svg>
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
                        const otherPromptPane = (() => {
                          for (let step = 1; step < tab.panes.length; step += 1) {
                            const candidate = (index + step) % tab.panes.length;
                            if (pendingPrompts[tab.panes[candidate].id]) return candidate;
                          }
                          return -1;
                        })();
                        if (!pane.connection) {
                          // 空窗格引导页（对齐 macOS PaneGuideView）
                          return (
                            <div className="pane-guide">
                              <div className="guide-actions">
                                <p>{t("guide.title")}</p>
                                <button
                                  className="primary"
                                  title={t("guide.local")}
                                  aria-label={t("guide.local")}
                                  onClick={() => {
                                    localSeq.current += 1;
                                    fillPane(tab.id, pane.id, { kind: "local" }, t("ssh.form.localTab", localSeq.current));
                                  }}
                                >
                                  <span>{t("guide.local")}</span>
                                  <span className="guide-short">{t("guide.localShort")}</span>
                                  <svg viewBox="0 0 16 16" aria-hidden="true"><path d="m2 3 5 5-5 5m6 0h6" /></svg>
                                </button>
                                <button
                                  title={t("guide.connect")}
                                  aria-label={t("guide.connect")}
                                  onClick={() => openManagerForPane(tab.id, index)}
                                >
                                  <span>{t("guide.connect")}</span>
                                  <span className="guide-short">{t("guide.connectShort")}</span>
                                  <svg viewBox="0 0 16 16" aria-hidden="true">
                                    <rect x="1" y="2" width="14" height="12" rx="2" />
                                    <path d="M1 8h14M4 5h2m-2 6h2" />
                                  </svg>
                                </button>
                                {tab.panes.length > 1 && (
                                  <button
                                    className="danger-text"
                                    title={t("guide.closePane")}
                                    aria-label={t("guide.closePane")}
                                    onMouseDown={(event) => event.preventDefault()}
                                    onClick={() => closePane(tab.id, index)}
                                  >
                                    <span>{t("guide.closePane")}</span>
                                    <span className="guide-short">{t("common.close")}</span>
                                    <svg viewBox="0 0 16 16" aria-hidden="true"><path d="m3 3 10 10M3 13 13 3" /></svg>
                                  </button>
                                )}
                              </div>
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
                              restored={pane.restored}
                              active={
                                tab.id === activeId &&
                                tab.view === "terminal" &&
                                tab.focusedPane === index
                              }
                              visible={tab.id === activeId && tab.view === "terminal"}
                              overlayOpen={windowOverlayOpen}
                              foregroundPrompt={!!activePane && !showSftp && !!pendingPrompts[activePane.id]}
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
                              onFocusPane={() => focusPaneAt(tab.id, index)}
                              onSwitchPromptPane={
                                otherPromptPane >= 0
                                  ? () => focusPaneAt(tab.id, otherPromptPane)
                                  : undefined
                              }
                              onPromptPending={reportPromptPending}
                              onToast={showToast}
                              onToggleQuickSidebar={toggleQuickSidebar}
                              onOpenBroadcast={() => setShowBroadcast(true)}
                              onConnected={markBookmarkConnected}
                              theme={terminalTheme}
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
            {quickVisible && (
              <QuickCommandSidebar
                data={quickData}
                broadcast={quickBroadcastActive}
                targetKey={quickTargetKey}
                targetCount={quickTargets.length}
                sendDisabled={quickTargets.length === 0}
                expanded={quickExpanded}
                onToggleFolder={toggleQuickFolder}
                onSend={sendQuickCommand}
                onSetBroadcast={setQuickScope}
                onClose={closeQuickSidebar}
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
                onNewHost={() => {
                  editSeq.current += 1;
                  setManagerDraft(emptyBookmark());
                  resetManagerCredentials();
                  setManagerError("");
                  setManagerStartNew(true);
                  pendingPaneRef.current = null;
                  setShowManager(true);
                }}
              />
            )}

            {tabs.flatMap((tab) => tab.panes.map((sftpPane) => {
              const sftpSessionId = sftpPane.sessionId;
              const sftpReady = tab.sftpOpened && sftpPane.connection?.kind === "ssh" &&
                sftpSessionId !== null && tab.sftpSessions?.includes(sftpSessionId);
              const visible = tab.id === activeId && tab.view === "sftp" && tab.sftpSessionId === sftpSessionId && sftpSessionReady(tab);
              return sftpReady && sftpPane && sftpSessionId !== null ? (
                <div
                  key={`sftp-${tab.id}-${sftpSessionId}`}
                  className={`sftp-layer ${
                    visible ? "" : "hidden"
                  }`}
                >
                  <SftpPanel
                    key={sftpSessionId}
                    sessionId={sftpSessionId}
                    clientKey={sftpPane.clientKey}
                    visible={visible}
                    settings={settings}
                    onSettingsChange={updateSettings}
                    transfers={transfers}
                    onToast={showToast}
                  />
                </div>
              ) : null;
            }))}

            {showManager && (
              <ManagerView
                bookmarks={bookmarks}
                folders={folders}
                draft={managerDraft}
                password={managerCredentialDraft.value}
                credentialStatus={managerCredentialDraft.status}
                credentialErrorCode={managerCredentialDraft.errorCode}
                error={managerError}
                onDraft={(bookmark) => {
                  const prevKind = managerDraftRef.current.authKind;
                  managerDraftRef.current = bookmark;
                  setManagerDraft(bookmark);
                  setManagerError("");
                  if (bookmark.authKind !== prevKind) {
                    editSeq.current += 1;
                    const activation = activateAuthKind(
                      managerCredentialsRef.current,
                      prevKind,
                      bookmark.authKind,
                      bookmark,
                    );
                    managerCredentialsRef.current = activation.state;
                    setManagerCredentials(activation.state);
                    if (
                      activation.load &&
                      (bookmark.authKind === "password" || bookmark.authKind === "key")
                    ) {
                      void loadManagerCredential(bookmark.id, bookmark.authKind, editSeq.current);
                    }
                  }
                }}
                onPassword={(value) => {
                  editSeq.current += 1;
                  const kind = managerDraftRef.current.authKind;
                  if (kind === "agent") return;
                  updateManagerCredentials((prev) => editCredential(prev, kind, value));
                }}
                onSave={saveBookmark}
                onDelete={removeBookmark}
                onEdit={(bookmark) => void editBookmark(bookmark)}
                onConnect={(bookmark) => connectBookmark(bookmark)}
                onAddFolder={addFolder}
                onRemoveFolder={removeFolder}
                onDeleteFolder={deleteFolderCascade}
                frozenIds={frozenBookmarkIds}
                verificationFailed={pendingManagerRefresh?.failure !== undefined}
                onRetryRefresh={retryManagerRefresh}
                onCancelEdit={() => {
                  editSeq.current += 1;
                  setManagerDraft(emptyBookmark());
                  resetManagerCredentials();
                  setManagerError("");
                }}
                onNewHost={(category) => {
                  editSeq.current += 1;
                  setManagerDraft({ ...emptyBookmark(), category: category ?? "" });
                  resetManagerCredentials();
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
            sessionHosts={tunnelSessionHostsOf(tabs, t("rail.local"))}
            startingConfigIds={startingTunnelIds}
            onStart={(config) => void startTunnel(config)}
            onStop={(run) => void stopTunnel(run)}
            onRemove={(config) => void removeTunnel(config)}
            onConfigs={setTunnelConfigs}
            onToast={showToast}
            onClose={() => setShowTunnel(false)}
          />
        )}

      {themeMenu && (
        <div className="theme-backdrop" onPointerDown={(event) => {
          if (event.target === event.currentTarget) {
            event.preventDefault();
            closeThemeMenu();
          }
        }}>
          <div
            className="theme-menu"
            role="menu"
            aria-label={t("theme.mode")}
            onKeyDown={(event) => {
              if (event.key === "Escape") {
                event.preventDefault();
                event.stopPropagation();
                closeThemeMenu();
                return;
              }
              if (!["Tab", "ArrowDown", "ArrowUp"].includes(event.key)) return;
              event.preventDefault();
              event.stopPropagation();
              const items = Array.from(event.currentTarget.querySelectorAll("button"));
              const index = items.findIndex((item) => item === document.activeElement);
              const back = event.key === "ArrowUp" || (event.key === "Tab" && event.shiftKey);
              items[(index + (back ? -1 : 1) + items.length) % items.length]?.focus();
            }}
          >
            {colorModes.map((mode) => (
              <button
                key={mode}
                role="menuitemradio"
                aria-checked={settings.theme === mode}
                autoFocus={settings.theme === mode}
                onClick={() => {
                  if (mode !== settings.theme) updateSettings({ ...settings, theme: mode });
                  closeThemeMenu();
                }}
              >
                {t("theme." + mode)}
              </button>
            ))}
          </div>
        </div>
      )}

      {showWorkspaces && (
        <WorkspaceDialog tabs={tabs} activeId={activeId} onClose={() => setShowWorkspaces(false)}
          onOpen={(item, current) => {
            const restored = restoreWorkspace(item, current);
            setTabs(prev => [...prev, ...restored.tabs]);
            setActiveId(restored.activeId);
            setShowWorkspaces(false);
            if (restored.skipped) showToast("err", t("workspace.skipped", restored.skipped));
          }} />
      )}
      {showSettings && (
        <SettingsDrawer
          systemTheme={systemTheme}
          settings={settings}
          onChange={updateSettings}
          onClose={() => {
            // 关闭抽屉时立即落盘，避免防抖窗口内退出丢失最后一次修改
            if (settingsDirty.current) void invoke("save_settings", { settings }).catch(() => {});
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
