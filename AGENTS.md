# Squall 项目说明

**Squall**（疾风终端）：原生 SSH 终端客户端，macOS（Swift 6 / SwiftUI + AppKit，macOS 13+）与 Windows（Tauri 2 + React 19 + xterm.js）共享 Rust 核心（C ABI 前缀 `sc_`）。功能对齐 Electerm 5.3.14。

技术栈、目录结构与实现细节以代码为准；分领域规范见 `.trellis/spec/`（`core` / `macos` / `windows`）及 `guides/`，动手前先读对应层规范。

## COMMANDS

| Action | Command |
|--------|---------|
| 构建 Rust 核心 | `./scripts/build-core.sh`（修改共享核心后在构建 Mac 端前重跑，Windows 宿主改动除外） |
| 构建 App | `cd app && swift build` |
| 装 App 测试 | `./scripts/build-app.sh`（验收一律用 `/Applications/Squall.app`；`swift run` 会被单实例锁激活旧进程） |
| Rust 测试 / lint | `cd rust && cargo test` / `cd rust && cargo clippy --all-targets`（零告警） |
| Swift 测试 | `cd app && swift test`（先隔离数据目录、偏好域与凭据，见「CODING STANDARDS」单测隔离） |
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
- **单测隔离**：落盘的 Store 必须让文件或目录路径可注入，测试一律指向临时目录并在结束后清理，禁止用默认真实路径构造（曾因直写真实传输历史目录导致全量测试清空用户数据）。

## 版本与方案文档

- **版本号每轮必问**：每轮新需求开工前先确认版本号，确认后才写方案、改代码。
- **两端版本一致**：macOS 真相源 = `scripts/build-app.sh` 的 `CFBundleShortVersionString` + `Core/L10n.swift` 的 `rail.foot`；Windows = `package.json`、`package-lock.json`（2 处）、`src-tauri/Cargo.toml`（`Cargo.lock` 随 cargo 更新）、`tauri.conf.json`、`src/RailView.tsx` 页脚。`rust/Cargo.toml` 是 crate 版本，不随产品版本改。
- **跨端闭环**：一端改完，另一端在对应方案文档的同步清单里逐条回填「已同步」；只改代码不留记录视为未完成。

## 关键契约（改动前必读）

