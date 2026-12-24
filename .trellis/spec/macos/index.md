# macos 层规范（Swift 客户端）

适用范围：`app/` 下的 SwiftPM 包（`app/Sources/Squall`、`app/Tests/SquallTests`）。不含 `vendor/SwiftTerm/`（上游快照，只读）。

## 前置阅读

| 顺序 | 读什么 | 取什么 |
|---|---|---|
| 1 | 仓库根 `AGENTS.md`「关键契约」（16、17、24、26、29 为 Windows 专属，其余均适用）与「CODING STANDARDS」 | C ABI 边界、订阅冲积压、SwiftUI 三禁、终端命中劫持、分屏几何、重连、快速命令侧栏、资源加载、命中区与挤压布局 |
| 2 | 本文与下表专题文件 | AGENTS.md 未展开的落地形态 |

## 专题文件

| 文件 | 何时读 |
|---|---|
| [directory-structure.md](./directory-structure.md) | 新建文件、找某类代码该放哪 |
| [c-abi-bridge.md](./c-abi-bridge.md) | 调用 Rust 核心、加桥接方法、订阅事件、关闭会话或释放回调上下文 |
| [swiftui-and-state.md](./swiftui-and-state.md) | 新建视图、Store、浮层，取色与公共控件 |
| [l10n-and-theme.md](./l10n-and-theme.md) | 加文案、改主题或字体 |
| [storage.md](./storage.md) | 加持久化字段、写日志、定位资源文件 |

## 开工前检查

- [ ] 同一功能在 Windows 端是否已有实现，先查 `../guides/code-reuse-thinking-guide.md` 的对应物表。
- [ ] 新需求先按 AGENTS.md「版本与方案文档」确认版本号并写方案文档。

## 完成前检查

- [ ] `cd app && swift build`、`cd app && swift test` 通过（AGENTS.md「COMMANDS」）。
- [ ] 改过 `.rs` 时已重跑 `./scripts/build-core.sh`；验收用 `./scripts/build-app.sh` 安装到 `/Applications`，不用 `swift run`。
- [ ] 新增文案键中英齐备（`app/Tests/SquallTests/BrandL10nTests.swift`）。
- [ ] 新增浮层已并入 `floatingLayerActive`，并与既有浮层互斥（AGENTS.md 契约 11、25c）。
- [ ] 调试用的 `NSLog` 已全部删除（AGENTS.md「NOTES」GUI 调试）。
