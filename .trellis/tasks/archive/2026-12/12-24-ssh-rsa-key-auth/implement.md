# 2.1.2 私钥认证修复执行清单

## 实施顺序

- [x] 取得方案确认后启动任务，检查工作树，保留其他任务。核对核心、Mac 和 Windows 规范。
- [x] R1。用不联网的测试覆盖 RSA 能力返回值、实际算法名和非 RSA 行为。修改 `ssh.rs` 两条认证分支，确保按连接隔离、代理可继续尝试其他身份、查询计入超时。
- [x] R2、R3。Mac 覆盖路径展开、目录、缺失、其他读取失败和跳板错误传播。修改书签配置和两处入口，适配 `BookmarkRepairTests.swift:80,86,93,126`，增加中英文提示。
- [x] R2、R3。Windows 覆盖已有简写与路径错误，目标和递归跳板都能在创建会话前停止。核对首次创建和重连两条错误处理路径及中英文文案。
- [x] R4。检查显式代理、密码、加密私钥口令传递和非 RSA 分支。检查日志、界面、任务文件和 Git 差异均无凭据或真实连接信息。

## 验证范围

以下为已批准的检查。禁止本机 SSH 回环、连接真实主机或访问个人书签和密钥。使用项目 `agent_scripts/tmp/` 下的隔离临时目录，优先离线和已有依赖。缺依赖时记录阻塞，禁止自动安装。检查已有测试是否启动回环服务，只运行符合范围的测试。每步记录实际结果、失败原因和未测项。

```bash
cd rust
cargo test --locked -p squall-core --lib rsa_auth
cargo clippy --locked --all-targets -- -D warnings
cd ..
./scripts/build-core.sh
```

Mac 构建前给 `TMPDIR` 指定项目隔离目录。使用 `swift build --package-path app --disable-automatic-resolution --skip-update --build-tests`。按 2.0.0 归档执行记录第 14.2 节隔离 `HOME`、`CFFIXED_USER_HOME`、偏好、凭据及 `ZDOTDIR` 后直接运行 XCTest 的 `BookmarkRepairTests` 和 `BrandL10nTests`，确认新增用例确实运行。不使用默认数据路径。

```bash
cd app-windows/src-tauri
cargo test --locked private_key
cargo check --locked
cd ..
npm run build
```

- [x] 测试过滤词与最终测试名核对，零匹配不能计通过。验证本地编译不等同于 Windows 安装版实测。
- [x] 实际验收。用户 2026-12-24 确认安装版用原书签「rsa测试」可以登录，主机校验保持开启。断开重连和路径简写未单独反馈，按用户决定保留未测。未使用本机回环。
- [x] 检查双端同步清单、任务记录和规范。若路径错误仍触发网络请求、代理回退或 SHA-1 降级，停止交付并复核对应改动。升版、安装、提交和发布另行确认。

## 实施记录

用户确认目标版本 2.1.2 并批准双端实施和离线检查。基线 `c833f00`，保留独立的工作区任务。用户随后单独授权构建并安装 Mac 修复版。升版随后获授权并完成，提交待用户确认，发布未授权。

- Rust 核心首次验证执行 `cargo test --offline --locked -p squall-core --lib rsa_auth`，3 项通过，88 项过滤。断言两种 RSA SHA-2 算法名、缺省值、旧算法拒绝、后续非 RSA 身份、同连接缓存和查询错误传播。`cargo clippy --offline --locked --all-targets -- -D warnings` 通过。离线运行 `./scripts/build-core.sh` 成功，`cmp` 确认 Release 静态库与生成的 Mac XCFramework 一致。
- Mac 编译通过。`cmp` 确认 `app/.build/debug/libsquall_core.a` 与新 Release 一致。XCTest 仅运行 `SquallTests.BookmarkRepairTests,SquallTests.BrandL10nTests`，6 项书签和 5 项文案用例全部通过，无跳过。已覆盖无权限、目录、缺失、无效编码、空路径、嵌套跳板、主目录简写、口令及明确选择的密码与代理，验证错误码和双语文案。测试进程通过 `env -i` 隔离 `HOME`、`CFFIXED_USER_HOME`、`ZDOTDIR` 和 `TMPDIR`，使用独立偏好、临时书签库和禁用旧钥匙串的测试实例。已有 Swift 并发隔离及 macOS 13 链接版本警告仍在。
- Windows 端在 Mac 上离线执行 `cargo check --offline --locked` 和 `cargo test --offline --locked private_key`，宿主 2 项通过，12 项过滤。覆盖两种简写、绝对路径、空路径、目录、不存在、无效编码、模拟权限错误分类、嵌套跳板和重新装配时文件丢失。Tauri 返回 `6002: private_key:<角色>:<原因>`，React 仅识别特定标识。`npm run build` 通过，Vite 仍提示分块超过 500 kB。通过 TypeScript 编译器在内存中执行实际 `keyErrorText` 和 `makeT`，最终 32 项映射检查通过，含两语、两种角色、五类读取错误、RSA 2001 提示和非目标错误排除。
- 双端静态复核、`git diff --check` 和 Trellis 上下文校验通过。再次运行 `./scripts/build-core.sh`，核对 Swift 链接产物一致。同步清单已按实现范围逐项回填，认证契约见 `.trellis/spec/core/ffi-and-session.md`。
- 验证边界为离线专项。未实际连接主机、操作个人密钥、启动本机回环服务或执行安装版界面验收。未验证真实 RSA 签名握手、真实代理、多跳、加密私钥解密、Windows 实机或 macOS 13。产品版本仍为 2.1.1，目标版本为 2.1.2。任务保留在进行中，待用户验收。
- Mac 修复版通过 `scripts/build-app.sh` 构建并安装到 `/Applications/Squall.app`，保留 2.1.1 版本号。旧应用移入废纸篓。安装包与 `app/dist/Squall.app` 目录内容一致，Release 链接库与 Rust 产物一致，签名身份及 `codesign --verify --deep --strict` 校验通过。arm64 可执行文件 SHA-256 为 `5be04227515647bbb5d65b5f78be346c07c8f6a5f1f1eef0babc05b6e6571ba2`。未启动应用或连接主机。
- 用户验收通过后双端升版至 2.1.2，涉及 `scripts/build-app.sh`、Mac `L10n.swift` 页脚、Windows `package.json`、`package-lock.json`、`src-tauri/Cargo.toml`、`tauri.conf.json` 和 `RailView.tsx` 页脚，`Cargo.lock` 随 `cargo check --offline` 更新。Windows 宿主检查和 `npm run build` 通过。用户退出应用后，Mac 2.1.2 包重新构建并安装到 `/Applications/Squall.app`，旧包移入废纸篓。版本号、签名、目录一致性和核心库核对通过，页脚只含 2.1.2，可执行文件 SHA-256 为 `e7c6ea39816ed062d2de09fe1ac32874d3dfe7ecb31237b4f0a030dcf7330214`。
- 用户另报一条 PEM 私钥书签连接失败。排查确认 `ssh.rs:478` 的 `PrivateKey::from_openssh` 只接受 OpenSSH 格式，自 `78163b7` 起未变，本次没有改动。该 PEM 书签在任何版本都没有成功连接记录，此前连上同一主机用的是密码书签。用户决定另行立项，在 2.1.2 之后处理。
