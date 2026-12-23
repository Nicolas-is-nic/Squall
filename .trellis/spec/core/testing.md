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

## 传输边界回归

| 入口 | 输入与判据 |
| --- | --- |
| `squall_zmodem` 的 `feed_incoming` | 已缓存的部分帧头计入消费量。按 `feed_zmodem_receiver` 的方式仅重送尚未消费的后缀。`tests.rs` 的 `check_splits` 对空和非空 `ZCRCE` 后的 `ZEOF` 逐位置拆分并逐字节输入，内容、应答、消费位置和事件次数都要与单块一致 |
| `sftp.rs` 的 `run_download` 和 `verified_partial` | 同一会话独占取走已停写记录。核对时取消或读取失败须交还记录，保留已有同键登记。取消优先报 4004，单独读错按本地或远端错误上报。不得把读错当作内容不符。重新继续从头核对全部前缀，复用时只留最终文件，内容不符时保留旧件另下。用 `ReadProbe` 在实际读取时注入中断 |
| `sftp.rs` 的 `run_upload` | 取消后不得越过已派发写入提前返回：有写入或末尾刷盘时先等 `flush` 获服务端确认，再报 4004；未派发或会话断开可直接取消。等待确认期间慢写失败保留 4003 及原因；末尾刷盘等待中取消且确认成功报 4004，不报成功。测试用 `WriteBarrier`、`PauseAfter` 或 `CloseOnFirstEvent` 覆盖等待确认、慢写失败、会话断开和末尾刷盘四类；断言释放前任务不返回，完整源 600000 B 在首块 256 KiB 取消后远端为逐字节前缀，续传后与源一致，不能只断言最终错误码。 |

## 运行

命令见 AGENTS.md「COMMANDS」的 Rust 测试、Rust lint 两行；真实主机测试的运行方式写在 `rust/crates/core/tests/chain_proxy_real.rs` 文件头。
