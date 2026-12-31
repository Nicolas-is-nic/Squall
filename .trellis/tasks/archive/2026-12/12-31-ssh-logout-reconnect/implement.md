# 2.4.1 实施与验证计划

## 开发前

- [x] 用户已批准计划及分工。`magpie/codex/gpt-6.1-sol` 以 `high` 编写回环测试，主模型负责修复、审查和验收。
- [x] 已校验任务上下文并执行 `task.py start`。初始工作区只有任务目录未跟踪。系统工具提示 Xcode 许可尚未接受，Git 和 Rust 检查按进程使用独立的 Command Line Tools。
- [x] 使用现有依赖，在 `agent_scripts/tmp/` 下单独隔离测试临时目录，不连接用户主机，不使用真实凭据。

## 实施顺序

1. [x] 扩展 `rust/crates/core/src/ssh.rs` 的进程内 SSH 测试服务。旧实现先发退出码的对照通过，先发 EOF、退出码 7、最后关闭的用例失败。子代理和主模型各复现一次，实际为 `peer_closed/0`，预期为 `normal/7`。
2. [x] 修改 `rust/crates/core/src/session.rs` 的 `Session::attach_ssh`，对首次 EOF 后缺少退出码的情况设置固定 3 秒截止时间。保留本地 PTY、保活、清理和两端重连策略。
3. [x] 核心回归矩阵通过。使用测试专用通知同步首次和重复 EOF，客户端在确认收到 EOF 后再触发服务端的下一步。平台实测范围见下文。
4. [x] 同步产品版本 2.4.1。macOS 更新 `scripts/build-app.sh`、`app/Sources/Squall/Core/L10n.swift` 的两处 `rail.foot`。Windows 更新 `app-windows/` 下的 `package.json`、`package-lock.json` 两处、`src-tauri/Cargo.toml`、`src-tauri/tauri.conf.json`、`src/RailView.tsx`。宿主 `Cargo.lock` 随允许的 Cargo 流程更新，未改 `rust/Cargo.toml` 的 crate 版本。
5. [x] 主模型已核对改动范围、两端触发条件、版本及验证结果，并回填 [跨端同步清单](design.md#跨端同步清单)。

## 回归矩阵

| 需求 | 输入或操作 | 预期 |
| --- | --- | --- |
| R1、R4 | 退出码 7、末尾数据、EOF、Close | 末尾数据完整，仅一次 `normal/7` |
| R1、R4 | EOF 先到，随后立即或分批收到退出码 0 或 7 | EOF 本身不发终态，收到退出码立即正常结束，即使 Close 尚未到达也不等满 3 秒 |
| R1、R2 | 退出码后直接关闭，或无退出码直接关闭、流结束 | 前者正常，后者立即 `peer_closed/0` |
| R2 | 只发 EOF 且连接健康，再发重复 EOF | 不延长首次 3 秒期限，到期一次 `peer_closed/0`，不无限等待 |
| R2、R3 | EOF 后先关闭或断流，信号终止无退出码 | 关闭或流结束时立即按异常处理，不伪造退出码 |
| R3、R4 | 等待中显式关闭，或保活先判死 | 显式关闭后无迟到回调。保活先判死仍为 `peer_closed/3003`，无第二个终态 |
| R3、R4 | 对照网络中断及重连开关 | 开启时符合条件的断线仍重连，关闭时不重连。核对传输释放和其他窗格不受影响 |
| R5 | 比对两端产品版本及页脚 | 均为 2.4.1，构建和实测状态分列 |

## 验证入口

获准开发与测试后，先在 `rust/` 执行专项用例，修复后复跑并执行全量检查。先确认临时目录和凭据隔离，不运行真实主机用例。

```bash
cargo test --locked -p squall-core ssh::lifecycle_tests
cargo test --locked -p squall-core session::lifecycle_tests
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
```

- macOS 在项目根目录重新运行 `./scripts/build-core.sh`，再在 `app/` 中执行 `swift build`。隔离数据目录、偏好域及凭据后，使用 `swift test --filter PrivateKeyAuthTests` 等已有测试核对正常退出与网络重试。安装验收使用 `/Applications/Squall.app`，安装与连接操作须在确认的范围内。使用隔离的 SSH 环境分别执行 `exit` 和 `logout`，对照真实中断。不能用本地 PTY 测试替代 SSH 验收。
- Windows 仅静态核对 `src-tauri/src/session_hub.rs`、`src/TerminalPane.tsx`、`src/SshSessionEvents.ts` 与 `tests/sshKeyAuth.test.mjs`。本地不恢复依赖、不构建、不运行宿主测试。构建和运行验收待授权的 GitHub Actions 与 Windows 环境验证，未验证的项目保持待验证。

## 本次验证结果

- Rust 使用 `--offline --locked` 和隔离目录。全工作区 154 项通过、0 项失败。基准和真实主机用例各忽略 1 项。SSH 生命周期 15 项及会话生命周期 7 项均通过。`cargo clippy --offline --locked --all-targets -- -D warnings` 通过。
- 同一反序用例修复后只收到一次 `normal/7`。退出码 0 分批到达且不再发送 Close 时也立即结束。普通及扩展尾部输出完整。重复 EOF 未重置截止时间。无退出状态的关闭、断流和信号退出均仍为 `peer_closed/0`。保活先判死为 `peer_closed/3003`。等待时显式关闭会释放会话，无迟到事件。
- macOS 在用户处理 Xcode 许可后重新执行 `./scripts/build-core.sh` 成功。默认 Swift 构建在 SwiftTerm 着色器编译阶段因缺少 Metal Toolchain 受阻，未安装组件。使用 Xcode 的 `swift build --build-system native --disable-automatic-resolution` 成功，使用相同构建参数执行隔离的 `swift test` 并限定 `PrivateKeyAuthTests`，6 项通过。Rust Release、正式 XCFramework 及 Swift 调试构建使用的静态库 SHA-256 一致。调试可执行文件包含 `Squall v2.4.1`。
- Windows 已静态核对 `session_hub.rs`、`TerminalPane.tsx`、`SshSessionEvents.ts` 和 `sshKeyAuth.test.mjs`。未执行 Windows 构建、测试、打包或工作流。未手改宿主 `Cargo.lock`，其中产品版本仍为 2.4.0。
- 经用户确认，使用 `./scripts/build-app.sh` 构建、签名并安装到 `/Applications/Squall.app`。本次仅在打包进程为 SwiftPM 指定 `--build-system native --disable-automatic-resolution`。安装版本为 2.4.1，严格签名核验通过，安装文件与 Release 可执行文件的 arm64 UUID 相同，Release 链接库与 Rust 产物 SHA-256 一致。安装时保留了正在运行的 2.4.0 进程，完全退出并重启后生效。
- 用户反馈 macOS 2.4.1 实机测试中暂未再遇到 SSH 主动登出后自动重连的问题。自动化测试使用回环服务端，未连接用户服务器。真实断网、多窗格和 Windows 运行验收仍待验证。
