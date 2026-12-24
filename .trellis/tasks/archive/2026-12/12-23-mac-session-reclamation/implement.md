# 2.1.1 Mac 会话回收执行计划

方案 A 和追加的本地 PTY 收尾修复均已实施，专项测试已通过，结果见第 6 节。

## 1. 确认基线和验证环境

- [x] 核对 `0ff1790` 与实施时工作树的差异，确认 Mac 链接的核心与回调关闭契约一致。核查 `app/Sources/Squall/Session/TerminalSession.swift` 和两个回调入口。
- [x] 按 `.trellis/spec/macos/storage.md` 和 2.0.0 归档任务 `12-19-squall-2-0-0-project-review/implement.md` 第 14.2 节准备隔离环境。临时数据限于 `agent_scripts/tmp/`。隔离数据目录、偏好域、凭据和 shell 启动文件，检查 `ZDOTDIR` 及本地命令实际继承的环境。独立构建目录不能隔离标准偏好。
- [x] 新用例优先使用 `/bin/cat` 或非交互 `/bin/sh`。不读取用户书签，不使用真实远端、凭据或传输历史。测试范围以批准的清单为准。

## 2. 建立释放证据

- [x] M02-1。在 `app/Tests/SquallTests/` 增加 `SessionReclamationTests`。对会话及其私有 Relay 各持有一个弱引用，必要时在 `#if DEBUG` 内提供只供测试使用的观察入口。先证明两者在运行中都存在，再由独立作用域创建、关闭并退出，观察者不得持有被测对象。
- [x] 在修复前用一例已完成回调注册的真实本地会话确认残留。等待有上限，超时时报告仍存活的对象，区分消费者未退出、槽位尚持有和闭包未释放。禁止靠固定休眠断定清理完毕。

## 3. 修改桥接与补充回归

- [x] 按获批的技术设计成组修改注册、关闭和清理。核对用户上下文的持有次数及最后访问时点，核查队列任务和 actor 重入。保留两个回调只复制和入队的行为。
- [x] M02-2。覆盖从未启动、先关后启、已启动但注册尚未完成、重复启停、输出中关闭。用可控的排队顺序覆盖立即关闭，另测注册已经完成的路径。
- [x] M02-3。自然退出时由流消费者调用 `close()`，检查首尾和顺序、终态次数、迟订阅与六条流结束。对主动关闭使用迟到探针，保留关闭前已入流的数据。
- [x] M02-4。通过 `SessionStore` 检查整标签和单窗格关闭、取消重连与替换。释放测试里的 `TabItem` 和 `PaneSlot` 快照，验证旧对象回收、邻格及替换会话可正常收发。

## 4. 构建与验收

使用本地已解析的依赖构建，直接用 XCTest 启动独立测试进程。`TerminalSessionE2ETests` 还包含会操作标准偏好和凭据的书签迁移用例，只选择三个本地终端用例。`SessionLifecycleTests` 与 `SessionReclamationTests` 按类运行。执行目录为仓库根目录。

```bash
root="$PWD/agent_scripts/tmp/m02-211"
mkdir -p "$root/home" "$root/tmp" "$root/zdot"
TMPDIR="$root/tmp/" swift build --package-path app \
  --disable-automatic-resolution --skip-update --build-tests
cases=SquallTests.SessionReclamationTests,SquallTests.SessionLifecycleTests
cases+=,SquallTests.TerminalSessionE2ETests/test本地会话端到端收发
cases+=,SquallTests.TerminalSessionE2ETests/test本地会话输出按序到达
cases+=,SquallTests.TerminalSessionE2ETests/test本地会话自行退出只收一条session_closed且close幂等
env -i HOME="$root/home" CFFIXED_USER_HOME="$root/home" \
  TMPDIR="$root/tmp/" ZDOTDIR="$root/zdot" \
  PATH=/usr/bin:/bin:/usr/sbin:/sbin LANG=en_US.UTF-8 \
  "$(xcrun --find xctest)" -XCTest "$cases" \
  "$PWD/app/.build/debug/SquallPackageTests.xctest"
```

