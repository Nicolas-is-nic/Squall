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
use russh::keys::{Algorithm, HashAlg};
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
    /// 跳板链（ProxyJump 语义：逐级 direct-tcpip 嵌套至目标；M3）
    #[serde(default)]
    pub hops: Vec<SshHop>,
    /// 连接代理（M5b）："socks5://host:port" 或 "http://host:port"
    #[serde(default)]
    pub proxy: Option<String>,
}

/// 单个跳板参数
#[derive(Debug, Clone, Deserialize)]
pub struct SshHop {
    pub host: String,
    #[serde(default)]
    pub port: Option<u16>,
    pub username: String,
    pub auth: SshAuth,
    /// 跳板自身 known_hosts 路径（缺省与主配置共用）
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
        // worker 数跟随 CPU（至少 4）：此前固定 2 线程，同主机开第二条 SSH 连接时
        // 握手/驱动任务会与会话 A 的 SFTP 事件泵争抢 worker，饥饿超过请求超时
        // 即触发 russh-sftp 报 Timeout，表现为进行中的大文件下载被"打断"
        let workers = std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(4)
            .max(4);
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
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
        if self.session.is_closed() {
            return Ok(false);
        }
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

        let (tx, rx) = tokio::sync::oneshot::channel::<bool>();
        if !self.session.register_host_prompt(crate::session::PendingHostKey {
            host: self.host.clone(),
            port: self.port,
            known_hosts_path: self.known_hosts_path.clone(),
            key,
            tx,
        }) {
            return Ok(false);
        }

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
        let answer = rx.await.unwrap_or(false);
        self.session.prompting.send_replace(false);
        Ok(answer)
    }

    /// R 转发回连：服务端发起的 forwarded-tcpip 通道路由到本地目标（M3）
    async fn server_channel_open_forwarded_tcpip(
        &mut self,
        channel: russh::Channel<russh::client::Msg>,
        connected_address: &str,
        connected_port: u32,
        originator_address: &str,
        originator_port: u32,
        reply: russh::client::ChannelOpenHandle,
        _session: &mut russh::client::Session,
    ) -> Result<(), Self::Error> {
        let _ = (connected_address, originator_address, originator_port);
        let Some(tunnel) = self.session.tunnel_for_remote_port(connected_port) else {
            reply.reject(russh::ChannelOpenFailure::AdministrativelyProhibited).await;
            return Ok(());
        };
        reply.accept().await;
        tokio::spawn(async move {
            crate::tunnel::handle_forwarded_channel(tunnel, channel).await;
        });
        Ok(())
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
        let session = Session::new_shell_state(cfg.cols, cfg.rows);

        let worker = Arc::clone(&session);
        let cfg = cfg.clone();
        runtime().spawn(async move {
            let mut stopping = worker.stopping.subscribe();
            let result = if *stopping.borrow() {
                Err(ScError::new(codes::PEER_CLOSED, "建连已取消"))
            } else {
                tokio::select! {
                    biased;
                    _ = stopping.changed() => Err(ScError::new(codes::PEER_CLOSED, "建连已取消")),
                    result = run_ssh_connect(&cfg, &ssh_cfg, &worker) => result,
                }
            };
            match result {
                Ok((handle, write_half, read_half)) => {
                    if worker.is_closed() {
                        // 连接期间会话已被关闭：立即断开并丢弃
                        use russh::Disconnect;
                        let _ = tokio::time::timeout(
                            Duration::from_secs(1),
                            handle.disconnect(Disconnect::ByApplication, "", "en"),
                        ).await;
                        return;
                    }
                    worker.attach_ssh(
                        handle,
                        write_half,
                        read_half,
                        std::time::Duration::from_millis(cfg.keepalive_interval_ms),
                        cfg.keepalive_count_max,
                    );
                    worker.emit_event(
                        "session_opened",
                        &serde_json::json!({ "kind": "ssh", "host": ssh_cfg.host }),
                    );
                }
                Err(e) => {
                    // 自然失败可在不可用后补投；显式关闭的回调门抑制迟到结果。
                    worker.mark_closed();
                    worker.emit_closed_once("error", e.code as u32, Some(&e.message));
                }
            }
        });
        session
    }
}

