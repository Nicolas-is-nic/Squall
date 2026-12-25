# 错误码、事件与日志

## 错误码

| 约束 | 依据 |
|---|---|
| 错误码常量只定义在 `mod codes`，按分段取值；新增码同时在 `common/error-codes.md` 登记，不得改变分段含义 | `rust/crates/core/src/error.rs`、`common/error-codes.md` |
| 构造用 `ScError::new(codes::X, "中文描述: 细节")`，消息面向使用者 | `rust/crates/core/src/error.rs` 及各模块调用点 |
| russh 错误不在调用点逐个包装，由 `From<russh::Error> for ScError` 统一落到 `CONNECT_FAILED` | `rust/crates/core/src/error.rs` |
| 需要更细分段时在边界改写 code（如 SFTP 初始化失败由 `SFTP_OP_FAILED` 细化为 `SFTP_INIT_FAILED`） | `rust/crates/core/src/sftp.rs` 的 `ensure_client` |
| `ScResult`、`ScValue` 用毕由调用方释放；`ScValue::free` 释放前覆写字节 | `rust/crates/core/src/error.rs` |

## 事件

| 约定 | 依据 |
|---|---|
| 信封固定为 `{ "ver", "type", "payload" }`，只改 payload 内容，不改信封字段名 | `rust/crates/core/src/session.rs` 的 `emit_event` |
| `ver` 与 `common/events.schema.json` 的 `ver.const` 同值 | `rust/crates/core/src/diagnostic.rs`、`common/events.schema.json` |
| 新增事件类型先加进 schema 的 `eventType.enum`，再写发射代码 | `common/events.schema.json` 的 `$defs.eventType` |
| 任务进度按 100ms 或 1% 节流，块粒度原始事件不外发 | `rust/crates/core/src/sftp.rs` 模块注释、`rust/crates/core/include/squall_core.h` |

## 日志

| 约定 | 依据 |
|---|---|
| 核心模块不写日志：可诊断信息写进 `ScError` 的 message 或事件 payload，由客户端呈现 | `rust/crates/core/src/error.rs`、`rust/crates/core/src/session.rs` |
| 唯一的日志门面在凭据模块（stderr，前缀 `[Squall][secret]`），其他模块不另建 | `rust/crates/core/src/secret.rs` 的 `mod log` |

## 改契约时的同步点

事件、错误码、C ABI 三类改动的跨端同步顺序见 `../guides/cross-layer-thinking-guide.md`；信封 `ver` 的三层同步规则见 `AGENTS.md` 契约 2、13。