- [x] 核实日志实际包含目标用例，记录成功、失败和跳过数量。新测试在同一进程内连续开关 100 次本地会话，逐批记录仍存活的会话和 Relay 数量，外部持有解除后两者均须为零。进程内存趋势只作辅助观察。
- [x] 记录本地 PTY 与真实 SSH 的覆盖差异。若安排 SSH 验收，使用隔离的回环环境核对连接后关闭、远端正常退出及取消重连。不得将本地 `peer_closed` 当作 SSH `normal` 的验证。
- [x] 全量测试须先逐项确认隔离。未运行的项目单独列出。若涉及安装、超出已确认的验证范围或预计超过 10 分钟的操作，先请用户决定。

## 5. 回退与收尾

- 发生关闭挂起时暂停交付，保留复现测试，成组回退 Swift 注册和关闭逻辑进行对照。旧版也复现后已恢复方案 A，按用户追加决定修复本地 PTY 收尾。最终复测未再触发回退条件。
- [x] 复核 Windows 适用性和代码差异。用户确认专项结果，追加升版、Mac 安装、归档、提交和推送，见第 7 节。

## 6. 执行记录

### 修复前对照

- 任务基线为 `0ff1790`，Swift 6.0.3，Apple Silicon。`cmp` 确认 `app/Libs/SquallCoreLib.xcframework/macos-arm64/libsquall_core.a` 及调试目录的归档文件与 `rust/target/release/libsquall_core.a` 一致。未发现更新时间晚于静态库的核心源码。
- 以 `env -i` 启动 XCTest，只传入独立的 `HOME`、`CFFIXED_USER_HOME`、`ZDOTDIR`、`TMPDIR`、系统 `PATH` 和语言设置。`portable-pty` 继承测试进程环境，已在隔离的 `zdot` 目录观察到 shell 历史。原有测试包的 11 项 `SessionLifecycleTests` 和 3 项本地端到端用例均通过，仅作运行环境核验。
- 在原有关闭逻辑上仅添加调试观察入口，重新构建测试。`test注册后主动关闭释放会话和中转对象` 使用 `/bin/cat`，收到 `session_opened` 后关闭。消费任务退出并离开创建作用域后，5 秒观察期届满时 `TerminalSession` 和 `Relay` 分别存活 1 个。单个用例两条释放断言均失败，复现 M02。

### 追加 M02-5 的依据与执行顺序

高速写入用例在收到首块后立即关闭，Swift 方案 A 的首次组合执行超过 110 秒。单独复现并采样后，临时恢复 `0ff1790` 的注册和关闭逻辑，重新构建并复测，同样卡住。两次采样分别为 `agent_scripts/tmp/m02-211/close.sample:113–146` 和 `before.sample:119–149`。关闭线程在 `mark_closed` 中等待子进程，读泵在同一函数内等锁，尚未进入 Swift 的配对释放代码。分批负载也出现超时。其余 22 项 Swift 用例独立运行通过。

用户确认本地 PTY 收尾纳入 2.1.1，并选择在读泵结束读取后提前释放读端。先改 `run_pump` 普通及溢出路径，使用可控清理锁验证读端析构时序，复核终态。随后运行 Rust 回归及 Clippy，重建核心并核对调试链接库，复跑两个原始负载、弱引用及会话专项。若仍阻塞则重新定位，避免更改 SSH 或回调契约。

```bash
root="$PWD/agent_scripts/tmp/m02-211"
export TMPDIR="$root/tmp/" ZDOTDIR="$root/zdot"
export CARGO_NET_OFFLINE=true
./scripts/build-core.sh
cd rust
cargo clippy --offline --locked --all-targets -- -D warnings
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
export HOME="$root/home" CFFIXED_USER_HOME="$root/home"
unset SSH_AUTH_SOCK SSH_AGENT_PID ENV BASH_ENV
cargo test --offline --locked
```

### 实施与验收结果

