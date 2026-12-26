# PROJECT KNOWLEDGE BASE

## OVERVIEW

**Squall**（疾风终端）：原生 SSH 终端客户端，双客户端共享 Rust 核心，个人自用。

- **macOS**：Swift 6.0.3（SwiftUI + AppKit 混排），macOS 13+，SPM executable（非 Xcode 工程）
- **Windows**：Tauri 2 + React 19 + xterm.js，NSIS 安装包
- **核心**：Rust（edition 2024；tokio 1.54 + russh 0.65 + portable-pty 0.8 + russh-sftp 3.0.1），C ABI（前缀 `sc_`）经 xcframework 桥接
- **依赖**：SwiftTerm v1.20.0（vendor 快照）、GRDB 7（书签 SQLite）
- **契约**：`common/events.schema.json`（事件信封，ver 字段）+ `common/error-codes.md`（错误码分段），两端共享

## STRUCTURE

```
Squall/
├── rust/                  # Cargo workspace（edition 2024）
│   ├── crates/core/       # squall-core：PTY/SSH 会话 + C ABI（staticlib → libsquall_core.a）
│   │   ├── src/ffi.rs     # sc_* 导出（全部经 panic_guard catch_unwind 包裹）
│   │   ├── src/session.rs # Session（双传输：PTY/SSH）+ 回调注册/缓冲/事件
│   │   ├── src/ssh.rs     # 异步建连 + 认证 + known_hosts + 全局 runtime
│   │   ├── src/sftp.rs    # SFTP 子系统（轻量 op + list/upload/download 大任务）
│   │   └── include/       # squall_core.h（C ABI 头，契约的一部分）
│   ├── crates/zmodem/     # squall-zmodem：Zmodem 协议状态机（移植自 npm 包 zmodem2）
│   └── crates/trzsz/      # squall-trzsz：trzsz 协议状态机（移植自 npm 包 trzsz2）
├── common/                # 事件 schema + 错误码表
├── app/                   # macOS SwiftPM 包（executable target: Squall）
│   ├── Sources/Squall/
│   │   ├── Core/          # C ABI wrapper + L10n（中英字典）
│   │   ├── Session/       # TerminalSession actor + SessionStore（TabItem/PaneSlot）
│   │   ├── AppKit/        # NSViewRepresentable 集成层（SwiftTerm 包装）
│   │   ├── Storage/       # GRDB（书签 + 快速命令/文件夹表）+ Keychain + SettingsStore
│   │   └── Features/      # Terminal（分屏几何/预设/收缩标记/快速命令侧栏）、Connect、Sftp、Settings
│   └── Tests/SquallTests/ # 含 BrandL10nTests（L10n 键完整性回归）
├── vendor/SwiftTerm/      # v1.20.0 tag 快照（无 .git；勿用上游 main，需 tools 6.2）
├── app-windows/           # Windows 客户端（Tauri 2 + React + xterm.js，共享 rust/crates/core）
│   ├── src/               # 前端：App.tsx（主控）+ TerminalPane（xterm 封装）+ 各功能面板 + L10n/types/styles.css
│   └── src-tauri/         # Tauri 宿主：session 命令 / 隧道 / xfer / store / localfs / logging
├── scripts/               # build-core.sh（必跑）/ build-app.sh / build-windows.ps1 / benchmark.sh
├── agent_docs/            # 设计/方案文档（gitignore，仅本地）；根目录只放进行中方案与真相源，已完结归档 archive/
└── agent_scripts/         # 工具脚本（gitignore，仅本地）；tmp/ 为证据包
```

## COMMANDS

| Action | Command |
|--------|---------|
| 构建 Rust 核心 | `./scripts/build-core.sh`（修改共享核心后在构建 Mac 端前重跑，Windows 宿主改动除外） |
| 构建 App | `cd app && swift build` |
| 装 App 测试 | `./scripts/build-app.sh`（验收一律用 `/Applications/Squall.app`；`swift run` 会被单实例锁激活旧进程） |
| Rust 测试 | `cd rust && cargo test` |
| Rust lint | `cd rust && cargo clippy --all-targets`（零告警） |
| Swift 测试 | `cd app && swift test` 前先隔离数据目录、偏好域和凭据。SFTP 历史用 `historyURL` 注入，旧测试的标准偏好副作用及隔离方法见 2.0.0 执行记录第 14.2 节 |
| 性能基准 | `./scripts/benchmark.sh` |
| Windows 构建和打包 | 统一在 GitHub Actions 完成。`windows-build` 支持手动触发或推送 `v*` 标签触发，`windows-x86-build` 仅手动触发。触发工作流或推送标签均需用户明确授权。 |

**Windows 开发限制**

- 本地禁止安装或恢复 Windows 端依赖，包括 `npm install`、`npm ci`。缺少依赖时也不要安装。
- 本地禁止编译、构建和打包 Windows 前端及 Tauri 宿主，包括 `npm run build`、`tsc`、`cargo check`、`cargo test`、`tauri build` 和 `scripts/build-windows.ps1`。提交前不要求本地构建。
- 本地只做源码核对和无需安装依赖、无需构建的检查。构建与打包结果以 GitHub Actions 记录为准。未执行的项目注明待验证。上述限制优先于其他规范中的本地 Windows 构建要求。

## GIT 规则

