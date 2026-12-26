# 跨层思考：契约变更流程

一次契约改动要依次穿过 Rust 核心、macOS 客户端、Windows 宿主与前端。下表按改动类型列出必须同步的位置，漏一处即视为未完成（AGENTS.md「跨端闭环」）。

## 新增或修改事件类型

| 步骤 | 位置 |
|---|---|
| 1 | `common/events.schema.json`：在 `$defs.eventType.enum` 登记；不兼容变更升 `ver` |
| 2 | `rust/crates/core/src/diagnostic.rs` 的 `EVENT_VERSION` 只在该文件出现：正式事件、测试通道和 Windows 宿主本地装配失败事件都调用 `event_envelope`，宿主不得另存版本常量 |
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

## 终端协议、SFTP 和外部编辑

### 1. Scope / Trigger

修改终端读泵、协议发送与取消、SFTP 任务派发、下载续传或编辑器回传时，同时核对共享核心和两个客户端。暂存与下载测试使用隔离目录、独立历史文件和清理替身。

### 2. Signatures (command/API/DB)

- `rust/crates/core/src/xfer.rs` 的 `on_incoming` 返回有序的 `Vec<XferOp>`。本地 PTY 执行 `apply_ops_sync`，SSH 读泵等待 `apply_ops_async`。`sc_zmodem_send`、`sc_trzsz_send` 和对应 `*_shared` 共用 `read_files`。
- `sftp::task_new` 返回会话内任务号。完成事件 `sftp_task_done` 携带 `task_id`、`ok`、`code`，列表成功时读取 `data.entries`。Mac `SftpStore` 每会话一个，`TransferQueue` 按窗口共享。
- Windows `localfs.rs` 的 `editor_file_version({path})` 返回 `{size, mtime, digest}` 或 `null`，`editor_snapshot_create({source})` 返回 `{path, size, digest}`，`editor_snapshot_remove({path})` 只清理暂存区内的快照。三个命令在 `lib.rs` 登记，在 `types.ts` 同步 `StagingVersion` 和 `StagingSnapshot`。耗时操作交给 `spawn_blocking`。

### 3. Contracts (request/response/env)

- 只暂留可构成协议标记的尾部。80 毫秒无后续输入或自然结束时交还普通字节。锁内推进协议状态，锁外按序回包和通知。SSH 读泵不得嵌套 `block_on`。
- 每次发送独占应答通道、取消标记和编号。挂载、取消、驱动写入共用 `xfer_writes`。写入取锁后再次检查取消，尾包写完才报告成功。Windows 一次点击只派发一次会话级取消。
- `prepare_send` 在读盘前取会话的 `cancel_generation`，锁外预读。`cancel` 即使看到空闲也递增代次。`commit_send` 在 `xfer_writes` 和 `xfer` 下复查代次与关闭状态。挂载后释放 `xfer`，发送启动通知后才释放 `xfer_writes`。不得在回调内重入核心。
- Zmodem 内部帧头解析返回可选帧头和消费位置。暂存的部分帧头已经消费，外层只可重送尚未缓存的后缀。
- 列表和传输在创建期间可能先收到终态。按会话与任务号暂存，登记后取走一次。断线结束等待并拒绝迟到登记。暂停产生的 4004 保留回调和快照，真正取消才结算失败。
- 下载续传由核心判定。会话内只登记已停写的残片，核对本地路径、原始远端路径、远端大小和修改时间、本地普通文件属性以及全部已下载字节。核对会重新读取远端前缀。无可用记录时保留旧件并独占创建新残片。冲突弹窗前不增加远端请求。
- 外部编辑按会话和区分大小写的完整远端路径分配目录。下载前取 `stat` 基线，回传前再次比较。只上传独立快照。原位回传成功且远端大小匹配才更新基线，另存保留原基线。草稿继续受监测，放弃入口在回传或暂停期间禁用。

### 4. Validation & Error Matrix

