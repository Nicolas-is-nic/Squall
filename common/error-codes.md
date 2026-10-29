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
