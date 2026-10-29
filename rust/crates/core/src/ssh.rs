//! SSH 会话实现（M1）：russh 0.65 + 全局 tokio 运行时。
//!
//! 流程：connect（host key 经事件回路交 Swift 确认）→ 认证（密码/私钥，
//! 失败后自动尝试键盘交互，2FA 提示经 auth_prompt 事件往返）→ 请求 PTY + shell
//! → attach_ssh 启动数据泵。
//! 认证材料用后零化（契约 4.2）。

use crate::error::codes;
use crate::error::ScError;
use crate::session::Session;
use russh::client::AuthResult;
use russh::client::Handle;
use russh::client::Handler;
use russh::client::KeyboardInteractiveAuthResponse;
use russh::keys::PrivateKey;
use russh::keys::PrivateKeyWithHashAlg;
use serde::Deserialize;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

/// SSH 认证方式（cfg_json.ssh.auth 字段）
#[derive(Debug, Clone, Deserialize)]
pub enum SshAuth {
    Password { password: String },
    Key { private_key: String, passphrase: Option<String> },
    /// ssh-agent 认证（经 SSH_AUTH_SOCK 枚举身份逐个尝试）
    Agent,
}

/// SSH 会话配置（cfg_json.ssh 字段）
#[derive(Debug, Clone, Deserialize)]
pub struct SshConfig {
    pub host: String,
    pub port: Option<u16>,
    pub username: String,
    pub auth: SshAuth,
    #[serde(default = "default_term")]
    pub term: String,
    #[serde(default)]
    pub known_hosts_path: Option<String>,
}

fn default_term() -> String {
    "xterm-256color".to_string()
}

/// 全局 tokio 运行时（FFI 同步门面下的异步世界；与 Swift 并发域隔离）
pub fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: std::sync::OnceLock<tokio::runtime::Runtime> = std::sync::OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("tokio 运行时初始化失败")
    })
}

/// russh 客户端 Handler：host key 校验经事件回路交 Swift 决策
pub struct SquallHandler {
    session: Arc<Session>,
    host: String,
    port: u16,
    known_hosts_path: Option<String>,
}

impl Handler for SquallHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_key: &russh::keys::PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        use russh::keys::PublicKeyOrCertificate;
        let key = match server_key {
            PublicKeyOrCertificate::PublicKey { key, .. } => key.clone(),
            PublicKeyOrCertificate::Certificate(c) => {
                russh::keys::PublicKey::new(c.public_key().clone(), "")
            }
        };
        let fingerprint = key.fingerprint(russh::keys::HashAlg::Sha256).to_string();
        let key_type = format!("{:?}", key.key_data().algorithm());

        // M1 范围：明文（非哈希）known_hosts 比对
        let known_kind = known_hosts_check(&self.host, self.port, self.known_hosts_path.as_deref(), &key);
        if known_kind == "same" {
            // 已知且一致的指纹：静默接受（对齐 ssh 默认行为）
            return Ok(true);
        }

        let pending = self.session.pending_confirm();
        let Some(pending) = pending else {
            return Ok(false);
        };
        *pending.server_key.lock().unwrap() = Some(key);

        let (tx, rx) = tokio::sync::oneshot::channel::<bool>();
        *pending.host_key_tx.lock().unwrap() = Some(tx);

        self.session.emit_event(
            "host_key_prompt",
            &serde_json::json!({
                "host": self.host,
                "port": self.port,
                "key_type": key_type,
                "fingerprint": fingerprint,
                "known_kind": known_kind,
            }),
        );
        match rx.await {
            Ok(accept) => Ok(accept),
            Err(_) => Ok(false), // 会话关闭等场景：拒绝
        }
    }
}

impl Session {
    /// 创建 SSH 会话：立即返回句柄，连接/认证在后台任务进行。
    ///
    /// 关键修复：host key 确认与 2FA 提示发生在连接握手期间，
    /// 若阻塞至 shell 建立才返回句柄，Swift 侧无法注册回调 → 双向死锁。
    /// 现改为异步：句柄先返回，回调随即注册；连接事件（opened/closed/
    /// host_key_prompt/auth_prompt）经事件流送达。
    pub fn new_ssh(cfg: &crate::session::SessionConfig, ssh_cfg: SshConfig) -> Arc<Session> {
        let port = ssh_cfg.port.unwrap_or(22);
        let session = Session::new_shell_state(cfg.cols, cfg.rows);
        session.set_pending_host_info(ssh_cfg.host.clone(), port, ssh_cfg.known_hosts_path.clone());

        let worker = Arc::clone(&session);
        let cfg = cfg.clone();
        runtime().spawn(async move {
            match run_ssh_connect(&cfg, &ssh_cfg, &worker).await {
                Ok((handle, write_half, read_half)) => {
                    if worker.is_closed() {
                        // 连接期间会话已被关闭：立即断开并丢弃
                        use russh::Disconnect;
                        let _ = handle.disconnect(Disconnect::ByApplication, "", "en").await;
                        return;
                    }
                    worker.attach_ssh(handle, write_half, read_half);
                    worker.emit_event(
                        "session_opened",
                        &serde_json::json!({ "kind": "ssh", "host": ssh_cfg.host }),
                    );
                }
                Err(e) => {
                    worker.mark_closed();
                    worker.emit_event(
                        "session_closed",
                        &serde_json::json!({
                            "reason": "error", "code": e.code, "message": e.message,
                        }),
                    );
                }
            }
        });
        session
    }
    /// 标记会话关闭（SSH 连接失败路径在后台任务中调用）
    pub(crate) fn mark_closed(&self) {
        self.closed.store(true, std::sync::atomic::Ordering::SeqCst);
    }
}

