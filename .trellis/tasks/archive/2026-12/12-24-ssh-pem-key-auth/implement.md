# 2.1.3 实施与验收计划

## 顺序与分工

- [x] 用户审阅双端方案并同意实施后，主代理在 `dev` 核对基线和任务路径，执行 `task.py start`。不得改动 `12-23-workspace-save-restore`。
- [x] 所有开发、修复、测试编写、构建和测试执行均派给 `opencode-go/deepseek-v4.1-flash`，`thinking=high`。派发首行使用 `Active task: ` 加 `task.py current` 的实际输出。模型不可用时暂停派发并说明，不替换模型。禁止子代理提交、推送、安装或读取个人凭据。
- [x] `trellis-implement` 完成共享解析、错误码表和离线测试。用同一身份的独立公钥预期值校验解码结果。保留原 RSA 协商测试。
- [x] `trellis-implement` 完成两端错误映射、单次提示及重试回归用例。禁止改变无关故障的重连策略。双端以同一批错误事件为输入。
- [x] `trellis-check` 执行下列离线专项并逐项记录命令、用例数、失败信息和跳过项。改动 Rust 后重新构建核心再做 Mac 验证。若发现问题由指定模型修复和复测。
- [x] 主代理亲自审查完整差异、测试断言、实际输出及未覆盖项，逐条核对 PRD 和双端方案，亲自作出验收结论。子代理不代替最终审查和验收。更新认证与重连规范及同步清单。

## 离线验证

用 `agent_scripts/tmp/` 下的独立目录作临时目录。禁止访问个人密钥、书签、真实主机和本机 SSH 回环。先审读筛选范围，只运行离线用例，不跑全量测试。不得安装依赖。

1. 在 `rust/` 执行以下命令。新增纯解析用例按 `pem_auth` 分组，`rsa_auth` 仅回归离线签名选择。

```bash
cargo test --offline --locked -p squall-core --lib pem_auth
cargo test --offline --locked -p squall-core --lib rsa_auth
cargo clippy --offline --locked --all-targets -- -D warnings
```

覆盖 PKCS#1、两类 PKCS#8、SEC1、两类 OpenSSH，明文残留口令、LF 和 CRLF、缺失或空口令、错误口令、损坏或混合块、传统加密头、PPK。确认错误不含输入和库内部细节。只使用专用样本，禁止把真实私钥或口令写入仓库。

2. 在仓库根目录重新构建核心和 Mac 测试包。

```bash
CARGO_NET_OFFLINE=true ./scripts/build-core.sh
swift build --package-path app --disable-automatic-resolution \
  --skip-update --build-tests
```

用 `cmp` 核对 Release 静态库、生成的 XCFramework 和实际链接的构建目录。按 `.trellis/tasks/archive/2026-12/12-19-squall-2-0-0-project-review/implement.md` 第 14.2 节隔离 `HOME`、`CFFIXED_USER_HOME`、`ZDOTDIR`、偏好和凭据，再定向运行 XCTest 的文案与本次重连用例。未完成隔离不得运行。

3. 在 `app-windows/src-tauri/` 执行 `cargo check --offline --locked`、`cargo test --offline --locked private_key`。在 `app-windows/` 执行 `npm run build`。前端无现成测试脚本，使用既有 TypeScript 工具和 Node 内置测试能力运行专用事件用例，不新增包。构建成功不能替代行为断言。宿主验证与实际 Windows 安装版验收分别记录。

4. 双端注入首连和重连中的 `reason=error` 事件，覆盖 2002 至 2004、中英文、单次提示、取消调度和修正后手动再连。对照 2001、普通 1002、3002、网络断开和 `normal` 携带相同数字的退出码。分别记录目标与跳板覆盖方式。无法离线验证的界面或真实连接列为未测。

## 验收与回退

主代理检查 `ssh.rs`、`error.rs`、错误码表、双端事件处理和文案是否一致，确认范围外文件和产品版本未变。回退以 `design.md` 的完整契约为单位。产品升版、安装、真实登录、提交与推送均单独处理。真实 Mac 登录仅由用户本人操作，主代理结合反馈记录结果。

## 实施记录

用户确认双端方案后，在 `dev` 的 `ff7ae9d` 启动任务。所有开发、测试和复测使用 `opencode-go/deepseek-v4.1-flash`，思考强度为 `high`。主代理负责代码审查和验收。用户另行批准在项目临时副本中按锁文件离线恢复 Windows 前端依赖。

### 共享核心