- 禁止使用 `git_stage` / `git_commit` 工具，一律原生 `git add` / `git commit` / `git push`。
- 提交前必须检查暂存内容（`git diff --cached`），确认不含敏感信息；私钥、口令、Token、Cookie、真实主机与账号、内部路径/文档等一律禁止进入 git，发现即撤销暂存并清理。
- 提交格式：`[FEAT]:中文一句话` / `[FIX]:…` / `[REFACTOR]:…`，无正文无 emoji。
- push 需用户明示。

## CODING STANDARDS

- **语言**：代码注释与日志一律中文；UI 字符串禁止硬编码，走 `L10n.t(key)`（中英键齐备）。
- **品牌**：代码/UI/注释禁止 ANCHOR/anchor/锚点 字眼；组件前缀 `Squall*`。
- **Rust**：edition 2024（导出符号 `#[unsafe(no_mangle)]`）；clippy 全开；测试名可用中文。
- **Swift**：Swift 5 语言模式；`TerminalSession` 为 actor，C 回调入口必须 `nonisolated static`。
- **幂等**：易连点入口统一「disabled + guard」双保险；`NSOpenPanel`/`NSSavePanel` 一律窗口 sheet 挂载（`runModal` 会重放连点）。
- **单测隔离**：落盘的 Store 必须让文件或目录路径可注入，测试一律指向临时目录并在用例结束后清理，禁止用默认真实路径构造（`TransferQueue` 曾直写 `~/Library/Application Support/Squall/transfer-history.json`，全量 `swift test` 即清空真实传输历史；2026-12-11 已改为经 `init(historyURL:)` 注入）。

## 版本与方案文档

- **版本号每轮必问**：每轮新需求开工前先确认版本号，确认后才写方案、改代码。
- **两端版本一致**：macOS 真相源 = `scripts/build-app.sh` 的 `CFBundleShortVersionString` + `Core/L10n.swift` 的 `rail.foot`；Windows = `package.json`、`package-lock.json`（2 处）、`src-tauri/Cargo.toml`（Cargo.lock 随 cargo 更新）、`tauri.conf.json`、`src/RailView.tsx` 页脚。`rust/Cargo.toml` 是 crate 版本，不随产品版本改。
- **方案必写**：先写 `agent_docs/<版本号>-<Mac端|Windows端>-<主题>改造方案.md`，经用户确认后再动代码。必含：版本、平台、基线 commit、范围（含不改动项）、问题认定（带真实文件行号）、按条对照表（跨端同步时）、待拍板决策点、验收清单、另一端同步清单。
- **跨端闭环**：一端改完，另一端在对应方案文档的同步清单里逐条回填「已同步」；只改代码不留记录视为未完成。
- **文档归档**：`agent_docs/` 根目录只放进行中方案与长期真相源；已完结方案移入 `agent_docs/archive/`（平铺，文件名不改）。归档条件三条全满足：①两端均已实施；②用户明确验收通过；③同步清单逐条「已同步」。归档前把文档内过时状态收口（未勾项补勾或注明结论），避免后续会话误读。归档时方案 md + 样式预览 html + 评审报告整版移动，AGENTS.md 引用同步改路径。
- **当前源码版本 v2.2.0**（2026-12-25）。Mac 和 Windows 同步 SSH 连接测试与建连诊断。Mac 已安装 2.2.0，界面手测待完成；Windows 安装版未验收。共享 Rust crate 仍为 0.1.0，事件信封为第 5 版。
- **2.1.0 功能与验证范围**。Mac `023f8bb`、Windows `03dd635` 完成界面改造，`c73a771` 修复 Windows 命令回车和共享核心上传暂停回执。M01 至 M14 按实现范围已同步。Mac 已安装 2.1.0，Windows 专项使用升版前的 2.0.0 修复包。用户决定按现有证据归档，保留未测项。
- **2.0.0 验收基线**为升版前的 1.3.2 修复版。全项目评审处理 54 项，第 10 批追加 8 项，第 11 批处理 7 项安装验收问题，共 69 项。第 11 批自动化回归 246 项通过、2 项忽略。Mac 和 Windows 11 ARM64 安装版均完成定向复验。升版与安装包发布分开记录。
- **历史版本**中，1.3.2 修复了 Mac 终端输出顺序以及 Windows 粘贴和回焦。1.3.1 的 Windows 全屏尝试已回退并暂停，见契约 29d。更早方案按版本号在 `agent_docs/archive/` 查找。

## 关键契约（改动前必读）