/// 连接全过程（在后台 tokio 任务中执行）
async fn run_ssh_connect(
    cfg: &crate::session::SessionConfig,
    ssh_cfg: &SshConfig,
    session: &Arc<Session>,
) -> Result<(Handle<SquallHandler>, russh::ChannelWriteHalf<russh::client::Msg>, russh::ChannelReadHalf), ScError> {
    let host = ssh_cfg.host.clone();
    let port = ssh_cfg.port.unwrap_or(22);
    let term = ssh_cfg.term.clone();
    let ready_timeout = Duration::from_millis(cfg.ssh_ready_timeout);
    let username = ssh_cfg.username.clone();
    let known_path = ssh_cfg.known_hosts_path.clone();
    let config = Arc::new(russh::client::Config {
                keepalive_interval: Some(Duration::from_millis(cfg.keepalive_interval_ms)),
                keepalive_max: cfg.keepalive_count_max as usize,
                ..Default::default()
            });
    let handler = SquallHandler {
        session: Arc::clone(session),
        host: host.clone(),
        port,
        known_hosts_path: known_path,
    };
    // TCP + 握手（host key 确认挂起期间不限时，属用户决策）
    let mut handle: Handle<SquallHandler> =
        match russh::client::connect(config, (host.as_str(), port), handler).await {
            Ok(h) => h,
            Err(e) => {
                return Err(ScError::new(codes::CONNECT_FAILED, format!("SSH 连接失败: {e}")))
            }
        };

            // 认证（每步受就绪超时约束；交互应答等待属用户决策不限时）
    let auth = ssh_cfg.auth.clone();
    match auth {
                SshAuth::Password { password } => {
                    let mut pw = password;
                    let step = tokio::time::timeout(ready_timeout, async {
                        handle.authenticate_password(&username, &pw).await
                    })
                    .await
                    .map_err(|_| ScError::new(codes::TIMEOUT, "认证超时"))??;
                    match step {
                        AuthResult::Success => {}
                        AuthResult::Failure { .. } => {
                            // 密码被拒：尝试键盘交互（2FA 场景），首答回填同一密码
                            interactive_auth(&mut handle, session, &username, Some(&pw)).await?;
                        }
                    }
                    crate::zeroize::zeroize_string(&mut pw);
                }
                SshAuth::Key { private_key, passphrase } => {
                    let mut pk_material = private_key;
                    let mut key = PrivateKey::from_openssh(&pk_material)
                        .map_err(|e| ScError::new(codes::INVALID_CONFIG, format!("私钥解析失败: {e}")))?;
                    if key.is_encrypted() {
                        let pp = passphrase.clone().unwrap_or_default();
                        key = key
                            .decrypt(&pp)
                            .map_err(|e| ScError::new(codes::INVALID_CONFIG, format!("私钥解密失败: {e}")))?;
                    }
                    crate::zeroize::zeroize_string(&mut pk_material);
                    let with_alg = PrivateKeyWithHashAlg::new(Arc::new(key), None);
                    let step = tokio::time::timeout(ready_timeout, async {
                        handle.authenticate_publickey(&username, with_alg).await
                    })
                    .await
                    .map_err(|_| ScError::new(codes::TIMEOUT, "认证超时"))??;
                    match step {
                        AuthResult::Success => {}
                        AuthResult::Failure { .. } => {
                            return Err(ScError::new(codes::CONNECT_FAILED, "公钥认证被拒绝"));
                        }
                    }
                }
                SshAuth::Agent => {
                    let mut agent = russh::keys::agent::client::AgentClient::connect_env()
                        .await
                        .map_err(|e| {
                            ScError::new(codes::CONNECT_FAILED, format!("连接 ssh-agent 失败: {e}"))
                        })?;
                    let identities = agent.request_identities().await.map_err(|e| {
                        ScError::new(codes::CONNECT_FAILED, format!("枚举 agent 身份失败: {e}"))
                    })?;
                    let mut success = false;
                    for identity in identities {
                        let key = match &identity {
                            russh::keys::agent::AgentIdentity::PublicKey { key, .. } => {
                                key.clone()
                            }
                            russh::keys::agent::AgentIdentity::Certificate { .. } => {
                                continue // 证书身份认证走 M1 后扩展
                            }
                        };
                        let step = tokio::time::timeout(ready_timeout, async {
                            handle.authenticate_publickey_with(&username, key, None, &mut agent).await
                        })
                        .await
                        .map_err(|_| ScError::new(codes::TIMEOUT, "认证超时"))?;
                        match step {
                            Ok(AuthResult::Success) => {
                                success = true;
                                break;
                            }
                            Ok(_) => continue, // 尝试下一身份
                            Err(_) => continue,
                        }
                    }
                    if !success {
                        return Err(ScError::new(codes::CONNECT_FAILED, "ssh-agent 无可用身份或全部被拒"));
                    }
                }
            }

            // 打开 shell 通道
            let channel = tokio::time::timeout(ready_timeout, handle.channel_open_session())
                .await
                .map_err(|_| ScError::new(codes::TIMEOUT, "打开通道超时"))?
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("打开通道失败: {e}")))?;
            channel
                .request_pty(false, &term, cfg.cols as u32, cfg.rows as u32, 0, 0, &[])
                .await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("请求 PTY 失败: {e}")))?;
            channel
                .request_shell(true)
                .await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("请求 shell 失败: {e}")))?;

    let (read_half, write_half) = channel.split();
    Ok((handle, write_half, read_half))
}

