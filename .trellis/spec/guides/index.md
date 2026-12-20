# 思考指南

本目录只放两份与 Squall 直接相关的对照性指南；工程常识不在此重复。

| 指南 | 解决什么 | 何时读 |
|---|---|---|
| [code-reuse-thinking-guide.md](./code-reuse-thinking-guide.md) | macOS 与 Windows 两端对应物对照表 | 新增或修改主题、文案、布局、队列、模型等两端共有的能力之前 |
| [cross-layer-thinking-guide.md](./cross-layer-thinking-guide.md) | 事件、错误码、C ABI、Tauri 命令与数据字段的同步顺序，以及终端协议、SFTP、外部编辑、目录拖放和隧道启停的验收约定 | 改动触及 `common/` 契约文件或跨层接口之前 |

## 何时必须停下来查指南

| 触发 | 去看 |
|---|---|
| 只在一端新增界面能力 | 两端对应物表：先确认另一端是否已有同类实现 |
| 修改 `common/events.schema.json`、`common/error-codes.md`、`rust/crates/core/include/squall_core.h` | 契约变更流程 |
| 修改两端各有一份的常量（主题色、终端主题、默认设置、分屏预设） | 两端对应物表 |
| 准备抽出新的公共模块或工具函数 | 两端对应物表：先确认另一端对应物是否已承担该职责 |
