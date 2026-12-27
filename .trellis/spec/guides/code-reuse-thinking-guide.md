# 代码复用：两端对应物对照表

两端共享同一个 Rust 核心，界面层各自实现。改下表任一项前，先打开另一端的对应文件对齐行为与数值；表里没有的共享能力，实现后在此补一行。

## 界面对应物

| 能力 | macOS | Windows |
|---|---|---|
| UI 主题令牌 | `app/Sources/Squall/Features/Common/DesignTokens.swift` | `app-windows/src/styles.css` 的 `:root` 与 `[data-theme="light"]` |
| 终端主题 | `app/Sources/Squall/Features/Common/TerminalTheme.swift` | `app-windows/src/TerminalPane.tsx` 的 `TERMINAL_THEMES` |
| 文案字典 | `app/Sources/Squall/Core/L10n.swift` | `app-windows/src/L10n.ts` |
| 下拉框 | `app/Sources/Squall/Features/Common/SquallControls.swift` 的 `SquallDropdown` | `app-windows/src/SquallDropdown.tsx` |
| 分屏几何 | `app/Sources/Squall/Features/Terminal/SplitLayoutMath.swift` | `app-windows/src/SplitLayout.tsx` 的 `layoutPanes` |
| 分屏预设 | `app/Sources/Squall/Features/Terminal/SplitLayout.swift` | `app-windows/src/SplitChrome.tsx` 的 `presetNode`、`presetMatches` |
| 快速命令侧栏 | `app/Sources/Squall/Features/Terminal/QuickCommandSidebar.swift` | `app-windows/src/QuickCommands.tsx` |
| 传输队列 | `app/Sources/Squall/Features/Sftp/TransferQueue.swift` | `app-windows/src/useTransferQueue.ts` |
| 传输浮窗 | `app/Sources/Squall/Features/Sftp/TransferFloatView.swift` | `app-windows/src/TransferFloat.tsx` |
| 外部编辑 | `app/Sources/Squall/Features/Sftp/ExternalEditStore.swift` | `app-windows/src/ExternalEdit.ts` |
| 隧道面板 | `app/Sources/Squall/Features/Tunnel/TunnelPanel.swift` | `app-windows/src/TunnelPanel.tsx` |
| 遥测 | `app/Sources/Squall/Features/Terminal/TelemetryStore.swift` | `app-windows/src/TelemetryRail.tsx`、`app-windows/src/TelemetryDialog.tsx` |
| 连接管理器 | `app/Sources/Squall/Features/Connect/ConnectionManagerView.swift` | `app-windows/src/ManagerView.tsx` |
| SSH 测试与诊断 | `Features/Connect/ManagerFormView.swift`、`SshTestController.swift`、`SshTestModel.swift` | `ManagerView.tsx`、`SshTest.ts`、`SshDiagnostics.ts` |
| 设置界面 | `app/Sources/Squall/Features/Settings/SettingsDrawer.swift` | `app-windows/src/SettingsDrawer.tsx` |

## 数据与契约对应物

| 能力 | macOS | Windows | 共享真相源 |
|---|---|---|---|
| 书签模型 | `app/Sources/Squall/Storage/BookmarkStore.swift` | `app-windows/src-tauri/src/store.rs`、`app-windows/src/types.ts` | 导入导出字段同名 |
| 工作区 | `Storage/Workspace.swift`、`SessionStore.restore` | `Workspace.ts`、`store/workspace.rs` | [工作区快照与恢复](./workspace.md) |
| 书签私钥认证 | `BookmarkStore.swift` 的 `hopConfig` | `store.rs` 的 `auth_json` | [路径失败和 RSA 选择规则](../core/ffi-and-session.md#书签私钥与-rsa-用户认证) |
| 设置模型 | `app/Sources/Squall/Storage/SettingsStore.swift` | `app-windows/src-tauri/src/store.rs` 的 `Settings` | 默认值两端一致 |
| 会话配置编码 | `app/Sources/Squall/Core/SquallCore.swift` 的 `SessionConfigSwift` | `app-windows/src-tauri/src/store.rs` 的 `connection_cfg_json`、`app-windows/src-tauri/src/session_hub.rs` 的 `create_ssh` | `rust/crates/core/src/session.rs` 的 `SessionConfig` |
| 事件信封解析 | `app/Sources/Squall/Core/SquallCore.swift` 的 `ScEvent` | `app-windows/src/types.ts` 的 `Envelope` | `common/events.schema.json` |
| 错误码呈现 | `app/Sources/Squall/Core/SquallCore.swift` 的 `ScErrorFfi` | `app-windows/src-tauri/src/lib.rs` 的 `err_text` | `common/error-codes.md`、`rust/crates/core/src/error.rs` |

## 不追求共用代码的地方

两端运行时不同（SwiftUI 与 AppKit 对 React 与 DOM），对应物只对齐行为、数值与字段名，不抽象跨端共用层，也不把一端的实现细节照搬到另一端（AGENTS.md 契约 29f）。
