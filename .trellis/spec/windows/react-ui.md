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
| 连接测试事件经 `start_ssh_test` 的专用 `Channel` 送达 `ManagerView`，不经过 `squall://event`。`applyTestEnvelope` 只接受当前请求标识，按递增的 `prompt_id` 丢弃旧提示，终态后忽略迟到事件 | `app-windows/src/SshTest.ts`；`app-windows/tests/sshTest.test.mjs` |
| `handleSessionClosed` 只在 SSH 的 `reason=error` 时用 `diagnostic` 选择文案，重试仍由 `reason` 和 `code` 决定 | `app-windows/src/SshSessionEvents.ts`；`app-windows/tests/sshKeyAuth.test.mjs` |

## 状态

| 约束 | 依据 |
|---|---|
| 标签、设置、书签等窗口级状态只在 `App` 持有，经 props 下发、回调上报（`onPhase`、`onSession`、`onAbandon`） | `app-windows/src/App.tsx`、`app-windows/src/TerminalPane.tsx` 的 `Props` |
| 窗口级单例用模块级状态实现，不靠组件树或 Context；唯一的 Context 是 `LanguageContext` | `app-windows/src/useTransferQueue.ts`、`app-windows/src/ExternalEdit.ts`、`app-windows/src/L10n.ts` |
| 不引入状态管理库或请求库 | `app-windows/package.json` 的 `dependencies` |
| 重连状态机放在 `TerminalPane` 组件内，键是窗格而非会话 | `app-windows/src/TerminalPane.tsx` 的 `ReconnectPhase`；AGENTS.md 契约 24e |
| `SftpPanel` 目录刷新时，`dispatchDrop` 和 `onDragDropEvent` 仍校验面板归属和 `remoteReady()`。未就绪的松手只提示重试，不延后自动派发。外部 `leave`、`drop` 和订阅清理均须解除高亮 | 延迟手工刷新与上传完成后的刷新，核对无错投、提示、离开、隐藏和就绪后只入队一次 |

## 样式

| 约束 | 依据 |
|---|---|
| 样式全部写在 `styles.css`，类名用小写加连字符并带功能前缀（如 `qcmd-`、`transfer-`、`manager-`、`split-`、`sftp-`、`settings-`、`pane-`、`tunnel-`） | `app-windows/src/styles.css` |
| 状态修饰用 `.active`、`.open` 等独立类 | `app-windows/src/styles.css` 的 `.tab.active`、`.manager-caret.open` |
| 颜色只用 `:root` 与 `[data-theme="light"]` 定义的 `--*` 令牌；令牌数值对齐 macOS 的 `app/Sources/Squall/Features/Common/DesignTokens.swift` | `app-windows/src/styles.css` 文件头注释 |
| 终端主题表 `TERMINAL_THEMES` 与 macOS 的 `app/Sources/Squall/Features/Common/TerminalTheme.swift` 数值一致，不单独调色 | `app-windows/src/TerminalPane.tsx` 文件头注释 |
| 窗格与分隔条矩形只由 `layoutPanes` 推导，预设由 `presetNode` 等函数生成 | `app-windows/src/SplitLayout.tsx`、`app-windows/src/SplitChrome.tsx` |
| 侧栏内弹窗提升到 App 根并挂窗口级遮罩类，不挂在窄容器里 | `app-windows/src/QuickCommands.tsx` 的 `qcmd-dialog-backdrop`；AGENTS.md 契约 26d |

## 终端尺寸、主机确认和早到隧道状态

