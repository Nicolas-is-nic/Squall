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
                    worker.mark_closed();
                    // 建连失败也要走 once：watchdog 不会启动，但 close() 可能并发
                    worker.emit_closed_once("error", e.code as u32, Some(&e.message));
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
        let h = if let Some(proxy) = ssh_cfg.proxy.as_deref() {
            connect_via_proxy(Arc::clone(&config), proxy, &host, port, mk_handler(host.clone(), port, known_path.clone())).await?
        } else {
            russh::client::connect(Arc::clone(&config), (host.as_str(), port), mk_handler(host.clone(), port, known_path.clone()))
                .await
                .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("SSH 连接失败: {e}")))?
        };
        let mut h = h;
        authenticate(&mut h, &ssh_cfg.auth, &username, session, ready_timeout, host.clone(), port).await?;
        h
    } else {
        let hop0 = &ssh_cfg.hops[0];
        let hop0_port = hop0.port.unwrap_or(22);
        let mut h = russh::client::connect(
            Arc::clone(&config),
            (hop0.host.as_str(), hop0_port),
            mk_handler(hop0.host.clone(), hop0_port, hop0.known_hosts_path.clone().or_else(|| known_path.clone())),
        )
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("跳板连接失败 {}: {e}", hop0.host)))?;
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
        let channel = handle
            .channel_open_direct_tcpip(&hop.host, hop_port as u32, "127.0.0.1", 0)
            .await
            .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("跳板通道失败 {}: {e}", hop.host)))?;
        let mut h: Handle<SquallHandler> = russh::client::connect_stream(
            Arc::clone(&config),
            channel.into_stream(),
            mk_handler(hop.host.clone(), hop_port, hop.known_hosts_path.clone().or_else(|| known_path.clone())),
        )
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("跳板握手失败 {}: {e}", hop.host)))?;
        let _ = idx;
        authenticate(&mut h, &hop.auth, &hop.username, session, ready_timeout, hop.host.clone(), hop_port).await?;
        handle = h;
    }
    if !ssh_cfg.hops.is_empty() {
        let channel = handle
            .channel_open_direct_tcpip(&host, port as u32, "127.0.0.1", 0)
            .await
            .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("目标通道失败 {host}: {e}")))?;
        let mut h: Handle<SquallHandler> = russh::client::connect_stream(
            Arc::clone(&config),
            channel.into_stream(),
            mk_handler(host.clone(), port, known_path.clone()),
        )
        .await
        .map_err(|e| ScError::new(codes::CONNECT_FAILED, format!("目标握手失败 {host}: {e}")))?;
        authenticate(&mut h, &ssh_cfg.auth, &username, session, ready_timeout, host.clone(), port).await?;
        handle = h;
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
                    interactive_auth(handle, session, username, Some(&pw)).await?;
                }
            }
            crate::zeroize::zeroize_string(&mut pw);
        }
        SshAuth::Key { private_key, passphrase } => {
            let mut pk_material = private_key.clone();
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
                handle.authenticate_publickey(username, with_alg).await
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
            let mut success = false;
            for identity in identities {
                let key = match &identity {
                    russh::keys::agent::AgentIdentity::PublicKey { key, .. } => key.clone(),
                    russh::keys::agent::AgentIdentity::Certificate { .. } => continue,
                };
                let step = tokio::time::timeout(ready_timeout, async {
                    handle.authenticate_publickey_with(username, key, None, &mut agent).await
                })
                .await
                .map_err(|_| ScError::new(codes::TIMEOUT, format!("认证超时 {host}:{port}")))?;
                match step {
                    Ok(AuthResult::Success) => {
                        success = true;
                        break;
                    }
                    Ok(_) => continue,
                    Err(_) => continue,
                }
            }
            if !success {
                return Err(ScError::new(codes::AUTH_FAILED, "ssh-agent 无可用身份或全部被拒"));
            }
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
                return Err(ScError::new(codes::AUTH_FAILED, "认证被拒绝"));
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
        crate::platform::home_dir().unwrap_or_default().join(".ssh/known_hosts")
    })
}
