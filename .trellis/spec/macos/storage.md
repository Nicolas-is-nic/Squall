# 持久化、资源与日志

## 书签库（GRDB）

| 约束 | 依据 |
|---|---|
| 库文件为用户数据目录下的 `bookmarks.sqlite`，队列由 `BookmarkStore` 持有并经 `database` 暴露；其他本地表建在同一队列 | `app/Sources/Squall/Storage/BookmarkStore.swift`；AGENTS.md 契约 25f |
| 工作区 | `WorkspaceStore` 复用书签队列，表结构与恢复校验见[工作区快照与恢复](../guides/workspace.md) |
| 新表在 `BookmarkStore.init` 里用 `create(table:ifNotExists:)` 建 | `app/Sources/Squall/Storage/BookmarkStore.swift` 的 `init` |
| 新列不能只改建表语句：先 `db.columns(in:)` 自检，缺列再 `db.alter(table:)` 补，否则旧库读不出 | `app/Sources/Squall/Storage/BookmarkStore.swift` 的「旧库补列」段 |
| 列名沿用既有写法（既有列混用 `auth_kind` 与 `keyPath` 两种风格），模型侧映射写在 `CodingKeys` | `app/Sources/Squall/Storage/BookmarkStore.swift` 的 `Bookmark` 与建表语句 |
| 导出全量装配，导入不校验不丢弃 | `app/Sources/Squall/Storage/BookmarkStore.swift` 的 `exportPayload`、`importMerge`；AGENTS.md 契约 12 |
| 旧存储迁移失败时保留数据，下次启动重试 | `app/Sources/Squall/Storage/BookmarkStore.swift` 的迁移分支；AGENTS.md 契约 25f |

## 设置与凭据

| 数据 | 位置 | 依据 |
|---|---|---|
| 应用设置 | `UserDefaults`，键名见各属性的 `didSet` | `app/Sources/Squall/Storage/SettingsStore.swift` |
| 书签密码与加密材料 | 经核心凭据库（`sc_secret_*`），明文不落盘不写日志 | `app/Sources/Squall/Storage/SecretStore.swift`；AGENTS.md 契约 5 |
| 外部编辑暂存 | `~/Library/Application Support/Squall/editor-staging`，启动时清空 | `app/Sources/Squall/Features/Sftp/ExternalEditStore.swift`、`app/Sources/Squall/SquallApp.swift`；AGENTS.md 契约 23 |
| 暂存文件名 | 完整远端路径决定隔离目录。文件名转义后含扩展名最多 200 个 UTF-8 字节，给 `.part` 和重名后缀留空间 | `ExternalEditStore.safeFileName`，`ExternalEditRepairTests` 实建长扩展名残片 |
| 回传快照 | 准备失败用 `sftp.edit.snapshotFailed` 提示，释放占位、保留草稿。历史仅对符合快照前后缀和 UUID 的上传记录显示远端目标名，另存显示副本名，不增加持久化字段 | `SftpStore.uploadStaged`、`TransferHistoryEntry.displayName`，核对成功、失败、重载和普通上传 |
| 测试隔离 | `TransferQueue` 传入临时 `historyURL`。会修改偏好的测试还需传独立 `defaults`，仅清理对应套件。独立 SwiftPM 构建目录不能隔离标准偏好 | `DirectoryTransferTests` |

## SFTP 本地起始目录

`LocalPaneModel.init(defaults:homeDirectory:)` 读取 `startDirectoryLocal`。留空时打开主目录。已配置的目录即使内容为空也应保留。仅首次列出自定义目录时遇到 `CocoaError.fileReadNoSuchFile` 或 `.fileNoSuchFile` 才回退到主目录，不回写偏好，不把失效路径加入返回历史。

主目录读取成功后，`readyPath` 与 `path` 一致，前台面板通过 `takeStartDirectoryNotice()` 取一次提示。读取失败时保留错误，`readyPath` 为 `nil`，不能发起批量传输。权限不足和手动导航失败均保留原行为，不能用 `fileExists` 返回 `false` 代替错误码判断。

`LocalPaneStartDirectoryTests` 使用独立偏好套件和临时主目录，核对回退、目录恢复、提示次数、权限错误及导航历史。

## 资源文件

| 约束 | 依据 |
|---|---|
| 资源 bundle 在 Release 下经 `Bundle.main.resourceURL` 定位，`Bundle.module` 只在 `#if DEBUG` 回落 | `app/Sources/Squall/Features/Common/FontAssets.swift`；AGENTS.md 契约 27 |
| 新资源放 `app/Sources/Squall/Resources/`，由 `app/Package.swift` 的 `.process("Resources")` 打包 | `app/Package.swift` |

## 日志

| 约束 | 依据 |
|---|---|
| 只用 `NSLog("[Squall] …")`，且只打在失败或异常分支；不用 `print` | `app/Sources/Squall/Storage/BookmarkStore.swift`、`app/Sources/Squall/Core/SquallCore.swift`、`app/Sources/Squall/Session/TerminalSession.swift` |
| 定位问题临时加的日志在修完后删除，查看方式见 AGENTS.md「NOTES」GUI 调试 | `AGENTS.md`「NOTES」GUI 调试 |
