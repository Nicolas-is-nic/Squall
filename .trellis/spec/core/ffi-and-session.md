# C ABI 导出与会话

导出函数形态与包裹函数定义在 `rust/crates/core/src/panic_guard.rs`，范例均在 `rust/crates/core/src/ffi.rs`。

## 导出函数的三种形态

| 返回形态 | 包裹方式 | 约定 | 范例 |
|---|---|---|---|
| `ScResult` | `guard_result` | 失败只走 `ScResult { code, message }` | `sc_session_write` |
| 句柄或编号，外加 `result` 出参 | `guard_opt` | 失败返回空句柄或 0，错误经出参送达，不开第二条错误通道 | `sc_session_new`、`sc_sftp_task_new`、`sc_tunnel_new` |
| 无返回（释放类） | 判空后直接释放 | 幂等，空指针安全 | `sc_result_free`、`sc_value_free` |

## 写法约束

| 约束 | 依据 |
|---|---|
| 导出用 `#[unsafe(no_mangle)] pub extern "C" fn sc_*`，函数名前缀固定 `sc_` | `rust/crates/core/src/ffi.rs` |
| 按约定收裸指针、不标 `unsafe`，由文件顶 `#![allow(clippy::not_unsafe_ptr_arg_deref)]` 放行 | `rust/crates/core/src/ffi.rs` 文件头 |
| 每个 `unsafe` 块上方写一行 `// 安全：…`，说明调用方保证的不变量 | `rust/crates/core/src/ffi.rs`、`rust/crates/core/src/session.rs`、`rust/crates/core/src/error.rs` |
| 入参指针先判空（`codes::INVALID_ARG`），再校验 UTF-8 与 JSON 解析，失败落到 `1xxx` | `rust/crates/core/src/ffi.rs` 的 `sc_session_answer`、`parse_cstr`、`parse_paths` |
| panic 一律由 `panic_guard` 捕获并转 `codes::PANIC`；不得给 release profile 设 `panic = "abort"` | `rust/crates/core/src/panic_guard.rs` 模块注释 |
| 后台任务一律 `crate::ssh::runtime().spawn(...)`，同步门面用 `runtime().block_on(...)`；禁止裸 `tokio::spawn` | `rust/crates/core/src/session.rs` 的 `attach_ssh`、`rust/crates/core/src/sftp.rs` 的 `sftp_call`、`rust/crates/core/src/telemetry.rs` 的 `start` |
| 凭据材料用后调 `crate::zeroize::zeroize_string` | `rust/crates/core/src/ssh.rs` 认证分支 |

## 句柄规则

| 场景 | 写法 | 依据 |
|---|---|---|
| 由句柄取会话引用 | `session_from(handle)`，只借用，不收回所有权 | `rust/crates/core/src/ffi.rs` 的 `session_from` |
| FFI 内需要持有 `Arc<Session>` 让后台任务续命 | 先 `Arc::increment_strong_count(ptr)` 再 `Arc::from_raw(ptr)`；不得用 `from_raw` 加 `forget` | `rust/crates/core/src/ffi.rs` 的 `sc_session_telemetry_start`、`sc_sftp_task_new` |
| 会话已关闭 | `sc_session_close` 后句柄进 `graveyard()` 保活；业务入口先查 `is_closed()` 再执行 | `rust/crates/core/src/ffi.rs` 的 `sc_session_close`、`sc_session_telemetry_start` |
| 任务与会话生命周期绑定 | `Session::close` 统一连坐取消：隧道 `cancel_all`、遥测 `stop`、SFTP `cancel_all` | `rust/crates/core/src/session.rs` 的 `close` |

## 事件与缓冲

| 约束 | 依据 |
|---|---|
| 事件只经 `Session::emit_event(type_name, &payload)` 投递，信封在此一处装配 | `rust/crates/core/src/session.rs` 的 `emit_event` |
| 断开通知只经 `emit_closed_once`；`session_closed` 不受 `is_closed` 抑制 | `rust/crates/core/src/session.rs` 的 `emit_closed_once`、`emit_event` |
| 回调未注册期间数据进 `BoundedBuffer`、事件进 `pending_events`，注册后先事件后数据补投 | `rust/crates/core/src/session.rs` 的 `set_data_cb`、`set_event_cb`、`rust/crates/core/src/ringbuf.rs` |
| 回调内不调用 `sc_*`、不阻塞；传入指针仅回调期间有效 | `rust/crates/core/include/squall_core.h` 文件头 |

