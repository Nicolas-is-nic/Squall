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
      /// ssh config 条目来源：key/agent 认证与预展开跳板链
      sshConfig?: SshConfigEntry;
    };

/// ~/.ssh/config 只读条目（对齐 macOS SshConfigEntry）
export type SshConfigEntry = {
  alias: string;
  host_name: string | null;
  user: string | null;
  port: number | null;
  identity_key: string | null;
  /// ProxyJump 展开的跳板链（cfg_json hops 格式）
  hops: unknown[];
  proxy_jump: string | null;
};
export type Tab = {
  id: string;
  title: string;
  /// 窗格槽位（单窗格 = 1 项；空槽 connection 为 null 渲染引导页）
  panes: PaneSlot[];
  /// 分屏布局树（pane.index 对应 panes 下标）
  split: SplitNode;
  /// 聚焦窗格下标（点击窗格切换；SFTP/遥测/发送以它为准）
  focusedPane: number;
  /// 首窗格状态（tab 标签圆点用）
  status: string;
  view: "terminal" | "sftp";
  /// 是否已打开过 SFTP（打开后常驻，切视图不销毁）
  sftpOpened: boolean;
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
  type?: string;
  payload?: Record<string, unknown>;
  reason?: string;
  message?: string;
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

export type LocalEntry = {
  name: string;
  isDir: boolean;
  isSymlink: boolean;
  hidden: boolean;
  size: number;
  permissions: number;
  mtime: number;
};

export type AppSettings = {
  fontSize: number;
  scrollback: number;
  theme: string;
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
  status: string;
  sessionId: number | null;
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
