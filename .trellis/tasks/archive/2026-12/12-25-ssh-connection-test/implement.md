# 2.2.0 SSH 连接测试与错误诊断实施计划

任务已按用户要求归档。需求编号见 [PRD](prd.md)，接口和回收顺序见 [设计](design.md)。项目本地 `agent_docs/archive/` 另有三份 2.2.0 方案，按 `2.2.0-` 前缀查找；仓库内的三份任务文档可独立阅读。

## 1. 启动条件

- [x] 用户同意按 R01 至 R07 修订方案并补充 T01 至 T10。此次确认仅涉及文档。
- [x] 用户确认按修订稿开发，选择子代理并行开发与测试。主模型负责跨层接口、集成验证、最终评审和修复。
- [x] 从 `dev` 的 `208cb74` 启动任务。两份上下文清单共 23 条通过校验。保留工作区保存与恢复任务。

## 2. 实施顺序与检查点

1. [x] 回归基线落在 `rust/crates/core/tests/ffi_ssh_test.rs`：回环服务记录每跳的认证、转发和会话通道次数。未使用真实的「允许认证但禁止 Shell」账户，以服务端不实现 PTY 和 Shell、并断言会话通道次数为 0 代替。
2. [x] 提取 `connect_authenticated`，正式连接仍在认证后按原顺序申请通道、PTY 和 Shell。基线 99 项核心测试保持通过。
3. [x] R06、R07：Agent 区分调用错误与认证结果，保留多身份尝试。schema、错误码表、核心、Swift 和 TypeScript 的版本常量同步为 5，`TelemetryTests` 断言已更新，Windows 关闭日志改为白名单字段。
4. [x] R01、R05：独立测试请求和 `CancellableStream`，先登记取消状态再拨号。两类提示按请求、轮次、类型和数量原子匹配。Rust API、`ffi.rs` 和 `squall_core.h` 成对增加，核心重建后验证 Mac。
5. [x] Mac：`SshTestController`、`SshTestModel`、`SshTestTransport` 和表单接入。凭据状态区分已读、未保存、加载中和读取失败，跳板在过滤前校验，双语文案齐备。
6. [x] Windows：`SshTestHub` 按窗口和请求标识隔离请求，装配放阻塞线程。React 表单分离密码与私钥口令草稿，保存按当前认证方式复核。宿主分离递归判环与全局去重。
7. [x] 主模型复核双端差异和用例，修复项见第 5 节。产品版本按双端版本规则改为 2.2.0。提交和发布另行确认。

## 3. 验证计划

2026-12-25 在 macOS 14（arm64）宿主执行。命令均设置 `TMPDIR` 为 `agent_scripts/tmp`，Cargo 使用 `--locked --offline`，运行前取消 `SSH_AUTH_SOCK`。Swift 测试按 [2.0.0 执行记录第 14.2 节](../archive/2026-12/12-19-squall-2-0-0-project-review/implement.md) 隔离，`CFFIXED_USER_HOME` 指向临时目录，只运行列出的套件。

| 位置 | 实际执行 | 结果 |
|---|---|---|
| `rust/` | `cargo clippy --locked --offline --all-targets`、`cargo test --locked --offline` | Clippy 零告警。147 项通过，2 项忽略。`tests/ffi_ssh_test.rs` 的 4 项经真实 C ABI 连接回环服务 |
| 第 5 版 schema | 设 `SQUALL_VERIFY_SCHEMA=1` 运行 `ffi_ssh_test`，输出的 19 条信封逐条用 Python `jsonschema` Draft 2020-12 按 `common/events.schema.json` 校验 | 全部通过：进度 11、结果 3、主机提示 3、认证提示 2。节点与阶段覆盖跳板的 connect、handshake、host_key、auth，目标的 forward、handshake、host_key、auth，代理的 proxy |
| 仓库根目录 | `CARGO_NET_OFFLINE=true ./scripts/build-core.sh` | 成功。XCFramework 头文件含 4 个 `sc_ssh_test_*` 声明 |
| `app/` | `swift build`、`swift test --filter 'SshTest\|PrivateKeyAuthTests\|TelemetryStoreTests\|BrandL10nTests'` | 构建通过，本轮文件无告警。44 项通过：SshTest 21、PrivateKeyAuth 6、Telemetry 12、BrandL10n 5。未运行全量 `swift test` |
| `app-windows/src-tauri/` | `cargo check`、`cargo clippy --all-targets`、`cargo test` | 29 项通过，其中本轮新增 14 项。Clippy 剩 3 条基线已有的参数数量告警，本轮代码无告警 |
| `app-windows/` | `node --test tests/*.test.mjs` | 42 项通过 |
| `app-windows/` | `npm run build` | 受限。子代理在依赖被移除前执行过一次并通过。主模型随后修改了 `ManagerView.tsx`、`SshTest.ts`、`SshSessionEvents.ts` 和测试，这部分只经 Node 运行时测试和人工复核，未经 `tsc` 与 Vite 构建。用户已决定不安装依赖 |
| 双端安装版 | Mac：`./scripts/build-app.sh` 构建 release 并安装到 `/Applications/Squall.app`，核对版本、签名、与构建产物的一致性、`sc_ssh_test_*` 符号和页脚版本。Windows：未执行 | Mac 已安装 2.2.0，界面手测待用户完成。Windows 需实机 |

