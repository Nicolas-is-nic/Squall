# 2.1.2 私钥认证设计

基线 `c833f00`。共享核心负责用户认证的签名算法，两端宿主负责读取本地文件并组装书签。保持现有 C ABI、事件版本、书签字段和错误码分段。

## R1 选择 RSA 签名算法

`rust/crates/core/src/ssh.rs:300,313,343,360` 对每个目标和跳板独立调用 `authenticate`。当前 `:462,487` 固定传入 `None`。Mac 锁定 russh 0.65.0，Windows 锁定 0.65.1。两版 `src/keys/key.rs:90-107` 和 `src/client/encrypted.rs:1409-1418,1435-1443` 都会在公钥探测阶段使用 `ssh-rsa`。服务器可以在签名前拒绝请求。此前系统 SSH 成功使用 `rsa-sha2-512`，尚无修复后应用实测。

采用方案 B，按当前连接的 `best_supported_rsa_hash()` 返回值选择。避免固定 SHA-512 排除只支持 SHA-256 的服务器，也避免逐次降级。仅 RSA 查询，在现有认证超时内完成，超时仍为 3002。非 RSA 保持原行为。

| 返回 | 处理 |
|---|---|
| `Some(Some(hash))` | 使用库选出的 SHA-512 或 SHA-256 |
| `None` | 未取得可用的 RSA 能力信息，尝试 SHA-256 一次。该返回也可能表示列表中没有 RSA |
| `Some(None)` | 库只匹配到旧版 RSA。直接私钥返回 2001，明确说明缺少 RSA SHA-2。代理跳过该 RSA 身份，继续其他身份 |
| 查询失败 | 传播错误，不能当作无扩展信息 |

禁止直接 `flatten()` 使空值重新落到 SHA-1。代理只在出现 RSA 身份时查询，同一连接复用结果，不跨跳板缓存。不更改代理证书、密码、交互认证、主机密钥校验。保持认证失败不重试。若需要将新原因传至两端，使用现有 2001 消息和本地化映射，保留其他失败的原提示。

## R2、R3 从路径到界面

Mac 的 `app/Sources/Squall/Storage/BookmarkStore.swift:324-380` 在组装时展开当前用户 `~`、`~/` 并读取文件，原始路径照常保存。`hopConfig`、`resolveHopChain`、`config` 逐层传播失败，不跳过失败的跳板。`Features/Connect/ConnectionManagerView.swift:433-435` 和 `Features/Terminal/MainWindowView.swift:659-661` 在调用建连之前捕获并显示本地化提示。`Core/SquallCore.swift:151-164` 的独立工厂只有密码测试引用，本次不改变未进入书签流程的接口。

Windows 的 `app-windows/src-tauri/src/store.rs:656-673,713-765,1104-1113` 复用已有 `~/` 和 `~\` 展开，处理单独的 `~`。`auth_json` 和 `collect_hops` 返回可失败结果，`connection_cfg_json` 将错误经 `lib.rs:284-296` 的现有字符串错误通道返回。只传固定错误标识与目标或跳板角色。`app-windows/src/TerminalPane.tsx:399,449-461` 在通用错误处理之前识别，首连和重连都清理当前尝试并给出一次可见提示，不再调度重试。不得把私钥内容传往前端。两端都按缺路径、目录、文件不存在、权限不足或其他读取失败提示如何纠正。路径解析不执行 shell，不展开环境变量，不写回绝对路径。

## R4 兼容和回退

保留显式代理认证。仅在读取文件时检查路径。Mac `SessionStore.swift:162,200,409` 复用既有配置，Windows 每次按书签建连时重新装配。文件可读但格式错误、解密失败和远端拒绝沿用独立路径。已依赖隐式代理回退的书签必须修正文件或主动选代理。仅支持 SHA-1 的服务器无法用该 RSA 身份登录。回退按本任务差异分别撤回核心协商与两端配置错误传播，并重建对应产物，无数据迁移。
