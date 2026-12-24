# 文案、主题与字体

## 文案

| 约束 | 依据 |
|---|---|
| UI 字符串不硬编码，经 `L10n.t(key)` 取；key 按「页面.用途」命名 | `app/Sources/Squall/Core/L10n.swift`；AGENTS.md「CODING STANDARDS」 |
| 中英是两个独立字典 `zh`、`en`，新增键两侧都要加；缺键回退键名本身，编译期不报错 | `app/Sources/Squall/Core/L10n.swift` 的 `t(_:)` 与 `table` |
| 带参数用重载：一个或两个 `String` 参数（`%@` 占位）、`Int` 参数（`%d` 占位） | `app/Sources/Squall/Core/L10n.swift` 的 `t(_:_:)` 系列 |
| 改键名后跑 `cd app && swift test`，由 `BrandL10nTests` 校验中英键集合一致 | `app/Tests/SquallTests/BrandL10nTests.swift` |
| 双语测试使用 `L10nTestLanguage` 切换 `UserDefaults.argumentDomain` 的进程易失值，并在 `defer` 中恢复。单独设置 `HOME` 和 `CFFIXED_USER_HOME` 无法阻止 `cfprefsd` 将 `L10n.language` 赋值写入本机 XCTest 偏好域 | `app/Tests/SquallTests/BrandL10nTests.swift`、`PrivateKeyAuthTests.swift` |
| 版本脚注 `rail.foot` 含产品版本号，改版本时同步 | `app/Sources/Squall/Core/L10n.swift`；AGENTS.md「版本与方案文档」 |

## 取色与尺寸

| 约束 | 依据 |
|---|---|
| 视图用 `@Environment(\.palette)` 取语义色（`ink0`、`line`、`amber` 等），不写十六进制色值 | `app/Sources/Squall/Features/Common/SquallControls.swift` |
| `Color(hex:)` 只出现在 `DesignTokens.swift`（UI 令牌）与 `TerminalTheme.swift`（终端 16 色），别处不写 | `app/Sources/Squall/Features/Common/DesignTokens.swift`、`app/Sources/Squall/Features/Common/TerminalTheme.swift` |
| `Color(hex:alpha:)` 的 `alpha` 直接用作不透明度。字节值在调用处除以 `255.0`，已有 `0...1` 的小数保持原值 | `DesignTokens.swift` 的 `searchHitBg` 与 `rowSeparator`，`ThemePresentationTests.swift` 核对两套主题 |
| 折叠分组和提示条分别使用 `menuAnimation`、`contentAnimation`。减少动态效果时分组内容直接显示。提示增删由视图统一控制动画，管理器只处理消息和计时 | `SquallControls.swift` 的 `CollapseSection`、`Toast.swift` 的 `ToastOverlay` |
| 尺寸取 `LayoutMetrics`，圆角取 `Radii`，阴影取 `ThemePalette` 的阴影规格 | `app/Sources/Squall/Features/Common/DesignTokens.swift` |
| 令牌数值与 `app-windows/src/styles.css` 的 `:root` 一致，终端主题与 `app-windows/src/TerminalPane.tsx` 的 `TERMINAL_THEMES` 一致；改任一侧先对另一侧 | `app-windows/src/styles.css` 文件头注释、`app-windows/src/TerminalPane.tsx` 文件头注释 |

## 字体与主题切换

| 约束 | 依据 |
|---|---|
| 字体只经 `FontAssets` 取；资源 bundle 的定位方式见 AGENTS.md 契约 27 | `app/Sources/Squall/Features/Common/FontAssets.swift` |
| 终端主题随 UI 主题切换，经 `ThemeManager.shared.terminalTheme` 提供给终端视图 | `app/Sources/Squall/Features/Common/ThemeManager.swift`、`app/Sources/Squall/AppKit/TerminalViewRepresentable.swift` 的 `applyTerminalTheme` |