/// 每个网络阶段分别使用连接预算；拨号、代理、跳板和通道请求都受限。
/// 主机确认期间暂停计时，交互回答在此网络预算外等待。
/// russh 的处理器可能独立于本 future 存活，结束后由 mark_closed 关闭提示发送端。
async fn network_ready<T>(
    session: &Session,
    budget: Duration,
    future: impl std::future::Future<Output = Result<T, ScError>>,
) -> Result<T, ScError> {
    let mut stopping = session.stopping.subscribe();
    let mut prompting = session.prompting.subscribe();
    let mut remaining = budget;
    tokio::pin!(future);
    loop {
        if *stopping.borrow() {
            return Err(ScError::new(codes::PEER_CLOSED, "建连已取消"));
        }
        let paused = *prompting.borrow_and_update();
        let started = tokio::time::Instant::now();
        tokio::select! {
            biased;
            _ = stopping.changed() => {
                return Err(ScError::new(codes::PEER_CLOSED, "建连已取消"));
            }
            result = &mut future => return result,
            _ = prompting.changed() => {
                if !paused { remaining = remaining.saturating_sub(started.elapsed()); }
            }
            _ = tokio::time::sleep(remaining), if !paused => {
                return Err(ScError::new(codes::TIMEOUT, "SSH 网络连接超时"));
            }
        }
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
    let config = Arc::new(russh::client::Config {
                keepalive_interval: Some(Duration::from_millis(cfg.keepalive_interval_ms)),
                keepalive_max: cfg.keepalive_count_max as usize,
                ..Default::default()
            });
    // 构造 per-hop Handler 工厂闭包（host key 确认经同一会话事件回路；
    // 跳板可用自己的 known_hosts 路径，缺省与目标共用同一文件——按 host:port 区分条目）
    let known_path = ssh_cfg.known_hosts_path.clone();
    let mk_handler = |host: String, port: u16, kh: Option<String>| SquallHandler {
        session: Arc::clone(session),
        host,
        port,
        known_hosts_path: kh,
    };

    // 首段：直连目标，或先连第一跳（M5b：配置代理时先拨代理流）
    let mut handle: Handle<SquallHandler> = if ssh_cfg.hops.is_empty() {
        let h = network_ready(session, ready_timeout, async {
            if let Some(proxy) = ssh_cfg.proxy.as_deref() {
                connect_via_proxy(Arc::clone(&config), proxy, &host, port, mk_handler(host.clone(), port, known_path.clone())).await
            } else {
                russh::client::connect(Arc::clone(&config), (host.as_str(), port), mk_handler(host.clone(), port, known_path.clone()))
                    .await
                    .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("SSH 连接失败: {e}")))
            }
        }).await?;
        let mut h = h;
        authenticate(&mut h, &ssh_cfg.auth, &username, session, ready_timeout, host.clone(), port).await?;
        h
    } else {
        let hop0 = &ssh_cfg.hops[0];
        let hop0_port = hop0.port.unwrap_or(22);
        let mut h = network_ready(session, ready_timeout, async { russh::client::connect(
            Arc::clone(&config),
            (hop0.host.as_str(), hop0_port),
            mk_handler(hop0.host.clone(), hop0_port, hop0.known_hosts_path.clone().or_else(|| known_path.clone())),
        )
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("跳板连接失败 {}: {e}", hop0.host)))
        }).await?;
        authenticate(
            &mut h,
            &hop0.auth,
            &hop0.username,
            session,
            ready_timeout,
            hop0.host.clone(),
            hop0_port,
        )
        .await?;
        h
    };

    // 中间跳板与最终目标：direct-tcpip 嵌套 + connect_stream
    for (idx, hop) in ssh_cfg.hops.iter().enumerate().skip(1) {
        let hop_port = hop.port.unwrap_or(22);
        let channel = network_ready(session, ready_timeout, async { handle
            .channel_open_direct_tcpip(&hop.host, hop_port as u32, "127.0.0.1", 0)
            .await
            .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("跳板通道失败 {}: {e}", hop.host)))
        }).await?;
        let mut h: Handle<SquallHandler> = network_ready(session, ready_timeout, async { russh::client::connect_stream(
            Arc::clone(&config),
            channel.into_stream(),
            mk_handler(hop.host.clone(), hop_port, hop.known_hosts_path.clone().or_else(|| known_path.clone())),
        )
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("跳板握手失败 {}: {e}", hop.host)))
        }).await?;
        let _ = idx;
        authenticate(&mut h, &hop.auth, &hop.username, session, ready_timeout, hop.host.clone(), hop_port).await?;
        handle = h;
    }
    if !ssh_cfg.hops.is_empty() {
        let channel = network_ready(session, ready_timeout, async { handle
            .channel_open_direct_tcpip(&host, port as u32, "127.0.0.1", 0)
            .await
            .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("目标通道失败 {host}: {e}")))
        }).await?;
        let mut h: Handle<SquallHandler> = network_ready(session, ready_timeout, async { russh::client::connect_stream(
            Arc::clone(&config),
            channel.into_stream(),
            mk_handler(host.clone(), port, known_path.clone()),
        )
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("目标握手失败 {host}: {e}")))
        }).await?;
        authenticate(&mut h, &ssh_cfg.auth, &username, session, ready_timeout, host.clone(), port).await?;
        handle = h;
    }

            // 打开 shell 通道
            let channel = tokio::time::timeout(ready_timeout, handle.channel_open_session())
                .await
                .map_err(|_| ScError::new(codes::TIMEOUT, "打开通道超时"))?
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("打开通道失败: {e}")))?;
            network_ready(session, ready_timeout, async { channel
                .request_pty(false, &term, cfg.cols as u32, cfg.rows as u32, 0, 0, &[])
                .await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("请求 PTY 失败: {e}")))
            }).await?;
            network_ready(session, ready_timeout, async { channel
                .request_shell(true)
                .await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("请求 shell 失败: {e}")))
            }).await?;

    let (read_half, write_half) = channel.split();
    Ok((handle, write_half, read_half))
}


/// 连接本机 ssh-agent：Unix 走 SSH_AUTH_SOCK；Windows 优先 OpenSSH 命名管道，退回 Pageant。
async fn connect_agent() -> Result<
    russh::keys::agent::client::AgentClient<
        Box<dyn russh::keys::agent::client::AgentStream + Send + Unpin + 'static>,
    >,
    ScError,
> {
    #[cfg(unix)]
    {
        let client = russh::keys::agent::client::AgentClient::connect_env()
            .await
            .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("连接 ssh-agent 失败: {e}")))?;
        Ok(client.dynamic())
    }
    #[cfg(windows)]
    {
        match russh::keys::agent::client::AgentClient::connect_named_pipe(
            r"\\.\pipe\openssh-ssh-agent",
        )
        .await
        {
            Ok(client) => Ok(client.dynamic()),
            Err(pipe_err) => {
                // 管道不可用时退回 PuTTY Pageant；两者都不可用会在枚举身份时报错。
                let client = russh::keys::agent::client::AgentClient::connect_pageant()
                    .await
                    .map_err(|e| {
                        ScError::new(
                            codes::CONNECT_FAILED,
                            format!(
                                "连接 ssh-agent 失败（命名管道与 Pageant 均不可用）: 管道={pipe_err}, Pageant={e}"
                            ),
                        )
                    })?;
                Ok(client.dynamic())
            }
        }
    }
}

/// 每个连接只查询一次 RSA 能力。缓存中的空值表示服务器只声明了旧版 RSA。
async fn signature_hash(
    algorithm: Algorithm,
    rsa_hash: &mut Option<Option<HashAlg>>,
    query: impl std::future::Future<Output = Result<Option<Option<HashAlg>>, russh::Error>>,
) -> Result<Option<HashAlg>, ScError> {
    if !algorithm.is_rsa() {
        return Ok(None);
    }
    let hash = match *rsa_hash {
        Some(hash) => hash,
        None => {
            // 没有匹配的扩展信息时尝试 SHA-256，不能将空值传给 RSA 签名接口。
            let hash = query.await?.unwrap_or(Some(HashAlg::Sha256));
            *rsa_hash = Some(hash);
            hash
        }
    };
    match hash {
        Some(hash) => Ok(Some(hash)),
        None => Err(ScError::new(codes::AUTH_FAILED, "服务器不支持 RSA SHA-2 签名")),
    }
}

fn key_format_invalid() -> ScError {
    ScError::new(codes::KEY_FORMAT_INVALID, "私钥格式不受支持或文件已损坏")
}

fn key_passphrase_required() -> ScError {
    ScError::new(codes::KEY_PASSPHRASE_REQUIRED, "请输入私钥口令")
}

fn key_decrypt_failed() -> ScError {
    ScError::new(codes::KEY_DECRYPT_FAILED, "私钥解密失败，请检查口令和文件")
}

