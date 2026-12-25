# Tauri 宿主

## 命令

| 约束 | 依据 |
|---|---|
| `lib.rs` 只放薄包装：`#[tauri::command]` 函数取 `State` 后转调 `SessionHub`、`Store` 或 `localfs`，业务逻辑不写在包装层 | `app-windows/src-tauri/src/lib.rs` 的 `write_session`、`save_bookmark` |
| 错误统一经 `err_text` 转成 `"code: message"` 字符串返回前端，不另造错误格式 | `app-windows/src-tauri/src/lib.rs` 的 `err_text` |
| 每个命令必须登记到 `run()` 的 `generate_handler![]`；前端 `invoke` 用与函数同名的 snake_case，参数用 camelCase | `app-windows/src-tauri/src/lib.rs` 的 `run()`、`app-windows/src/App.tsx` 的 `invoke` 调用 |
| 会阻塞的命令（网络往返、进程启动、PowerShell）必须 `async fn` 加 `tauri::async_runtime::spawn_blocking` | `app-windows/src-tauri/src/lib.rs` 的 `sftp_call`、`export_bookmarks`，`app-windows/src-tauri/src/localfs.rs` 的 `recycle_path`；AGENTS.md 契约 24b |
| 按书签连接时凭据与跳板链由宿主解析，前端不持有各跳明文口令 | `app-windows/src-tauri/src/lib.rs` 的 `create_ssh_session_for_bookmark` |

## 会话与事件

| 约束 | 依据 |
|---|---|
| 每个会话一条写线程和一条数据泵，输出按时间或字节阈值合批后经 `Channel` 送前端 | `app-windows/src-tauri/src/session_hub.rs` 的 `register`、`spawn_data_pump` |
| 核心事件经回调转 `app.emit("squall://event", ...)`，负载带 `session_id` 与 `client_key` 供前端路由 | `app-windows/src-tauri/src/session_hub.rs` 的 `event_trampoline` |
| 宿主主动关闭会话不产生 `session_closed` 事件；依赖该事件的清理要另挂组件卸载点 | `rust/crates/core/src/session.rs` 的 `close`；AGENTS.md 契约 24a |
| 宿主直调核心的 `Arc` 版接口（`*_shared`），改动后两端各验一次 | `app-windows/src-tauri/src/session_hub.rs` 的 `tunnel_new`、`zmodem_send`；AGENTS.md 契约 18 |
| 连接测试请求由 `SshTestHub` 按窗口标识和请求标识管理。配置装配放阻塞线程，装配前即可取消。结果派发或通道断开后在回调外释放请求，窗口关闭时清理该窗口的全部请求。失败信封调用核心 `event_envelope` | `app-windows/src-tauri/src/ssh_test.rs` |

## 日志与能力

| 约束 | 依据 |
|---|---|
| `crate::logging::log(...)` 写入数据目录下的 logs 子目录。正式关闭事件仅记录会话号、事件类型、已知原因和错误码。测试通道不写会话日志 | `app-windows/src-tauri/src/session_hub.rs` 的 `closed_event_log` 和 `event_trampoline` |
| 前端用到的新插件能力要在白名单登记，当前只有 `core:default`、`dialog:default` | `app-windows/src-tauri/capabilities/default.json` |
| 窗口配置（拖放、CSP、单实例）改 `app-windows/src-tauri/tauri.conf.json` 与 `app-windows/src-tauri/src/lib.rs` 的插件注册；相关陷阱见 AGENTS.md 契约 16 与 24 首段 | `app-windows/src-tauri/tauri.conf.json`、`app-windows/src-tauri/src/lib.rs` 的 `run()` |
