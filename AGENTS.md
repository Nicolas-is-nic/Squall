# PROJECT KNOWLEDGE BASE

**Generated:** 2026-10-29

## OVERVIEW

Project: **Squall** — 原生 macOS SSH 终端客户端（替代 ANCHOR/Electerm，个人自用）

Stack:

- **App 层**：Swift 6.0.3（SwiftUI + AppKit 混排），macOS 13+，SPM executable（非 Xcode 工程）
- **核心层**：Rust 1.98（tokio + russh 0.65 + portable-pty 0.8），C ABI（前缀 `sc_`）经 xcframework 桥接
- **依赖**：SwiftTerm v1.20.0（vendor 快照）、GRDB 7（书签 SQLite）、russh-sftp 3.0.1（M2 待用）
- **契约**：`common/events.schema.json`（事件信封，ver 字段）+ `common/error-codes.md`（错误码分段 0/1xxx~9xxx），两侧共享

## STRUCTURE

```
ssh-client/
├── rust/                  # Cargo workspace（edition 2024）
│   ├── crates/core/       # squall-core：PTY/SSH 会话 + C ABI（staticlib → libsquall_core.a）
│   │   ├── src/ffi.rs     # sc_* 导出（全部经 panic_guard catch_unwind 包裹）
│   │   ├── src/session.rs # Session（双传输：PTY/SSH）+ 回调注册/缓冲/事件
│   │   ├── src/ssh.rs     # 异步建连 + 认证（密码/私钥/agent/2FA）+ known_hosts
│   │   └── include/       # squall_core.h（C ABI 头，契约的一部分）
│   ├── crates/zmodem/     # M4 占位
│   └── crates/trzsz/      # M4 占位
├── common/                # 事件 schema + 错误码表（Rust/Swift 两侧共享契约）
├── app/                   # SwiftPM 包（executable target: Squall）
│   ├── Sources/Squall/
│   │   ├── Core/          # C ABI wrapper（SquallCore.swift）+ L10n（中英字典）
│   │   ├── Session/       # TerminalSession actor（缓冲+订阅冲积压模式）+ SessionStore
│   │   ├── AppKit/        # NSViewRepresentable 集成层（SwiftTerm 包装）
│   │   ├── Storage/       # GRDB 书签 + Keychain + SettingsStore + ssh config/快速连接解析
│   │   └── Features/      # Terminal（多标签/连接表单/交互弹层）、Bookmarks、Settings
│   └── Tests/SquallTests/
├── vendor/SwiftTerm/      # v1.20.0 tag 快照（无 .git；勿用上游 main，需 tools 6.2）
├── scripts/
│   ├── build-core.sh      # cargo build --release → xcframework 到 app/Libs/（改 Rust 后必跑）
│   └── benchmark.sh       # 性能三项（冷启动/空载 RSS/100MB 吞吐）
├── agent_docs/            # 设计方案 v3、实施计划（含执行记录）、性能回归表
└── agent_scripts/         # 逆向工具（asar_list.js/asar_extract.js）；tmp/ 为大体积证据包
```

## COMMANDS

| Action | Command |
|--------|---------|
| 构建 Rust 核心 | `./scripts/build-core.sh`（改任何 .rs 后必须重跑，否则 Swift 链接旧符号） |
| 构建 App | `cd app && swift build` |
| 运行 App | `cd app && swift run` |
| Rust 测试 | `cd rust && cargo test` |
| Rust lint | `cd rust && cargo clippy --all-targets`（零告警是验收线） |
| Swift 测试 | `cd app && swift test` |
| 性能基准 | `./scripts/benchmark.sh`（每里程碑收尾跑一次，抄录进性能回归表） |

## CODING STANDARDS

- **语言纪律**：代码注释与日志一律中文；UI 字符串禁止硬编码，走 `L10n.t(key)`（中英字典在 `Core/L10n.swift`，双语键齐备）
- **Rust**：edition 2024（导出符号用 `#[unsafe(no_mangle)]`）；workspace 级 clippy 全开；测试名可用中文描述
- **Swift**：Swift 5 语言模式（SwiftPM 默认，Swift 6 告警暂容忍）；`TerminalSession` 为 actor，C 回调入口必须 `nonisolated static`
- **提交格式**：`[FEAT]:中文一句话` / `[FIX]:…` / `[REFACTOR]:…`，无正文无 emoji

## 关键契约（改动前必读）

1. **C ABI 是唯一边界**：Swift 不触碰 Rust 内存；Rust 不回调进 UI。回调内禁止调用任何 `sc_*`（重入禁止）、禁止阻塞；传入指针仅回调期间有效
2. **事件信封**：`{ver, type, payload}`，未知 type 忽略并记日志；变更 schema 必须升 `ver`。`session_closed` 类型在 Rust `emit_event` 中豁免 `is_closed` 抑制（断开通知必须送达）
3. **订阅冲积压模式**：`TerminalSession` 内 `pendingData/pendingEvents` 缓冲订阅前数据，`subscribeData()/subscribeEvents()` 订阅时冲积压。新增消费者必须保持此模式（曾因事件早于订阅被丢导致线上卡死）
4. **SSH 建连是异步的**：`sc_session_new` 立即返回句柄，连接/认证/交互（host key、2FA）经事件往返（`PendingConfirm` oneshot）。勿改回同步阻塞（曾死锁）
5. **凭据零化**：密码/私钥材料用后 `zeroize`，不落盘不写日志；书签密码只存 Keychain（方案一）
6. **内存回收**：`sc_result/sc_value` 用毕必须 `_free`；`sc_session_close` 幂等，close 后 Session 入墓园保活（句柄悬空保护）

## WHERE TO LOOK

- **设计真相源**：`agent_docs/2026-10-29-Squall原生macOS-SSH客户端设计方案.md`（v3，含 C ABI 函数表/附录 ABC 功能对照表/决策记录）
- **进度与执行记录**：`agent_docs/2026-10-29-Squall实施计划.md`（M0 完成、M1 代码完成待真机验收、M2 SFTP 代码完成待真机验收、UI 复刻 ANCHOR 完成）
- **契约文件**：`common/events.schema.json`、`common/error-codes.md`、`rust/crates/core/include/squall_core.h`
- **测试范例**：`rust/crates/core/tests/ffi_local.rs`（C 回调 user 指针 + Arc 捕获模式）

## NOTES

- **进度对齐 ANCHOR（Electerm 5.3.14 换壳）**：功能行为以它为基准（方案 A 口径）；逆向产物在 `agent_scripts/tmp/`（99MB REA 证据包，已 gitignore，勿删勿提交）
- **SwiftTerm 锁死 v1.20.0**：上游 main 需 swift-tools 6.2，本机 Xcode 16.2 只有 6.0
- **改 Rust 后忘跑 build-core.sh** 是最常见翻车点（Swift 链接旧 .a，符号找不到或行为陈旧）
- 大改文件优先整文件重写（write）而非多次锚点替换；小改后立即 build 验证（本项目曾多次锚点替换致结构破损）
- git 为纯本地仓库（无远程）；提交用原生 git 命令（用户已授权，git-helper 工具不适配无远程场景）；push 需用户明示
- 删除文件用 `trash`（禁 rm）；临时文件放 `agent_scripts/tmp/`（禁 /tmp）
- 待办：M1 真机验收（云主机连接走查）、M0-11 快捷键实机提取、M2 真机验收（SFTP 对云主机：列表/传输/冲突/权限）、UI 复刻与 ANCHOR 并排比对