fn has_prefix_ignore_ascii_case(text: &str, prefix: &str) -> bool {
    text.as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

/// 仅接受有匹配首尾的单个受支持 PEM 块，并校验正文只含 Base64 字符（兼容 LF/CRLF）。
fn single_pem_block(secret: &str) -> Result<(&str, &str), ScError> {
    let text = secret.trim();
    let mut lines = text.lines();
    let header = lines.next().ok_or_else(key_format_invalid)?;
    let label = header
        .strip_prefix("-----BEGIN ")
        .and_then(|line| line.strip_suffix("-----"))
        .filter(|label| {
            matches!(
                *label,
                "OPENSSH PRIVATE KEY"
                    | "RSA PRIVATE KEY"
                    | "PRIVATE KEY"
                    | "EC PRIVATE KEY"
                    | "ENCRYPTED PRIVATE KEY"
            )
        })
        .ok_or_else(key_format_invalid)?;
    let footer = lines.next_back().ok_or_else(key_format_invalid)?;
    let footer_label = footer
        .strip_prefix("-----END ")
        .and_then(|line| line.strip_suffix("-----"));
    if footer_label != Some(label) {
        return Err(key_format_invalid());
    }
    let mut total_chars = 0usize;
    let mut padding = 0usize;
    let mut seen_padding = false;
    let mut has_body = false;
    for line in lines {
        let trimmed = line.trim_start();
        if has_prefix_ignore_ascii_case(trimmed, "Proc-Type:")
            || has_prefix_ignore_ascii_case(trimmed, "DEK-Info:")
        {
            return Err(key_format_invalid());
        }
        if line.is_empty() || line.starts_with("-----") {
            return Err(key_format_invalid());
        }
        has_body = true;
        for byte in line.bytes() {
            match byte {
                b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'+' | b'/' => {
                    if seen_padding {
                        return Err(key_format_invalid());
                    }
                    total_chars += 1;
                }
                b'=' => {
                    seen_padding = true;
                    padding += 1;
                    total_chars += 1;
                }
                _ => return Err(key_format_invalid()),
            }
        }
    }
    if !has_body || total_chars == 0 || !total_chars.is_multiple_of(4) || padding > 2 {
        return Err(key_format_invalid());
    }
    Ok((label, text))
}

/// 按 PEM 标签选择保守的解码路径；借用输入，错误消息不包含密钥、口令或库内部细节。
fn parse_private_key(secret: &str, passphrase: Option<&str>) -> Result<PrivateKey, ScError> {
    let (label, block) = single_pem_block(secret)?;
    match label {
        "OPENSSH PRIVATE KEY" => {
            let key = PrivateKey::from_openssh(block).map_err(|_| key_format_invalid())?;
            if key.is_encrypted() {
                let passphrase = passphrase
                    .filter(|pass| !pass.is_empty())
                    .ok_or_else(key_passphrase_required)?;
                key.decrypt(passphrase).map_err(|_| key_decrypt_failed())
            } else {
                Ok(key)
            }
        }
        "ENCRYPTED PRIVATE KEY" => {
            let passphrase = passphrase
                .filter(|pass| !pass.is_empty())
                .ok_or_else(key_passphrase_required)?;
            russh::keys::decode_secret_key(block, Some(passphrase))
                .map_err(|_| key_decrypt_failed())
        }
        "RSA PRIVATE KEY" | "PRIVATE KEY" | "EC PRIVATE KEY" => {
            russh::keys::decode_secret_key(block, None).map_err(|_| key_format_invalid())
        }
        _ => Err(key_format_invalid()),
    }
}

/// 对已建立的连接执行认证（密码/私钥/agent；密码被拒自动转键盘交互）。
async fn authenticate(
    handle: &mut Handle<SquallHandler>,
    auth: &SshAuth,
    username: &str,
    session: &Arc<Session>,
    ready_timeout: Duration,
    host: String,
    port: u16,
) -> Result<(), ScError> {
    match auth {
        SshAuth::Password { password } => {
            let mut pw = password.clone();
            let step = tokio::time::timeout(ready_timeout, async {
                handle.authenticate_password(username, &pw).await
            })
            .await
            .map_err(|_| ScError::new(codes::TIMEOUT, format!("认证超时 {host}:{port}")))??;
            match step {
                AuthResult::Success => {}
                AuthResult::Failure { .. } => {
                    interactive_auth(handle, session, username, Some(&pw), ready_timeout).await?;
                }
            }
            crate::zeroize::zeroize_string(&mut pw);
        }
        SshAuth::Key { private_key, passphrase } => {
            let key = parse_private_key(private_key, passphrase.as_deref())?;
            let step = tokio::time::timeout(ready_timeout, async {
                let hash = signature_hash(key.algorithm(), &mut None, handle.best_supported_rsa_hash()).await?;
                let with_alg = PrivateKeyWithHashAlg::new(Arc::new(key), hash);
                handle.authenticate_publickey(username, with_alg).await.map_err(ScError::from)
            })
            .await
            .map_err(|_| ScError::new(codes::TIMEOUT, format!("认证超时 {host}:{port}")))??;
            match step {
                AuthResult::Success => {}
                AuthResult::Failure { .. } => {
                    return Err(ScError::new(codes::AUTH_FAILED, "公钥认证被拒绝"));
                }
            }
        }
        SshAuth::Agent => {
            let mut agent = connect_agent().await?;
            let identities = agent.request_identities().await.map_err(|e| {
                ScError::new(codes::CONNECT_FAILED, format!("枚举 agent 身份失败: {e}"))
            })?;
            let mut rsa_hash = None;
            let mut unsupported = None;
            let mut attempted = false;
            for identity in identities {
                let key = match &identity {
                    russh::keys::agent::AgentIdentity::PublicKey { key, .. } => key.clone(),
                    russh::keys::agent::AgentIdentity::Certificate { .. } => continue,
                };
                let step = tokio::time::timeout(ready_timeout, async {
                    let hash = signature_hash(key.algorithm(), &mut rsa_hash, handle.best_supported_rsa_hash()).await?;
                    attempted = true;
                    Ok::<_, ScError>(handle.authenticate_publickey_with(username, key, hash, &mut agent).await)
                })
                .await
                .map_err(|_| ScError::new(codes::TIMEOUT, format!("认证超时 {host}:{port}")))?;
                match step {
                    Ok(Ok(AuthResult::Success)) => return Ok(()),
                    Ok(_) => continue,
                    Err(e) if e.code == codes::AUTH_FAILED => unsupported = Some(e),
                    Err(e) => return Err(e),
                }
            }
            if !attempted && let Some(error) = unsupported {
                return Err(error);
            }
            return Err(ScError::new(codes::AUTH_FAILED, "ssh-agent 无可用身份或全部被拒"));
        }
    }
    Ok(())
}

/// 经代理连接（M5b）：SOCKS5/HTTP CONNECT 拨号后走 connect_stream
async fn connect_via_proxy(
    config: Arc<russh::client::Config>,
    proxy: &str,
    host: &str,
    port: u16,
    handler: SquallHandler,
) -> Result<Handle<SquallHandler>, ScError> {
    // 解析 scheme://host:port
    let (scheme, rest) = proxy
        .split_once("://")
        .ok_or_else(|| ScError::new(codes::INVALID_CONFIG, "代理地址需为 scheme://host:port"))?;
    let (proxy_host, proxy_port) = rest
        .rsplit_once(':')
        .ok_or_else(|| ScError::new(codes::INVALID_CONFIG, "代理缺少端口"))?;
    let proxy_port: u16 = proxy_port
        .parse()
        .map_err(|_| ScError::new(codes::INVALID_CONFIG, "代理端口非法"))?;
    let mut stream = tokio::net::TcpStream::connect((proxy_host, proxy_port))
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("连接代理失败: {e}")))?;
    use tokio::io::AsyncReadExt;
    use tokio::io::AsyncWriteExt;
    match scheme.to_ascii_lowercase().as_str() {
        "socks5" | "socks5h" => {
            // 问候：无认证
            stream.write_all(&[0x05, 0x01, 0x00]).await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("代理握手失败: {e}")))?;
            let mut m = [0u8; 2];
            stream.read_exact(&mut m).await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("代理应答失败: {e}")))?;
            if m[0] != 5 || m[1] != 0 {
                return Err(ScError::new(codes::CONNECT_FAILED, "SOCKS5 代理要求认证（暂不支持）"));
            }
            // CONNECT（域名型）
            let host_b = host.as_bytes();
            let mut req = vec![0x05, 0x01, 0x00, 0x03, host_b.len() as u8];
            req.extend_from_slice(host_b);
            req.extend_from_slice(&port.to_be_bytes());
            stream.write_all(&req).await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("代理请求失败: {e}")))?;
            let mut head = [0u8; 4];
            stream.read_exact(&mut head).await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("代理应答失败: {e}")))?;
            if head[1] != 0 {
                return Err(ScError::new(codes::CONNECT_FAILED, format!("SOCKS5 CONNECT 被拒: {}", head[1])));
            }
            // 跳过绑定地址
            match head[3] {
                0x01 => {
                    let mut b = [0u8; 4 + 2];
                    stream.read_exact(&mut b).await.map_err(|e| ScError::new(codes::CONNECT_FAILED, e.to_string()))?;
                }
                0x03 => {
                    let mut len = [0u8; 1];
                    stream.read_exact(&mut len).await.map_err(|e| ScError::new(codes::CONNECT_FAILED, e.to_string()))?;
                    let mut b = vec![0u8; len[0] as usize + 2];
                    stream.read_exact(&mut b).await.map_err(|e| ScError::new(codes::CONNECT_FAILED, e.to_string()))?;
                }
                0x04 => {
                    let mut b = [0u8; 16 + 2];
                    stream.read_exact(&mut b).await.map_err(|e| ScError::new(codes::CONNECT_FAILED, e.to_string()))?;
                }
                _ => return Err(ScError::new(codes::CONNECT_FAILED, "SOCKS5 应答地址类型非法")),
            }
        }
        "http" | "https" | "http-connect" => {
            let req = format!(
                "CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("代理请求失败: {e}")))?;
            // 读到空行
            let mut buf = Vec::new();
            let mut byte = [0u8; 1];
            loop {
                stream.read_exact(&mut byte).await
                    .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("代理应答失败: {e}")))?;
                buf.push(byte[0]);
                if buf.ends_with(b"\r\n\r\n") {
                    break;
                }
                if buf.len() > 8192 {
                    return Err(ScError::new(codes::CONNECT_FAILED, "HTTP 代理应答过长"));
                }
            }
            let head = String::from_utf8_lossy(&buf);
            if !head.starts_with("HTTP/1.1 2") && !head.starts_with("HTTP/1.0 2") {
                return Err(ScError::new(codes::CONNECT_FAILED, "HTTP CONNECT 被拒"));
            }
        }
        other => {
            return Err(ScError::new(codes::INVALID_CONFIG, format!("不支持的代理类型: {other}")));
        }
    }
    russh::client::connect_stream(config, stream, handler)
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("代理内 SSH 握手失败: {e}")))
}