链接器提示静态库中部分对象的目标系统高于 macOS 13。这些对象来自 Rust 工具链，与源码改动无关，本轮未处理。
release 构建中，本轮文件只有与基线同类的尾随闭包弃用告警，以及 `ScEvent` 既有的 Sendable 告警。

过程说明：Mac 子代理曾在 `/tmp` 创建替身检查目录，主模型将其移入项目临时目录，验证结束后按用户要求移至废纸篓。Windows 前端子代理曾从废纸篓恢复 `node_modules` 并构建，`node_modules` 和 `dist` 已移回废纸篓。

## 4. 验收记录与回退

「核心」指 Rust 回环测试，「Mac」「Windows」指各自的自动化测试。界面布局、剪贴板、安装版行为和真实服务器未实测的项目单独列出。

| 用例 | 证据 | 结果 |
|---|---|---|
| A1 | 核心：测试配置取点击时的值。Mac：`SshTestConnectionTests` 的端口、目标和代理装配，`SshTestControllerTests` 的凭据等待、失败和主动输入。Windows：`sshTest.test.mjs` 的端口与凭据状态，宿主的「测试装配目标使用当前表单值不回退已存凭据」 | 自动化通过。安装版手动操作未测 |
| A2 | 核心：`多跳提示逐轮消费且认证后不请求终端` 断言两跳和目标的会话通道为 0、认证各 1 次。`代理响应拒绝或握手停止均回收` 覆盖代理的失败与停止 | 密码、多级跳板和代理失败路径通过。私钥、Agent 经代理完成认证，以及代理成功后完成认证的路径未做回环验证。未使用真实的「允许认证但禁止 Shell」账户 |
| A3 | 核心：`known_hosts` 文件不变的断言，测试请求不进入正式句柄表。Mac：真实桥接用例同一请求号连续三轮各收到一个终态。Windows 宿主：`测试装配沿用代理与超时设置且不写书签`，测试请求不进入 `SessionHub` | 自动化通过。最近连接和标签未变化依据代码走查：两端测试路径都不调用标记连接和会话创建 |
| A4 | 核心：两跳逐轮确认，旧答、错类型和重复提交被拒，零问题和多问题轮次按序回答。两端：`known_kind` 的未知、变化、冲突文案与解析单测 | 未知指纹和多轮验证通过。变化、冲突在测试通道上未做真实回环。人工等待超过网络预算仍成功已断言 |
| A5 | 核心：停止和超时后服务端观察到断开。Mac：`test开始失败与重置忽略迟到事件`、`test提交失败不消费当前提示且可重试`。Windows：终态后忽略迟到事件、旧提示号被拒，宿主的「关闭早于装配完成」和「结果派发后自动释放」 | 自动化通过。连点只发起一次、修改字段后旧结果消失依据禁用加 guard 的代码走查，未做界面实测 |
| A6 | 核心：拒绝、超时、握手、代理、认证、Agent、私钥和主机密钥分类有断言，事件不含合成口令。Windows 宿主：关闭日志只含白名单字段。两端：复制文本清除控制字符 | 通过。解析失败和不可达未单独断言，界面和剪贴板未实测 |
| A7 | Mac：`BrandL10nTests` 和 `testR07页脚版本与新增双语文案完整`。Windows：Node 用例使用真实中英字典。两端测试中禁用保存 | 文案齐备。窄面板布局和安装版操作未实测 |
| A8 | 核心：正式关闭事件带诊断且错误码一致。Mac：`PrivateKeyAuthTests` 6 项和 `testR07正式关闭事件诊断走共享分类且旧载荷保留原提示`。Windows：`sshKeyAuth.test.mjs` 和正式关闭事件的 Node 用例。资源回收同 A3 | 自动化通过。正式重连的界面行为未实测 |

