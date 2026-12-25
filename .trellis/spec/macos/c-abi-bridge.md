# C ABI 桥接

## 调用规则

| 约束 | 依据 |
|---|---|
| 业务代码只调 `TerminalSession` 的 `*Bridge` 方法，不直接调 `sc_*` | `app/Sources/Squall/Session/TerminalSession.swift` 末尾的 extension |
| 拿到 `sc_result` 后必须经 `try scCheck(&result)`：内部释放并按非 0 码抛 `ScErrorFfi`，不得自己读 `code` | `app/Sources/Squall/Core/SquallCore.swift` 的 `scCheck` |
| 拿到 `sc_value` 后先 `defer { sc_value_free(&value) }` 再解析 JSON | `app/Sources/Squall/Session/TerminalSession.swift` 的 `sftpCallBridge` |
| 含网络往返或阻塞的桥接方法标 `nonisolated`，调用方放 `Task.detached { ... }.value`，不得在主线程直接调 | `app/Sources/Squall/Session/TerminalSession.swift` 的 `sftpCallBridge`、`app/Sources/Squall/Features/Sftp/SftpStore.swift` 的 `call` |
| C 回调入口必须是 `nonisolated static`，回调内只拷贝并经 `Relay.queue` 转发 | `app/Sources/Squall/Session/TerminalSession.swift` 的 `relayData`、`relayEvent` |
| 连接测试不进入 `TerminalSession`，走 `SshTestCRequest` 和 `SshTestBridge`。启动前先 `passRetained` 回调上下文，回调内只复制数据并经专用串行队列入队。`close()` 等核心返回静默后，再在同一队列上结束事件流并配对释放上下文，重复关闭安全 | `app/Sources/Squall/Session/SshTestTransport.swift`；`SshTestControllerTests` 的真实桥接用例 |

## 事件订阅

| 约束 | 依据 |
|---|---|
| 订阅即冲积压：新消费者沿用 `subscribe*()` 形态，不得绕过 pending 缓冲直接接 Continuation | `app/Sources/Squall/Session/TerminalSession.swift` 的 `subscribeData` 等；AGENTS.md 契约 3 |
| 新增一类旁路事件时在 `deliver` 里按 `type` 前缀或全名路由到专用 Continuation，并同时加 pending 缓冲、`close()` 与 `session_closed` 分支里的 `finish` | `app/Sources/Squall/Session/TerminalSession.swift` 的 `deliver`、`close` |
| 通用事件流 `subscribeEvents` 是单订阅槽，由 `listenEvents` 占用；SFTP、隧道、传输、遥测各走专用槽 | `app/Sources/Squall/Features/Terminal/TerminalTabView.swift` 的 `listenEvents`、`app/Sources/Squall/Session/TerminalSession.swift` |
| Relay 队列到会话 actor 的逐块投递必须串行化：不得每块各起一个无结构 `Task` 直接 `await deliver`。语言不保证无结构 `Task` 的先后，紧邻两块会互换，曾表现为粘贴回车后换行块晚于提示符块到达、提示符被接在命令同一行。用 `start()` 里的任务链（`dataTail`、`eventTail`，每块先等上一块的 `value`）或等价的单生产者单消费者结构；`deliver`、`pending*` 缓冲与 `subscribe*()` 不动 | `app/Sources/Squall/Session/TerminalSession.swift` 的 `start()`；1.3.2 终端输出有序投递修复；`app/Tests/SquallTests/SquallTests.swift` 的 `test本地会话输出按序到达` |
| 信封 `ver` 不匹配只记日志不硬拒；未知 `type` 由消费者忽略 | `app/Sources/Squall/Core/SquallCore.swift` 的 `ScEvent.parse` |

## 会话配置编码

| 约束 | 依据 |
|---|---|
| `SessionConfigSwift` 的 `CodingKeys` 用 snake_case 对齐 Rust `SessionConfig` 字段名 | `app/Sources/Squall/Core/SquallCore.swift` 的 `SessionConfigSwift`、`rust/crates/core/src/session.rs` 的 `SessionConfig` |
| 认证形态手写编解码，输出 serde 外部标签形状（`{"Password": {...}}`、`"Agent"`） | `app/Sources/Squall/Core/SquallCore.swift` 的 `SshAuthSwift` |
| 改 Rust 侧 `SessionConfig`、`SshConfig` 字段时同步改这里的结构体与 `CodingKeys` | `rust/crates/core/src/ssh.rs` 的 `SshConfig` |

### macOS 本地会话字符环境

**适用范围**。`SessionConfigSwift.local(shell:)` 为新标签和空窗格生成配置，克隆标签复用原配置。SSH 与 Windows 不使用此默认值。

