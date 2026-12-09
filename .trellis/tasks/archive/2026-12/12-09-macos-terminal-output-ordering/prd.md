# Mac端终端输出乱序修复：粘贴回车后偶发行错位

## Goal

让 Mac 端终端输出严格按到达顺序上屏：连续「⌘V 粘贴、回车」不再出现命令、换行、提示符次序错乱的行。

## Background

已确认事实（2026-12-09 静态排查，基线 `bdaae47`）：

- 现象（截图 `clipboard-2026-12-09-135304-111B6EEF.png`）：远端为 bash（Ubuntu 默认 PS1），⌘C 复制后重复「⌘V 粘贴、回车」共 7 次，前 6 行正常；最后一行为 `cd /home/ubuntu` 后紧接 `ubuntu@VM-` 与又一个 `cd /home/ubuntu`，换行与提示符剩余部分缺失，光标落在下一空行行首。间歇出现，重复若干次才碰上一次
- 用户补充：`cd /home/ubuntu` 上的深色底色是 bash 对刚粘贴区域的高亮，不是应用选区。该干扰项已排除
- 输入路径（已排除重复触发）：应用未另接 ⌘V/⌘C（全仓只有 `.cancelAction` 快捷键，无 `NSMenu` keyEquivalent）。⌘V 仅经 SwiftTerm `MacTerminalView.keyDown`（`vendor/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalView.swift:1567` 起，`.command` 分支走 `interpretKeyEvents`）调 `paste`（`:2723-2728`）再到 `insertText(..., isPaste: true)`（`:1875-1932`），括号粘贴模式下连发三次 `send`（起始序列、正文、结束序列）
- 输入桥接：`app/Sources/Squall/AppKit/TerminalViewRepresentable.swift:189-195` 每次 `send` 新建 `Task { try? await session.write(payload) }`。创建于主线程上下文，实际按主队列先后执行，但语言层不保证无结构 `Task` 的执行顺序
- 输出桥接（主要嫌疑）：`app/Sources/Squall/Session/TerminalSession.swift:266-273` 的 `relayData` 把每个回调块拷贝后经 `relay.queue.async` 串行派发，到这里顺序正确；`start()`（`:138-149`）中 `relay.onData = { data in Task { await session.deliver(data) } }`，`relay.onEvent` 同构。这些 `Task` 在后台队列上创建、不挂任何 actor，由全局并发线程池执行后再跳到会话 actor；两块数据紧邻到达时，谁先排进会话 actor 存在竞争，可能乱序或个别块延迟
- 块来源：Rust 读泵按 8192 字节块回调（`rust/crates/core/src/session.rs:600`、`:618-623`），一块通常对应远端一次 write。「粘贴后回车」恰好产生紧邻的多类块：粘贴回显、去高亮重绘、回车换行、新提示符
- 生命周期：Relay 盒由 `passRetained` 交给 Rust 作回调 user 指针，从不释放（`TerminalSession.swift:62`；Rust 侧墓园保证回调安全）。`close()`（`:251-262`）调 `sc_session_close` 后收尾各流，Rust 保证「返回后回调静默」（`session.rs:425-426`）；断线不走 `close()`，由 `deliver` 的 `session_closed` 分支（`:163` 起）结束旁路流
- Windows 端对照：宿主经 Tauri `Channel` 送前端（`app-windows/src-tauri/src/session_hub.rs:176`、`:377-378`；`app-windows/src/TerminalPane.tsx:328` 的 `channel.onmessage` 调 `term.write`），单线程按序消费，无同类竞争；用户也未在 Windows 报告乱序
- 必须保住的既有语义：订阅前到达的数据缓冲在 `pendingData`，`subscribeData()` 订阅时冲积压（`TerminalSession.swift:71-79`、`:150-156`）；AGENTS.md 契约 3；规范 `.trellis/spec/macos/c-abi-bridge.md`
- 可测性：`app/Tests/SquallTests/SquallTests.swift:34-62` 已有本地 zsh 会话端到端测试（建连、订阅、写入、收流、关闭），可仿写顺序回归测试
- 根因状态：未确认。「输出块乱序」有代码依据，且与现象形态、间歇性、Mac 独有相符；截图中提示符为何截断在 `ubuntu@VM-` 尚未解释，需插桩复现来证实或推翻

用户拍板（2026-12-09）：

- 版本号：Mac 升 1.3.2，与 Windows 版本号重新对齐
- 走法：先诊断后修（阶段一出诊断包取证，证实后再修）

## Requirements

- R1 阶段一（诊断）：临时插桩给输出块编到达序号，只在检测到乱序时打一条 NSLog（含序号与前后块内容预览），诊断包启动时打一条标识行。由用户在 Mac 复现并按日志判定「证实 / 证伪 / 不确定」。诊断代码不提交
- R2 阶段二（修复）：输出数据块与事件严格按到达顺序进入会话 actor，消除逐块无结构 `Task` 的竞争；移除全部诊断代码
- R3 保住订阅前缓冲与订阅时冲积压语义（契约 3）、各旁路流路由、断线处理、`close()` 幂等
- R4 回归测试：仿 `test本地会话端到端收发` 新增一条，验证输出内容按序到达（待拍板 D-M4）
- R5 版本号 1.3.2 在 Mac 三处同步：`scripts/build-app.sh`、`L10n.swift` 中英页脚；AGENTS.md 版本说明改为两端均为 1.3.2 并分别注明修复内容
- R6 输入方向（`TerminalViewRepresentable.swift:189-195`）不改：当前由主队列先后执行，无证据表明被触发（待拍板 D-M2）
- R7 只动 Mac 桥接层与测试，不改 Rust 核心、事件信封、SwiftTerm、Windows 端

## Acceptance Criteria

阶段一：

- [x] 诊断包装入 `/Applications/Squall.app`，启动日志含诊断标识行
- [x] 用户复现后的判定结论：证实（2026-12-09，两次乱序日志），证据记入方案第 11 章

阶段二（阶段一证实后）：

- [x] Mac 上连续「⌘V 粘贴、回车」30 次以上无行错位（用户 2026-12-09 真机验收通过）
- [x] 大段输出（编译日志等）无乱序花屏
- [x] 建连后立即有输出的场景首屏不丢块，订阅前数据仍完整上屏
- [x] 顺序回归测试通过；`cd app && swift build` 与 `swift test` 通过
- [x] 诊断代码全部移除，无残留 NSLog
- [x] 版本号 1.3.2 在 Mac 三处一致；AGENTS.md 版本说明已更新

若阶段一证伪：乱序假设不成立，回到规划重新定方向，不进入阶段二。

## Out of Scope

- Windows 端（无同类竞争）
- SwiftTerm 渲染器与解析器（除非诊断指向它，届时回到规划）
- Rust 核心读泵与 SSH 传输
- 输入方向逐块 `Task` 的写法（D-M2 推荐不动）

