# core 层规范（Rust 共享核心）

适用范围：`rust/` 工作区全部 crate（`rust/crates/core`、`rust/crates/zmodem`、`rust/crates/trzsz`）。macOS 与 Windows 两个客户端链接同一份代码。

## 前置阅读

| 顺序 | 读什么 | 取什么 |
|---|---|---|
| 1 | 仓库根 `AGENTS.md`「关键契约」1、2、4、5、6、9、13、18 | C ABI 边界、事件信封、异步建连、凭据零化、内存回收、超时与 runtime、遥测四律、核心 Arc 版接口 |
| 2 | 本文与下表专题文件 | AGENTS.md 未展开的落地形态 |

## 专题文件

| 文件 | 何时读 |
|---|---|
| [ffi-and-session.md](./ffi-and-session.md) | 新增或修改 `sc_*` 导出、持有句柄、起后台任务、调整本地 PTY 读泵与关闭顺序、修改书签私钥和 RSA 用户认证 |
| [errors-and-events.md](./errors-and-events.md) | 新增错误码、新增或修改事件类型、需要打日志 |
| [testing.md](./testing.md) | 在 `rust/` 下写或改测试 |

## 开工前检查

- [ ] 新模块已在 `rust/crates/core/src/lib.rs` 的 `pub mod` 清单登记。
- [ ] 改动触及事件、错误码或 C ABI 签名时，已按 `../guides/cross-layer-thinking-guide.md` 列出两端同步点。
- [ ] 被改函数若带 `Arc` 版本（`*_shared`），已确认 Windows 宿主调用点不受影响（AGENTS.md 契约 18）。

## 完成前检查

- [ ] `cd rust && cargo clippy --all-targets` 零告警，`cd rust && cargo test` 通过（AGENTS.md「COMMANDS」）。
- [ ] 改过 `.rs` 后已重跑 `./scripts/build-core.sh`。
- [ ] `rust/crates/core/include/squall_core.h` 与 `rust/crates/core/src/ffi.rs` 的函数清单一致。
- [ ] 新 crate 的 `Cargo.toml` 含 `[lints] workspace = true`（写法见 `rust/crates/zmodem/Cargo.toml`）。
