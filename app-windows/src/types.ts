export type Connection =
  | { kind: "local" }
  | {
      kind: "ssh";
      host: string;
      port: number;
      username: string;
      password: string;
      /// 书签来源：连接参数与跳板链由后端按书签解析
      bookmarkId?: string;
    };

/// 窗格连接相位：行为判定（圆点/遥测就绪/按钮禁用）一律用枚举，勿与显示文案耦合。
/// 注意与 TerminalPane 内部重连状态机 ReconnectPhase 同名不同义：本类型是对外上报的连接相位。
export type PanePhase = "connected" | "connecting" | "closed";

export type Tab = {
  id: string;
  title: string;
  /// 窗格槽位（单窗格 = 1 项；空槽 connection 为 null 渲染引导页）
  panes: PaneSlot[];
  /// 分屏布局树（pane.index 对应 panes 下标）
  split: SplitNode;
  /// 聚焦窗格下标（点击窗格切换；SFTP/遥测/发送以它为准）
  focusedPane: number;
  /// 首窗格连接相位（tab 标签圆点用；由 panes[0] 派生）
  phase: PanePhase;
  view: "terminal" | "sftp";
  /// 是否已打开过 SFTP（打开后常驻，切视图不销毁）
  sftpOpened: boolean;
  /// 打开时的目标会话，目标消失时禁止自动改投邻格。
  sftpSessionId?: number;
  sftpSessions?: number[];
  /// 跳板层数（仅书签连接，用于 TARGET 地址行）
  hopCount: number;
};

export type HostKeyPrompt = {
  session_id: number;
  host: string;
  port: number;
  key_type: string;
  fingerprint: string;
  known_kind: string;
};

export type AuthPrompt = {
  session_id: number;
  name: string;
  instruction: string;
  prompts: { prompt: string; echo: boolean }[];
};

export type Envelope = {
  /// 信封版本（契约 2）：当前核心发 5；不匹配只记日志，不硬拒
  ver?: number;
  type?: string;
  payload?: Record<string, unknown>;
  /// 兼容字段：session_closed 的 reason/message 实际在 payload 内，顶层只作旧读法兜底
  reason?: string;
  message?: string;
  code?: number;
};

/// 第 5 版 SSH 建连诊断节点与原因（字段对齐 common/events.schema.json）
export type SshDiagnosticRole = "target" | "hop" | "proxy";
export type SshDiagnosticStage =
  | "config"
  | "resolve"
  | "connect"
  | "proxy"
  | "forward"
  | "handshake"
  | "host_key"
  | "auth"
  | "channel"
  | "pty"
  | "shell";
export type SshAgentReason = "unavailable" | "enumeration" | "no_identity" | "sign_failed";
export type SshKeyReason = "empty" | "directory" | "notFound" | "permission" | "unreadable";
export type SshKnownKind = "unknown" | "changed" | "conflict";

export type SshDiagnostic = {
  code: number;
  kind: string;
  stage: SshDiagnosticStage | string;
  role: SshDiagnosticRole;
  hop_index?: number;
  host?: string;
  port?: number;
  auth_method?: string;
  agent_reason?: SshAgentReason;
  key_reason?: SshKeyReason;
  known_kind?: SshKnownKind;
  rejected?: boolean;
  detail?: string;
};

/// 测试事件平铺节点字段（role/host/port/hop_index/stage 与诊断同层）
export type SshTestNodePayload = {
  role?: SshDiagnosticRole;
  hop_index?: number;
  host?: string;
  port?: number;
  stage?: string;
};

export type SshTestProgressPayload = SshTestNodePayload & {
  request_id: string;
  stage: string;
};

export type SshTestHostKeyPromptPayload = SshTestNodePayload & {
  request_id: string;
  prompt_id: number;
  host: string;
  port: number;
  key_type: string;
  fingerprint: string;
  known_kind: string;
};

export type SshTestAuthPromptPayload = SshTestNodePayload & {
  request_id: string;
  prompt_id: number;
  name: string;
  instruction: string;
  prompts: { prompt: string; echo: boolean }[];
};

export type SshTestResultPayload = {
  request_id: string;
  ok: boolean;
  elapsed_ms?: number;
  diagnostic?: SshDiagnostic;
};

export type BookmarkAuthKind = "password" | "key" | "agent";

export type Bookmark = {
  id: string;
  title: string;
  host: string;
  port: number;
  username: string;
  authKind: BookmarkAuthKind;
  keyPath?: string;
  category: string;
  tags: string[];
  /// 有序跳板书签 id
  hops: string[];
  /// socks5://host:port 或 http://host:port，空 = 直连
  proxy: string;
  /// 书签级保活秒数（缺省跟随全局）
  keepaliveInterval?: number;
  createdAt: number;
  /// 最近一次连接成功时间（Unix 秒；RECENT 排序依据，缺省 = 从未连接成功）
  lastConnectedAt?: number;
  hasPassword?: boolean;
};

