# 持久化与数据结构

## 文件与目录

数据目录由 `app-windows/src-tauri/src/store.rs` 的 `data_dir()` 决定（Windows 为 `%LOCALAPPDATA%\Squall`），读写一律经同文件的 `load_json`、`write_json`。

| 数据 | 文件 | 说明 |
|---|---|---|
| 书签 | `bookmarks.json` | 密码只存核心加密后的 `secret` 字段 |
| 空文件夹 | `folders.json` | |
| 设置 | `settings.json` | 启动时做一次性迁移并立即落盘 |
| 隧道 | `tunnels.json` | 结构对齐 macOS |
| 快速命令 | `quick_commands.json` | 命令与文件夹同文件 |
| 工作区 | `workspaces.json` | [工作区快照与恢复](../guides/workspace.md)，读取失败禁止覆盖 |

## 结构体写法

| 约束 | 依据 |
|---|---|
| 对前端的序列化结构体标 `#[serde(rename_all = "camelCase")]` | `app-windows/src-tauri/src/store.rs` 的 `Bookmark`、`Settings`、`TunnelConfig`、`QuickCommand` |
| 每个字段都带 `#[serde(default ...)]`，保证旧文件缺字段仍能读 | `app-windows/src-tauri/src/store.rs`；同文件单测「书签旧数据缺连接时间为空」 |
| 可缺省字段用 `Option` 并加 `skip_serializing_if = "Option::is_none"` | `app-windows/src-tauri/src/store.rs` 的 `Bookmark` |
| 字段名含连续大写缩写时显式 `#[serde(rename)]`，并加键名快照断言 | `app-windows/src-tauri/src/store.rs` 的 `QuickCommand`、同文件单测「快速命令键名与前端一致」；AGENTS.md 契约 26a |
| 前端类型在 `app-windows/src/types.ts` 手写镜像（如 `Bookmark`、`AppSettings`、`TunnelConfig`、`QuickCommand`），改宿主结构体必须同步改 | `app-windows/src/types.ts` |
| 默认值与 macOS 端保持一致，保活默认值尤其如此 | `app-windows/src-tauri/src/store.rs` 的 `default_*` 函数；AGENTS.md 契约 22 |
| 一次性迁移靠持久化标记位防重复触发 | `app-windows/src-tauri/src/store.rs` 的 `Settings.keepalive_migrated` |

## 测试与导入导出

| 约束 | 依据 |
|---|---|
| 持久化单测用 `Store::open(dir)` 注入构建产物目录下 store-tests 的临时目录，不碰用户数据目录 | `app-windows/src-tauri/src/store.rs` 的 `#[cfg(test)] mod tests` |
| 导出产物是与 macOS 一致的二进制文件，核心返回的 base64 在命令层解码；判重与合并语义见 AGENTS.md 契约 12 | `app-windows/src-tauri/src/lib.rs` 的 `export_bookmarks`、`import_bookmarks` |
