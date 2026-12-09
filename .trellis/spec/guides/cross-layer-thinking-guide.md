# 跨层思考：契约变更流程

一次契约改动要依次穿过 Rust 核心、macOS 客户端、Windows 宿主与前端。下表按改动类型列出必须同步的位置，漏一处即视为未完成（AGENTS.md「跨端闭环」）。

## 新增或修改事件类型

| 步骤 | 位置 |
|---|---|
| 1 | `common/events.schema.json`：在 `$defs.eventType.enum` 登记；不兼容变更升 `ver` |
| 2 | `rust/crates/core/src/session.rs`：`emit_event` 内的 `ver`；在所属模块发射 |
| 3 | macOS：`app/Sources/Squall/Core/SquallCore.swift` 的 `contractVer`，`app/Sources/Squall/Session/TerminalSession.swift` 的 `deliver` 路由，以及消费该事件的 Store |
| 4 | Windows：`app-windows/src/TerminalPane.tsx` 的 `CONTRACT_VER` 与事件分支，`app-windows/src/types.ts` 的负载类型 |
| 5 | 重跑 `./scripts/build-core.sh` 后两端各验一次 |

## 新增错误码

| 步骤 | 位置 |
|---|---|
| 1 | `rust/crates/core/src/error.rs` 的 `mod codes`，分段不变 |
| 2 | `common/error-codes.md` 对应分段的明细表 |
| 3 | 按码段分支的调用方：两端把 2xxx 整段视为认证失败且不重连，见 `app/Sources/Squall/Session/SessionStore.swift`、`app-windows/src/TerminalPane.tsx`；AGENTS.md 契约 22 |

## 新增 C ABI 函数

| 步骤 | 位置 |
|---|---|
| 1 | `rust/crates/core/src/ffi.rs`：按 `../core/ffi-and-session.md` 选包裹方式 |
| 2 | `rust/crates/core/include/squall_core.h`：写声明（随 `./scripts/build-core.sh` 打进 xcframework） |
| 3 | macOS：`app/Sources/Squall/Session/TerminalSession.swift` 新增 `*Bridge` 方法 |
| 4 | Windows 宿主：`app-windows/src-tauri/src/session_hub.rs` 加方法，`app-windows/src-tauri/src/lib.rs` 加命令并登记到 `generate_handler!` |
| 5 | Windows 前端：在对应组件 `invoke`，调用点集中在 `app-windows/src/TerminalPane.tsx`、`app-windows/src/App.tsx`、`app-windows/src/SftpPanel.tsx` |

## 新增 Tauri 命令或插件

| 步骤 | 位置 |
|---|---|
| 1 | `app-windows/src-tauri/src/lib.rs`：命令包装与注册；新插件另加 `.plugin(...)` |
| 2 | `app-windows/src-tauri/capabilities/default.json`：新插件的能力白名单 |
| 3 | `app-windows/src/types.ts`：入参与返回类型 |

## 改书签、设置、隧道、快速命令字段

| 步骤 | 位置 |
|---|---|
| 1 | Windows：`app-windows/src-tauri/src/store.rs` 的结构体与默认值，`app-windows/src/types.ts` 的镜像类型 |
| 2 | macOS：对应 Store 的模型与持久化写法（见 `../macos/storage.md`） |
| 3 | 两端文案字典各补键：`app/Sources/Squall/Core/L10n.swift`、`app-windows/src/L10n.ts` |
| 4 | 导入导出往返验证：`app/Sources/Squall/Storage/BookmarkStore.swift` 的 `exportPayload`、`importMerge`，`app-windows/src-tauri/src/store.rs` 的 `import_bookmarks`（AGENTS.md 契约 12） |

## 提交前

- [ ] 上表每一行都能指到已改的文件，或写明本次不涉及的原因。
- [ ] 两端验证命令已跑（AGENTS.md「COMMANDS」）。
- [ ] 已在对端方案文档的同步清单里回填（AGENTS.md「跨端闭环」）。