1. **C ABI 是唯一边界**：Swift 不触碰 Rust 内存；Rust 不回调进 UI。回调内禁止调用 `sc_*`、禁止阻塞；传入指针仅回调期间有效。
2. **事件信封**：`{ver, type, payload}`，未知 type 忽略并记日志；改 schema 必须升 `ver`（当前 5，连接测试走独立通道，正式 SSH 建连失败可带 `diagnostic`，保留 `telemetry_disks`、`session_unstable`；`session_closed.reason=normal` 表远端 ExitStatus 主动结束、不重连，此时 `code` 是退出码）。断开通知由 `emit_closed_once` 保证只发一次（读泵/看门狗/溢出/建连失败多路径竞争），且豁免 `is_closed` 抑制。
3. **订阅冲积压**：`TerminalSession` 缓冲订阅前数据，`subscribe*()` 订阅时冲积压。新增消费者必须保持此模式。`subscribeSftpEvents` 每会话只有一个订阅槽，所以每会话只能有一个 SftpStore。
4. **SSH 建连异步**：`sc_session_new` 立即返回句柄，连接/认证/host key/2FA 经事件往返；勿改回同步阻塞（曾死锁）。
5. **凭据处理**。密码和私钥材料用后 `zeroize`，明文禁止落盘或写入日志。书签凭据经共享核心加密，Mac 旧 Keychain 迁移与回退见 `app/Sources/Squall/Storage/BookmarkStore.swift` 的 `bootstrapSecrets()`、`migrateFromKeychain()`。
6. **内存回收**：`sc_result/sc_value` 用毕必须 `_free`；`sc_session_close` 幂等，close 后 Session 入墓园保活。
7. **task_id 仅会话内唯一**：队列匹配必须 `(sessionId, taskId)` 双键（曾单键撞号误杀）。冲突「全部应用」作用域 = 单次派发交互（`endBatch()` 前后配对）；applyAll 不作用于 renameTo。
8. **会话级资源禁止在 body 求值期创建**：`SftpStore` 等只能在按钮/事件回调里创建缓存；body 内 `@State` 缓存会被 SwiftUI 丢弃 → 面板漂移、订阅被顶掉、等待者挂死。
9. **SFTP 超时 60s + runtime worker 随 CPU**：`request_timeout_secs=60`，`ssh.rs` worker=max(CPU,4)；勿改回默认值（曾因请求超时误判传输出错）。
10. **SwiftUI 交互三禁**：a) 行内按钮不得嵌套在行 Button 内；b) `onTapGesture(count:2)` 挂 Button 外层会被吞（用 `simultaneousGesture`）；c) 视图插入事务内写 @State 会丢失通知（用 `.task(id:)`）。
11. **终端 NSView 命中劫持**：SwiftTerm 是真实 AppKit 子视图，hitTest 先于 SwiftUI overlay。浮层打开时终端必须让出命中（`SquallTerminalView.overlayHitTestGate`，由 `TerminalTabView.floatingLayerActive` 聚合）。新增浮层必须并进 gate，否则按钮悬停变色但点击无反应。窗口级浮层可用 hover 驱动（浮窗传输卡即此方案）。
12. **导入导出保真**：`exportPayload` 全量装配、`importMerge` 不校验不丢弃（含空 host 条目）；判重键不含 category。曾因静默跳过致文件夹整体消失。
13. **遥测采样四律**：a) Rust 侧 spawn 必须走 `ssh::runtime()`；b) exec 通道读毕显式 `channel.close()`（否则挂起后续 exec）；c) 采样循环用代际机制复活；d) telemetry 走专用分发槽；事件信封 ver 三层同步。
14. **分屏槽位常驻**：`TabItem.panes` 是 `PaneSlot`（session 可空），空槽渲染引导页，断线只清会话。窗格按会话 id 常驻，布局形变不得重建其他终端 NSView（旧递归 Split 会清空另一端）。
15. **窗口拖拽与终端输入**：`isMovableByWindowBackground` 必须 false；标题栏用 `WindowDragArea`。GUI 启动无 TERM，`new_local` 必须补 `TERM=xterm-256color`（否则 Backspace 只回显空格）。右键菜单 Esc 用 `NSEvent` 本地监听。系统 `Menu` + `.borderlessButton` 会模板化自定义 label，需要外观时用普通 Button 自绘。
16. **Windows 原生拖放互斥**：`dragDropEnabled=true` 后 HTML5 dragstart/dataTransfer 全部失效，页内拖拽必须 pointer 自实现；改回 false 则外部拖入失效。
17. **Windows 窗格模型**：`Tab.panes` + `split` 布局树 + `focusedPane`；SFTP/遥测/隧道/广播按聚焦窗格取 sessionId；渲染稳定键 = `PaneSlot.id`。`useTransferQueue` 是窗口级单例，doneCache 键必须 `${sessionId}:${taskId}`。
18. **核心 Arc 版接口**：Tauri 宿主直接调 `xfer::{zmodem_send_shared,trzsz_send_shared,cancel}` 与 `tunnel::{tunnel_new_shared,tunnel_close_shared}`；改动必须 `cargo test` + 两端各验一次，FFI 行为不得变。
19. **传输队列**：窗口级 `TransferQueue` 串行调度，条目自带归属会话（禁用「最后入队的会话」）；`cancel` 与 `finish` 未命中时都必须驱动 `pump()`；完成/失败停留 4 秒后清扫；浮窗最多 3 行 + 汇总行。会话断开必须结束 sftp/xfer/tunnel/telemetry 旁路事件流（`TerminalSession.deliver`），让 `pumpEvents` 退出并 `dropSession`。下载冲突弹窗不得依赖远端 `stat`（大小用列表值），否则下载中第二次派发会被卡住。
20. **传输浮窗清单卡（两端一致）**：表头计数 + 最多 3 行 + 排队汇总行；行显示优先级 running > paused > queued > done/failed，串行下同一时刻只有一行 running；完成/失败停留 4 秒后清扫，主动取消（4004）不停留直接移除；暂停保留 `taskId` 直到 4004 回执（期间「继续」置灰，防续传双写）；`pause()` 额外起 1s 兜底泵，队首在「取消回执**或** 1s」先到者处放行（1s 兜底允许 <1s 双任务重叠，写不同文件安全）；30s 未回执只把行内文案切成「停止中（网络阻塞）」，**不得**强清 `taskId`（上传续传按内存 offset 追加写，会远端重复字节）；Windows 侧 `TransferFloat` 的 `items` 必须传 `visibleItems`。
21. **分屏几何单一来源**：窗格与分隔条矩形只由 `SplitLayoutMath`（`panes`/`divisions`）推导，真实布局、收缩标记、预设缩略图三处共用同一份算法；禁止另写一套几何。分隔栏拖动用 `.global` 坐标空间 + 绝对位置换算，命中区固定不动、只移动内部指示线；旧实现「命中区随 dragDelta 平移 + `DragGesture` 默认 `.local`」会形成坐标反馈环（表现为不跟手、左右乱跳）。拖动期间不写布局树、不触发 SIGWINCH（逐帧重排会抖动）。
22. **断线重连与检测**：建连配置必须存窗格级（`PaneSlot.reconnectConfig`，`init` 里必须真正赋值——漏赋过一次，断开时 `cfg=nil` 静默不重连）；重连**成功只能由 `session_opened` 确认**，禁止以 `TerminalSession.start()` 返回当成功（建连异步，失败以 `session_closed` 回来；判错会退化成无限重试 + 覆盖层闪烁）；每次失败尝试先 `close()` 旧会话（幂等）；`reason=normal`（远端 ExitStatus）与认证失败 `2001` 都不重连；keepalive 默认 10s × 3，**两端设置页默认值必须一致**（Swift 曾默认 10 覆盖 Rust 的 3，≈100s 才判死）；保活探针 2 次无应答发 `session_unstable`、达到上限判死；重连覆盖层必须挂在窗格容器层（键 = 槽位 id）并并入 `overlayHitTestGate`。
23. **外部编辑器**：远端文件先下载到 `~/Library/Application Support/Squall/editor-staging/<sessionId>/<完整远端路径对应的隔离目录>/<安全文件名>`。回传使用独立快照，上传或暂停期间禁止放弃草稿。回传基线用**下载前那次 `stat`** 的 `(size, mtime)`，不得用文件列表值（列表可能是几分钟前的，必然误报冲突）；`TransferQueue.enqueue` 的 `onFinish` 必须在 `finish`/`cancel`/`cancelQueued`/`dropSession` 四条路径都回调（暂停产生的 4004 不算完成）；回传前再 `stat` 比对，不一致走「覆盖/另存副本/放弃」三选；放弃修改走 `NSWorkspace.recycle`，**禁止**手拼 `~/.Trash` 再删同名项；单文件上限 20MB；启动清空 staging 根、会话结束删该会话目录；冲突续体在会话结束前必须 resume，防 Task 永久悬挂。
24. **Windows 同步防坑（基础）**：a) 核心**主动 `close_session` 不发 `session_closed`**（SSH 分支 `pump.abort()`）——依赖该事件的清理必须双挂点：App 级 `session_closed` 监听 + `TerminalPane` 卸载清理；b) Tauri **同步命令在主线程执行**，长命令（进程 spawn、PowerShell）必须 `async fn` + `spawn_blocking`（`recycle_path` 教训：同步等 PowerShell 冻结全部 invoke 0.5-2s，含终端键入）；c) 暂存路径镜像用**百分号转义保单射**（`ExternalEdit.ts` 的 `encodeSegment`，`%` 亦转义 + 截断附哈希）——简单替换 `_` 会让 `a:b` 与 `a_b` 撞暂存，回传静默写错远端；d) 冲突弹窗续体存**模块级注册表**（`ExternalEdit.ts`），`SftpPanel` 卸载（关视图/切焦）**不得 resolve**，只有会话结束按「中止」收尾；e) 重连状态机在 `TerminalPane` 组件内（卸载即取消），沿用窗格 `clientKey` 事件才能路由回来。Windows 图标从 Mac `app/Assets/AppIcon.icns` 提取 1024 成品图生成，不要用 Tauri 默认图标。
25. **Mac 快速命令侧栏与 RECENT 回填**
    - 两端工具栏的 `>_` 位于分屏与主题之间。首页和 SFTP 禁用，终端右键也可开关。换标签或关闭侧栏后复位到当前窗格，同标签 SFTP 往返保留范围。
    - Mac 用 `HStack` 停靠 300 pt 宽侧栏，不进入 `TabItem.layout`。确认层并入 `floatingLayerActive`，与既有浮层互斥，保留 zIndex 180/185/190/195。`SplitCloseMarks` 的红色斜线表示收缩删除，绿色无斜线表示克隆。确认区域的 `trailingInset` 扣除实际可见的侧栏宽度。
    - RECENT 回填只挂 `markConnected`，首连和重连均以 `session_opened` 为准，用 `PaneSlot.bookmarkID` 跨重连识别。快速命令与书签共用 `BookmarkStore.database`，旧 `quickCommands` 偏好迁移失败保留重试。
    - 侧栏用 `sendToFocused` 或 `sendBroadcastToConnected`，只向当前标签已连接目标发送，按 `appendNL` 追加一次 LF。独立 `BroadcastInputSheet` 预拼 LF 后交给 `broadcastToPanes`。发送区、勾选框和操作钮使用平级 Button，行容器不挂手势。弹窗挂窗口级 overlay，避免侧栏裁切。