| 条件 | 结果 |
| --- | --- |
| 两种协议预读时取消 | 挂载前检测到旧代次时静默退出，不发启动、结束或中止字节，不吞终端输出。挂载后取消必须先启动再结束 |
| 多选中任一文件不可读 | `LOCAL_IO` 列明所有失败项，整批不启动 |
| 当前发送尾包写失败 | 当前任务报告失败 |
| 旧发送编号迟到 | 丢弃旧结果，不得结算新任务 |
| 上传空文件且偏移为零 | 执行创建或截断，远端失败保留草稿 |
| 残片无来源、缺版本、内容不符 | 保留原件，另起下载。重连后不继承旧会话记录 |
| 核对残片时暂停或读错 | 交还已停写登记，不覆盖同键新记录。暂停优先返回 4004，其他读取错误按来源返回。再次继续须重新核对全部前缀 |
| 回传期间再次保存、草稿不可读或原位新基线不明 | 保留待回传状态，终态只清本次快照 |

### 5. Good/Base/Bad Cases

- 正常续传时同一会话在核对前缀后追加，改名成功后移除记录。
- 普通下载从零开始，同名未知残片保持原样。
- 同秒同长度的中段替换也会改变内容。仅核对首尾会放过这类变化。

### 6. Tests Required (with assertion points)

- `xfer::tests` 和 `tunnel::tests::已挂接通道异步协议回包与取消后输出` 覆盖大块与分段输入、PTY 和回环 SSH 握手、取消重发、迟到写入、尾包和唯一终态。
- 用 `SendPhase::Read` 与 `SendPhase::Mounted` 分别截停两种协议，前者断言取消后无事件和字节且立即重发有效，后者断言事件仅一对且顺序正确。Zmodem 对空和非空结束子包逐字节拆分，比对单块结果。
- `sftp::tests` 比对零字节目标、续传内容、原残片和改名重试。`SftpLifecycleTests` 断言断线唤醒、早到结果归属和暂停前后回调次数。
- `ExternalEditRepairTests` 与 Windows `localfs.rs` 测试核对大小写隔离、版本变化、快照清理和序列化。两端另验清空草稿、延迟回执、取消、冲突另存及失败重试。

### 7. Wrong vs Correct

| 错误做法 | 正确做法 |
| --- | --- |
| 取消时只将模式设为空闲，旧线程稍后仍能发送尾包 | 关闭旧应答通道，在写入锁内复核取消状态，按发送编号收尾 |
| 以空闲模式推断没有预读请求，或放开写锁后才发启动通知 | 预读前记录取消代次，挂载前核对，启动通知和取消共用写锁 |
| 以 `.part` 长度或客户端偏移决定续传 | 由核心核对会话、路径、元数据和已下载内容 |
| 收到 4004 一律调用完成回调并删快照 | 暂停回执只解除旧任务号，最终结束再结算 |
| 回传成功就删除编辑器正在使用的文件 | 清本次快照，核对草稿版本后更新待回传状态 |

## 目录传输、拖放与隧道启停

### 1. Scope / Trigger

修改面板拖放、递归传输、隧道创建或会话清理时，核对来源会话、实际目标、任务登记和底层资源释放。

### 2. Signatures (command/API/DB)

- Mac 的 `SftpPanelView.submit(_:to:)` 调用 `SftpBatch.start(_:)`，隧道入口为 `TunnelStore.start(_:session:)`。
- Windows 页内拖动走 `SftpPanel.dispatchDrop` 和 `submit`，外部拖入走 `onDragDropEvent`。两者经 `startTransfer` 进入 `prepareBatch`。`App.onSessionEnd(sessionId)` 接收远端结束和组件卸载清理。
- 两端复用 `sftp_call` 的只读 `probe` 操作，Windows 本地用 `local_batch_names(path)` 和 `local_batch_probe(path)`。保留已有单文件任务及事件版本。
- Rust 的 `sc_tunnel_new`、`sc_tunnel_close` 与宿主 `tunnel_new_shared`、`tunnel_close_shared` 共用 `tunnel_start`、`tunnel_shutdown`。`Session::mark_closed` 调用 `TunnelRegistry::cancel_all`。

### 3. Contracts (request/response/env)

