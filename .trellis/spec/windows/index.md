# windows 层规范（Tauri 宿主与 React 前端）

适用范围：`app-windows/`（`app-windows/src-tauri/` Rust 宿主与 `app-windows/src/` React 前端）。两者同层：每个前端 `invoke` 都对应宿主一个命令，改动成对出现。共享核心的规则在 `../core/`。

## 前置阅读

| 顺序 | 读什么 | 取什么 |
|---|---|---|
| 1 | 仓库根 `AGENTS.md`「关键契约」16、17、18、19、20、24、26、29 | 原生拖放、窗格模型、核心 Arc 接口、传输队列与浮窗、宿主同步防坑、快速命令防坑、层级缩进与全屏暂停 |
| 2 | 本文与下表专题文件 | AGENTS.md 未展开的落地形态 |

## 专题文件

| 文件 | 何时读 |
|---|---|
| [directory-structure.md](./directory-structure.md) | 新建文件、找某类代码该放哪 |
| [tauri-host.md](./tauri-host.md) | 新增或修改 Tauri 命令、事件转发、日志 |
| [persistence-and-types.md](./persistence-and-types.md) | 改书签、设置、隧道、快速命令的数据结构 |
| [react-ui.md](./react-ui.md) | 写组件、加文案、订阅事件、改样式、改终端按键或右键菜单 |

## 开工前检查

- [ ] 同一功能在 macOS 端是否已有实现，先查 `../guides/code-reuse-thinking-guide.md` 的对应物表。
- [ ] macOS 侧关于命中区、挤压侧栏、终端抢命中的结论不照搬（AGENTS.md 契约 29f）。
- [ ] 新需求先按 AGENTS.md「版本与方案文档」确认版本号并写方案文档。

## 完成前检查

- [ ] `cd app-windows && npm run build` 通过（AGENTS.md「COMMANDS」）。
- [ ] 改过 `app-windows/src-tauri/` 时 `cd app-windows/src-tauri && cargo check` 与 `cargo test` 通过。
- [ ] 新增或改动的 serde 字段有键名快照断言（AGENTS.md 契约 26a）。
- [ ] 版本号已按 AGENTS.md「版本与方案文档」在 Windows 各处同步。
