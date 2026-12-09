# 目录结构

包定义见 `app/Package.swift`（executable target `Squall` 与测试 target `SquallTests`）。

## 目录与职责

| 路径 | 放什么 | 代表文件 |
|---|---|---|
| `app/Sources/Squall/SquallApp.swift` | 入口与 `AppDelegate`（单实例锁、字体注册、暂存清理） | 同文件 |
| `app/Sources/Squall/Core/` | C ABI 封装与文案字典，不放 UI | `SquallCore.swift`、`L10n.swift` |
| `app/Sources/Squall/Session/` | 会话 actor 与标签、窗格状态 | `TerminalSession.swift`、`SessionStore.swift` |
| `app/Sources/Squall/AppKit/` | NSViewRepresentable 集成层 | `TerminalViewRepresentable.swift` |
| `app/Sources/Squall/Storage/` | GRDB 书签库、Keychain、设置 | `BookmarkStore.swift`、`SecretStore.swift`、`SettingsStore.swift` |
| `app/Sources/Squall/Features/Common/` | 令牌、公共控件、图标、主题、提示条 | `DesignTokens.swift`、`SquallControls.swift`、`SquallIcons.swift`、`ThemeManager.swift`、`Toast.swift` |
| `app/Sources/Squall/Features/<功能>/` | 按功能分目录：`Terminal`、`Connect`、`Sftp`、`Settings`、`Tunnel` | `MainWindowView.swift`、`SftpViews.swift`、`TunnelPanel.swift` |
| `app/Sources/Squall/Resources/` | SPM 资源（字体与许可） | `app/Sources/Squall/Resources/Fonts/` |
| `app/Assets/` | 图标源图与 `AppIcon.icns` | `AppIcon.icns` |
| `app/Libs/SquallCoreLib.xcframework` | `./scripts/build-core.sh` 产物，勿手改 | 同目录 |
| `app/Tests/SquallTests/` | XCTest 用例 | `SplitAndOrderTests.swift`、`SftpSwiftTests.swift` |
| `vendor/SwiftTerm/` | 上游快照，只读 | 同目录 |

## 放置规则

| 规则 | 依据 |
|---|---|
| 新功能在 `app/Sources/Squall/Features/` 下新建目录；跨功能复用的控件放 `app/Sources/Squall/Features/Common/`，类型名以 `Squall` 开头 | `app/Sources/Squall/Features/Common/SquallControls.swift` |
| 调用 `sc_*` 的代码只出现在 `app/Sources/Squall/Core/SquallCore.swift`、`app/Sources/Squall/Session/TerminalSession.swift`、`app/Sources/Squall/Storage/SecretStore.swift` | 同左三个文件 |
| 单实例锁只在 `app/Sources/Squall/SingleInstance.swift` 实现，由 `AppDelegate` 持有 | `app/Sources/Squall/SquallApp.swift` |

## 依赖

| 约束 | 依据 |
|---|---|
| SwiftTerm 锁定 `vendor/SwiftTerm/` 快照，不换上游 main | `app/Package.swift`、AGENTS.md「NOTES」 |
| 新增 SPM 资源走 `app/Package.swift` 的 `.process("Resources")`，取用规则见 AGENTS.md 契约 27 | `app/Package.swift` |
