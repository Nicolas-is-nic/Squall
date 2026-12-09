# C ABI 导出与会话

导出函数形态与包裹函数定义在 `rust/crates/core/src/panic_guard.rs`，范例均在 `rust/crates/core/src/ffi.rs`。

## 导出函数的三种形态

| 返回形态 | 包裹方式 | 约定 | 范例 |
|---|---|---|---|
| `ScResult` | `guard_result` | 失败只走 `ScResult { code, message }` | `sc_session_write` |
| 句柄或编号，外加 `result` 出参 | `guard_opt` | 失败返回空句柄或 0，错误经出参送达，不开第二条错误通道 | `sc_session_new`、`sc_sftp_task_new`、`sc_tunnel_new` |
| 无返回（释放类） | 判空后直接释放 | 幂等，空指针安全 | `sc_result_free`、`sc_value_free` |

## 写法约束

| 约束 | 依据 |
|---|---|
| 导出用 `#[unsafe(no_mangle)] pub extern "C" fn sc_*`，函数名前缀固定 `sc_` | `rust/crates/core/src/ffi.rs` |
| 按约定收裸指针、不标 `unsafe`，由文件顶 `#![allow(clippy::not_unsafe_ptr_arg_deref)]` 放行 | `rust/crates/core/src/ffi.rs` 文件头 |
| 每个 `unsafe` 块上方写一行 `// 安全：…`，说明调用方保证的不变量 | `rust/crates/core/src/ffi.rs`、`rust/crates/core/src/session.rs`、`rust/crates/core/src/error.rs` |
| 入参指针先判空（`codes::INVALID_ARG`），再校验 UTF-8 与 JSON 解析，失败落到 `1xxx` | `rust/crates/core/src/ffi.rs` 的 `sc_session_answer`、`parse_cstr`、`parse_paths` |
| panic 一律由 `panic_guard` 捕获并转 `codes::PANIC`；不得给 release profile 设 `panic = "abort"` | `rust/crates/core/src/panic_guard.rs` 模块注释 |
| 后台任务一律 `crate::ssh::runtime().spawn(...)`，同步门面用 `runtime().block_on(...)`；禁止裸 `tokio::spawn` | `rust/crates/core/src/session.rs` 的 `attach_ssh`、`rust/crates/core/src/sftp.rs` 的 `sftp_call`、`rust/crates/core/src/telemetry.rs` 的 `start` |
| 凭据材料用后调 `crate::zeroize::zeroize_string` | `rust/crates/core/src/ssh.rs` 认证分支 |

## 句柄规则

| 场景 | 写法 | 依据 |
|---|---|---|
| 由句柄取会话引用 | `session_from(handle)`，只借用，不收回所有权 | `rust/crates/core/src/ffi.rs` 的 `session_from` |
| FFI 内需要持有 `Arc<Session>` 让后台任务续命 | 先 `Arc::increment_strong_count(ptr)` 再 `Arc::from_raw(ptr)`；不得用 `from_raw` 加 `forget` | `rust/crates/core/src/ffi.rs` 的 `sc_session_telemetry_start`、`sc_sftp_task_new` |
| 会话已关闭 | `sc_session_close` 后句柄进 `graveyard()` 保活；业务入口先查 `is_closed()` 再执行 | `rust/crates/core/src/ffi.rs` 的 `sc_session_close`、`sc_session_telemetry_start` |
| 任务与会话生命周期绑定 | `Session::close` 统一连坐取消：隧道 `cancel_all`、遥测 `stop`、SFTP `cancel_all` | `rust/crates/core/src/session.rs` 的 `close` |

## 事件与缓冲

| 约束 | 依据 |
|---|---|
| 事件只经 `Session::emit_event(type_name, &payload)` 投递，信封在此一处装配 | `rust/crates/core/src/session.rs` 的 `emit_event` |
| 断开通知只经 `emit_closed_once`；`session_closed` 不受 `is_closed` 抑制 | `rust/crates/core/src/session.rs` 的 `emit_closed_once`、`emit_event` |
| 回调未注册期间数据进 `BoundedBuffer`、事件进 `pending_events`，注册后先事件后数据补投 | `rust/crates/core/src/session.rs` 的 `set_data_cb`、`set_event_cb`、`rust/crates/core/src/ringbuf.rs` |
| 回调内不调用 `sc_*`、不阻塞；传入指针仅回调期间有效 | `rust/crates/core/include/squall_core.h` 文件头 |
