# PROJECT KNOWLEDGE BASE

**Generated:** 2026-10-29（2026-11-09 更新：品牌定名、SFTP 并发修复、git 远程与历史清洗、窗口/管理器交互重做；同日二更：终端命中劫持修复、导入保真、弹窗幂等防连点；2026-11-10：遥测侧栏 TARGET/TREND 全量交付、分屏/标签交互重做）

## OVERVIEW

Project: **Squall**（中文名：疾风终端）— 原生 macOS SSH 终端客户端（替代 参考实现/Electerm，个人自用）

Stack:

- **App 层**：Swift 6.0.3（SwiftUI + AppKit 混排），macOS 13+，SPM executable（非 Xcode 工程）
- **核心层**：Rust 1.98（tokio + russh 0.65 + portable-pty 0.8），C ABI（前缀 `sc_`）经 xcframework 桥接
- **依赖**：SwiftTerm v1.20.0（vendor 快照）、GRDB 7（书签 SQLite）、russh-sftp 3.0.1（M2 已用）
- **契约**：`common/events.schema.json`（事件信封，ver 字段）+ `common/error-codes.md`（错误码分段 0/1xxx~9xxx），两侧共享

## STRUCTURE

```
ssh-client/
├── rust/                  # Cargo workspace（edition 2024）
│   ├── crates/core/       # squall-core：PTY/SSH 会话 + C ABI（staticlib → libsquall_core.a）
│   │   ├── src/ffi.rs     # sc_* 导出（全部经 panic_guard catch_unwind 包裹）
│   │   ├── src/session.rs # Session（双传输：PTY/SSH）+ 回调注册/缓冲/事件
│   │   ├── src/ssh.rs     # 异步建连 + 认证（密码/私钥/agent/2FA）+ known_hosts + 全局 runtime
│   │   ├── src/sftp.rs    # SFTP 子系统（轻量 op + list/upload/download 大任务，task_id 会话内唯一）
│   │   └── include/       # squall_core.h（C ABI 头，契约的一部分）
│   ├── crates/zmodem/     # M4 占位
│   └── crates/trzsz/      # M4 占位
├── common/                # 事件 schema + 错误码表（Rust/Swift 两侧共享契约）
├── app/                   # SwiftPM 包（executable target: Squall）
│   ├── Sources/Squall/
│   │   ├── Core/          # C ABI wrapper（SquallCore.swift）+ L10n（中英字典）
│   │   ├── Session/       # TerminalSession actor（缓冲+订阅冲积压模式）+ SessionStore（TabItem 含 showsSftp）
│   │   ├── AppKit/        # NSViewRepresentable 集成层（SwiftTerm 包装）
│   │   ├── Storage/       # GRDB 书签 + Keychain + SettingsStore + ssh config/快速连接解析
│   │   └── Features/      # Terminal（多标签/连接管理器/SFTP/隧道）、Connect、Settings
│   └── Tests/SquallTests/ # 含 BrandL10nTests（L10n 键改名回归）
├── vendor/SwiftTerm/      # v1.20.0 tag 快照（无 .git；勿用上游 main，需 tools 6.2）
├── app-windows/           # Windows 客户端（Tauri 2 + React + xterm.js，共享 rust/crates/core；打包走 scripts/build-windows.ps1）
│   └── src-tauri/         # Tauri 宿主（Rust）；bundle.targets 为 NSIS（仅 Windows 有效）
├── scripts/
│   ├── build-core.sh      # cargo build --release → xcframework 到 app/Libs/（改 Rust 后必跑）
│   ├── build-app.sh       # release 构建 + 组装 + 动态取签名身份（security find-identity）+ 装 /Applications
│   └── benchmark.sh       # 性能三项（冷启动/空载 RSS/100MB 吞吐）
├── agent_docs/            # 设计方案 v3、实施计划、凭据方案 B、性能回归表（已 gitignore，仅本地）
└── agent_scripts/         # 工具脚本（已 gitignore，仅本地）；tmp/ 为大体积证据包
```

## COMMANDS

| Action | Command |
|--------|---------|
| 构建 Rust 核心 | `./scripts/build-core.sh`（改任何 .rs 后必须重跑，否则 Swift 链接旧符号） |
| 构建 App | `cd app && swift build` |
| 装 App 测试 | `./scripts/build-app.sh`（**验收测试一律用装好的 /Applications 包**；`swift run` 会被单实例锁激活旧进程，测到旧代码） |
| Rust 测试 | `cd rust && cargo test` |
| Rust lint | `cd rust && cargo clippy --all-targets`（零告警是验收线） |
| Swift 测试 | `cd app && swift test`（44 例；Keychain 相关 1 例偶发抖动，重跑即绿） |
| 性能基准 | `./scripts/benchmark.sh`（每里程碑收尾跑一次，抄录进性能回归表） |
| Windows 客户端（本机预览） | `cd app-windows && npm run tauri dev`（macOS 上仅 UI 预览：dev 窗口，不安装） |
| Windows 客户端（正式打包） | `scripts/build-windows.ps1`（需 Windows 机器：`tauri build --target aarch64-pc-windows-msvc --bundles nsis`） |

