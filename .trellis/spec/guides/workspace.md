# 工作区快照与恢复

## 适用范围

更改工作区保存、分屏结构、空槽模型或书签建连时，检查 macOS 和 Windows 两端。工作区仅保存在本机，不参与书签迁移或导出。

## 存储与接口

- macOS 通过 `BookmarkStore.database` 访问 `workspaces(name TEXT PRIMARY KEY, snapshot BLOB NOT NULL)`。`WorkspaceStore.list()` 读取 JSON，`save(_:overwrite:)` 区分新增与更新，`delete(name:)` 只删除快照。
- Windows 通过 `list_workspaces()`、`save_workspace({item, overwrite})`、`delete_workspace({name})` 返回完整 `Workspace[]`。`store/workspace.rs` 在 `workspace_lock` 内完成读取、校验、写入同目录临时文件和替换 `workspaces.json`。只有文件不存在才初始化为空列表。

## 版本 1 契约

名称去首尾空白、规范化为 NFC，按名称区分大小写。保存 `version`、`name`、`selectedTab`、有序 `tabs`。每项保存 `title`、`focusedPane`、分屏树和有序 `panes`。下标从 0 开始。macOS 采用 `layout: SplitNode` 和 `Workspace.Pane` 的 Codable 编码。Windows 采用 `split: SplitNode`，每个窗格只含 `kind`，取值 `local`、`empty` 或 `bookmark`，最后一种另有 `bookmarkId`。

## 校验与错误

| 条件 | 处理 |
|---|---|
| 未知版本、空名称、标签数超出 1 至 64、窗格数超出 1 至 3 | 拒绝保存或加载，保留原数据 |
| 焦点越界、分屏叶子不与槽位一一对应、比例不在开区间 (0, 1) | 整体验证失败，禁止部分建连 |
| 目标书签丢失或配置不可用 | 仅对应槽位留空并提示，其他目标继续 |
| 创建会话后槽位已关闭 | 关闭迟到的会话，不改其他槽位 |

## 恢复示例

首页保存时选中下标回落到 0。重复打开同一工作区时，新标签追加在窗口末尾。重复引用同一书签时，各槽位独立创建会话。Windows 每次重建 `id` 与 `clientKey`。无书签的 SSH 保留空槽。

## 回归测试

`WorkspaceTests` 核对数据库往返、布局、来源、焦点与异步填槽。`tests/workspace.test.mjs` 核对字段白名单、最新书签和会话隔离。宿主测试 `工作区字段往返与损坏保护` 核对 serde 键名、覆盖语义和损坏文件保护。

## 易错路径

不能从旧 `reconnectConfig` 或完整 `Connection` 直接生成快照。前者在空槽里可能仍有值，后者包含认证字段。Mac 先检查 `pendingSource` 和 `session`，Windows 从 `connection` 提取窗格种类与书签标识。连接成功仍以 `session_opened` 为准。
