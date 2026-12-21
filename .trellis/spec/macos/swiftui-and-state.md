# SwiftUI 与状态

## 状态容器

| 约束 | 依据 |
|---|---|
| 状态容器统一写成 `@MainActor final class <名>: ObservableObject`，可变状态用 `@Published`；不引入其他状态框架 | `app/Sources/Squall/Session/SessionStore.swift`、`app/Sources/Squall/Storage/BookmarkStore.swift`、`app/Sources/Squall/Features/Sftp/SftpStore.swift` |
| 创建点用 `@StateObject`，向下游显式传参并用 `@ObservedObject` 接收，不走环境注入 | `app/Sources/Squall/Features/Terminal/MainWindowView.swift` |
| 会话级 Store 只能在按钮或事件回调里创建，不得在视图 body 求值期创建 | `app/Sources/Squall/Features/Terminal/MainWindowView.swift` 的 `sftpStore(for:)`；AGENTS.md 契约 8 |
| 标签与窗格模型（`TabItem`、`PaneSlot`）只在 `SessionStore` 维护；窗格按会话 id 常驻，布局形变不重建终端视图 | `app/Sources/Squall/Session/SessionStore.swift`；AGENTS.md 契约 14 |
| `TerminalViewRepresentable` 的外观参数以值传入，由上层观察设置后下发 | `app/Sources/Squall/AppKit/TerminalViewRepresentable.swift` 字段注释 |

## 公共控件

先复用 `app/Sources/Squall/Features/Common/` 下的现有控件，缺了再新增并放回该目录。

| 需求 | 用 |
|---|---|
| 按钮、输入框、折叠分组、下拉、开关 | `app/Sources/Squall/Features/Common/SquallControls.swift`：`SquallButton`、`SquallPrimaryButton`、`SquallTextButton`、`SquallTextField`、`FormFieldRow`、`CollapseSection`、`SquallDropdown`、`SquallToggle` |
| 模态与危险操作 | `app/Sources/Squall/Features/Common/SquallModal.swift`：`SquallModal`、`ModalButtonRow`、`DangerButton` |
| 右键菜单 | `app/Sources/Squall/Features/Common/SquallContextMenu.swift`：`SquallContextMenuView` |
| 提示条 | `app/Sources/Squall/Features/Common/Toast.swift`：`ToastManager`、`ToastOverlay` |
| 图标 | `app/Sources/Squall/Features/Common/SquallIcons.swift`：`SquallIcon`；路径解析在 `app/Sources/Squall/Features/Common/SVGPath.swift` |
| 字体 | `app/Sources/Squall/Features/Common/FontAssets.swift`：`plexMono`、`mapleMono`、`cap` |

自绘按钮的 label 末尾加 `.contentShape(Rectangle())`（AGENTS.md 契约 28a）；行内可点区域用平级 Button（AGENTS.md 契约 25h）。

## 浮层与命中

| 约束 | 依据 |
|---|---|
| 新浮层在 `MainWindowView` 的 overlay 链里挂窗口级，并并入 `floatingLayerActive`（由 showSettings、showManager、showTunnels 相或得出） | `app/Sources/Squall/Features/Terminal/MainWindowView.swift`、`app/Sources/Squall/Features/Terminal/TerminalTabView.swift` |
| 与既有浮层互斥用 guard 挡连点；`NSOpenPanel`、`NSSavePanel` 走窗口 sheet | `app/Sources/Squall/Features/Terminal/MainWindowView.swift` 的 guard；AGENTS.md 契约 25c 与「CODING STANDARDS」幂等条 |
| 分屏几何只取 `SplitLayoutMath.panes`、`divisions` | `app/Sources/Squall/Features/Terminal/SplitLayoutMath.swift`；AGENTS.md 契约 21 |

| 重连卡片可见性必须同时满足窗口激活、当前标签为终端页、槽位为前台聚焦槽位、重连状态存在、该槽位没有认证提示、`windowPrompts.isEmpty` 且没有其他阻塞浮层。窗口级提示覆盖整窗，任意槽位存在窗口级提示时都不能省略通用断开通知 | `MainWindowView.reconnectCardVisiblyPresented(slotID:)` |
| 窗口级提示的 Esc 只能处理当前聚焦槽位的最上层提示，认证提示或主机确认被其他浮层遮挡时不得让重连卡片判定为可见 | `MainWindowView.canEscWindowPrompt(_:)`、`MainWindowView.activeWindowPrompt` |

## 窗口级浮层 zIndex 表

新浮层先对表取值，落在语义相邻的两档之间；依据为 `app/Sources/Squall/Features/Terminal/MainWindowView.swift` 各 `.zIndex(...)` 调用处。

| zIndex | 浮层 | zIndex | 浮层 |
|---|---|---|---|
| 90 | 设置抽屉 `SettingsDrawer` | 150 | 传输浮窗 `TransferFloatView` |
| 95 | 隧道面板 `TunnelPanelView` | 170 | 分屏预设选择 `SplitPresetPicker` |
| 100 | 连接管理器 `ConnectionManagerView` | 180 | 分屏收缩确认 `SplitCloseConfirmLayer` |
| 110 | 书签或文件夹删除确认 | 185 | 标签重命名弹窗 |
| 120 | 广播输入 `BroadcastInputSheet` | 190 | 标签克隆确认 `CloneConfirmLayer` |
| 140 | 快速命令悬浮钮 `QuickCommandFab` | 195 | 快速命令编辑、文件夹命名、删文件夹弹窗 |
| 200 | 全局提示 `ToastOverlay` | | |