## GIT 规则

- 本项目禁止使用 `git_stage` / `git_commit` 工具。
- 提交与推送一律使用原生 git 命令：`git add`、`git commit`、`git push`。
- 提交格式仍为 `[FEAT]:中文一句话` / `[FIX]:…` / `[REFACTOR]:…`，无正文无 emoji。
- `git push` 仍需用户明示；未明示不得推送。

## CODING STANDARDS

- **语言纪律**：代码注释与日志一律中文；UI 字符串禁止硬编码，走 `L10n.t(key)`（中英字典在 `Core/L10n.swift`，双语键齐备）
- **品牌纪律**：代码/UI/注释中禁止出现 ANCHOR/anchor/锚点 字眼；内部组件前缀 `Squall*`（SquallButton/SquallModal/SquallDropdown…）；标题栏文案键 `app.brand`/`app.brandSub`（Squall / 疾风终端 / Squall Terminal）
- **Rust**：edition 2024（导出符号用 `#[unsafe(no_mangle)]`）；workspace 级 clippy 全开；测试名可用中文描述
- **Swift**：Swift 5 语言模式（SwiftPM 默认，Swift 6 告警暂容忍）；`TerminalSession` 为 actor，C 回调入口必须 `nonisolated static`
- **提交格式**：`[FEAT]:中文一句话` / `[FIX]:…` / `[REFACTOR]:…`，无正文无 emoji
- **幂等范式**：易连点入口（文件面板、长任务确认钮）统一「disabled 置灰 + guard 兜底」双保险；`SquallButton`/`SquallPrimaryButton` 自带 `disabled`，`ModalButtonRow` 传 `confirmDisabled`；`NSOpenPanel`/`NSSavePanel` 一律窗口 sheet 挂载（`runModal` 嵌套事件循环会重放连点事件，串弹多个面板）
- **FormFieldRow 参数**：`labelWidth`（默认 58）+ `labelAlignment`（默认 .trailing）向后兼容旧页面；设置抽屉走 `drawerField` 助手（120/.leading），新长标签页面照此

## 关键契约（改动前必读）

1. **C ABI 是唯一边界**：Swift 不触碰 Rust 内存；Rust 不回调进 UI。回调内禁止调用任何 `sc_*`（重入禁止）、禁止阻塞；传入指针仅回调期间有效
2. **事件信封**：`{ver, type, payload}`，未知 type 忽略并记日志；变更 schema 必须升 `ver`。`session_closed` 类型在 Rust `emit_event` 中豁免 `is_closed` 抑制（断开通知必须送达）
3. **订阅冲积压模式**：`TerminalSession` 内 `pendingData/pendingEvents` 缓冲订阅前数据，`subscribe*()` 订阅时冲积压。新增消费者必须保持此模式（曾因事件早于订阅被丢导致线上卡死）。注意 `subscribeSftpEvents` 每会话只有**一个订阅槽**（后者顶掉前者）——所以每会话只能有一个 SftpStore
4. **SSH 建连是异步的**：`sc_session_new` 立即返回句柄，连接/认证/交互（host key、2FA）经事件往返（`PendingConfirm` oneshot）。勿改回同步阻塞（曾死锁）
5. **凭据零化**：密码/私钥材料用后 `zeroize`，不落盘不写日志；书签密码只存 Keychain（方案一）
6. **内存回收**：`sc_result/sc_value` 用毕必须 `_free`；`sc_session_close` 幂等，close 后 Session 入墓园保活（句柄悬空保护）
7. **task_id 仅会话内唯一**：Rust `SftpState::next_id` 每会话从 1 起。Swift 侧 `TransferQueue` 匹配必须 `(sessionId, taskId)` 双键（曾因单键撞号：B 会话列目录事件误杀 A 会话下载）。传输冲突「全部应用」批量决策作用域 = 单次派发交互（`SftpViews` 派发入口 `endBatch()` 前后配对；曾永久残留致冲突弹窗全 app 静默跳过）；applyAll+renameTo 不入批量（重命名逐名生成，批量复用同一字面名会同目录互相覆盖）
8. **会话级资源严禁在 body 求值期创建**：`SftpStore` 等含事件订阅的资源只能在按钮/事件回调上下文创建缓存；body 内写 `@State` 缓存会被 SwiftUI 丢弃 → 每次求值重建实例 → 面板漂移回初始路径、事件订阅被顶掉、等待者孤儿化挂死（传输后跳根目录的根因，2026-11-09 修复）
9. **SFTP 请求超时 60s + runtime worker 随 CPU**：russh-sftp 每请求默认 10s 超时，并发建连/事件泵争抢 worker 饥饿超时即传输出错；`ssh.rs` runtime worker=max(CPU,4)，`sftp.rs` `request_timeout_secs=60`。勿改回默认值
10. **SwiftUI 交互三禁**：a) 行内按钮不得嵌套在行 Button 内（内外 action 双触发，编辑按钮曾失效）；b) `onTapGesture(count:2)` 挂 Button 外层会被吞（用 `simultaneousGesture`）；c) 视图插入事务内写 @State 会丢失效通知（草稿装载用 `.task(id:)`，展示值必要时从模型直读兜底）

