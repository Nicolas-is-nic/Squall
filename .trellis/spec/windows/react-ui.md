# React 前端

## 文案

| 约束 | 依据 |
|---|---|
| 不硬编码 UI 字符串；字典是 `zh: Dict`，每项为 `[中文, 英语]` 元组，key 按「页面.用途」命名，两语同时补 | `app-windows/src/L10n.ts` 文件头注释与字典 |
| 组件内用 `const t = useT()`；处于 `LanguageContext.Provider` 之外的代码（`App` 自身、需要显式传 `lang` 的 hook）用 `makeT(lang)` | `app-windows/src/L10n.ts` 的 `useT`、`makeT`，`app-windows/src/useTransferQueue.ts` 文件头注释 |
| 缺键返回键名本身，没有编译期报错 | `app-windows/src/L10n.ts` 的 `makeT` |

## 事件与后端调用

| 约束 | 依据 |
|---|---|
| 每个窗格各自 `listen("squall://event")`，先按 `clientKey` 过滤再解析 `Envelope` | `app-windows/src/TerminalPane.tsx` 的 `listen` 调用 |
| 信封 `ver` 与 `CONTRACT_VER` 不一致只告警一次，不硬拒；未知事件类型走忽略分支 | `app-windows/src/TerminalPane.tsx` 的 `CONTRACT_VER` |
| 事件负载字段在 `types.ts` 声明（`Envelope`、`HostKeyPrompt`、`AuthPrompt`） | `app-windows/src/types.ts` |
| 控制台输出只保留版本不匹配那一处 `console.warn`，不加其他输出 | `app-windows/src/TerminalPane.tsx` |

## 状态

| 约束 | 依据 |
|---|---|
| 标签、设置、书签等窗口级状态只在 `App` 持有，经 props 下发、回调上报（`onPhase`、`onSession`、`onAbandon`） | `app-windows/src/App.tsx`、`app-windows/src/TerminalPane.tsx` 的 `Props` |
| 窗口级单例用模块级状态实现，不靠组件树或 Context；唯一的 Context 是 `LanguageContext` | `app-windows/src/useTransferQueue.ts`、`app-windows/src/ExternalEdit.ts`、`app-windows/src/L10n.ts` |
| 不引入状态管理库或请求库 | `app-windows/package.json` 的 `dependencies` |
| 重连状态机放在 `TerminalPane` 组件内，键是窗格而非会话 | `app-windows/src/TerminalPane.tsx` 的 `ReconnectPhase`；AGENTS.md 契约 24e |

## 样式

| 约束 | 依据 |
|---|---|
| 样式全部写在 `styles.css`，类名用小写加连字符并带功能前缀（如 `qcmd-`、`transfer-`、`manager-`、`split-`、`sftp-`、`settings-`、`pane-`、`tunnel-`） | `app-windows/src/styles.css` |
| 状态修饰用 `.active`、`.open` 等独立类 | `app-windows/src/styles.css` 的 `.tab.active`、`.manager-caret.open` |
| 颜色只用 `:root` 与 `[data-theme="light"]` 定义的 `--*` 令牌；令牌数值对齐 macOS 的 `app/Sources/Squall/Features/Common/DesignTokens.swift` | `app-windows/src/styles.css` 文件头注释 |
| 终端主题表 `TERMINAL_THEMES` 与 macOS 的 `app/Sources/Squall/Features/Common/TerminalTheme.swift` 数值一致，不单独调色 | `app-windows/src/TerminalPane.tsx` 文件头注释 |
| 窗格与分隔条矩形只由 `layoutPanes` 推导，预设由 `presetNode` 等函数生成 | `app-windows/src/SplitLayout.tsx`、`app-windows/src/SplitChrome.tsx` |
| 侧栏内弹窗提升到 App 根并挂窗口级遮罩类，不挂在窄容器里 | `app-windows/src/QuickCommands.tsx` 的 `qcmd-dialog-backdrop`；AGENTS.md 契约 26d |