1. **C ABI 是唯一边界**：Swift 不触碰 Rust 内存；Rust 不回调进 UI。回调内禁止调用 `sc_*`、禁止阻塞；传入指针仅回调期间有效。
2. **事件信封**：`{ver, type, payload}`，未知 type 忽略并记日志；改 schema 必须升 `ver`（当前 5，`ver` 只在 `rust/crates/core/src/diagnostic.rs` 定义，宿主不得另存常量）。正式 `session_closed` 仅在 SSH 建连 `reason=error` 时带 `diagnostic`；`reason=normal` 表远端主动退出、不重连。断开通知由 `emit_closed_once` 保证只发一次且豁免 `is_closed` 抑制；**重试判定只看 `reason` 与 `code`**，不得由诊断对象决定。
3. **订阅冲积压**：`TerminalSession` 缓冲订阅前数据，`subscribe*()` 订阅时冲积压；新增消费者必须保持此模式。`subscribeSftpEvents` 每会话只有一个订阅槽，故每会话只能有一个 SftpStore。
4. **SSH 建连异步**：`sc_session_new` 立即返回句柄，连接/认证/host key/2FA 经事件往返；勿改回同步阻塞（曾死锁）。
5. **凭据处理**：密码和私钥材料用后 `zeroize`，明文禁止落盘或写入日志；书签凭据经共享核心加密。
6. **内存回收**：`sc_result/sc_value` 用毕必须 `_free`；`sc_session_close` 幂等，close 后 Session 入墓园保活。
7. **task_id 仅会话内唯一**：队列匹配必须 `(sessionId, taskId)` 双键（曾单键撞号误杀）；冲突「全部应用」作用域 = 单次派发交互，applyAll 不作用于 renameTo。
8. **会话级资源禁止在 body 求值期创建**：`SftpStore` 等只能在按钮/事件回调里创建缓存；body 内 `@State` 缓存会被 SwiftUI 丢弃，导致面板漂移、订阅被顶掉、等待者挂死。
9. **SFTP 超时与 runtime**：`request_timeout_secs=60`，`ssh.rs` worker=max(CPU,4)；勿改回默认值（曾因请求超时误判传输出错）。
10. **SwiftUI 交互三禁**：a) 行内按钮不得嵌套在行 Button 内；b) `onTapGesture(count:2)` 挂 Button 外层会被吞，用 `simultaneousGesture`；c) 视图插入事务内写 `@State` 会丢失通知，用 `.task(id:)`。
11. **终端 NSView 命中劫持**：SwiftTerm 是真实 AppKit 子视图，hitTest 先于 SwiftUI overlay。浮层打开时终端必须让出命中（`SquallTerminalView.overlayHitTestGate`，由 `TerminalTabView.floatingLayerActive` 聚合）；新增浮层必须并入 gate。窗口级浮层可用 hover 驱动。
12. **导入导出保真**：`exportPayload` 全量装配、`importMerge` 不校验不丢弃（含空 host 条目）；判重键不含 category。
13. **遥测采样四律**：a) Rust 侧 spawn 必须走 `ssh::runtime()`；b) exec 通道读毕显式 `channel.close()`；c) 采样循环用代际机制复活；d) telemetry 走专用分发槽；事件信封 `ver` 三层同步。
14. **分屏槽位常驻**：`TabItem.panes` 是 `PaneSlot`（session 可空），空槽渲染引导页，断线只清会话；窗格按会话 id 常驻，布局形变不得重建其他终端 NSView。
15. **窗口拖拽与终端输入**：`isMovableByWindowBackground` 必须 false，标题栏用 `WindowDragArea`；无 TERM 的本地会话 `new_local` 必须补 `TERM=xterm-256color`；右键菜单 Esc 用 `NSEvent` 本地监听；需要外观的系统 `Menu` 用普通 Button 自绘。
16. **Windows 原生拖放互斥**：`dragDropEnabled=true` 后 HTML5 dragstart/dataTransfer 全部失效，页内拖拽必须 pointer 自实现；改回 false 则外部拖入失效。
17. **Windows 窗格模型**：`Tab.panes` + `split` 布局树 + `focusedPane`；SFTP/遥测/隧道/广播按聚焦窗格取 sessionId；渲染稳定键 = `PaneSlot.id`；`useTransferQueue` 为窗口级单例，doneCache 键必须 `${sessionId}:${taskId}`。
18. **核心 Arc 版接口**：Tauri 宿主直接调 `xfer::{zmodem_send_shared,trzsz_send_shared,cancel}` 与 `tunnel::{tunnel_new_shared,tunnel_close_shared}`；改动必须 `cargo test` + 两端各验一次，FFI 行为不得变。
19. **传输队列**：窗口级 `TransferQueue` 串行调度，条目自带归属会话（禁用「最后入队的会话」）；`cancel` 与 `finish` 未命中时都必须驱动 `pump()`；会话断开必须结束 sftp/xfer/tunnel/telemetry 旁路事件流，让 `pumpEvents` 退出并 `dropSession`；下载冲突弹窗不得依赖远端 `stat`（大小用列表值）。
20. **传输浮窗清单卡（两端一致）**：表头计数 + 最多 3 行 + 排队汇总行；完成/失败停留 4 秒后清扫，主动取消（4004）不停留直接移除；暂停保留 `taskId` 直到 4004 回执（期间「继续」置灰防续传双写），`pause()` 额外起 1s 兜底泵；30s 未回执只把文案切成「停止中（网络阻塞）」，不得强清 `taskId`（上传按内存 offset 追加写，会远端重复字节）；Windows `TransferFloat` 的 `items` 必须传 `visibleItems`。
21. **分屏几何单一来源**：窗格与分隔条矩形只由 `SplitLayoutMath`（`panes`/`divisions`）推导，真实布局、收缩标记、预设缩略图共用同一算法；分隔栏拖动用 `.global` 坐标 + 绝对位置换算，命中区固定、只移动指示线；拖动期间不写布局树、不触发 SIGWINCH。
22. **断线重连与检测**：建连配置存窗格级 `PaneSlot.reconnectConfig`，`init` 必须真正赋值；重连成功只能由 `session_opened` 确认，禁止以 `start()` 返回当成功；每次失败尝试先 `close()` 旧会话；`reason=normal`（远端 ExitStatus）与认证失败 2001 都不重连；keepalive 默认 10s×3，两端设置页默认值必须一致；探针 2 次无应答发 `session_unstable`、达上限判死；重连覆盖层挂窗格容器层（键=槽位 id）并并入 `overlayHitTestGate`。
    - **SSH 主动登出**由 `Session::attach_ssh` 根据通道消息判定。若 EOF 先于 `ExitStatus` 到达，从首次 EOF 起最多等 3 秒，重复 EOF 不延期。退出码先到时继续接收末尾输出。两者齐备即按 `normal` 结束，保留原退出码（含非零值）。通道关闭、消息流结束或超时时仍无退出码，沿用 `peer_closed/0`。显式关闭和保活判死无需等满 3 秒。
    - 不解析 `logout`、`exit` 等输入来判断登出。改动读泵时运行 `ssh::lifecycle_tests`，覆盖两种消息顺序、缺失退出码和关闭竞争，详见 `.trellis/spec/core/ffi-and-session.md`。