11. **终端 NSView 命中劫持**：NSViewRepresentable（SwiftTerm）是真实 AppKit 子视图，hitTest 中**先于** SwiftUI overlay 命中（渲染 z 序与命中序不一致）→ 浮层打开时终端必须让出命中：`SquallTerminalView.overlayHitTestGate`，由 `TerminalTabView.floatingLayerActive` 聚合主窗口浮层（设置/管理器/隧道/快速命令/广播/分屏下拉）与终端内模态（host key/2FA/搜索/右键菜单）。**新增浮层必须把状态并进 gate**，否则浮层按钮悬停变色但点击无反应、按住拖动还会拖移窗口+终端文字被拖选（2026-11-09 修复）
12. **导入导出保真**：`exportPayload` 全量装配、`importMerge` 不校验不丢弃（空 host 条目也如实导入；用户口径：导出是啥样导入就应是啥样）。曾因空 host 静默跳过致「文件夹整体消失」。判重键 `host:port:user|authKind` 不含 category（2026-11-09 修复）
13. **遥测采样四律**（2026-11-10，设计见 `agent_docs/2026-11-09-Squall遥测侧栏设计方案.md`）：a) Rust 侧任何 spawn 必须走 `ssh::runtime()` 全局 runtime（裸 `tokio::spawn` 在 FFI 线程无 reactor 直接 panic）；b) exec 通道读毕必须显式 `channel.close()`（russh Channel drop 不保证发 CHANNEL_CLOSE，泄漏通道挂起后续 exec——阿里云第二轮起全挂的根因）；c) 采样循环用 `gen_id_counter` 代际机制复活（只翻 running 标志不重挂任务=永久死亡）；d) telemetry 事件走 `TerminalSession` 专用分发槽（`subscribeTelemetryEvents`，通用事件流单槽被 TerminalTabView 占用）。事件信封 ver=3 三层同步（schema/Rust `emit_event`/Swift `ScEvent.parse` 记日志）
14. **分屏槽位常驻**（2026-11-10）：`TabItem.panes` 是 `PaneSlot`（`session` 可空）；空槽位渲染 `PaneGuideView`（本地终端/连接主机），断线/退出只清空会话回引导页，显式 × 才移除槽位。窗格渲染必须按**会话 id** 常驻（`SplitLayoutView` 算 frame + offset），布局树形变（关窗格/调比例）不得重建其他终端 NSView——旧递归 HSplit/VSplit 会销毁 SwiftTerm 视图，导致另一端内容被清空
15. **窗口拖拽与终端输入**（2026-11-10）：`isMovableByWindowBackground` 必须 false（窗口模式下会抢终端拖选与分隔条拖动，全屏看不出来）；标题栏拖拽由 `WindowDragArea`（`performDrag`）接管。GUI 启动的 app 无 TERM，`new_local` 必须补 `TERM=xterm-256color`，否则本地 zsh 取不到 terminfo，Backspace 只回显空格（字符其实已删）。右键菜单 Esc 关闭用 `NSEvent` 本地监听（SwiftTerm 的 `keyDown` 非 open 不可跨模块覆写）。系统 `Menu` 的 `.borderlessButton` 会把自定义 label 模板化（白字、胶囊丢失），需要外观控制时用普通 Button + 自绘下拉
## WHERE TO LOOK

- **设计真相源**：`agent_docs/2026-10-29-Squall原生macOS-SSH客户端设计方案.md`（v3，含 C ABI 函数表/附录 ABC 功能对照表/决策记录；本地文件，不入库）
- **进度与执行记录**：`agent_docs/2026-10-29-Squall实施计划.md`（M0~M5 代码全部完成；各里程碑真机验收项）
- **凭据方案 B**：`agent_docs/2026-11-04-Squall凭据存储方案B.md`（v2 定稿）
- **契约文件**：`common/events.schema.json`、`common/error-codes.md`、`rust/crates/core/include/squall_core.h`
- **测试范例**：`rust/crates/core/tests/ffi_local.rs`（C 回调 user 指针 + Arc 捕获模式）；`app/Tests/SquallTests/BrandL10nTests.swift`（L10n 键完整性回归范式）