## 本地 PTY 关闭顺序

`Session::new_local` 为 `run_pump` 克隆独立读端。`mark_closed` 持有 `cleanup` 锁等待子进程退出。持续输出时，读泵如果停止读取却仍持有主端副本等锁，子进程可能无法退出。读泵结束读取时必须显式 `drop(reader)`，不能等函数返回再析构。

| 触发条件 | 读泵收尾 | 验证 |
| --- | --- | --- |
| 正常 EOF | 释放读端，处理剩余尾缀，再清理 | 普通退出只发一次 `peer_closed`，代码为 0，晚注册仍能收到积压 |
| 分发时缓冲溢出 | 释放读端，再调用 `finish_with_overflow` | 只发一次 `buffer_overflow`，代码为 `BUFFER_OVERFLOW` |
| 宿主主动关闭 | 先在 `callbacks` 锁内停止回调。读泵退出循环后先释放读端，再竞争清理锁 | 显式关闭返回后不再访问回调上下文。高速和分批输出中关闭均能返回 |

`session::lifecycle_tests::读泵先释放读端再清理且终态正确` 持有清理锁，要求在解锁前收到读端析构通知，随后核对终态次数、原因和代码。Mac 的 `SessionReclamationTests` 使用真实本地进程，要求关闭和数据流结束均在 5 秒内完成，并检查 [Swift 回调上下文回收](../macos/c-abi-bridge.md#断线处理)。

## 主机密钥确认与保存

### 1. 适用范围

直连和每一级跳板的 `host_key_prompt`。两端共用核心确认入口。

### 2. 接口

`Session::register_host_prompt(PendingHostKey)` 将主机、端口、有效保存路径、公钥和一次性应答通道一起登记。`Session::confirm_host_key(accept, write_known_hosts)` 返回 `Result<(), ScError>`。C ABI 和 Tauri 命令参数保持不变。

### 3. 行为约定

调用方只消费当前提示一次。写入使用发出提示的 `SquallHandler` 所属地址和路径。文件操作在取出提示并释放锁后执行。仅追加现有格式的条目，保留同算法密钥变更检查。

### 4. 结果与错误

| 条件 | 核心与界面结果 |
| --- | --- |
| 仅本次接受 | 应答为接受，不写文件 |
| 接受并保存成功 | 写完完整条目后才可提示保存成功 |
| 目录创建、打开或写入失败 | 仍应答接受，向调用方返回 `LOCAL_IO`（6002），两端提示未保存 |
| 没有待确认提示 | 返回 `ANSWER_WITHOUT_PROMPT`，不写文件 |

### 5. 典型场景

首次保存陌生主机，后续连接识别相同密钥。跳板可指定自己的文件。已有冲突记录仍按原规则提示变更。

### 6. 必测项

`ssh::lifecycle_tests` 的两条主机保存测试核对跳板回读、目标文件未写、仅本次接受、失败码与交互认证继续。回环复验用测试路径，断开后再次确认不得报告保存成功。

### 7. 易错点

用最终目标配置保存跳板公钥会错记归属。应随每次提示保存对应上下文。应答通道收到接受只表明本次可继续，界面还要检查写入结果。

## 书签私钥与 RSA 用户认证

### 1. 适用范围

直连目标和每一级跳板各自选择用户认证算法。此选择独立于服务器主机密钥校验。

### 2. 接口

Mac 从 `BookmarkStore.config(for:settings:)` 装配，Windows 从 `Store::connection_cfg_json` 装配。核心 `ssh.rs` 的 `signature_hash` 使用当前 `Handle::best_supported_rsa_hash()` 的结果，私钥和代理签名都传入所选哈希。

`SshAuth::Key { private_key: String, passphrase: Option<String> }` 由 `ssh.rs` 的 `parse_private_key(&str, Option<&str>)` 借用解析。失败时由 `emit_closed_once` 投递版本 4 的 `session_closed`，`payload.reason` 为 `error`。两端按整数 `payload.code` 选择本地化提示。Windows 宿主记录关闭事件，`payload.message` 只能包含固定说明，不得拼接原始库错误、私钥或口令。

### 3. 行为约定

书签 `keyPath` 在读取时展开当前用户的 `~/`，Windows 同时接受 `~\`。保留书签原文。只有显式选择代理才能构造 `SshAuth::Agent`。仅 RSA 查询算法，计入认证超时。同一连接的代理身份可复用结果，下一跳独立查询。

只接收首尾标签一致的单个私钥块，支持 LF 和 CRLF。OpenSSH 使用 `PrivateKey::from_openssh`，仅在 `is_encrypted()` 时解密。明文 PKCS#1 RSA、PKCS#8 和 SEC1 EC 调用 `russh::keys::decode_secret_key` 时传 `None`。加密 PKCS#8 的算法兼容性以锁定的 russh 为限。识别为加密私钥时传入非空口令原文，保留首尾空白。拒绝 PPK、混合块、带传统加密头的 PEM。失败后不再尝试其他身份。

### 4. 结果与错误

| 输入 | 结果 |
|---|---|
| `Some(Some(hash))` | 采用库选出的 SHA-512 或 SHA-256 |
| `None` | 未匹配到 RSA 能力信息，尝试一次 SHA-256 |
| `Some(None)` | 该 RSA 身份不可用。直接私钥返回 2001 和「服务器不支持 RSA SHA-2 签名」，代理可尝试其他身份 |
| 查询错误或超时 | 传播错误，超时仍为 3002 |
| 本地路径错误 | Mac 抛出 `BookmarkKeyError`，Windows 通过 `err_text` 返回 `6002: private_key:<target或hop>:<原因>`，宿主在创建会话前提示目标或跳板及原因，停止本次连接，禁止改用其他凭据 |
| 格式不支持、外层结构无效或明文解析失败 | 2002，私钥格式不受支持或文件已损坏 |
| 加密 OpenSSH 或加密 PKCS#8 缺少口令或口令为空 | 2003，请输入私钥口令 |
| 已提供非空口令但解密失败 | 2004，私钥解密失败，请检查口令和文件。密文损坏与口令错误可能无法区分 |

### 5. 典型场景

RSA 私钥可用时按服务器能力登录。代理中的 RSA 身份不兼容时，仍可使用 Ed25519。跳板路径指向目录时，即使目标可用也要停止。

目标或跳板返回 2002、2003、2004 时，首连不启动重试，重连中清理调度并保留空槽位，每次失败只提示一次。`reason=normal` 时相同数字是远端退出码。普通 1002 和网络中断仍按原策略处理。

### 6. 必测项

`ssh::rsa_auth` 核对实际算法名、查询次数、非 RSA 和错误分支。双端书签测试使用隔离文件，断言简写与绝对路径等价，读取失败不会生成代理配置。Windows 重新装配失败也应停止重试。

`ssh::pem_auth` 使用合成样本和独立的预期公钥核对各格式、换行、残留口令、错误分类和 RSA SHA-2 选择。Mac 的 `PrivateKeyAuthTests` 和 Windows 的 `app-windows/tests/sshKeyAuth.test.mjs` 直接调用生产关闭事件处理入口，覆盖首连、重连、单次双语提示、正常退出及网络重试。

### 7. 易错点

`PrivateKeyWithHashAlg::new(key, None)` 对 RSA 会请求 `ssh-rsa`。不要将查询结果直接 `flatten()`。先区分未获信息和只匹配旧算法，再将 `Some(hash)` 传给 RSA 认证接口。

明文 PKCS#8 和 SEC1 即使书签有残留口令也必须传 `None`。传入 `Some` 会让 russh 进入解密分支。私钥内容错误若沿用普通 1002，将触发无效重试。专用错误使用上述 2xxx 码，不按提示文字判断是否重试。