/// 键盘交互认证循环：每个 InfoRequest 发 auth_prompt 事件并等 Swift 回填
async fn interactive_auth(
    handle: &mut Handle<SquallHandler>,
    session: &Arc<Session>,
    username: &str,
    initial_password: Option<&str>,
    ready_timeout: Duration,
) -> Result<(), ScError> {
    let mut first = true;
    let mut resp = network_ready(session, ready_timeout, async {
        handle.authenticate_keyboard_interactive_start(username, None).await
            .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("键盘交互启动失败: {e}")))
    }).await?;
    loop {
        match resp {
            KeyboardInteractiveAuthResponse::Success => return Ok(()),
            KeyboardInteractiveAuthResponse::Failure { .. } => {
                return Err(ScError::new(codes::AUTH_FAILED, "认证被拒绝"));
            }
            KeyboardInteractiveAuthResponse::InfoRequest { name, instructions, prompts } => {
                let (tx, rx) = tokio::sync::oneshot::channel::<Vec<String>>();
                if !session.register_auth_prompt(tx) {
                    return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭"));
                }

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
                session.prompting.send_replace(false);
                if answers.is_empty() && !prompts.is_empty() {
                    return Err(ScError::new(codes::AUTH_FAILED, "认证已取消"));
                }
                resp = network_ready(session, ready_timeout, async { handle
                    .authenticate_keyboard_interactive_respond(answers)
                    .await
                    .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("认证应答失败: {e}")))
                }).await?;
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
    let mut found_same = false;
    let entry = format!("{host}:{port}");
    let content = std::fs::read_to_string(known_hosts_path(host, port, path)).unwrap_or_default();
    // 当前协商出的 host key 的算法与 blob（openssh 行首两段）
    let current = key.to_openssh().ok();
    let current_algo = current.as_deref().and_then(|c| c.split_whitespace().next());
    let current_blob = current.as_deref().and_then(|c| c.split_whitespace().nth(1));
    for line in content.lines() {
        let mut parts = line.split_whitespace();
        let (Some(hosts), Some(algo), Some(blob)) = (parts.next(), parts.next(), parts.next()) else {
            continue;
        };
        if !hosts.split(',').any(|h| h == entry || h == host) {
            continue;
        }
        // 同主机多种算法的条目正常共存（如 rsa 与 ed25519），只比对同算法行；
        // 否则 rsa 旧条目会把 ed25519 连接误判为密钥变更（实测踩坑）
        if current_algo != Some(algo) {
            continue;
        }
        match current_blob {
            Some(cur) if cur == blob => found_same = true,
            Some(_) => return "changed",
            None => return "conflict",
        }
    }
    if found_same {
        "same"
    } else {
        "unknown"
    }
}