- 指针按下时保存来源路径、条目、指针号及面板身份，松手时检查目标栏和当前会话。目录下载只对存在的最终目标应用冲突策略。仅有 `.part` 时从偏移 0 派发，由核心确认能否续传。
- 只有最新请求成功且路径匹配的目录可以收件，空列表也可就绪。首次异步等待前固定会话、方向、源项和目标。面板按会话保活，切换焦点不注销监听。
- `{"op":"probe","path":"/file"}` 通过 `symlink_metadata` 读属性。只有 `NoSuchFile` 返回 `{"entry":null}`，存在时 `entry` 含 `is_dir`、`is_symlink`、`permissions` 和 `size`。保留权限类型位。Windows 本地属性仅 `NotFound` 返回空值，重解析点按链接处理。
- `preparing` 按会话互斥，冲突决策限本批。`reserved` 覆盖文件和目录，下载按窗口内本地等价路径判重，上传按会话和远端精确路径判重。异步查询或确认后复核占用，再登记目标。整批枚举完且所有文件已结算才释放预留，按原目标合并刷新。
- 队列以 `(sessionId, taskId)` 匹配事件，按条目只消费一次 `batchResult`。创建中和暂停等待停写时禁止继续，暂停的 4004 保留回调。主动取消后隐藏条目，迟到成功或受理失败仍结算为取消。清空排队同时停止准备并解除冲突等待，运行和暂停项保留。
- `tunnel_state` 按会话和 `tunnel_id` 匹配。创建返回前按配置记录会话，返回后复查归属。同步失败不写入运行记录。
- 取消与资源登记由同一把锁保护。R 注册成功后只有一个撤销方，网络请求放到锁外。L、D 监听在取消时释放，`watch` 唤醒等待者，单次 `poll_accept` 返回后释放锁。

### 4. Validation & Error Matrix

| 条件 | 预期结果 |
| --- | --- |
| 目录创建、枚举或单项属性查询失败 | 报告相对路径和原因，其他独立分支继续 |
| 链接、断链、被预留的目标 | 来源链接跳过，目标只允许跳过或重命名，候选名重新查询 |
| 远端类型缺失或为特殊文件 | 报告失败，禁止当作普通文件传输或覆盖 |
| 指针取消、同栏、栏外、面板失效 | 不派发传输 |
| 先停止再收到远端注册成功 | 由注册任务撤销一次，不发 `active` |
| 创建失败或会话已结束 | 清理对应记录，保留其他会话的同号隧道 |

### 5. Good/Base/Bad Cases

- 正常路径覆盖新目录双向传输、R 注册后停止和端口复用。
- 边界路径覆盖空目录、仅有残片、固定端口成功应答不带端口号、取消早于监听任务调度。
- 失败路径覆盖同名文件阻挡、目标端口无效、监听被占用和远端拒绝注册。

### 6. Tests Required (with assertion points)

- `DirectoryTransferTests` 验证先有父目录再派发，跳过冲突后仍补齐缺失文件。Windows 核对拖动源路径、实际落点、每项入队次数、取消与切换会话。
- `SftpSelectionTests` 和 `sftpSelection.test.mjs` 断言范围反向缩短、移除起点和过滤交集。`SftpLifecycleTests`、`sftpBatch.test.mjs` 和 `sftpQueue.test.mjs` 核对百项只有一次最终刷新、延迟受理、不同会话同号回执和取消只结算一次。核心 SFTP 测试分别断言 `probe` 的目录、缺失和拒绝访问。
- `tunnel::tests` 检查原 SSH 保持在线时远端撤销次数及端口。已激活的空闲 L、D 在单停和关闭会话返回后直接重绑，不自拨唤醒。
- `TunnelLifecycleTests` 验证无效端口不留运行记录。Windows 核对关闭 A、保留 B、重开同一配置及迟到结果。

### 7. Wrong vs Correct

| 错误做法 | 正确做法 |
| --- | --- |
| 选择跳过就忽略目录内所有文件 | 逐个检查最终目标是否存在 |
| 批量按文件长度跳过或合并 | 仅普通单文件可合并，批量覆盖从零开始 |
| 以浮窗行消失当作实际停写 | 等待最终回执、受理失败或会话释放 |
| 看到面板行消失就判定端口已释放 | 本地直接重绑，远端核对实际撤销及端口复用 |
| 只按隧道号清理 | 同时匹配会话编号和隧道号 |