- `ssh.rs` 的 `single_pem_block` 校验单个私钥块。`parse_private_key` 借用输入，按标签和加密状态选择解码入口。新增 2002、2003、2004，固定消息，不输出库错误。直连、首跳、中间跳板和最终目标共用 `authenticate`，按源码核对错误经 `emit_closed_once` 投递，未做真实多跳认证。
- `pem_auth` 8 项、`rsa_auth` 3 项通过，零失败、零忽略。样本覆盖 RSA PKCS#1、RSA 和 Ed25519 的明文及加密 PKCS#8、SEC1 EC、明文及加密 OpenSSH。公钥对照、口令空白、损坏输入和 SHA-2 选择均通过。加密 PKCS#8 的样本为 PBES2，不代表所有加密组合。
- Clippy 零告警。已重新构建核心，Release 静态库、XCFramework 和 Mac Debug 测试用库经 `cmp` 比对一致。

### Windows

- 主代理复核 `App.tsx` 与 `RailView.tsx` 后发现初版同时保留侧栏明细和弹出提示。已由子代理改为仅对 SSH 的 `reason=error` 且代码为 2002 至 2004 清空关闭明细，由 `abandon` 提示一次。2001 和 6002 沿用既有行为。
- macOS 上 Tauri 宿主 `cargo check` 通过，`private_key` 2 项通过。覆盖目标和嵌套跳板的读取失败，未实测 Windows 私钥握手。
- 正式工作区缺少 `node_modules`，首次构建缺少 `tsc`。在核对源码和锁文件一致的临时副本中，用 `npm ci --offline --no-audit --no-fund` 恢复缓存依赖。`npm run build` 通过，Vite 保留大分块提示。Node 24.22.1 的 `node --test tests/sshKeyAuth.test.mjs` 通过 16 项，零失败、零跳过。副本已清理，正式工作区依赖和锁文件未改。
- 事件测试调用生产处理器和双语字典，断言上报、清理、放弃与调度回调。`abandon` 清理计时器和窗格保留逻辑经源码核对。未运行 WebView2、实际点击重连或 Windows 安装版。验证记录在 `agent_scripts/tmp/pem-213-win-results/`。

### Mac

- `TerminalTabView.handleSessionClosedEvent` 显示具体错误。`SessionStore` 复用同一文案判断以抑制重复通知。主代理审查后移除了同步建连异常中无法触发的私钥特判，测试与调试接口统一受 `#if DEBUG` 保护。
- 首次 SwiftPM 构建尝试从 GitHub 拉取 GRDB 子模块失败。验证子代理复用已有 GRDB 7.8.0 缓存，在被忽略的 `app/.build/workspace-state.json` 补齐检出状态。未改依赖清单或锁文件。后续使用 `GIT_ALLOW_PROTOCOL=file` 重建通过，未验证从空构建目录全新离线构建。保留既有 Swift 并发和 macOS 链接版本告警。
- 早期两次 XCTest 虽已隔离环境变量，仍将 `uiLanguage` 写入本机 `com.apple.dt.xctest.tool` 偏好域，结束后语言为 `system`。未发现 Squall 应用偏好变化。排查时临时创建的两个偏好域已清理。两组测试已改用 `L10nTestLanguage` 保存和恢复进程易失参数域，不再用 `L10n.language` 的持久化设置器。
- 最终定向 XCTest 共 11 项通过，零失败、零跳过。其中 `BrandL10nTests` 5 项、`PrivateKeyAuthTests` 6 项。用本地 `/bin/cat` 句柄注入关闭事件，断言首连和重连的通知、状态清理及空槽位复用。验证记录在 `agent_scripts/tmp/pem-213-mac-results/`，最终输出为 `xctest-isolated-volatile.log`。

### 主代理验收结论

主代理已复核生产代码、测试断言和输出。四组专项共 40 项通过，不重复计算复测。检查了错误码表、两端本地化、关闭事件处理、重连清理、网络重试及正常退出对照，已更新 `.trellis/spec/core/ffi-and-session.md` 并回填双端方案。`git diff --check` 和 Trellis 上下文清单校验通过。

本次通过代码审查和离线专项验收。未读取个人书签或私钥，未连接真实 SSH 主机或启动 SSH 回环。真实腾讯云登录、实际多跳、Windows 实机、安装版界面及 macOS 13 兼容性未验。本节记录安装前的离线验收。后续安装结果见下节，未提交、推送或归档。

### Mac 修复版安装

用户随后明确授权构建并安装 Mac 修复版，产品版本保持 2.1.2，任务版本为 2.1.3。指定模型子代理完成 Release 构建、签名和安装，耗时 118 秒。执行时限制 Git 为本地协议、Cargo 离线，不安装依赖，不改源码、锁文件或版本。

为遵守删除规则，在 `agent_scripts/tmp/pem-213-install-tmp/build-app.sh` 保留等价脚本副本，仅固定仓库根路径并将旧安装删除改为 `trash`。安装时目标不存在，未删除旧包。构建日志在 `agent_scripts/tmp/pem-213-install-results/build-app.log`。临时脚本待用户决定是否清理。

主代理独立核对 `/Applications/Squall.app`：严格深度签名检查通过，版本为 2.1.2，标识符为 `com.yangming.squall`。与 `app/dist/Squall.app` 的整个包比较无差异。Release 链接的核心与 Rust 产物及 XCFramework 一致。安装的可执行文件 SHA-256 为 `4ecd93a2e7a976c66f37cf881b709276e2b87298b38de6a993d73ca86defe06d`。应用未启动，真实 PEM 登录等待用户自行验收。