- `TerminalPane.fitIfMeasured()` 统一处理初始化、字号、容器变化和重新显示。先登记插件，容器宽或高为零时跳过适配。隐藏时执行 `fit()` 会将 xterm 缩到 2 列 1 行，之后恢复尺寸也无法还原截断内容。用两个标签、分屏、长历史及后台输出检查尺寸、内容和键盘焦点。
- 拒绝主机和取消交互认证共用 `cancelAuthRef`，按会话编号关闭并清除重试。迟到的关闭事件不得触发重连。正常网络中断仍按原策略重试。`confirm_host_key` 保存失败的 6002 用独立提示显示，避免连接成功覆盖状态栏明细。见 [核心确认约定](../core/ffi-and-session.md#主机密钥确认与保存)。
- `SshSessionEvents.handleSessionClosed` 对 SSH 的 `reason=error` 且 `code` 为 2002、2003、2004 时，依次执行 `reportClosed(undefined)`、`cleanup()`、`abandon(本地化提示)`。若把提示也传给 `reportClosed`，`App.abandonPane` 会保留明细，`RailView` 与弹出提示重复显示。正常退出码不参与该映射。用 `app-windows/tests/sshKeyAuth.test.mjs` 核对首连与重连的回调顺序。
- `App.startTunnel` 等待 `tunnel_new` 时，同会话的 `tunnel_state` 可能先到。按 `${sessionId}:${tunnelId}` 暂存，返回时消费一次。`active` 直接登记，`failed`、`closed` 不留运行行，终态后迟到的激活无效。会话结束或该会话最后一个创建请求结束时清理。测试要覆盖同号跨会话、同会话并发创建及 React 批量更新。

## 快速命令回车与双入口

| 约束 | 依据 |
|---|---|
| 侧栏勾选「回车」才追加一次，未勾选不追加；独立右键「广播输入」固定追加一次。追加时本地连接用 CR `\r`，SSH 用 LF `\n`，混合广播按每个目标自身的 `connection.kind` 选择字节，不能按焦点窗格统一处理 | `app-windows/src/App.tsx` 的 `enterBytes`、`sendQuickCommand`、`broadcastToTab` |
| 侧栏目标快照包含 `sessionId` 与 `kind`，只取当前标签已就绪窗格；点击前复核标签、范围和目标签名。独立右键「广播输入」按当前标签全部已有 `sessionId` 的窗格发送，不复用侧栏范围状态；两入口关闭或取消均不发送 | `App.tsx` 的 `quickTargetsOf`、`quickTargetKeyOf`、`closeQuickSidebar`；`TerminalPane.tsx` 的右键广播菜单 |
| 验证必须同时覆盖侧栏发送和独立右键广播：记录每次 `write_session` 的次数和十六进制尾部，断言取消为 0 次、后台标签为 0 次、关闭后焦点回到原终端 `textarea`。隔离 mock 只验证字节和调用；真实 Windows ConPTY 本地 cmd 必须确认命令自动执行，真实或回环 SSH 保留 LF，不能用 mock 或人工补 Enter 代替 | `App.tsx` 的两条发送路径；M04 实机复现与隔离回归 |

## 终端输入与剪贴板

| 约束 | 依据 |
|---|---|
| `attachCustomKeyEventHandler` 返回 `false` 只跳过 xterm 自身的按键处理，不调用 `preventDefault()`；组合键在浏览器里有默认动作时，要么 `event.preventDefault()`，要么确认原生动作与手动动作幂等。粘贴不幂等：曾因手动 `term.paste` 与原生 `paste` 事件叠加让 Ctrl+Shift+V 粘贴两遍，V 分支必须 `preventDefault()`。复制幂等：C 分支不阻止默认动作，原生 copy 事件与手动 `writeText` 写入同一选区，保留现状 | `app-windows/src/TerminalPane.tsx` 的 KeyV 与 KeyC 分支；xterm `src/browser/CoreBrowserTerminal.ts` 的 `_keyDown`；1.3.2 终端粘贴修复 |
| 自绘右键菜单的每个关闭点（菜单项与遮罩）都必须经 `closeCtxMenu()` 收起并 `term.focus()` 回焦；点击 `<button>` 或不可聚焦的遮罩会让焦点离开 xterm 的 textarea，菜单卸载后焦点落到 `document.body`，光标变空心、后续按键进不了终端 | `app-windows/src/TerminalPane.tsx` 的 `closeCtxMenu` 及其调用点；1.3.2 终端粘贴修复 |
| 回焦在点击处理器内同步调用即可：焦点先转移到 textarea，React 随后卸载菜单时按钮已不是焦点元素，不会再次改变焦点；且不依赖异步剪贴板读取的结果 | 同上 |
| 从终端上下文打开的模态弹窗（输入框带 `autoFocus`）关闭后要把焦点还给打开前的元素：挂载时用 `useState` 惰性初始化记下 `document.activeElement`，卸载清理里 `focus({ preventScroll: true })` 还回去；不要为此让 App 层持有 Terminal 实例。曾因弹窗关闭只收起状态，输入框卸载后焦点落到 body | `app-windows/src/QuickCommands.tsx` 的 `BroadcastSheet`；1.3.2 追加修复 |

新增菜单条目时关闭路径统一走 `closeCtxMenu()`，不要再直接写 `setCtxMenu(null)`：

```ts
// 错误：菜单卸载后终端失焦，光标空心，回车无效
onClick={() => {
  setCtxMenu(null);
  doSomething();
}}

// 正确：收起菜单的同时把焦点还给终端
function closeCtxMenu() {
  setCtxMenu(null);
  termRef.current?.focus();
}
```
