# Squall 错误码分段表（契约，与 events.schema.json 同版本冻结）

所有 C ABI 函数返回 `sc_result { code, message }`，成功码为 0。Swift 侧按分段映射领域错误类型。

| 分段 | 含义 | 典型场景 |
|---|---|---|
| 0 | 成功 | - |
| 1xxx | 参数与契约错误 | cfg_json 解析失败、字段缺失、answer 未收到 prompt 即调用、句柄为空 |
| 2xxx | 认证失败 | 密码/私钥/agent 认证被拒、无可用认证方式 |
| 3xxx | 网络与传输层 | TCP 连接失败、超时、代理连接失败、对端异常断开（含缓冲溢出触发的断开） |
| 4xxx | SFTP 操作 | 目录列表、stat、上传下载等 SFTP 协议层错误 |
| 5xxx | 协议状态机（zmodem/trzsz） | 帧错误、校验失败、状态机非法状态 |
| 6xxx | 本地资源 | PTY 创建失败、本地文件读写失败 |
| 9xxx | 内部错误（含 panic 捕获） | catch_unwind 捕获的 Rust panic、不变量破坏 |

具体错误码明细随实现补充到本文件；新增错误码不得改变分段含义。

## 4xxx SFTP 操作明细（M2 冻结）

| 码 | 含义 | 场景 |
|---|---|---|
| 4001 | 非 SSH 会话或未连接 | 本地 PTY 会话上调用 sc_sftp_*、SSH 连接未建立 |
| 4002 | SFTP 通道初始化失败 | channel_open/子系统请求/协议握手失败 |
| 4003 | SFTP 协议操作失败 | stat/mkdir/rename/read/write 等对端返回错误 |
| 4004 | 传输已取消 | sc_transfer_cancel 命中、会话关闭连坐取消、或取消已结束的任务 |

## 7xxx 凭据库（方案 B 2026-11-04 冻结）

| 码 | 含义 | 场景 |
|---|---|---|
| 7001 | 凭据模块未初始化 | sc_secret_init 未调用或失败后调用 encrypt/decrypt/export/import |
| 7002 | 解密失败 | 密文损坏（个别行）或本机密钥链变更（机器标识/salt 变化，check 行同样失败） |
| 7003 | 导入口令错误或文件损坏 | GCM tag 校验失败（二者不可区分是密码学事实） |
| 7004 | 导出文件格式/版本不受支持 | magic 不符、version/kdf_id 不识别、长度不足 |

配套映射：init 文件类失败沿用 6002；非法 base64、超短 blob 用 1001。