26. **Windows 快速命令与 RECENT 回填**
    - serde `rename_all="camelCase"` 会把 `append_nl` 转成 `appendNl`，必须显式使用 `#[serde(rename = "appendNL")]`。含连续大写缩写的字段都要加 `serde_json::to_value` 键名快照断言，参考 `快速命令键名与前端一致`。
    - 侧栏用 `.content-row` 的 `flex: 0 0 300px` 挤压终端，不进入 `SplitLayout` 或 `layoutPanes`。`.panes` 定位只由 `.content-row .panes` 控制。工具栏、终端右键与侧栏关闭钮共用开关逻辑。`quickScopeTabId` 将广播范围绑定到当前标签。
    - 命令编辑、文件夹命名、删除文件夹和 `BroadcastSheet` 挂 App 根层，`.qcmd-dialog-backdrop` 的 z-index 为 230。收缩与克隆确认同为 220 且互斥，`sessionId === null` 时禁用克隆。克隆 `hopCount` 用 `hopCountOf(bookmarks, bookmarkId)` 复算。
    - RECENT 回填挂 `TerminalPane` 的 `session_opened`，读取 `connectionRef.current.bookmarkId`。`quick_commands.json` 存 `{commands, folders}`，删除文件夹将 `folder_id` 清空，保留命令。旧 `quickCommands` 迁移全部成功才删除，展开态用 `quickCmdExpandedFolders`。
    - `sendQuickCommand` 只向当前标签的已连接目标发送，发送前复核目标快照。独立右键 `broadcastToTab` 面向当前标签已有会话号的窗格。两个入口均由 `enterBytes` 按目标选择本地 CR 或 SSH LF，侧栏未勾选回车时不追加。发送区、勾选框和操作组使用平级 `<button>`，行容器不挂 onClick。勾选框命中区 20×20，视觉 12×12。