export type ImportOutcome = {
  added: number;
  updated: number;
  droppedHops: number;
};

export type ExportOutcome = {
  file: number[];
  undecryptable: number;
};

export type StagingVersion = { size: number; mtime: number; digest: string };
export type StagingSnapshot = { path: string; size: number; digest: string };

export type LocalEntry = {
  name: string;
  isDir: boolean;
  isSymlink: boolean;
  hidden: boolean;
  size: number;
  permissions: number;
  mtime: number;
};

export const colorModes = ["system", "light", "dark"] as const;
export type ColorMode = (typeof colorModes)[number];
export const terminalThemeIDs = ["paperLight", "amberDark"] as const;
export type TerminalThemeID = (typeof terminalThemeIDs)[number];

export type AppSettings = {
  fontSize: number;
  scrollback: number;
  theme: ColorMode;
  lightTerminalTheme: TerminalThemeID;
  darkTerminalTheme: TerminalThemeID;
  cursorStyle: string;
  cursorBlink: boolean;
  terminalType: string;
  sshReadyTimeout: number;
  keepaliveInterval: number;
  keepaliveCount: number;
  localShell: string;
  language: string;
  sftpShowHidden: boolean;
  dragDrop: string;
  externalEditor: string;
  startDirectoryLocal: string;
  sftpAutoRefresh: boolean;
  sftpDblClickTransfer: boolean;
  showSize: boolean;
  showMtime: boolean;
  globalProxy: boolean;
  defaultProxy: string;
  autoReconnect: boolean;
  /// keepalive 10→3 一次性迁移标记（Tauri 侧持久化字段；仅老配置迁移，前端不改写）
  keepaliveMigrated?: boolean;
};

/// 隧道配置（tunnels.json 持久化形态，字段对齐 macOS）
export type TunnelConfig = {
  id: string;
  kind: "L" | "R" | "D";
  name: string;
  bind_host: string;
  bind_port: number;
  dest_host: string;
  dest_port: number;
  bookmark_host?: string | null;
};

/// 运行中的隧道实例（会话 id + Rust 隧道号 + 最近状态）
export type TunnelRun = {
  configId: string;
  sessionId: number;
  tunnelId: number;
  state: string;
  message: string;
};

/// 分屏布局树（对齐 macOS SplitNode：递归 split，pane 引用窗格下标）
export type SplitAxis = "horizontal" | "vertical";

export type SplitNode =
  | { kind: "pane"; index: number }
  | { kind: "split"; axis: SplitAxis; ratio: number; top: SplitNode; bottom: SplitNode };

/// 窗格槽位（session 可空 = 空窗格引导页；id 为稳定渲染键，布局变化不重建终端）
export type PaneSlot = {
  id: string;
  /// 窗格级事件通道键（每窗格独立订阅，避免多窗格事件互串）
  clientKey: string;
  connection: Connection | null;
  restored?: boolean;
  /// 连接相位（行为判定一律用它，与显示文案解耦）
  phase: PanePhase;
  /// 状态明细（断开原因/瞬态错误等，已翻译）
  detail?: string;
  sessionId: number | null;
};

export type WorkspacePane = { kind: "empty" } | { kind: "local" } | { kind: "bookmark"; bookmarkId: string };
export type Workspace = {
  version: 1;
  name: string;
  selectedTab: number;
  tabs: Array<Pick<Tab, "title" | "focusedPane" | "split"> & { panes: WorkspacePane[] }>;
};

/// 分屏预设（对齐 macOS 七种）
export type SplitPresetKey =
  | "single"
  | "twoColumns"
  | "twoRows"
  | "threeColumns"
  | "threeRows"
  | "twoTopOneBottom"
  | "oneTopTwoBottom";

/// 快速命令条目（1.3.0 侧栏化；folderId 为空 = 根级散命令）
export type QuickCommand = {
  id: string;
  name: string;
  command: string;
  /// 所属文件夹 id（空 = 根级；删除文件夹时回根级，不级联删）
  folderId: string | null;
  /// 发送后自动回车（默认 true）
  appendNL: boolean;
};

/// 快速命令文件夹（一层，不嵌套）
export type QuickCommandFolder = {
  id: string;
  name: string;
};

/// 快速命令库快照（Rust 侧 quick_commands.json 顶层结构）
export type QuickData = {
  commands: QuickCommand[];
  folders: QuickCommandFolder[];
};