/// 追加明文 known_hosts 条目（用户确认接受且要求写入时由 FFI 层调用）
pub(crate) fn known_hosts_append(
    host: &str, port: u16, path: Option<&str>, key: &russh::keys::PublicKey,
) -> Result<(), ScError> {
    use std::io::Write;
    let path = known_hosts_path(host, port, path);
    let save_error = |e| ScError::new(codes::LOCAL_IO, format!("保存主机密钥失败，本次连接已接受：{e}"));
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(save_error)?;
    }
    let openssh = key.to_openssh().map_err(|_| ScError::new(codes::LOCAL_IO, "主机公钥编码失败"))?;
    let mut parts = openssh.split_whitespace();
    let (Some(algo), Some(blob)) = (parts.next(), parts.next()) else {
        return Err(ScError::new(codes::LOCAL_IO, "主机公钥格式不完整"));
    };
    let line = format!("{host}:{port} {algo} {blob}\n");
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(path).map_err(save_error)?;
    file.write_all(line.as_bytes()).map_err(save_error)
}

fn known_hosts_path(_host: &str, _port: u16, path: Option<&str>) -> PathBuf {
    path.map(PathBuf::from).unwrap_or_else(|| {
        crate::platform::home_dir().unwrap_or_default().join(".ssh/known_hosts")
    })
}

#[cfg(test)]
mod pem_auth {
    use super::*;

    // 以下均为仓库专用合成样本，不含真实凭据。
    const PASS: &str = "pem-test-pass";
    const SPACE_PASS: &str = " pem-test-pass ";
    const WRONG_PASS: &str = "wrong-pem-pass";

    const PKCS1: &str = include_str!("ssh_pem_samples/rsa_pkcs1.pem");
    const PKCS8_RSA: &str = include_str!("ssh_pem_samples/rsa_pkcs8.pem");
    const PKCS8_RSA_ENC: &str = include_str!("ssh_pem_samples/rsa_pkcs8_enc.pem");
    const PKCS8_ED25519: &str = include_str!("ssh_pem_samples/ed25519_pkcs8.pem");
    const PKCS8_ED25519_ENC: &str = include_str!("ssh_pem_samples/ed25519_pkcs8_enc.pem");
    const SEC1_EC: &str = include_str!("ssh_pem_samples/ec_sec1.pem");
    const OPENSSH_PLAIN: &str = include_str!("ssh_pem_samples/openssh_plain.pem");
    const OPENSSH_ENC: &str = include_str!("ssh_pem_samples/openssh_enc.pem");
    const RSA_PUB: &str = include_str!("ssh_pem_samples/rsa_pub.txt");
    const EC_PUB: &str = include_str!("ssh_pem_samples/ec_pub.txt");
    const ED25519_PUB: &str = include_str!("ssh_pem_samples/ed25519_pub.txt");

    const FORMAT_MESSAGE: &str = "私钥格式不受支持或文件已损坏";
    const PASSPHRASE_MESSAGE: &str = "请输入私钥口令";
    const DECRYPT_MESSAGE: &str = "私钥解密失败，请检查口令和文件";

    fn crlf(text: &str) -> String {
        text.replace('\n', "\r\n")
    }

    fn assert_public_key(key: &PrivateKey, expected: &str) {
        let actual = key.public_key().to_openssh().expect("公钥编码失败");
        assert!(actual == expected.trim(), "解析出的公钥与独立预期不一致");
    }

    fn assert_error(result: Result<PrivateKey, ScError>, code: i32, message: &str) {
        let error = match result {
            Err(error) => error,
            Ok(_) => panic!("应返回私钥错误"),
        };
        assert_eq!(error.code, code);
        assert_eq!(error.message.as_str(), message);
        assert!(!error.message.contains(PASS));
        assert!(!error.message.contains(SPACE_PASS));
    }

    fn corrupt_first_body_char(sample: &str) -> String {
        let mut lines: Vec<String> = sample.lines().map(str::to_owned).collect();
        let mut chars: Vec<char> = lines[1].chars().collect();
        chars[0] = if chars[0] == 'A' { 'B' } else { 'A' };
        lines[1] = chars.into_iter().collect();
        lines.join("\n")
    }

    #[test]
    fn 明文样本忽略残留口令并兼容两类换行() {
        for (sample, expected) in [
            (PKCS1, RSA_PUB),
            (PKCS8_RSA, RSA_PUB),
            (PKCS8_ED25519, ED25519_PUB),
            (SEC1_EC, EC_PUB),
            (OPENSSH_PLAIN, RSA_PUB),
        ] {
            for line_ending in [sample.to_string(), crlf(sample)] {
                for pass in [None, Some(""), Some("残留口令")] {
                    let key = parse_private_key(line_ending.as_str(), pass)
                        .expect("明文私钥应可解析");
                    assert_public_key(&key, expected);
                }
            }
        }
    }

    #[test]
    fn 加密样本正确口令解析并兼容两类换行() {
        for (sample, pass, expected) in [
            (PKCS8_RSA_ENC, SPACE_PASS, RSA_PUB),
            (PKCS8_ED25519_ENC, PASS, ED25519_PUB),
            (OPENSSH_ENC, PASS, RSA_PUB),
        ] {
            for line_ending in [sample.to_string(), crlf(sample)] {
                let key = parse_private_key(line_ending.as_str(), Some(pass))
                    .expect("加密私钥应可用正确口令解密");
                assert_public_key(&key, expected);
            }
        }
    }

    #[test]
    fn 加密私钥缺少或空口令返回2003() {
        for sample in [PKCS8_RSA_ENC, PKCS8_ED25519_ENC, OPENSSH_ENC] {
            for pass in [None, Some("")] {
                assert_error(
                    parse_private_key(sample, pass),
                    codes::KEY_PASSPHRASE_REQUIRED,
                    PASSPHRASE_MESSAGE,
                );
            }
        }
    }

    #[test]
    fn 错误口令与口令空白不裁剪返回2004() {
        for sample in [PKCS8_RSA_ENC, PKCS8_ED25519_ENC, OPENSSH_ENC] {
            assert_error(
                parse_private_key(sample, Some(WRONG_PASS)),
                codes::KEY_DECRYPT_FAILED,
                DECRYPT_MESSAGE,
            );
        }
        assert_error(
            parse_private_key(PKCS8_RSA_ENC, Some(PASS)),
            codes::KEY_DECRYPT_FAILED,
            DECRYPT_MESSAGE,
        );
        assert_error(
            parse_private_key(PKCS8_RSA_ENC, Some("   ")),
            codes::KEY_DECRYPT_FAILED,
            DECRYPT_MESSAGE,
        );
    }