/// 键盘交互认证循环：每个 InfoRequest 发 auth_prompt 事件并等 Swift 回填
async fn interactive_auth(
    handle: &mut Handle<SquallHandler>,
    session: &Arc<Session>,
    username: &str,
    initial_password: Option<&str>,
) -> Result<(), ScError> {
    let mut first = true;
    let mut resp = match handle.authenticate_keyboard_interactive_start(username, None).await {
        Ok(r) => r,
        Err(e) => return Err(ScError::new(codes::CONNECT_FAILED, format!("键盘交互启动失败: {e}"))),
    };
    loop {
        match resp {
            KeyboardInteractiveAuthResponse::Success => return Ok(()),
            KeyboardInteractiveAuthResponse::Failure { .. } => {
                return Err(ScError::new(codes::CONNECT_FAILED, "认证被拒绝"));
            }
            KeyboardInteractiveAuthResponse::InfoRequest { name, instructions, prompts } => {
                let pending = session.pending_confirm();
                let Some(pending) = pending else {
                    return Err(ScError::new(codes::CONNECT_FAILED, "会话状态异常"));
                };
                let (tx, rx) = tokio::sync::oneshot::channel::<Vec<String>>();
                *pending.answer_tx.lock().unwrap() = Some(tx);

                session.emit_event(
                    "auth_prompt",
                    &serde_json::json!({
                        "name": name,
                        "instruction": instructions,
                        "prompts": prompts.iter().map(|p| serde_json::json!({
                            "prompt": p.prompt, "echo": p.echo,
                        })).collect::<Vec<_>>(),
                        // 首轮若有预填密码，Swift 端可默认填入（契约扩展字段，未知字段忽略）
                        "prefill_password": first && initial_password.is_some(),
                    }),
                );
                first = false;

                let answers = match rx.await {
                    Ok(a) => a,
                    Err(_) => return Err(ScError::new(codes::CONNECT_FAILED, "等待认证应答被中断")),
                };
                resp = handle
                    .authenticate_keyboard_interactive_respond(answers)
                    .await
                    .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("认证应答失败: {e}")))?;
            }
        }
    }
}

// ---- known_hosts 明文条目（M1 范围）----

/// 比对结果，对应契约 host_key_prompt.known_kind
fn known_hosts_check(
    host: &str,
    port: u16,
    path: Option<&str>,
    key: &russh::keys::PublicKey,
) -> &'static str {
    let content = std::fs::read_to_string(known_hosts_path(host, port, path)).unwrap_or_default();
    let entry = format!("{host}:{port}");
    let mut found_same = false;
    for line in content.lines() {
        let mut parts = line.split_whitespace();
        let (Some(hosts), Some(_algo), Some(blob)) = (parts.next(), parts.next(), parts.next()) else {
            continue;
        };
        if !hosts.split(',').any(|h| h == entry || h == host) {
            continue;
        }
        match key.to_openssh() {
            Ok(current) => {
                let current_blob = current.split_whitespace().nth(1).unwrap_or("");
                if current_blob == blob {
                    found_same = true;
                } else {
                    return "changed";
                }
            }
            Err(_) => return "conflict",
        }
    }
    if found_same {
        "same"
    } else {
        "unknown"
    }
}

/// 追加明文 known_hosts 条目（用户确认接受且要求写入时由 FFI 层调用）
pub(crate) fn known_hosts_append(host: &str, port: u16, path: Option<&str>, key: &russh::keys::PublicKey) {
    let path = known_hosts_path(host, port, path);
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if let Ok(openssh) = key.to_openssh() {
        let entry = format!("{host}:{port}");
        let mut parts = openssh.split_whitespace();
        let (Some(algo), Some(blob)) = (parts.next(), parts.next()) else {
            return;
        };
        let line = format!("{entry} {algo} {blob}\n");
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
            let _ = f.write_all(line.as_bytes());
        }
    }
}

fn known_hosts_path(_host: &str, _port: u16, path: Option<&str>) -> PathBuf {
    path.map(PathBuf::from).unwrap_or_else(|| {
        PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".ssh/known_hosts")
    })
}