23. **外部编辑器**：远端文件下载到 `~/Library/Application Support/Squall/editor-staging/<sessionId>/<完整远端路径对应隔离目录>/<安全文件名>`；回传用独立快照，上传或暂停期间禁止放弃草稿；基线用下载前那次 `stat` 的 `(size, mtime)`，不得用文件列表值；`TransferQueue.enqueue` 的 `onFinish` 必须在 `finish`/`cancel`/`cancelQueued`/`dropSession` 四条路径都回调（暂停 4004 不算完成）；回传前再 `stat` 比对，不一致走「覆盖/另存副本/放弃」；放弃修改用 `NSWorkspace.recycle`，禁止手拼 `~/.Trash`；单文件上限 20MB；启动清空 staging 根、会话结束删该会话目录；冲突续体在会话结束前必须 resume。
24. **Windows 同步防坑（基础）**：a) 核心主动 `close_session` 不发 `session_closed`（SSH 分支 `pump.abort()`），依赖该事件的清理必须双挂点：App 级 `session_closed` 监听 + `TerminalPane` 卸载清理；b) Tauri 同步命令在主线程执行，长命令（进程 spawn、PowerShell）必须 `async fn` + `spawn_blocking`；c) 暂存路径镜像用百分号转义（`ExternalEdit.ts` 的 `encodeSegment`，`%` 亦转义 + 截断附哈希），简单替换 `_` 会让 `a:b` 与 `a_b` 撞暂存；d) 冲突弹窗续体存模块级注册表，`SftpPanel` 卸载不得 resolve，只有会话结束按「中止」收尾；e) 重连状态机在 `TerminalPane` 组件内，沿窗格 `clientKey` 路由；Windows 图标从 Mac `app/Assets/AppIcon.icns` 提取生成，不用 Tauri 默认图标。
25. **Mac 快速命令侧栏与 RECENT 回填**
    - 工具栏 `>_` 位于分屏与主题之间，首页和 SFTP 禁用；换标签或关闭侧栏后复位当前窗格，同标签 SFTP 往返保留范围；侧栏 300 pt 停靠挤压终端（不进 `TabItem.layout`）。
    - **25c** 确认层并入 `floatingLayerActive`，与既有浮层互斥；`SplitCloseMarks` 红斜线=收缩删除、绿色无斜线=克隆；`trailingInset` 扣除实际可见侧栏宽度。
    - **25f** RECENT 回填只挂 `markConnected`，首连和重连均以 `session_opened` 为准，用 `PaneSlot.bookmarkID` 跨重连识别；快速命令与书签共用 `BookmarkStore.database`，旧 `quickCommands` 偏好迁移失败保留重试。
    - **25h** 侧栏用 `sendToFocused`/`sendBroadcastToConnected`，只向当前标签已连接目标发送，按 `appendNL` 追加一次 LF；`BroadcastInputSheet` 预拼 LF 后交 `broadcastToPanes`；发送区/勾选框/操作钮用平级 Button，行容器不挂手势；弹窗挂窗口级 overlay。