**接口**。`SessionConfigSwift.localEnvironment(processEnvironment: [String: String], term: String) -> [[String]]` 只返回要在继承环境上覆盖的键值对。

**环境约定**。按 `LC_ALL`、`LC_CTYPE`、`LANG` 的优先级保留非空配置。三项全部缺失或为空字符串时才补 `LC_CTYPE=en_US.UTF-8`。始终保留 `TERM`，不得将整个进程环境写入会话配置或日志。

**判定和示例**。配置生成不校验地区名称，也不因显式的非 UTF-8 值报错。

| 继承环境示例 | 本地 `env` |
| --- | --- |
| 三项均缺失、均为空、缺失与空值混合，或仅设 `LC_TIME` | `[["TERM", term], ["LC_CTYPE", "en_US.UTF-8"]]` |
| `LANG=zh_CN.UTF-8` 或 `LC_CTYPE=UTF-8` | `[["TERM", term]]` |
| `LC_ALL=POSIX` 与 `LANG=zh_CN.UTF-8` 并存，或显式 `LC_CTYPE=C` | `[["TERM", term]]`，保留原优先级，中文回显可能仍异常 |

**验证**。`LocalTerminalLocaleTests` 检查配置编码、SSH 边界及本地 PTY。以 `/bin/zsh -f -c` 比较子进程三项均为空和仅补字符类别的结果，检查字符集及「你好」的长度。安装版另验回车前的输入、粘贴、光标和退格。

**常见误判**。仅凭 `locale` 显示 `LC_CTYPE="C"` 无法确认用户显式指定了 `C`，应核对原始导出值。正确的 UTF-8 字节也不能证明编辑时回显正常。

## 建连提示关闭

`TerminalTabView.promptDismissal` 按提示编号一次性消费关闭操作。主机拒绝、遮罩和 Esc 通过 `SessionStore.disconnectPane` 终止本次会话并清除重试。只清界面会让 Rust 继续等待，等待答复不消耗网络超时。交互问题为零时 `answer([])` 是正常提交。正常提交应先捕获本轮回答，旧关闭回调不可断开下一轮。`SessionLifecycleTests` 核对两类提示、零问题、重复和迟到关闭，`ssh.rs` 的回环测试检查等待解除和重建连接。

重连卡片按槽位保留状态。`TerminalTabView` 上报主机或认证提示可见性，`MainWindowView` 只在该槽位没有提示时显示重连卡片。终端持焦时本地 `keyDown` 监听核对窗口、当前标签、聚焦槽位及会话、提示编号和上层浮层。切换目标或视图消失时撤销监听。复验须覆盖输入框聚焦前后、切换标签和提示消失后的普通 Esc。

`ModalButtonRow` 必须同时提供 `confirmTitle` 和 `onConfirm` 才显示保存按钮。`TerminalSession.confirmHostKey` 成功返回后才提示已保存，详见 [核心确认约定](../core/ffi-and-session.md#主机密钥确认与保存)。

## 断线处理

`TerminalSession.deliver` 收到 `session_closed` 时立即结束 SFTP、传输、隧道和遥测旁路流。`TerminalTabView` 将终态转交 `SessionStore.handleSessionClosed`，由宿主安排 `close()`。不能在事件投递任务内等待包含自身的事件链。

`start()` 在 `Relay.queue` 上执行一次 `passRetained`，事件与数据回调借用同一上下文。`close()` 在首次挂起前完成 `sc_session_close` 并清空句柄。Rust 在关闭时等待在途回调并阻止下一次调用，Swift 再向同一队列提交清理，确保先前排队的注册、补投和数据复制已完成。取出两条任务链尾，清空闭包与链尾，配对释放已登记的上下文一次。只弱化会话引用仍会留下 Relay 自身的闭包环。

| 时序 | 必须保留的行为 |
| --- | --- |
| 未启动或多次关闭 | 未登记时不释放上下文，同一句柄只传给 `sc_session_close` 一次 |
| 启动后注册尚在排队 | 即使核心拒绝迟到注册，仍在注册之后清理该次持有 |
| 主动关闭 | 抑制迟到投递，允许消费先前已入流的数据 |
| 自然结束 | 队列外等待数据和事件链完成，再结束主流，保证尾块可读 |

`SessionReclamationTests` 在外部引用解除后，分别检查会话和 Relay 的弱引用。`SessionLifecycleTests` 和 `TerminalSessionE2ETests` 的本地会话用例验证输出顺序、终态及流结束。Rust 的 `关闭等待在途` 两项测试覆盖回调返回前不得释放上下文。