主会话审查了 Swift 桥接、两端关闭调用点及新增测试。`TerminalSession.swift:174–181,289–321` 的两个回调共用一次保留。关闭在首次挂起前清空句柄，再由串行队列清空回调闭包和任务链尾，配对释放一次。自然退出等待已接收的投递完成。`session.rs:745–778` 在读泵正常和溢出路径进入清理前均释放读端。未改清理锁范围、回调契约或 SSH 实现。

| 项目 | 结果 |
| --- | --- |
| 构建 | 最后一次 Rust 修改后再执行 `build-core.sh`，Swift 产品与测试包重新链接。`cmp` 确认 XCFramework 和 Swift 调试目录的静态库均与 Rust release 产物一致 |
| M02-1 | 原失败用例中两类对象各由 1 个降为 0 个。同一进程连续开关 100 个已注册本地会话，每 10 个检查一次，10 批的 `TerminalSession` 和 `Relay` 存活数均为 0 |
| M02-2、M02-3 | 未启动关闭、注册排队时关闭、重复启停、迟到探针、快速退出后补投、两万行顺序、单次终态与六条流结束均通过 |
| M02-4 | 关闭窗格、关闭标签、取消重连和同槽替换均通过。邻格及替换会话的子进程返回带 `ack-` 前缀的应答，排除了 PTY 自身回显 |
| M02-5 | Rust 单测在持有清理锁时收到读端析构通知，普通 EOF 与溢出均只收到一次预期终态。两种本地输出负载额外重复 10 轮，20 次均通过。最终构建中高速输出用例耗时 0.220 秒，分批输出用例耗时 0.336 秒，均包含关流和释放检查 |
| Swift 专项 | 最终构建执行 24 项，回收 10 项、生命周期 11 项、本地端到端 3 项。全部通过，无跳过，用时 28.644 秒 |
| Rust 工作区 | 121 项通过，0 项失败。按既有标记忽略 100 MB 吞吐和真实跳板链 2 项。`cargo clippy --all-targets -- -D warnings` 零告警 |

### 验证边界

- Swift 只运行上述定向测试。Rust 覆盖回环 SSH 正常退出，Swift 本地 `peer_closed` 未覆盖 SSH `normal` 的退出码路径。未用 Swift 连接回环或真实远端 SSH，未做安装版 GUI 验收，也未测量每次释放的字节数或进程常驻内存趋势。
- `app-windows/src-tauri/src/session_hub.rs:127,312–324` 通过 `Session::new_local` 和 `Session::close` 共用本地修复。C ABI、事件和 Windows 宿主逻辑均无改动。Windows 实机未测。
- Rust `graveyard()` 仍保留已关闭的核心会话。Swift 每个句柄只关闭一次，未修改 C 层重复关闭同一原始句柄的所有权处理。基线已有 Swift 非 Sendable 句柄捕获和静态库部署目标版本告警。

## 7. 2.1.1 升版、安装与归档

2026-12-24，用户确认按上述专项结果归档。修复基线为 `0ff1790`，升版前 `main` 为 `fc30769`。双端 8 个版本文件的 10 处产品版本均为 2.1.1。共享 Rust crate 仍为 0.1.0，事件信封仍为第 4 版。

| 同步项 | 结果 |
| --- | --- |
| 会话回收 | 已同步核对。Mac 修复 Swift 回调上下文，Windows 使用 `SessionEntry`，无需同类修改 |
| 本地 PTY | 已同步至共享核心。两端共用 `run_pump`，保留两端原有接口 |
| Mac 版本与安装 | 已同步。`scripts/build-app.sh` 构建并安装 arm64 应用。`/Applications/Squall.app` 的版本为 2.1.1，标识为 `com.yangming.squall`。严格签名校验通过，安装目录与 `app/dist/Squall.app` 一致，Release 链接库与修复后的核心一致 |
| Windows 版本 | 已同步。Mac 上执行 `npm run build`、`cargo check --offline` 和 `cargo test --offline --locked`，前端与宿主检查通过，宿主 12 项测试通过。Vite 提示主包超过 500 kB。未生成 Windows 安装包 |

按用户要求归档本任务。工作区保存与恢复仍为独立规划任务。