27. **资源加载与可分发性（Mac）**：a) **Release 禁止使用 `Bundle.module`**——SPM 生成的 accessor 只认「`.app` 根目录/<Pkg>_<Target>.bundle」与「构建机绝对路径」，两者都不可依赖（改名后启动即 fatal）；正解是 `Bundle.main.resourceURL` 下定位资源 bundle（`FontAssets.resourceBundle`），仅 `#if DEBUG` 回落 `Bundle.module`，Release 缺资源只 NSLog 不 fatal；b) 新增 SPM 资源必须走同一入口；c) **项目目录改名/迁移后必须清空 `app/.build` 全量重建**——SPM 会复用嵌入旧绝对路径的 accessor 与 PCH（症状：`PCH was compiled with module cache path .../<旧目录>/...`，或二进制 `strings | grep <旧目录>` 有残留）；d) 不可把 `.bundle` 放到 `.app` 根目录——`codesign --verify --strict` 会报 `unsealed contents present in the bundle root`；e) 当前包用 Apple Development 证书签名（未公证），分发他人机器需手动放行 Gatekeeper。
28. **SwiftUI 命中区与挤压布局（Mac）**：a) **自定义按钮命中区必须显式 `contentShape`**——`Button` label 默认只命中可见内容（字形 + 描边），`padding` 出的空白不响应，表现为「按钮亮着却点不动」（`PaneIconButton` 曾致侧栏 `×` 20 次点击仅 3 次触发）；凡自绘按钮组件都要在 label 末尾加 `.contentShape(Rectangle())`；b) **「挤压式侧栏」必须验证终端真的变窄**——`HStack { GeometryReader 子视图; 固定宽侧栏 }` 中 GeometryReader 会按全宽铺开导致侧栏变覆盖式：主区显式 `.frame(maxWidth: .infinity, maxHeight: .infinity)`、侧栏 `.fixedSize(horizontal: true, vertical: false)` + `.layoutPriority(1)`；验收看 `tput cols` 变化（仅看「侧栏出现」会误判）；c) **AppKit 子视图先于 SwiftUI 命中**（契约 11）的延伸防御：终端加 `trailingHitInset`，命中点落在窗口右边缘侧栏宽度内让出；d) **三处 `NSLog` 分层诊断法**：①目标按钮 action 内打点；②AppKit 子视图 `hitTest` 打命中与 frame；③窗口级 `NSEvent` 鼠标监控打命中视图类型 + `isKeyWindow` + `NSApp.isActive`——足以区分「终端抢命中 / 窗口未激活 / SwiftUI 命中区问题」，定位后必须删除全部临时日志。
29. **Windows 1.3.1 同步防坑**：a) 层级缩进三参数互相咬合——子命令 `margin-left: 32px` + 行内 `padding-left: 8px` = 名称 x 40px，文件夹名 x = 26px（folder `padding-left` 8 + chev 12 + gap 6），竖线 `left: 14px` 对齐箭头中心；改任一值都要重算，否则复现「子项比父文件夹靠左」；b) 自绘下拉 `SquallDropdown` 的浮层必须 `position: absolute` + `max-height: 220px` 内部滚动——`.modal` 带 `overflow: auto`，不限高时文件夹多会撑出内容盒被裁剪；关闭语义与 Mac 一致（选中即关 / 再点触发器收起，**不做**外部点击关闭与 Esc 分级）；c) 同名文件夹消歧是纯数据逻辑 `folderDropdownOptions`（第 2 个起 ` (N)`）；**value 用文件夹 id、根级为空串**，不要改回显示名；d) **Windows 全屏已暂停（2026-11-17 实测）**：Tauri 2.12.5 + tao 0.37.2 的 `setFullscreen(true)` 在本机 Windows **不生效**（F11、最大化接管、显式切换三条路径均失败，出包后仍是最大化外观）；**F11 由 WebView2 浏览器加速键消费，页面收不到 keydown**（wry `browser_accelerator_keys` 默认 true，Tauri 2 无配置项）；故窗口控制交给系统标题栏，代码里的 F11 绑定是死代码；**后续重启该议题直接从 Rust Win32 入手**（`SetWindowLongW` + `SetWindowPos` + `WINDOWPLACEMENT` 保存/恢复），不要再试 `setFullscreen`；e) 若将来实现全屏，必须同时隐藏应用内 `.titlebar` 并提供可见退出入口；f) 侧栏「覆盖 vs 挤压」、按钮命中区、终端抢命中三条在 Windows **不存在**（flex 子项必然挤压、DOM `<button>` 命中=元素盒、终端被 flex 限宽），不要照搬 Mac 的 `trailingHitInset` 或 `contentShape` 等价物。
30. **SSH 连接测试与建连诊断**：a) 测试走独立请求（Rust `ssh_test::SshTest`、Mac `sc_ssh_test_*`、Windows `start_ssh_test` 等四条命令），目标身份认证通过即断开，不申请终端通道，不进正式会话表和 `graveyard()`，不写书签、凭据、`known_hosts` 和最近连接；b) **握手中途取消**：`russh::client::connect_stream` 在返回句柄前已启动驱动任务，丢弃等待它的 Future 不释放连接。直连、首跳、代理流和每级 `channel.into_stream()` 都必须包成 `CancellableStream`，停止时唤醒在途读写并返回非 `Interrupted` 的 I/O 错误。证据只认服务端观察到断开和资源计数归零，界面显示「已停止」或 `disconnect()` 返回都不算；c) 测试提示带 `request_id` 和请求内递增的 `prompt_id`。应答在同一临界区核对请求、提示号、类型和回答数量后才取走等待者，零问题时 `answer([])` 有效。两端按递增提示号丢弃旧提示；d) 事件信封第 5 版：`ver` 只在 `rust/crates/core/src/diagnostic.rs` 定义，正式事件、测试通道和 Windows 宿主本地装配失败信封都调用 `event_envelope`，宿主不得另存版本常量。正式 `session_closed` 仅在 SSH 建连 `reason=error` 时带 `diagnostic`。`message` 对 2xxx 保留核心固定文案，其余码只放安全说明，不拼接库、系统或远端原文。**重试判定只看 `reason` 与 `code`**，不得由诊断对象决定。Windows 关闭日志只记录会话号、原因白名单和错误码；e) 测试凭据：`SshAuth` 析构时零化，Windows 宿主的配置和口令用 `Zeroizing` 包裹，Mac 经 `BookmarkStore.testCredential(for:)` 区分已读、未保存、加载中和读取失败。读取失败在拨号前返回 `credential_read`，保留 7001、7002；f) 验证入口为 `rust/crates/core/tests/ffi_ssh_test.rs`（真实 C ABI 回环）。设 `SQUALL_VERIFY_SCHEMA=1` 运行会输出全部信封，供 `jsonschema` 校验。Agent 测试不得修改进程环境变量 `SSH_AUTH_SOCK`，用 `cfg(test)` 的 `ssh::TEST_AGENT_PATH` 注入套接字路径。