| 编号 | 证据 | 结果 |
|---|---|---|
| T01 | 核心 `版本交换后停止或超时均断开连接`，以及 `ssh_test.rs` 的停止和超时两项：服务端断开、资源计数归零、后台退出 | 通过 |
| T02 | 核心 `中间跳板握手时停止关闭所有传输`：首跳与中间流关闭，目标未收到连接 | 通过。立即重试由 Mac 真实桥接的同号三轮覆盖，未在同一回环用例内重试 |
| T03 | Mac：凭据等待与失败不拨号，替身启动次数为 0。隔离 `BookmarkStore` 覆盖延迟、损坏密文和主动输入优先。Windows：Node 凭据状态和宿主「读取目标凭据区分未保存与读取失败」 | 通过 |
| T04 | Windows 宿主「嵌套跳板凭据读取失败在拨号前定位跳数」。Mac `testR02嵌套跳板凭据失败定位展开跳数节点与本地错误码` | 通过 |
| T05 | Windows 宿主「保存复核认证方式禁止跨方式继承密文」和测试取值不回退已存凭据。Mac `BookmarkRepairTests` 和 `testR02目标凭据加载等待读取失败与主动输入清空优先` | 保存规则和测试取值规则一致。保存后重开并正式连接的端到端未做 |
| T06 | Mac `testR04` 两项：A→B→A→C 顺序、同层重复保留、循环和失效阻止拨号。Windows 宿主「测试装配严格校验原始跳板并按正式顺序展开」：A→B→C，同层去重 | 通过 |
| T07 | 核心 `多跳提示逐轮消费且认证后不请求终端`：等待第二跳时重放第一跳的接受和拒绝均被拒，正确应答重复提交只消费一次，主机文件不变 | 通过 |
| T08 | 同上及 `测试交互提示零问题空答有效且多轮旧答无效`：空数组在零问题轮次有效，错误数量、过期和重复无效，显式关闭释放等待者 | 通过 |
| T09 | 核心 `ssh_test.rs` 的四项 Agent 用例：不可用、枚举失败、无身份、签名失败、算法不兼容、混合失败、首个身份失败后成功和超时，使用 Unix 套接字替身 | 通过。Windows 命名管道和 Pageant 路径未测 |
| T10 | 19 条实际信封通过 schema 校验。核心、Swift 和 TypeScript 的版本常量均为 5。两端覆盖第 4 版无诊断、未知类型和 `normal` 退出码 2001 | 通过 |

### 未覆盖范围

- Mac 安装版已安装 2.2.0，界面手测未完成。Windows 安装版未实测。界面布局、剪贴板、键盘 Esc、窗口关闭和真实服务器登录均未验证。
- Windows 前端在本轮后续修改后未经 `tsc` 和 Vite 构建。
- 指纹变化、指纹冲突和代理成功路径未做真实回环。

### 回退

事件版本、核心 ABI 和两端桥接作为一组验证与回退。若正式连接回归、敏感信息泄露或测试资源未释放，停止该版本交付，恢复匹配的核心与双端版本。无需回滚用户数据。

## 5. 主模型复核与修复

| 范围 | 修复 |
|---|---|
| Rust 核心 | Clippy 19 条告警清零：`ConnectFailure` 的诊断装箱，取消和拨号错误改用 `io::Error::other`，握手失败前缀按节点角色生成。`SshAuth` 析构时零化，`cfg_json` 解析失败和代理类型错误不回显输入。正式关闭事件的 `message` 对非 2xxx 只放安全说明，不再拼接库或系统错误原文 |
| Rust 测试 | Agent 用例不再修改进程环境变量 `SSH_AUTH_SOCK`，改由 `cfg(test)` 的套接字路径注入。新增代理回收用例和人工等待超过网络预算的断言 |
| Windows 宿主 | 装配直接序列化核心配置结构，配置和表单口令用 `Zeroizing` 包裹。结果派发后或通道断开时在回调外释放请求。成功耗时加上宿主装配耗时。本地装配失败信封改用核心 `event_envelope`，删除重复的版本常量 |
| Windows 前端 | 新建草稿的空凭据不再停留在加载状态。按递增的 `prompt_id` 丢弃旧提示。诊断只在 SSH 的 `reason=error` 时用于选择文案，重试只看原因和错误码。凭据加载中禁用测试按钮 |
| Mac | 测试替身使用控制器生成的请求号。凭据加载中且未输入时禁用测试按钮。修改保活参数使旧测试失效。端口只接受十进制整数。新增真实 C 桥接用例 |

## 6. Windows 核心单测修复

推送 `v2.2.0` 标签触发 `windows-build`，核心单元测试 100 通过、3 失败。根因认定与改动见项目本地 `agent_docs/2.2.0-共享核心-Windows核心单测修复改造方案.md`。

| 用例 | 根因 | 改动 |
|---|---|---|
| `pem_auth::明文样本忽略残留口令并兼容两类换行`、`pem_auth::加密样本正确口令解析并兼容两类换行` | Windows runner `autocrlf=true` 把 `.pem` 样本检出为 CRLF，测试辅助 `crlf()` 再转成 `\r\r\n`，`lines()` 剥一个 `\r` 后首行标签校验失败返回 2002 | `.gitattributes` 固定 `*.pem text eol=lf`；`crlf()` 先归一化再转换 |
| `ssh_test::tests::测试正式建连失败事件带第五版诊断与一致错误码` | Windows 对 `127.0.0.1` 无人监听端口的 connect 重发 SYN，约 2 秒才返回拒绝；500 ms 预算先到期返回 3002 | 预算 500 改 5000 ms，等待窗口 2 秒改 6 秒 |

两条均为测试与 fixture 问题，生产解析、超时分类和 C ABI 未改。

验证：macOS `cargo test -p squall-core --lib` 110 项通过，`cargo clippy --all-targets` 零告警。把 8 个 `.pem` 样本临时转 CRLF 后跑 `pem_auth` 8 项通过，证明 `crlf()` 修复独立于 `.gitattributes` 有效；样本已还原。Windows CI 结果待推送后回填。

提交：`bd0c8ae [FIX]:修复 Windows 核心单测换行与超时预算`，已推送 `origin/dev`。