## NOTES

- **进度对齐参考实现（Electerm 5.3.14 换壳）**：功能行为以参考实现为基准（方案 A 口径）；逆向产物在 `agent_scripts/tmp/`（99MB REA 证据包，已 gitignore，勿删勿提交）
- **git 已有远程**：`origin = git@github.com:Nicolas-is-nic/Squall.git`；历史已 filter-branch 清洗（无邮箱/agent 目录，commit hash 已改写）；提交用原生 git 命令；push 需用户明示；`agent_docs/`、`agent_scripts/` 已 gitignore 不入库
- **SwiftTerm 锁死 v1.20.0**：上游 main 需 swift-tools 6.2，本机 Xcode 16.2 只有 6.0
- **改 Rust 后忘跑 build-core.sh** 是最常见翻车点（Swift 链接旧 .a，符号找不到或行为陈旧）
- 大改文件优先整文件重写（write）而非多次锚点替换；小改后立即 build 验证（本项目曾多次锚点替换致结构破损）；python 批量改写后必须 grep 复验 + 编译
- **GUI 调试**：本机 System Events/AX 对 Squall 窗口枚举失灵（环境问题，勿再浪费时间）；自动化鼠标（CGEvent swift 脚本）可用但会扰动焦点。UI 类疑难用「NSLog 诊断 + `log show --process Squall` + 用户复现」闭环，**定位后必须删诊断日志**
- 删除文件用 `trash`（禁 rm）；临时文件放 `agent_scripts/tmp/`（禁 /tmp）
- **解密核对导出文件**：`agent_scripts/tmp/decrypt_export.py <文件> <口令>`（python cryptography，输出条数+分类摘要）。注意 swift 下 CommonCrypto `CCKeyDerivationPBKDF` 结果与标准 PBKDF2 不符（与 RFC 向量/openssl 对拍不一致），勿再用它做密钥推导
- **2026-11-05~09 交互重做**（均已真机验收）：窗口默认 1280×800+一次性抬升；绿钮=原生全屏；管理器单击选中/双击连接/行内编辑；跳板链显示双保险（.task 装载 + displaySlots 草稿直读）；分类下拉+新建分类弹窗；导入三段式（选文件→输口令→校验）；SFTP 每 tab 独立状态 + 面板随 tab 保活 + 并发传输三连环修复（worker 饥饿/撞号/store 重建）
- **2026-11-09 晚 UI 修复轮**（已真机验收）：连接态浮层点击被终端 NSView 吃掉（契约 11）；SFTP 双击手势（simultaneousGesture）；冲突弹窗重命名裸文件名拼回目录+候选名查重+批量决策作用域；设置页两区块 leading 对齐+drawerField（120/.leading）+自绘 placeholder；管理器空态引导+搜索无匹配区分；导入保真（契约 12）；导入导出弹窗幂等防连点（disabled+guard+sheet 挂载）
- **2026-11-10 遥测侧栏**（已真机验收，阿里云+mac-mini 双 Debian）：TARGET 身份 kv+相位圆点+SessionStore 状态链；TREND 内存/CPU 双 tab+sparkline 固定量程；Rust exec 采样通道（契约 13 四律）；三真机 bug 教训：reactor panic/connecting 时序/channel 泄漏；review P0×1（代际复活）+P1×4+P2×8 全吸收；Rust 11 测+Swift 51 测全绿
- **2026-11-10 分屏/交互轮**（已真机验收）：窗格槽位 + 空窗格引导页 + 断线回引导页；tabbar 分屏按钮改自绘药丸/下拉；点击窗格切焦点；预设收缩确认；分隔条拖动只移指示线、松手才提交比例；标签拖动排序 + 右键重命名
- **打包口径**（2026-11-11）：本项目有两套客户端。说「macOS 打包/装包」一律指原生客户端 `./scripts/build-app.sh`（装到 `/Applications/Squall.app`，验收用这个）；`app-windows/` 是 Windows 客户端（Tauri），macOS 上执行 `tauri build --bundles app` 只是临时的 UI 预览产物，**不安装、不算正式包**，正式打包走 `scripts/build-windows.ps1`（NSIS，需 Windows）。两套程序 bundle id 同为 `com.yangming.squall`，勿混淆
- 待办（人工验收）：M1 云主机走查、M3 隧道/跳板真机、M4 lrzsz/trzsz 实收发、M5 走查项、M0-11 快捷键提取、UI 并排比对；review 遗留 P2（L10n 重复键防护、ioreg 换 IOKit、导出弱口令警示）