26. **Windows 快速命令与 RECENT 回填**
    - **26a** serde `rename_all="camelCase"` 会把 `append_nl` 转成 `appendNl`，必须显式 `#[serde(rename = "appendNL")]`；含连续大写缩写的字段都要加 `serde_json::to_value` 键名快照断言。
    - 侧栏用 `.content-row` 的 `flex: 0 0 300px` 挤压终端，不进 `SplitLayout`/`layoutPanes`；`.panes` 定位只由 `.content-row .panes` 控制；`quickScopeTabId` 将广播范围绑定到当前标签。
    - **26d** 命令编辑、文件夹命名、删除文件夹和 `BroadcastSheet` 挂 App 根层，`.qcmd-dialog-backdrop` z-index 230；收缩与克隆确认同为 220 且互斥，`sessionId === null` 禁用克隆；克隆 `hopCount` 用 `hopCountOf(bookmarks, bookmarkId)` 复算。
    - RECENT 回填挂 `TerminalPane` 的 `session_opened`；`quick_commands.json` 存 `{commands, folders}`，删除文件夹清空 `folder_id` 并保留命令；旧 `quickCommands` 迁移全部成功才删除；展开态用 `quickCmdExpandedFolders`。
    - `sendQuickCommand` 只向当前标签已连接目标发送，发送前复核快照；独立右键 `broadcastToTab` 面向当前标签已有会话号的窗格；两个入口由 `enterBytes` 按目标选择本地 CR 或 SSH LF；勾选框命中区 20×20、视觉 12×12。
27. **资源加载与可分发性（Mac）**：Release 禁止使用 `Bundle.module`（accessor 只认 `.app` 根目录 bundle 与构建机绝对路径），正解是 `Bundle.main.resourceURL` 定位资源 bundle（如 `FontAssets.resourceBundle`），仅 `#if DEBUG` 回落 `Bundle.module`，Release 缺资源只 NSLog 不 fatal；新增 SPM 资源必须走同一入口；项目目录改名/迁移后必须清空 `app/.build` 全量重建；`.bundle` 不可放 `.app` 根目录（`codesign --strict` 会报 unsealed contents）；当前包用 Apple Development 证书签名（未公证），分发他人需手动放行 Gatekeeper。
28. **SwiftUI 命中区与挤压布局（Mac）**：a) 自定义按钮命中区必须显式 `.contentShape(Rectangle())`，否则 padding 空白不响应；b) 「挤压式侧栏」用 `HStack { GeometryReader; 固定宽侧栏 }` 时主区必须显式 `.frame(maxWidth: .infinity, maxHeight: .infinity)`，侧栏 `.fixedSize` + `.layoutPriority(1)`，验收看 `tput cols` 变化；c) 终端加 `trailingHitInset`，命中点落在右边缘侧栏宽度内让出；d) 命中问题用「按钮 action + AppKit hitTest + 窗口 NSEvent 监控」三处 NSLog 分层诊断，定位后删除全部临时日志。
29. **Windows 1.3.1 同步防坑**：a) 层级缩进三参数互相咬合（子命令 `margin-left: 32px` + 行内 `padding-left: 8px`；文件夹名 x=26px；竖线 `left: 14px`），改任一值需重算；b) 自绘下拉 `SquallDropdown` 浮层必须 `position: absolute` + `max-height: 220px` 内部滚动（`.modal` 带 `overflow: auto` 会裁剪），关闭语义与 Mac 一致（选中即关/再点触发器收起，不做外部点击关闭与 Esc 分级）；c) 同名文件夹消歧用 `folderDropdownOptions`（第 2 个起 ` (N)`），value 用文件夹 id、根级为空串；d) Windows 全屏已暂停（Tauri 2.12.5 + tao 0.37.2 的 `setFullscreen(true)` 不生效，F11 被 WebView2 浏览器加速键消费）；后续重启从 Rust Win32（`SetWindowLongW` + `SetWindowPos` + `WINDOWPLACEMENT`）入手，不要再试 `setFullscreen`；e) 将来实现全屏必须同时隐藏应用内 `.titlebar` 并提供可见退出入口；f) Mac 的侧栏挤压、按钮命中区、终端抢命中三条结论在 Windows 不存在，不要照搬 `trailingHitInset` 或 `contentShape`。
30. **SSH 连接测试与建连诊断**：a) 测试走独立请求（Rust `ssh_test::SshTest`、Mac `sc_ssh_test_*`、Windows `start_ssh_test`），目标身份认证通过即断开，不申请终端通道，不进正式会话表和 `graveyard()`，不写书签、凭据、`known_hosts` 和最近连接；b) 握手中途取消：`russh::client::connect_stream` 返回句柄前已启动驱动任务，丢弃等待的 Future 不释放连接；直连、首跳、代理流和每级 `channel.into_stream()` 都必须包 `CancellableStream`，停止时唤醒在途读写并返回非 `Interrupted` 的 I/O 错误；c) 测试提示带 `request_id` 和请求内递增 `prompt_id`；应答在同一临界区核对请求、提示号、类型和回答数量后才取走等待者，零问题时 `answer([])` 有效；两端按递增提示号丢弃旧提示；d) 正式事件、测试通道和 Windows 宿主本地装配失败信封都调用 `event_envelope`；`message` 对 2xxx 保留核心固定文案，其余只放安全说明，不拼接库/系统/远端原文；Windows 关闭日志只记录会话号、原因白名单和错误码；e) 测试凭据：`SshAuth` 析构时零化，Windows 配置和口令用 `Zeroizing` 包裹，Mac 经 `BookmarkStore.testCredential(for:)` 区分已读/未保存/加载中/读取失败；读取失败拨号前返回 `credential_read`，保留 7001、7002；f) 验证入口 `rust/crates/core/tests/ffi_ssh_test.rs`；设 `SQUALL_VERIFY_SCHEMA=1` 输出全部信封供 `jsonschema` 校验；Agent 测试不得修改进程环境变量 `SSH_AUTH_SOCK`，用 `cfg(test)` 的 `ssh::TEST_AGENT_PATH` 注入套接字路径。