    #[test]
    fn 加密密文损坏在提供口令后返回2004() {
        let damaged = corrupt_first_body_char(PKCS8_RSA_ENC);
        assert_error(
            parse_private_key(damaged.as_str(), Some(SPACE_PASS)),
            codes::KEY_DECRYPT_FAILED,
            DECRYPT_MESSAGE,
        );
    }

    #[test]
    fn 损坏混合与不支持格式均返回2002() {
        let invalid = [
            "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----".to_string(),
            "-----BEGIN RSA PRIVATE KEY-----\n!!!!\n-----END RSA PRIVATE KEY-----".to_string(),
            "-----BEGIN DSA PRIVATE KEY-----\nAAAA\n-----END DSA PRIVATE KEY-----".to_string(),
            "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----".to_string(),
            "-----BEGIN RSA PRIVATE KEY-----\nAAAA".to_string(),
            format!("{PKCS1}\n{OPENSSH_PLAIN}"),
            format!("{PKCS1}\n{PKCS1}"),
            format!("说明文字\n{PKCS1}"),
            format!("{PKCS1}\n多余内容"),
            "PuTTY-User-Key-File-3: ssh-ed25519\nEncryption: none\nComment: test\nPublic-Lines: 1\nAAAA\nPrivate-Lines: 1\nAAAA\nPrivate-MAC: 0000".to_string(),
        ];
        for sample in invalid {
            for pass in [None, Some(PASS)] {
                assert_error(
                    parse_private_key(sample.as_str(), pass),
                    codes::KEY_FORMAT_INVALID,
                    FORMAT_MESSAGE,
                );
            }
        }
    }

    #[test]
    fn 传统加密头即使有口令也返回2002() {
        let body = PKCS1.lines().skip(1).collect::<Vec<_>>().join("\n");
        for header in [
            "Proc-Type: 4,ENCRYPTED",
            "DEK-Info: AES-256-CBC,00000000000000000000000000000000",
        ] {
            let sample = format!("-----BEGIN RSA PRIVATE KEY-----\n{header}\n{body}");
            assert_error(
                parse_private_key(sample.as_str(), Some(PASS)),
                codes::KEY_FORMAT_INVALID,
                FORMAT_MESSAGE,
            );
        }
    }

    #[tokio::test]
    async fn 私钥解析后沿用安全哈希协商() {
        for (sample, pass) in [
            (PKCS1, None),
            (PKCS8_RSA, None),
            (PKCS8_RSA_ENC, Some(SPACE_PASS)),
            (OPENSSH_PLAIN, None),
            (OPENSSH_ENC, Some(PASS)),
        ] {
            let key = parse_private_key(sample, pass).expect("RSA 私钥应可解析");
            assert!(key.algorithm().is_rsa());
            let mut cache = None;
            let hash = signature_hash(
                key.algorithm(),
                &mut cache,
                async { Ok::<Option<Option<HashAlg>>, russh::Error>(Some(Some(HashAlg::Sha256))) },
            )
            .await
            .expect("RSA 应沿用 SHA-2 协商");
            assert_eq!(hash, Some(HashAlg::Sha256));
        }
    }
}

#[cfg(test)]
mod rsa_auth {
    use super::*;
    use std::future::ready;

    #[tokio::test]
    async fn 按服务器能力选择签名且缺少信息时尝试安全算法() {
        for (info, expected) in [
            (Some(Some(HashAlg::Sha512)), "rsa-sha2-512"),
            (Some(Some(HashAlg::Sha256)), "rsa-sha2-256"),
            (None, "rsa-sha2-256"),
        ] {
            let mut cache = None;
            let key = Algorithm::Rsa { hash: None };
            let hash = signature_hash(key.clone(), &mut cache, ready(Ok(info))).await.unwrap();
            assert_eq!((Algorithm::Rsa { hash }).as_str(), expected);
            let reused = signature_hash(key, &mut cache, async { panic!("同一连接不应重复查询") }).await.unwrap();
            assert_eq!(reused, hash);
        }
    }

    #[tokio::test]
    async fn 仅旧算法时拒绝该身份且不影响代理中的其他密钥() {
        let mut cache = None;
        let key = Algorithm::Rsa { hash: None };
        let error = signature_hash(key, &mut cache, ready(Ok(Some(None)))).await.unwrap_err();
        assert_eq!(error.code, codes::AUTH_FAILED);
        assert_eq!(error.message, "服务器不支持 RSA SHA-2 签名");
        let hash = signature_hash(Algorithm::Ed25519, &mut cache, async { panic!("非 RSA 无需查询") }).await.unwrap();
        assert_eq!(hash, None);
    }

    #[tokio::test]
    async fn 查询错误不得当作缺少扩展() {
        let mut cache = None;
        let key = Algorithm::Rsa { hash: None };
        let error = signature_hash(key, &mut cache, ready(Err(russh::Error::Inconsistent))).await.unwrap_err();
        assert_eq!(error.code, codes::CONNECT_FAILED);
        assert!(cache.is_none());
    }
}

#[cfg(test)]
pub(crate) mod lifecycle_tests {
    use super::*;
    use russh::server::Server as _;

    fn config(port: u16) -> crate::session::SessionConfig {
        serde_json::from_value(serde_json::json!({
            "kind": "ssh", "ssh_ready_timeout": 150,
            "ssh": {
                "host": "127.0.0.1", "port": port, "username": "test",
                "auth": { "Password": { "password": "test" } },
                "known_hosts_path": std::env::temp_dir().join(format!("squall-unused-known-hosts-{}-{port}", std::process::id())),
            }
        })).unwrap()
    }

    async fn wait_for(session: &Session, condition: impl Fn() -> bool) {
        tokio::time::timeout(Duration::from_secs(4), async {
            while !condition() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }).await.unwrap_or_else(|_| panic!("等待超时，事件：{:?}", session.test_pending_events()));
    }

    fn has_event(session: &Session, name: &str) -> bool {
        session.test_pending_events().iter().any(|e| {
            serde_json::from_str::<serde_json::Value>(e).unwrap()["type"] == name
        })
    }

