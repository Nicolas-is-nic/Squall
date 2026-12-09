# 测试

## 测试放哪

| 类型 | 位置 | 范例 |
|---|---|---|
| 模块内单测 | 同文件末尾 `#[cfg(test)] mod tests` | `rust/crates/core/src/session.rs`、`rust/crates/core/src/sftp.rs`、`rust/crates/core/src/tunnel.rs` |
| 协议 crate 回放测试 | 独立文件，`lib.rs` 末尾 `#[cfg(test)] mod tests;` | `rust/crates/zmodem/src/tests.rs`、`rust/crates/trzsz/src/tests.rs` |
| FFI 集成测试 | `rust/crates/core/tests/`，经 C ABI 入口驱动 | `rust/crates/core/tests/ffi_local.rs` |
| 真实主机验证 | `#[ignore]` 加环境变量注入凭据，默认不跑 | `rust/crates/core/tests/chain_proxy_real.rs` |

## 写法约束

| 约束 | 依据 |
|---|---|
| 测试函数名用中文，直接写被验证的行为 | `rust/crates/core/src/tunnel.rs`、`rust/crates/core/src/ringbuf.rs` |
| 需要异步的用 `#[tokio::test]`；异步模型下连接结果靠等待 `session_closed` 事件，不靠同步返回值 | `rust/crates/core/tests/ssh_connect.rs` |
| 集成测试的回调捕获器用 `Arc<Capture>` 经 `user` 指针传入，收尾用 `release_user` 收回 | `rust/crates/core/tests/ffi_local.rs` |
| `#[tokio::test]` 内不得直接调用会 `block_on` 全局 runtime 的函数（如 `Session::close`），放进 `std::thread::spawn(...).join()` | `rust/crates/core/src/tunnel.rs` 的「会话关闭连坐取消隧道」 |
| 远端用进程内测试服务代替，不依赖真实主机 | `rust/crates/core/src/tunnel.rs` 的 `TestServer`、`rust/crates/core/src/sftp.rs` 的 `FsServer` |

## 运行

命令见 AGENTS.md「COMMANDS」的 Rust 测试、Rust lint 两行；真实主机测试的运行方式写在 `rust/crates/core/tests/chain_proxy_real.rs` 文件头。