## WHERE TO LOOK

- **设计真相源**：`agent_docs/2026-10-29-Squall原生macOS-SSH客户端设计方案.md`（v3，C ABI 函数表/功能对照/决策记录）
- **凭据方案 B**：`agent_docs/2026-11-04-Squall凭据存储方案B.md`
- **2.1.3 Mac 本地终端中文回显修复已归档（Issue #5）**。`SessionConfigSwift.local()` 仅在 `LC_ALL`、`LC_CTYPE` 和 `LANG` 均缺失或为空时补 `LC_CTYPE=en_US.UTF-8`，保留显式设置和 `TERM`。仅影响 Mac 本地会话。见[配置约定](.trellis/spec/macos/c-abi-bridge.md#macos-本地会话字符环境)和[执行记录](.trellis/tasks/archive/2026-12/12-25-mac-local-utf8-locale/implement.md)。用户确认本机安装版手测正常，报告者原环境未复验。方案与评审报告在 `agent_docs/archive/`，按 `2.1.3-Mac端-本地终端中文回显` 前缀查找。
- **2.1.3 已归档**。[执行记录](.trellis/tasks/archive/2026-12/12-24-system-color-mode/implement.md)记录双端色彩模式跟随系统、独立昼夜终端配色及验证范围。用户确认 Mac 安装版手动验收通过，Windows 未做实机验收。
- **2.1.2 已归档**。[执行记录](.trellis/tasks/archive/2026-12/12-24-ssh-rsa-key-auth/implement.md)记录 RSA SHA-2 签名协商、私钥路径主目录简写和读取失败即停止的实现与验证范围。两端方案在 `agent_docs/archive/`，按 `2.1.2-` 前缀查找。用户在 Mac 安装版确认 RSA 私钥登录通过；断开重连、Windows 实机和加密私钥未测。PEM 后续支持见 2.1.3 私钥任务。认证约定见 `.trellis/spec/core/ffi-and-session.md`。
- **2.1.3 PEM 私钥任务已验收，按用户要求归档**。[执行记录](.trellis/tasks/archive/2026-12/12-24-ssh-pem-key-auth/implement.md)记录常见 PEM 私钥支持、2002 至 2004 停止重试、40 项离线专项及测试隔离修复。用户确认正确密钥文件可在 Mac 安装版登录腾讯云；Windows 实机、真实多跳和加密私钥真实登录未测。验收包为升版前 2.1.2，源码对齐 main 已有 2.1.3，不另升版。双端方案在 `agent_docs/archive/`，按 `2.1.3-` 前缀查找。
- **2.1.1 已归档**。[执行记录](.trellis/tasks/archive/2026-12/12-23-mac-session-reclamation/implement.md)第 6、7 节记录 M02 会话回收、本地 PTY 关闭阻塞、验证边界及安装结果。[本地方案](agent_docs/archive/2.1.1-Mac端-会话内存回收改造方案.md)已归档。Windows 共用核心修复，未做实机验证。
- **2.1.0 已归档**。[Mac 执行记录](.trellis/tasks/archive/2026-12/12-21-ui-polish/implement.md)保留界面走查和用户确认结果。[Windows 执行记录](.trellis/tasks/archive/2026-12/12-22-ui-polish-210-windows/implement.md)第九节列出双端功能同步清单、安装版专项、Mac 核心复验和升版结果。两端方案、走查及 HTML 对照页在 `agent_docs/archive/`，按 `2.1.0-` 前缀查找。
- **2.2.0 已归档（SSH 连接测试与错误诊断，Issue #2、#4）**。[执行记录](.trellis/tasks/archive/2026-12/12-25-ssh-connection-test/implement.md)第 3 至 5 节记录双端自动化结果、主模型修复和未覆盖范围，第 6 节记录 Windows 核心单测修复。两端代码、事件第 5 版和版本号 2.2.0 已落地。Mac 已安装 2.2.0 界面手测未完成，Windows 安装版未验收，Windows 核心单测修复后 CI 待复验。三份方案在 `agent_docs/archive/`，按 `2.2.0-` 前缀查找。2.0.0 的评审、修复和验收记录见 [归档任务](.trellis/tasks/archive/2026-12/12-19-squall-2-0-0-project-review/implement.md)，第 14.2 节记录测试隔离，第 18 节记录双端复验，第 19 节记录升版。
- **2.0.0 本地文档**在 `agent_docs/archive/`，按 `2.0.0-` 前缀查找。问题裁决见 `2.0.0-全项目代码评审反向复核清单.md`，安装验收修复见 `2.0.0-Mac端-第11批安装验收改造方案.md` 和 `2.0.0-Windows端-第11批安装验收改造方案.md`。
- **历史方案（已归档）**：`agent_docs/archive/1.3.2-Windows端-终端粘贴修复改造方案.md`、`agent_docs/archive/1.3.2-Mac端-终端输出有序投递改造方案.md`、`agent_docs/archive/1.3.1-Mac端-快速命令层级与全屏修复改造方案.md`、`agent_docs/archive/1.3.1-Windows端-快速命令层级下拉与全屏同步改造方案.md`（第 12.5 章全屏暂停结论）；更早版本同目录按版本号查找
- **契约文件**：`common/events.schema.json`、`common/error-codes.md`、`rust/crates/core/include/squall_core.h`
- **测试范式**：`rust/crates/core/tests/ffi_local.rs`、`app/Tests/SquallTests/BrandL10nTests.swift`