## WHERE TO LOOK

- **设计真相源**：`agent_docs/2026-10-29-Squall原生macOS-SSH客户端设计方案.md`（v3，C ABI 函数表/功能对照/决策记录）
- **凭据方案 B**：`agent_docs/2026-11-04-Squall凭据存储方案B.md`
- **分领域规范**：`.trellis/spec/core/`、`.trellis/spec/macos/`、`.trellis/spec/windows/`、`.trellis/spec/guides/`
- **契约文件**：`common/events.schema.json`、`common/error-codes.md`、`rust/crates/core/include/squall_core.h`
- **测试范式**：`rust/crates/core/tests/ffi_local.rs`、`app/Tests/SquallTests/BrandL10nTests.swift`
- **历史方案与执行记录**：`agent_docs/archive/`、`.trellis/tasks/archive/`（按版本号或日期查找）

## NOTES

- 修改 `rust/` 共享核心后，构建 Mac 端前必须重跑 `./scripts/build-core.sh`，避免 Swift 链接旧 `.a`。仅修改 Windows 宿主时无需运行。
- 大改文件优先整文件重写，批量改写后必须 grep 复验。Windows 端遵循上文的 GitHub Actions 构建规则。
- GUI 调试：AX/System Events 对 Squall 失灵；用「NSLog + `log show --process Squall` + 用户复现」，定位后删诊断日志。
- 删除文件用 `trash`；临时文件放 `agent_scripts/tmp/`。
- SwiftTerm 锁定 `v1.20.0`，勿换 `vendor/SwiftTerm/`。若默认构建因缺少 Metal Toolchain 在 `Shaders.metal` 处失败，依赖已就绪时可给 `swift build` 或 `swift test` 加 `--build-system native --disable-automatic-resolution`。安装仍走 `./scripts/build-app.sh`，该脚本默认不带这两个参数。
- 导出解密核对：`agent_scripts/decrypt_export.py`；CommonCrypto 的 PBKDF2 与标准/openssl 不一致，勿用于密钥推导。
- 打包口径：macOS 用 `./scripts/build-app.sh`（装 `/Applications`）；分发用 `./scripts/build-dmg.sh`（仅 Apple Silicon，签名未公证，接收方首次需右键→打开）；Windows 仅由 GitHub Actions 构建和打包。两端 bundle id 同为 `com.yangming.squall`。
- Windows 分发：NSIS 包未做代码签名，Chrome 会按 Safe Browsing 拦截未签名 exe；放行用 `chrome://downloads` 保留、换 Edge 或命令行下载。CI 成本：`windows-arm64.yml` 仅手动与 tag 触发，额度 $12/月。
- 已知测试噪音：全量 `swift test` 尾部可能打印两行「凭据模块初始化失败（回退 Keychain 读）: SQLite error 10: disk I/O error」，来源是测试临时目录与后台 `bootstrapSecrets()` 竞态，生产无影响，不处理。
- 存量缺陷：`reconnectConfig` 含明文密码随窗格常驻，Swift String 无法保证清零。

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
