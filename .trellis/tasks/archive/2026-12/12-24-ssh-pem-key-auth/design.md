# 2.1.3 私钥解析与停止重试设计

基线为 `dev` 上的 `ff7ae9d`。两端共享同一套认证错误定义，解析结果、关闭事件和重试行为一并验收。

## 解析边界

保持 Mac 与 Windows 的文件读取、书签配置和显式代理选择逻辑。仅调整 `rust/crates/core/src/ssh.rs` 的 `SshAuth::Key`，直连和各跳均调用同一私钥解析函数。借用私钥与口令，避免额外克隆。若必须持有临时副本，成功和提前返回都要清零。不得输出原始库错误、路径、私钥、口令或测试密钥内容。

| 文件头标签 | 处理 |
|---|---|
| `OPENSSH PRIVATE KEY` | 沿用 `PrivateKey::from_openssh`，只对 `is_encrypted()` 为真的密钥调用 `decrypt`。 |
| `RSA PRIVATE KEY` | 仅接受明文 PKCS#1，调用 `russh::keys::decode_secret_key` 时传 `None`。 |
| `PRIVATE KEY`、`EC PRIVATE KEY` | 明文 PKCS#8 和 SEC1 传 `None`，忽略书签残留口令。 |
| `ENCRYPTED PRIVATE KEY` | 加密 PKCS#8 传入已有的非空口令，不裁剪口令空白。算法范围受当前两版 russh 限制。 |

对新增 PEM 输入按内容识别，兼容 LF 和 CRLF。只向库提交有匹配首尾的单个受支持块。拒绝混合块、传统 `Proc-Type` 或 `DEK-Info` 加密头和 PPK，避免通用解码器额外接受范围外格式。不自行实现密码算法。解析成功后复用 `signature_hash`、`PrivateKeyWithHashAlg` 和原认证超时。解析失败直接返回，不尝试其他身份。

## 错误与重连契约

在 `rust/crates/core/src/error.rs` 的 `codes` 和 `common/error-codes.md` 同步登记。沿用版本 4 的 `session_closed`，`reason=error`，整数 `code` 决定提示，`message` 提供安全的中文说明。

| 码 | 判定 | 中文 | 英文 |
|---|---|---|---|
| 2002 | 格式不支持、外层结构或明文解析失败 | 私钥格式不受支持或文件已损坏 | The private key format is unsupported or the file is damaged. |
| 2003 | 已识别为加密私钥，口令缺失或为空 | 请输入私钥口令 | Enter the private key passphrase. |
| 2004 | 已提供口令，解密失败 | 私钥解密失败，请检查口令和文件 | Could not decrypt the private key. Check the passphrase and file. |

损坏的密文、错误口令和库不支持的加密方案可能返回相同错误。对已进入解密且无法细分的失败统一报 2004。2003 只显示提示，不新增交互式口令弹窗。

- Mac 在 `TerminalTabView` 的关闭事件使用 `L10n` 按码翻译。`SessionStore` 复用相同判断，已提示时禁止 `finishReconnect` 再发通用通知。保留原 2001 的 RSA 精确匹配和其他认证提示。
- Windows 在 `TerminalPane` 的 SSH 错误关闭事件按整数码选取 `L10n.ts` 文案，经现有结束会话及 `abandon` 路径清理。保留宿主 6002 及 RSA 2001 的原匹配逻辑。
- 两端使用已有 2xxx 规则阻止首连进入重试、停止进行中的重连，不改退避参数。`reason=normal` 优先解释为退出，不将退出码当成私钥错误。其他 1002、网络错误和超时保持原行为。

## 兼容与回退

无需数据迁移、依赖升级或 C ABI、事件结构变更。旧版客户端即使只识别 2xxx 也会停止重试，具体提示需双端同步。若需回退，整体撤回本次解析、错误码登记和双端映射，重新构建核心和客户端。保留 2.1.2 的签名协商及路径修复，不触碰书签和密钥。