## NOTES

- **目录改名（2026-11-16）**：项目根目录由 `ssh-client` 改名为 `Squall`（`/Users/yangming/pycharm-workspace/Squall`）；历史文档中出现的旧目录名一律按新路径换算；git 仓库、远程、构建脚本不受影响。
- **远程**。`origin = git@github.com:Nicolas-is-nic/Squall.git`。项目根目录的 `AGENTS.md` 已纳入版本管理，Trellis 任务记录随仓库提交。`agent_docs/` 和 `agent_scripts/` 按 `.gitignore` 仅在本地维护。
- **行为基准**：功能对齐 Electerm 5.3.14。
- **SwiftTerm 锁死 v1.20.0**：上游 main 需 tools 6.2，本机 Xcode 16.2 只有 6.0。
- 修改 `rust/` 共享核心后，构建 Mac 端前必须重跑 `./scripts/build-core.sh`，避免 Swift 链接旧 `.a`。仅修改 Windows 宿主时无需运行。
- 大改文件优先整文件重写，小改后立即 build；批量改写后必须 grep 复验 + 编译。 Windows 端遵循上文的 GitHub Actions 构建规则。
- **GUI 调试**：AX/System Events 对 Squall 失灵；用「NSLog + `log show --process Squall` + 用户复现」，定位后删诊断日志。
- 删除文件用 `trash`；临时文件放 `agent_scripts/tmp/`。
- **导出解密核对**：`agent_scripts/decrypt_export.py`；CommonCrypto 的 PBKDF2 与标准/openssl 不一致，勿用于密钥推导。
- **打包口径**：macOS = `./scripts/build-app.sh`（装 `/Applications`）；分发给他人 = `./scripts/build-dmg.sh`（先跑 build-app 再出 `app/dist/Squall-<版本>-arm64.dmg`，含拖拽安装布局；仅 Apple Silicon，Apple Development 签名未公证，接收方首次需右键→打开放行一次）；Windows 仅由 GitHub Actions 构建和打包。两端 bundle id 同为 `com.yangming.squall`。
- **CI 成本**：`windows-arm64.yml` 只认手动触发与 tag；用户额度 $12/月；job 级 `if` 不能引用 matrix（已拆双 job）。
- **Windows 分发**：NSIS 包未做代码签名，Chrome 会以「已屏蔽危险的下载内容」拦截（Safe Browsing 对未签名 exe + 新哈希的启发式判定，非代码问题）；放行方式：`chrome://downloads` 保留、换 Edge、或用命令行下载。长期需 Azure Trusted Signing 或 OV/EV 证书。
- **2.1.0 传输验证**。Windows 修复包通过上传暂停续传、取消排队项验证。Mac 同源核心通过真实回环 SFTP 验证，未进行对应 GUI 复验。运行中直接取消只记录了界面调用返回后仍有写入，缺少 4004 时间，无法判定回执后是否仍写入。用户决定不再追查。长文件名和英文换行等未测场景保留在归档记录中。
- **上传回执**。`run_upload` 取消后停止派发新块，已派发写入须等待确认，成功确认后返回 4004，慢写失败保留 4003。未派发写入或会话断开可快速取消。续传按远端实际长度对账，进度事件可能滞后。详见[核心测试规范](.trellis/spec/core/testing.md)。
- **存量缺陷**。`reconnectConfig` 含明文密码随窗格常驻，Swift String 无法保证清零。
- **待处理既有问题**（2026-12-09 两轮 1.3.2 修复的复核中发现；用户 2026-12-09 决定暂不立项，日后再议）：应用启动建会话时 SwiftUI 报 4 次 `Modifying state during view update` 运行时错误（`log show --process Squall` 可见），属契约 10c 一类，来源未定位。已了结两条（2026-12-10）：原 b（缺断线路径端到端测试）已补 `TerminalSessionE2ETests` 的 `test本地会话自行退出只收一条session_closed且close幂等`，只覆盖本地会话——本地 PTY 退出走 `run_pump` 的 EOF 分支，发 `peer_closed` 且 `code` 为 0、不带退出码，SSH 远端 `exit` 的 `normal` 加退出码路径 Swift 层未覆盖；原 d（启动日志 `(Metal) Unable to open mach-O`）经核实与终端渲染无关、不处理——SwiftTerm 的 Metal 渲染默认关闭（`vendor/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalView.swift` 的 `useMetalRenderer`）且 App 从未调用 `setUseMetal`，终端一直用 CoreGraphics，该日志出现在启动建窗时的后台线程，疑似系统框架探测应用包内的默认 Metal 库，无功能影响，原记录「SwiftTerm 走回退渲染」有误。
- **重连与主机确认**。网络阶段超时返回 3002，等待用户确认或交互输入的时间单独计算。Mac 让同一窗格的认证提示优先于重连卡片，Esc 只处理前台聚焦会话的当前提示。Windows 主动拒绝主机时关闭目标会话并停止重试。保存主机密钥按当前跳板或目标写入，失败返回 6002，本次接受仍有效。追加新密钥后保留同算法旧记录，冲突仍需提示。「立即重试」沿用原策略，Windows 仅在等待退避时响应，Mac 的 `retryReconnectNow` 排除正在拨号的状态。Windows 拨号期间取消是否完整释放在途连接仍缺独立实测。
- **Windows 终端和隧道**。隐藏标签宽或高为零时跳过 xterm 适配，防止历史被重排为 2 列 1 行。隧道创建返回前的状态按会话号和隧道号暂存并消费一次，失败时提示原因，终态后不再激活。细节见 `.trellis/spec/windows/react-ui.md`。
- **已知测试噪音（不处理）**：全量 `swift test` 尾部出现两行「凭据模块初始化失败（回退 Keychain 读）: SQLite error 10: disk I/O error」，打印位置落在后续用例（通常是 `test本地会话端到端收发`）执行期间，与该用例无关。来源：`test导入语义_新增还原连接时间更新保留本机` 与 `test快速命令GRDB迁移与文件夹归宿` 用临时目录构造 `BookmarkStore` 并在 `defer` 里删目录，而后台的 `bootstrapSecrets()`（`app/Sources/Squall/Storage/BookmarkStore.swift`）还在跑，随后的写库因目录已不存在而失败。纯测试竞态，生产不受影响；只等 `secretReady` 修不干净（其后 `migrateFromKeychain()` 还会再写一次库），用户 2026-12-10 决定不修，无需排查。
- **2.0.0 暂缓项**。R08 为 Mac 窄窗口下克隆标签标题裁切，D04 为旧数据迁移，C03 为 Windows 本地 PTY 输出竞争，F04 为暂停后同目标写入是否重叠（2.1.0 已修复上传暂停回执过早，验证范围见上文），M02 为 Swift Relay 持有会话（2.1.1 已修复，100 次本地会话均已释放。Rust `graveyard()` 仍保活核心会话）。证据与决定见归档任务第 8、16 至 18 节。T09 在 Windows 实机复现后已按 R04 修复。
- **验收边界**。Windows 补测覆盖双 SSH 窗格隐藏期间输出、主机密钥变更和 L、R、D 三种隧道。虚拟机桥接网络不可用时通过隔离共享目录转发至本机测试服务。外部云主机、真实多跳链、lrzsz/trzsz 实机收发、M5 走查、UI 并排比对及 macOS 13 兼容性仍未全面验证。
<!-- TRELLIS:START -->
# Trellis Instructions

These instructions are for AI assistants working in this project.

This project is managed by Trellis. The working knowledge you need lives under `.trellis/`:

- `.trellis/workflow.md` — development phases, when to create tasks, skill routing
- `.trellis/spec/` — package- and layer-scoped coding guidelines (read before writing code in a given layer)
- `.trellis/workspace/` — per-developer journals and session traces
- `.trellis/tasks/` — active and archived tasks (PRDs, research, jsonl context)

If a Trellis command is available on your platform (e.g. `/trellis:finish-work`, `/trellis:continue`), prefer it over manual steps. Not every platform exposes every command.

If you're using Codex or another agent-capable tool, additional project-scoped helpers may live in:
- `.agents/skills/` — reusable Trellis skills
- `.codex/agents/` — optional custom subagents

Managed by Trellis. Edits outside this block are preserved; edits inside may be overwritten by a future `trellis update`.

<!-- TRELLIS:END -->