    #[tokio::test]
    async fn 直连首跳和两类代理网络停滞返回3002() {
        for mode in 0..8 {
            let close_early = mode >= 4;
            let network_mode = mode % 4;
            let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let (accepted_tx, accepted_rx) = tokio::sync::oneshot::channel();
            let server = runtime().spawn(async move {
                let (mut stream, _) = listener.accept().await.unwrap();
                let _ = accepted_tx.send(());
                let mut bytes = Vec::new();
                // 仅接受连接而不响应，客户端超时后必须关闭流。
                tokio::time::timeout(Duration::from_secs(3), tokio::io::AsyncReadExt::read_to_end(&mut stream, &mut bytes)).await.unwrap().unwrap();
            });
            let mut cfg = config(port);
            let known_hosts_path = cfg.ssh.as_ref().unwrap().known_hosts_path.clone();
            match network_mode {
                1 => cfg.ssh.as_mut().unwrap().hops.push(SshHop {
                    host: "127.0.0.1".into(), port: Some(port), username: "test".into(),
                    auth: SshAuth::Password { password: "test".into() },
                    known_hosts_path,
                }),
                2 | 3 => cfg.ssh.as_mut().unwrap().proxy = Some(format!("{}://127.0.0.1:{port}", if network_mode == 2 { "socks5" } else { "http" })),
                _ => {}
            }
            let session = Session::new_ssh(&cfg, cfg.ssh.clone().unwrap());
            accepted_rx.await.unwrap();
            if close_early { session.close(); }
            wait_for(&session, || {
                if close_early { Arc::strong_count(&session) == 1 }
                else { has_event(&session, "session_closed") }
            }).await;
            let events = session.test_pending_events();
            let closed: Vec<serde_json::Value> = events.iter().map(|e| serde_json::from_str(e).unwrap()).filter(|e: &serde_json::Value| e["type"] == "session_closed").collect();
            if close_early {
                assert!(closed.is_empty(), "显式关闭不发迟到终态，模式 {mode}");
            } else {
                assert_eq!(closed.len(), 1, "模式 {mode}");
                assert_eq!(closed[0]["payload"]["code"], codes::TIMEOUT, "模式 {mode}");
            }
            assert!(!session.ssh_ready());
            session.close();
            server.await.unwrap();
            wait_for(&session, || Arc::strong_count(&session) == 1).await;
        }
    }

    #[tokio::test]
    async fn 网络预算暂停于用户等待并在回答后恢复() {
        let session = Session::new_shell_state(80, 24);
        let result = network_ready(&session, Duration::from_millis(40), async {
            session.prompting.send_replace(true);
            tokio::time::sleep(Duration::from_millis(100)).await;
            session.prompting.send_replace(false);
            Ok::<_, ScError>(())
        }).await;
        assert!(result.is_ok());
        let error = network_ready(&session, Duration::from_millis(40), async {
            session.prompting.send_replace(true);
            tokio::time::sleep(Duration::from_millis(100)).await;
            session.prompting.send_replace(false);
            std::future::pending::<Result<(), ScError>>().await
        }).await.unwrap_err();
        assert_eq!(error.code, codes::TIMEOUT);
        session.close();
    }

    // 与现有隧道测试相同的一次性测试密钥，无真实主机或用户凭据。
    const TEST_KEY: &str = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nQyNTUxOQAAACAaa6OP4UTLxDuh3wO+roQU2fkqADgYF7isaKs/u5fdoAAAAJAHAVD+BwFQ\n/gAAAAtzc2gtZWQyNTUxOQAAACAaa6OP4UTLxDuh3wO+roQU2fkqADgYF7isaKs/u5fdoA\nAAAECqMbEvX2M26CUN+7i1gso0hlLWtsFpmjCISuIeGm7vjBpro4/hRMvEO6HfA76uhBTZ\n+SoAOBgXuKxoqz+7l92gAAAAC3NxdWFsbC10ZXN0AQI=\n-----END OPENSSH PRIVATE KEY-----";

    #[derive(Clone)]
    struct PromptServer { finish_shell: bool }

    impl russh::server::Server for PromptServer {
        type Handler = Self;
        fn new_client(&mut self, _: Option<std::net::SocketAddr>) -> Self { self.clone() }
    }

    impl russh::server::Handler for PromptServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<russh::server::Auth, Self::Error> {
            Ok(russh::server::Auth::reject())
        }