### 用户验收与归档决定

用户随后确认原来的「公钥认证被拒绝」由其密钥文件问题引起；更换正确文件后，腾讯云私钥登录成功。用户明确接受当前结果，要求关闭并归档本任务。真实多跳、加密私钥、Windows 实机、macOS 13 兼容性仍未新增验证，不将本次成功扩大为这些场景通过。

用户要求合并前将 `dev` 双端产品元数据和页脚对齐为 2.1.3，任务版本继续为 2.1.3。`main` 已由 `cd70649` 的色彩模式改造使用 2.1.3，本次刻意沿用同一产品版本，不另升版、不移动已有标签。已安装的 PEM 验收包仍为升版前 2.1.2，本轮归档不包含重新构建安装或发布。

合并须保留 `main` 的色彩模式跟随系统、独立昼夜终端配色和相关测试、文案及归档记录。主代理核对双方共同修改文件，合并后相对既有 `main` 只能新增本任务改动，不撤销既有有效提交。合并不等于远端推送，本次未获推送授权。

### 合并前核对

已获取远端引用，`main` 与 `origin/main` 均为 `cd70649`，`dev` 的提交基线为 `ff7ae9d`。`main` 新增色彩模式提交，不属于待丢弃改动。双端版本对齐为 2.1.3 后，构建脚本、Windows 元数据及页脚与 main 对应文件逐字节一致，Cargo 锁文件仅变更产品包版本，未更新依赖。

指定模型在项目临时目录中对 11 个共同改动文件做三方预演，不改真实分支、暂存区或工作区代码。主代理复核相对 main 的预演差异，两份 L10n 与 Mac TerminalTabView 保留原有主题功能，只增加 PEM 错误和事件处理。Windows TerminalPane 的 import 块发生一处冲突，解决方式是同时保留 `TerminalThemeID` 和 `SshSessionEvents` 导入，不选整文件任何一边。main 的其余主题、存储、样式和测试文件不在 PEM 提交范围。用户审阅提交清单并确认保留合成测试样本后，工作提交为 `2d28d17`。随后按相同预演方案合并，并在合并提交前验证保留 main 既有功能。

### 提交前敏感信息检查

主代理检查拟提交的已跟踪差异、新增代码、任务文档和测试样本，按模式搜索云访问密钥、GitHub Token、带凭据的 URL、邮箱、本机用户目录和 IP 地址，未发现本次新增真实凭据或连接信息。原始构建日志、个人书签和密钥、项目临时目录及独立工作区任务不纳入提交。未安装额外扫描器，本结论来自差异、模式与人工检查，不代表对整个仓库历史的扫描。

发现 `ssh_pem_samples/` 包含 8 个专用合成私钥和 3 个预期公钥。测试模块已明确标注为合成样本，内含口令也仅用于这些测试数据；不得用于真实认证。主代理向用户说明完整私钥材料可能触发 GitHub 等扫描工具告警，并提供运行时生成的替代方案，用户明确选择保留标注的合成样本。本轮据此继续原提交清单，不将测试材料当作真实泄露凭据。

### 合并验证结果

`dev` 完成工作提交 `2d28d17`、归档提交 `dce13c6` 和会话提交 `5dcde8f` 后，在 `main` 的 `cd70649` 上执行保留双方历史的三方合并。实际冲突仅为 Windows TerminalPane 导入区和 AGENTS 归档索引；由指定模型按主代理审阅的并集方案解决，解决结果与预演逐字节一致。保留色彩模式的类型、配色更新及背景绑定、Mac 主题注入，以及两份任务的历史记录。

合并结果相对原 main，ThemeManager、MainWindowView、TabbarView、TerminalViewRepresentable、ThemeTests 和 Windows App、SettingsDrawer、styles、types、store、产品版本文件及既有色彩模式归档均未变。PEM 核心与测试相对 dev 保持一致，没有删除任何已跟踪文件。

指定模型执行合并后定向验证：Mac 离线 Swift 测试构建通过，隔离 XCTest 17 项通过（原 PEM 与文案 11 项、既有主题 6 项），核心静态库一致。Windows 在用户已授权的临时副本中离线恢复锁定依赖，TypeScript 和 Vite 构建通过，生产事件测试 16 项通过；副本已清理。主代理核对测试日志与差异，通过最终合并验收。日志保留于 `agent_scripts/tmp/pem-213-merge-results/`，未提交这些原始日志。

主代理对合并暂存区重新检查敏感模式，除用户同意保留的 8 个合成私钥外未发现新增真实凭据、邮箱、主机地址或本机用户目录。既有 `v2.1.3` 标签仍指向 `cd70649`，本轮不推送远端、不重新安装应用。