        async fn auth_keyboard_interactive<'a>(&'a mut self, _: &str, _: &str, response: Option<russh::server::Response<'a>>) -> Result<russh::server::Auth, Self::Error> {
            if response.is_some() { return Ok(russh::server::Auth::Accept); }
            Ok(russh::server::Auth::Partial {
                name: "test".into(), instructions: "test".into(),
                prompts: vec![("code".into(), false)].into(),
            })
        }

        async fn channel_open_session(&mut self, _: russh::Channel<russh::server::Msg>, reply: russh::server::ChannelOpenHandle, _: &mut russh::server::Session) -> Result<(), Self::Error> {
            reply.accept().await;
            Ok(())
        }

        async fn pty_request(&mut self, channel: russh::ChannelId, _: &str, _: u32, _: u32, _: u32, _: u32, _: &[(russh::Pty, u32)], session: &mut russh::server::Session) -> Result<(), Self::Error> {
            let _ = session.channel_success(channel);
            Ok(())
        }

        async fn shell_request(&mut self, channel: russh::ChannelId, session: &mut russh::server::Session) -> Result<(), Self::Error> {
            let _ = session.channel_success(channel);
            if self.finish_shell {
                session.exit_status_request(channel, 7)?;
                session.eof(channel)?;
                session.close(channel)?;
            }
            Ok(())
        }
    }

    async fn prompt_server(finish_shell: bool) -> (u16, tokio::task::JoinHandle<()>) {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_cfg = Arc::new(russh::server::Config {
            keys: vec![PrivateKey::from_openssh(TEST_KEY).unwrap()],
            auth_rejection_time: Duration::ZERO,
            ..Default::default()
        });
        let server = runtime().spawn(async move {
            let _ = PromptServer { finish_shell }.run_on_socket(server_cfg, &listener).await;
        });
        (port, server)
    }

    #[tokio::test]
    async fn 关闭早于最终挂接时晚成功不重新装入传输() {
        let (port, server) = prompt_server(false).await;
        let mut cfg = config(port);
        cfg.ssh_ready_timeout = 500;
        let session = Session::new_shell_state(80, 24);
        let worker = Arc::clone(&session);
        let connect = runtime().spawn(async move {
            run_ssh_connect(&cfg, cfg.ssh.as_ref().unwrap(), &worker).await
        });
        wait_for(&session, || has_event(&session, "host_key_prompt")).await;
        session.confirm_host_key(true, false).unwrap();
        wait_for(&session, || has_event(&session, "auth_prompt")).await;
        session.answer_interactive(vec!["123456".into()]).unwrap();
        let (handle, write, read) = connect.await.unwrap().unwrap();
        // 确定性重现：网络已成功，传输挂接前关闭。
        session.close();
        session.attach_ssh(handle, write, read, Duration::from_secs(1), 3);
        assert!(!session.ssh_ready());
        session.emit_event("session_opened", &serde_json::json!({}));
        assert!(session.test_pending_events().is_empty());
        wait_for(&session, || Arc::strong_count(&session) == 1).await;
        server.abort();
    }

    #[tokio::test]
    async fn 远端正常退出只发一次退出码并回收传输() {
        let (port, server) = prompt_server(true).await;
        let mut cfg = config(port);
        cfg.ssh_ready_timeout = 500;
        let session = Session::new_ssh(&cfg, cfg.ssh.clone().unwrap());
        wait_for(&session, || has_event(&session, "host_key_prompt")).await;
        session.confirm_host_key(true, false).unwrap();
        wait_for(&session, || has_event(&session, "auth_prompt")).await;
        session.answer_interactive(vec!["123456".into()]).unwrap();
        wait_for(&session, || has_event(&session, "session_closed")).await;
        assert!(session.is_closed());
        assert!(!session.ssh_ready());
        let events: Vec<serde_json::Value> = session.test_pending_events().iter().map(|e| serde_json::from_str(e).unwrap()).filter(|e: &serde_json::Value| e["type"] == "session_closed").collect();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["payload"]["reason"], "normal");
        assert_eq!(events[0]["payload"]["code"], 7);
        session.close();
        session.close();
        wait_for(&session, || Arc::strong_count(&session) == 1).await;
        server.abort();
    }

    #[tokio::test]
    async fn 主机保存失败反馈错误且本次仍接受() {
        let (port, server) = prompt_server(false).await;
        let mut cfg = config(port);
        cfg.ssh_ready_timeout = 1000;
        let mut ssh = cfg.ssh.clone().unwrap();
        ssh.known_hosts_path = Some(std::env::temp_dir().to_string_lossy().into_owned());
        let session = Session::new_ssh(&cfg, ssh);
        wait_for(&session, || has_event(&session, "host_key_prompt")).await;
        let result = session.confirm_host_key(true, true);
        wait_for(&session, || has_event(&session, "auth_prompt")).await;
        session.close();
        server.abort();
        assert_eq!(result.unwrap_err().code, codes::LOCAL_IO);
    }

    #[tokio::test]
    async fn 主机保存按提示所属跳板写入并在下次识别() {
        let (port, server) = prompt_server(false).await;
        let cfg = config(port);
        let mut ssh = cfg.ssh.clone().unwrap();
        let destination = ssh.known_hosts_path.clone().unwrap();
        let hop_path = format!("{destination}-hop");
        ssh.hops = serde_json::from_value(serde_json::json!([{
            "host": "127.0.0.1", "port": port, "username": "test",
            "auth": { "Password": { "password": "test" } }, "known_hosts_path": hop_path
        }])).unwrap();
        ssh.host = "destination.invalid".into();
        for save in [false, true] {
            let session = Session::new_ssh(&cfg, ssh.clone());
            wait_for(&session, || has_event(&session, "host_key_prompt")).await;
            session.confirm_host_key(true, save).unwrap();
            wait_for(&session, || has_event(&session, "auth_prompt")).await;
            session.close();
            if !save {
                assert!(!std::path::Path::new(&hop_path).exists());
            }
        }
        let key = PrivateKey::from_openssh(TEST_KEY).unwrap().public_key().clone();
        let kind = known_hosts_check("127.0.0.1", port, Some(&hop_path), &key);
        let wrong_file = std::path::Path::new(&destination).exists();
        for path in [&hop_path, &destination] {
            if std::path::Path::new(path).exists() { std::fs::remove_file(path).unwrap(); }
        }
        server.abort();
        assert_eq!(kind, "same");
        assert!(!wrong_file);
    }

    pub(crate) fn test_host_prompt(tx: tokio::sync::oneshot::Sender<bool>) -> crate::session::PendingHostKey {
        crate::session::PendingHostKey {
            host: "127.0.0.1".into(),
            port: 1,
            known_hosts_path: Some(std::env::temp_dir().to_string_lossy().into_owned()),
            key: PrivateKey::from_openssh(TEST_KEY).unwrap().public_key().clone(),
            tx,
        }
    }

    #[tokio::test]
    async fn 独立主机校验处理器关闭后不能晚登记等待() {
        let session = Session::new_shell_state(80, 24);
        let key = PrivateKey::from_openssh(TEST_KEY).unwrap().public_key().clone();
        let mut handler = SquallHandler {
            session: Arc::clone(&session), host: "127.0.0.1".into(), port: 1,
            known_hosts_path: Some(std::env::temp_dir().join("unused-known-hosts").to_string_lossy().into_owned()),
        };
        session.close();
        let (tx, rx) = tokio::sync::oneshot::channel();
        assert!(!session.register_host_prompt(test_host_prompt(tx)));
        assert!(rx.await.is_err());
        let key = russh::keys::PublicKeyOrCertificate::PublicKey { key, hash_alg: None };
        let accepted = tokio::time::timeout(Duration::from_millis(100), handler.check_server_key(&key)).await.unwrap().unwrap();
        assert!(!accepted);
        assert!(!*session.prompting.borrow());
    }

    #[tokio::test]
    async fn 主机提示和交互提示可等待拒绝取消关闭并重建连接() {
        let (port, server) = prompt_server(false).await;
        for mode in 0..5 {
            let mut cfg = config(port);
            cfg.ssh_ready_timeout = 500;
            let session = Session::new_ssh(&cfg, cfg.ssh.clone().unwrap());
            wait_for(&session, || has_event(&session, "host_key_prompt")).await;
            if mode == 0 {
                session.close();
            } else if mode == 1 {
                session.confirm_host_key(false, false).unwrap();
                wait_for(&session, || has_event(&session, "session_closed")).await;
            } else {
                // 超过网络预算仍应等用户确认，不得返回 3002。
                tokio::time::sleep(Duration::from_millis(600)).await;
                assert!(!session.is_closed());
                session.confirm_host_key(true, false).unwrap();
                wait_for(&session, || has_event(&session, "auth_prompt")).await;
                tokio::time::sleep(Duration::from_millis(600)).await;
                assert!(!session.is_closed());
                match mode {
                    2 => session.close(),
                    3 => {
                        session.answer_interactive(Vec::new()).unwrap();
                        wait_for(&session, || has_event(&session, "session_closed")).await;
                        assert!(session.test_pending_events().iter().any(|e| e.contains("认证已取消")));
                    }
                    _ => {
                        session.answer_interactive(vec!["123456".into()]).unwrap();
                        wait_for(&session, || session.ssh_ready()).await;
                    }
                }
            }
            session.close();
            assert!(!session.ssh_ready());
            let pending = session.pending_confirm().unwrap();
            assert!(pending.host_key.lock().unwrap().is_none());
            assert!(pending.answer_tx.lock().unwrap().is_none());
            wait_for(&session, || Arc::strong_count(&session) == 1).await;
        }
        server.abort();
    }
}
