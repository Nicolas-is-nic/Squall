//! SSH 会话实现（M1）：russh 0.65 + 全局 tokio 运行时。
//!
//! 流程：connect（host key 经事件回路交 Swift 确认）→ 认证（密码/私钥，
//! 失败后自动尝试键盘交互，2FA 提示经 auth_prompt 事件往返）→ 请求 PTY + shell
//! → attach_ssh 启动数据泵。
//! 认证材料用后零化（契约 4.2）。

use crate::diagnostic::Diagnostic;
use crate::diagnostic::NodeInfo;
use crate::diagnostic::Role;
use crate::diagnostic::Stage;
use crate::error::ScError;
use crate::error::codes;
use crate::session::Session;
use crate::ssh_test::AuthPromptError;
use crate::ssh_test::HostKeyAnswer;
use crate::ssh_test::ResourceGuard;
use crate::ssh_test::TestFlight;
use russh::client::AuthResult;
use russh::client::Handle;
use russh::client::Handler;
use russh::client::KeyboardInteractiveAuthResponse;
use russh::keys::Algorithm;
use russh::keys::HashAlg;
use russh::keys::PrivateKey;
use russh::keys::PrivateKeyWithHashAlg;
use serde::Deserialize;
use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU8;
use std::sync::atomic::Ordering;
use std::task::Context as TaskContext;
use std::task::Poll;
use std::task::Waker;
use std::time::Duration;
use tokio::io::AsyncRead;
use tokio::io::AsyncWrite;
use tokio::io::ReadBuf;
use tokio::sync::watch;

/// SSH 认证方式（cfg_json.ssh.auth 字段）
#[derive(Debug, Clone, Deserialize, serde::Serialize)]
pub enum SshAuth {
    Password { password: String },
    Key {
        private_key: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        passphrase: Option<String>,
    },
    /// ssh-agent 认证（经 SSH_AUTH_SOCK 枚举身份逐个尝试）
    Agent,
}

impl Drop for SshAuth {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        match self {
            Self::Password { password } => password.zeroize(),
            Self::Key { private_key, passphrase } => {
                private_key.zeroize();
                passphrase.zeroize();
            }
            Self::Agent => {}
        }
    }
}

/// SSH 会话配置（cfg_json.ssh 字段）
#[derive(Debug, Clone, Deserialize, serde::Serialize)]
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
#[derive(Debug, Clone, Deserialize, serde::Serialize)]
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

// ---- 取消令牌与可取消读写流（R01：握手阶段也能立即释放底层流）----

/// 测试请求或正式建连共用的取消信号；取消会唤醒已注册的读写等待。
#[derive(Clone, Default)]
pub(crate) struct CancelToken {
    cancelled: Arc<AtomicBool>,
    wakers: Arc<Mutex<Vec<Waker>>>,
}

impl CancelToken {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// 幂等取消：使后续读写以不可重试错误结束，并唤醒当前等待的读写任务。
    pub(crate) fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        let wakers = {
            let mut list = self
                .wakers
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            std::mem::take(&mut *list)
        };
        for waker in wakers {
            waker.wake();
        }
    }

    pub(crate) fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    fn register(&self, waker: &Waker) {
        let mut list = self
            .wakers
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if !list.iter().any(|existing| existing.will_wake(waker)) {
            list.push(waker.clone());
        }
    }
}

fn cancelled_io() -> std::io::Error {
    // 刻意不用 Interrupted，避免上层按可重试中断继续等待。
    std::io::Error::other("SSH 建连已取消")
}

/// 包装底层传输：读写等待时登记唤醒，取消后立即以错误结束并释放底层流。
pub(crate) struct CancellableStream<S> {
    inner: S,
    cancel: CancelToken,
    _guard: Option<Arc<ResourceGuard>>,
}

impl<S> CancellableStream<S> {
    pub(crate) fn new(inner: S, cancel: CancelToken, guard: Option<Arc<ResourceGuard>>) -> Self {
        Self {
            inner,
            cancel,
            _guard: guard,
        }
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for CancellableStream<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        if self.cancel.is_cancelled() {
            return Poll::Ready(Err(cancelled_io()));
        }
        let this = self.get_mut();
        match Pin::new(&mut this.inner).poll_read(cx, buf) {
            Poll::Pending => {
                this.cancel.register(cx.waker());
                if this.cancel.is_cancelled() {
                    return Poll::Ready(Err(cancelled_io()));
                }
                Poll::Pending
            }
            Poll::Ready(Err(_)) if this.cancel.is_cancelled() => Poll::Ready(Err(cancelled_io())),
            other => other,
        }
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for CancellableStream<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        if self.cancel.is_cancelled() {
            return Poll::Ready(Err(cancelled_io()));
        }
        let this = self.get_mut();
        match Pin::new(&mut this.inner).poll_write(cx, buf) {
            Poll::Pending => {
                this.cancel.register(cx.waker());
                if this.cancel.is_cancelled() {
                    return Poll::Ready(Err(cancelled_io()));
                }
                Poll::Pending
            }
            Poll::Ready(Err(_)) if this.cancel.is_cancelled() => Poll::Ready(Err(cancelled_io())),
            other => other,
        }
    }

    fn poll_flush(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<std::io::Result<()>> {
        if self.cancel.is_cancelled() {
            return Poll::Ready(Err(cancelled_io()));
        }
        let this = self.get_mut();
        match Pin::new(&mut this.inner).poll_flush(cx) {
            Poll::Pending => {
                this.cancel.register(cx.waker());
                if this.cancel.is_cancelled() {
                    return Poll::Ready(Err(cancelled_io()));
                }
                Poll::Pending
            }
            Poll::Ready(Err(_)) if this.cancel.is_cancelled() => Poll::Ready(Err(cancelled_io())),
            other => other,
        }
    }

    fn poll_shutdown(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<std::io::Result<()>> {
        if self.cancel.is_cancelled() {
            return Poll::Ready(Err(cancelled_io()));
        }
        let this = self.get_mut();
        match Pin::new(&mut this.inner).poll_shutdown(cx) {
            Poll::Pending => {
                this.cancel.register(cx.waker());
                if this.cancel.is_cancelled() {
                    return Poll::Ready(Err(cancelled_io()));
                }
                Poll::Pending
            }
            Poll::Ready(Err(_)) if this.cancel.is_cancelled() => Poll::Ready(Err(cancelled_io())),
            other => other,
        }
    }

    fn poll_write_vectored(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        bufs: &[std::io::IoSlice<'_>],
    ) -> Poll<std::io::Result<usize>> {
        if self.cancel.is_cancelled() {
            return Poll::Ready(Err(cancelled_io()));
        }
        let this = self.get_mut();
        match Pin::new(&mut this.inner).poll_write_vectored(cx, bufs) {
            Poll::Pending => {
                this.cancel.register(cx.waker());
                if this.cancel.is_cancelled() {
                    return Poll::Ready(Err(cancelled_io()));
                }
                Poll::Pending
            }
            Poll::Ready(Err(_)) if this.cancel.is_cancelled() => Poll::Ready(Err(cancelled_io())),
            other => other,
        }
    }

    fn is_write_vectored(&self) -> bool {
        self.inner.is_write_vectored()
    }
}

/// 正式连接（持有正式会话）与测试请求（独立接收通道）的建连归属。
#[derive(Clone)]
pub(crate) enum Flight {
    Formal(Arc<Session>),
    Test(Arc<TestFlight>),
}

impl Flight {
    pub(crate) fn is_closed(&self) -> bool {
        match self {
            Self::Formal(session) => session.is_closed(),
            Self::Test(request) => request.is_stopped(),
        }
    }

    pub(crate) fn formal_session(&self) -> Option<&Arc<Session>> {
        match self {
            Self::Formal(session) => Some(session),
            Self::Test(_) => None,
        }
    }

    fn progress(&self, node: &NodeInfo, stage: Stage) {
        if let Self::Test(request) = self {
            request.emit_progress(node, stage);
        }
    }

    pub(crate) fn track_stream(&self) -> Option<Arc<ResourceGuard>> {
        match self {
            Self::Test(request) => Some(request.track_stream()),
            Self::Formal(_) => None,
        }
    }

    fn track_handler(&self) -> Option<Arc<ResourceGuard>> {
        match self {
            Self::Test(request) => Some(request.track_handler()),
            Self::Formal(_) => None,
        }
    }

    async fn ask_host_key(
        &self,
        node: &NodeInfo,
        known_path: Option<&str>,
        key: &russh::keys::PublicKey,
        known_kind: &'static str,
        key_type: &str,
        fingerprint: &str,
    ) -> HostKeyAnswer {
        match self {
            Self::Formal(session) => {
                let (tx, rx) = tokio::sync::oneshot::channel::<bool>();
                if !session.register_host_prompt(crate::session::PendingHostKey {
                    host: node.host.clone(),
                    port: node.port,
                    known_hosts_path: known_path.map(str::to_owned),
                    key: key.clone(),
                    tx,
                }) {
                    return HostKeyAnswer::Aborted;
                }
                session.emit_event(
                    "host_key_prompt",
                    &serde_json::json!({
                        "host": node.host,
                        "port": node.port,
                        "key_type": key_type,
                        "fingerprint": fingerprint,
                        "known_kind": known_kind,
                    }),
                );
                let answer = rx.await;
                session.prompting.send_replace(false);
                match answer {
                    Ok(true) => HostKeyAnswer::Accept,
                    Ok(false) => HostKeyAnswer::Reject,
                    Err(_) => HostKeyAnswer::Aborted,
                }
            }
            Self::Test(request) => {
                request
                    .ask_host_key(node, known_kind, key_type, fingerprint)
                    .await
            }
        }
    }

    async fn ask_auth_prompt(
        &self,
        ctx: &DiagCtx,
        name: &str,
        instruction: &str,
        prompts: &[russh::client::Prompt],
        prefill: bool,
    ) -> Result<Vec<String>, ConnectFailure> {
        let prompts_json: Vec<serde_json::Value> = prompts
            .iter()
            .map(|prompt| {
                serde_json::json!({
                    "prompt": prompt.prompt,
                    "echo": prompt.echo,
                })
            })
            .collect();
        match self {
            Self::Formal(session) => {
                let (tx, rx) = tokio::sync::oneshot::channel::<Vec<String>>();
                if !session.register_auth_prompt(tx) {
                    return Err(ConnectFailure::stopped());
                }
                session.emit_event(
                    "auth_prompt",
                    &serde_json::json!({
                        "name": name,
                        "instruction": instruction,
                        "prompts": prompts_json,
                        "prefill_password": prefill,
                    }),
                );
                let answer = rx.await;
                session.prompting.send_replace(false);
                match answer {
                    Ok(answers) => Ok(answers),
                    Err(_) if self.is_closed() => Err(ConnectFailure::stopped()),
                    Err(_) => Err(ctx.fail(
                        ScError::new(codes::CONNECT_FAILED, "等待认证应答被中断"),
                        "auth_failed",
                        Stage::Auth,
                    )),
                }
            }
            Self::Test(request) => match request
                .ask_auth_prompt(
                    &ctx.node,
                    name,
                    instruction,
                    serde_json::Value::Array(prompts_json),
                    prefill,
                )
                .await
            {
                Ok(answers) => Ok(answers),
                Err(AuthPromptError::Stopped) => Err(ConnectFailure::stopped()),
                Err(AuthPromptError::Interrupted) => Err(ctx.fail(
                    ScError::new(codes::CONNECT_FAILED, "等待认证应答被中断"),
                    "auth_failed",
                    Stage::Auth,
                )),
            },
        }
    }
}

pub(crate) trait NetworkSignals {
    fn stopping_tx(&self) -> &watch::Sender<bool>;
    fn prompting_tx(&self) -> &watch::Sender<bool>;
    fn is_cancelled(&self) -> bool;
}

impl NetworkSignals for Session {
    fn stopping_tx(&self) -> &watch::Sender<bool> {
        &self.stopping
    }

    fn prompting_tx(&self) -> &watch::Sender<bool> {
        &self.prompting
    }

    fn is_cancelled(&self) -> bool {
        self.is_closed() || *self.stopping.borrow()
    }
}

impl NetworkSignals for Flight {
    fn stopping_tx(&self) -> &watch::Sender<bool> {
        match self {
            Self::Formal(session) => &session.stopping,
            Self::Test(request) => request.stopping_tx(),
        }
    }

    fn prompting_tx(&self) -> &watch::Sender<bool> {
        match self {
            Self::Formal(session) => &session.prompting,
            Self::Test(request) => request.prompting_tx(),
        }
    }

    fn is_cancelled(&self) -> bool {
        self.is_closed() || *self.stopping_tx().borrow()
    }
}

/// 建连失败：同时保留既有错误码/消息与第 5 版诊断；stopped 表示主动停止不派发结果。
#[derive(Debug, Clone)]
pub(crate) struct ConnectFailure {
    pub(crate) error: ScError,
    pub(crate) diagnostic: Box<Diagnostic>,
    pub(crate) stopped: bool,
}

impl ConnectFailure {
    fn new(error: ScError, mut diagnostic: Diagnostic) -> Self {
        diagnostic.code = error.code;
        Self {
            error,
            diagnostic: Box::new(diagnostic),
            stopped: false,
        }
    }

    pub(crate) fn stopped() -> Self {
        let error = ScError::new(codes::PEER_CLOSED, "建连已取消");
        Self {
            diagnostic: Box::new(Diagnostic::new(error.code, "other", Stage::Connect, Role::Target)),
            error,
            stopped: true,
        }
    }
}

#[derive(Clone)]
struct DiagCtx {
    node: NodeInfo,
    auth_method: Option<&'static str>,
}

impl DiagCtx {
    fn new(node: &NodeInfo) -> Self {
        Self {
            node: node.clone(),
            auth_method: None,
        }
    }

    fn auth(node: &NodeInfo, method: &'static str) -> Self {
        Self {
            node: node.clone(),
            auth_method: Some(method),
        }
    }

    fn diag(&self, kind: &'static str, stage: Stage) -> Diagnostic {
        let mut diagnostic =
            Diagnostic::new(0, kind, stage, self.node.role).with_node(&self.node);
        if let Some(method) = self.auth_method {
            diagnostic = diagnostic.with_auth_method(method);
        }
        diagnostic
    }

    fn fail(&self, error: ScError, kind: &'static str, stage: Stage) -> ConnectFailure {
        ConnectFailure::new(error, self.diag(kind, stage))
    }

    fn timeout(&self, message: String, stage: Stage) -> ConnectFailure {
        self.fail(ScError::new(codes::TIMEOUT, message), "timeout", stage)
    }
}

#[derive(Debug, Clone)]
struct HostKeyFailure {
    known_kind: &'static str,
    rejected: bool,
}

/// russh 客户端 Handler：host key 校验经正式会话或测试通道交用户决策
pub struct SquallHandler {
    flight: Flight,
    node: NodeInfo,
    known_hosts_path: Option<String>,
    host_key_failure: Arc<Mutex<Option<HostKeyFailure>>>,
    _resource_guard: Option<Arc<ResourceGuard>>,
}

fn make_handler(
    flight: &Flight,
    node: &NodeInfo,
    known_path: Option<String>,
    host_key_failure: Arc<Mutex<Option<HostKeyFailure>>>,
) -> SquallHandler {
    SquallHandler {
        flight: flight.clone(),
        node: node.clone(),
        known_hosts_path: known_path,
        host_key_failure,
        _resource_guard: flight.track_handler(),
    }
}

impl Handler for SquallHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_key: &russh::keys::PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        use russh::keys::PublicKeyOrCertificate;
        if self.flight.is_closed() {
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
        let known_kind = known_hosts_check(
            &self.node.host,
            self.node.port,
            self.known_hosts_path.as_deref(),
            &key,
        );
        if known_kind == "same" {
            // 已知且一致的指纹：静默接受（对齐 ssh 默认行为）
            return Ok(true);
        }

        let answer = self
            .flight
            .ask_host_key(
                &self.node,
                self.known_hosts_path.as_deref(),
                &key,
                known_kind,
                &key_type,
                &fingerprint,
            )
            .await;
        match answer {
            HostKeyAnswer::Accept => Ok(true),
            HostKeyAnswer::Reject => {
                *self.host_key_failure.lock().unwrap_or_else(|p| p.into_inner()) =
                    Some(HostKeyFailure {
                        known_kind,
                        rejected: true,
                    });
                Ok(false)
            }
            HostKeyAnswer::Aborted => {
                *self.host_key_failure.lock().unwrap_or_else(|p| p.into_inner()) =
                    Some(HostKeyFailure {
                        known_kind,
                        rejected: false,
                    });
                Ok(false)
            }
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
        let Some(session) = self.flight.formal_session() else {
            reply
                .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                .await;
            return Ok(());
        };
        let Some(tunnel) = session.tunnel_for_remote_port(connected_port) else {
            reply
                .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                .await;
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
        let cancel = CancelToken::new();
        let cancel_task = cancel.clone();
        runtime().spawn(async move {
            let mut stopping = worker.stopping.subscribe();
            let result: Result<_, ConnectFailure> = if *stopping.borrow() {
                cancel_task.cancel();
                Err(ConnectFailure::stopped())
            } else {
                tokio::select! {
                    biased;
                    _ = stopping.changed() => {
                        cancel_task.cancel();
                        Err(ConnectFailure::stopped())
                    }
                    result = run_ssh_connect(&cfg, &ssh_cfg, &worker, &cancel_task) => result,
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
                        )
                        .await;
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
                Err(failure) => {
                    // 取消令牌唤醒尚未返回句柄的握手任务，先释放传输再报告失败。
                    cancel_task.cancel();
                    // 自然失败可在不可用后补投；显式关闭的回调门抑制迟到结果。
                    worker.mark_closed();
                    worker.emit_closed_once_with_diagnostic(
                        "error",
                        failure.error.code as u32,
                        // 认证错误保留既有固定文案，网络错误不透传远端或库返回的原文。
                        if (2000..3000).contains(&failure.error.code) {
                            Some(&failure.error.message)
                        } else {
                            failure.diagnostic.detail.or(Some("连接失败"))
                        },
                        Some(&failure.diagnostic),
                    );
                }
            }
        });
        session
    }
}

/// 单个网络阶段使用连接预算；用户等待不计时，停止信号始终生效。
async fn wait_network<N, T, E>(
    signals: &N,
    budget: Duration,
    future: impl Future<Output = Result<T, E>>,
) -> Result<T, WaitFailure<E>>
where
    N: NetworkSignals + ?Sized,
{
    let mut stopping = signals.stopping_tx().subscribe();
    let mut prompting = signals.prompting_tx().subscribe();
    let mut remaining = budget;
    tokio::pin!(future);
    loop {
        if signals.is_cancelled() || *stopping.borrow() {
            return Err(WaitFailure::Stopped);
        }
        let paused = *prompting.borrow_and_update();
        let started = tokio::time::Instant::now();
        tokio::select! {
            biased;
            _ = stopping.changed() => {
                return Err(WaitFailure::Stopped);
            }
            result = &mut future => return result.map_err(WaitFailure::Inner),
            _ = prompting.changed() => {
                if !paused { remaining = remaining.saturating_sub(started.elapsed()); }
            }
            _ = tokio::time::sleep(remaining), if !paused => {
                return Err(WaitFailure::Timeout);
            }
        }
    }
}

enum WaitFailure<E> {
    Stopped,
    Timeout,
    Inner(E),
}

/// 兼容原有网络预算入口（正式会话/测试辅助）。
#[cfg(test)]
async fn network_ready<T>(
    session: &Session,
    budget: Duration,
    future: impl Future<Output = Result<T, ScError>>,
) -> Result<T, ScError> {
    match wait_network(session, budget, future).await {
        Ok(value) => Ok(value),
        Err(WaitFailure::Stopped) => Err(ScError::new(codes::PEER_CLOSED, "建连已取消")),
        Err(WaitFailure::Timeout) => Err(ScError::new(codes::TIMEOUT, "SSH 网络连接超时")),
        Err(WaitFailure::Inner(error)) => Err(error),
    }
}

/// 带诊断的网络阶段包装：超时保留实际阶段，内层失败已自带分类。
async fn guarded<N, T, F>(
    signals: &N,
    budget: Duration,
    timeout_message: &str,
    ctx: &DiagCtx,
    stage: Stage,
    future: F,
) -> Result<T, ConnectFailure>
where
    N: NetworkSignals + ?Sized,
    F: Future<Output = Result<T, ConnectFailure>>,
{
    match wait_network(signals, budget, future).await {
        Ok(value) => Ok(value),
        Err(WaitFailure::Stopped) => Err(ConnectFailure::stopped()),
        Err(WaitFailure::Timeout) => Err(ctx.timeout(timeout_message.to_string(), stage)),
        Err(WaitFailure::Inner(failure)) => {
            if failure.stopped || signals.is_cancelled() {
                Err(ConnectFailure::stopped())
            } else {
                Err(failure)
            }
        }
    }
}


fn transport_failure(
    ctx: &DiagCtx,
    prefix: &str,
    error: russh::Error,
    kind: &'static str,
    stage: Stage,
) -> ConnectFailure {
    let timeout = matches!(&error, russh::Error::ConnectionTimeout | russh::Error::Elapsed(_))
        || matches!(&error, russh::Error::IO(io) if io.kind() == std::io::ErrorKind::TimedOut);
    let message = format!("{prefix}{error}");
    if timeout {
        ConnectFailure::new(
            ScError::new(codes::TIMEOUT, message),
            ctx.diag("timeout", stage),
        )
    } else {
        ConnectFailure::new(ScError::new(codes::CONNECT_FAILED, message), ctx.diag(kind, stage))
    }
}

fn signature_hash_failure(ctx: &DiagCtx, error: ScError) -> ConnectFailure {
    let kind = if error.code == codes::AUTH_FAILED {
        "rsa_sha2"
    } else if error.code == codes::TIMEOUT {
        "timeout"
    } else {
        "auth_failed"
    };
    ctx.fail(error, kind, Stage::Auth)
}

fn agent_failure(
    ctx: &DiagCtx,
    error: ScError,
    reason: &'static str,
    detail: &'static str,
) -> ConnectFailure {
    let mut diagnostic = ctx
        .diag("agent", Stage::Auth)
        .with_agent_reason(reason);
    diagnostic.detail = Some(detail);
    ConnectFailure::new(error, diagnostic)
}

fn handshake_failure(
    ctx: &DiagCtx,
    prefix: &str,
    error: russh::Error,
    host_key: Option<HostKeyFailure>,
) -> ConnectFailure {
    let message = format!("{prefix}{error}");
    if let Some(host_key) = host_key {
        let error = ScError::new(codes::CONNECT_FAILED, message);
        let diagnostic = Diagnostic::new(error.code, "host_key", Stage::HostKey, ctx.node.role)
            .with_node(&ctx.node)
            .with_host_key(host_key.known_kind, host_key.rejected);
        return ConnectFailure::new(error, diagnostic);
    }
    let timeout = matches!(&error, russh::Error::ConnectionTimeout | russh::Error::Elapsed(_))
        || matches!(&error, russh::Error::IO(io) if io.kind() == std::io::ErrorKind::TimedOut);
    if timeout {
        return ConnectFailure::new(
            ScError::new(codes::TIMEOUT, message),
            ctx.diag("timeout", Stage::Handshake),
        );
    }
    let kind = match &error {
        russh::Error::NoCommonAlgo { .. }
        | russh::Error::Kex
        | russh::Error::KexInit
        | russh::Error::StrictKeyExchangeViolation { .. } => "key_exchange",
        _ => "handshake",
    };
    ConnectFailure::new(
        ScError::new(codes::CONNECT_FAILED, message),
        ctx.diag(kind, Stage::Handshake),
    )
}

const PHASE_RESOLVE: u8 = 0;
const PHASE_CONNECT: u8 = 1;
const PHASE_PROXY: u8 = 2;
const PHASE_HANDSHAKE: u8 = 3;

fn phase_for_dial(stage: Stage) -> u8 {
    if matches!(stage, Stage::Proxy) {
        PHASE_PROXY
    } else {
        PHASE_CONNECT
    }
}

fn timeout_stage(phase: u8, dial_stage: Stage) -> Stage {
    match phase {
        PHASE_RESOLVE => Stage::Resolve,
        PHASE_HANDSHAKE => Stage::Handshake,
        PHASE_PROXY => Stage::Proxy,
        _ => dial_stage,
    }
}

/// 分离本地解析与多地址拨号；解析失败归 dns，拒绝/不可达/超时按系统错误归类。
async fn dial_tcp_for(
    ctx: &DiagCtx,
    host: &str,
    port: u16,
    prefix: &str,
    phase: &AtomicU8,
    dial_stage: Stage,
) -> Result<tokio::net::TcpStream, ConnectFailure> {
    phase.store(PHASE_RESOLVE, Ordering::SeqCst);
    let addrs = tokio::net::lookup_host((host, port))
        .await
        .map_err(|error| {
            let error = ScError::new(codes::CONNECT_FAILED, format!("{prefix}{error}"));
            ConnectFailure::new(error, ctx.diag("dns", Stage::Resolve))
        })?
        .collect::<Vec<_>>();
    if addrs.is_empty() {
        let error = ScError::new(
            codes::CONNECT_FAILED,
            format!("{prefix}未解析到目标地址"),
        );
        return Err(ConnectFailure::new(
            error,
            ctx.diag("dns", Stage::Resolve),
        ));
    }
    phase.store(phase_for_dial(dial_stage), Ordering::SeqCst);
    let mut last_error = None;
    for addr in addrs {
        match tokio::net::TcpStream::connect(addr).await {
            Ok(stream) => return Ok(stream),
            Err(error) => last_error = Some(error),
        }
    }
    let error = last_error
        .unwrap_or_else(|| std::io::Error::other("连接失败"));
    let (kind, code) = match error.kind() {
        std::io::ErrorKind::ConnectionRefused => ("refused", codes::CONNECT_FAILED),
        std::io::ErrorKind::TimedOut => ("timeout", codes::TIMEOUT),
        _ => ("unreachable", codes::CONNECT_FAILED),
    };
    Err(ConnectFailure::new(
        ScError::new(code, format!("{prefix}{error}")),
        ctx.diag(kind, dial_stage),
    ))
}

fn wrap_stream<S>(
    flight: &Flight,
    cancel: &CancelToken,
    stream: S,
) -> CancellableStream<S> {
    CancellableStream::new(stream, cancel.clone(), flight.track_stream())
}

async fn connect_direct(
    config: Arc<russh::client::Config>,
    node: &NodeInfo,
    known_path: Option<String>,
    prefix: &str,
    flight: &Flight,
    cancel: &CancelToken,
    ready_timeout: Duration,
) -> Result<Handle<SquallHandler>, ConnectFailure> {
    let ctx = DiagCtx::new(node);
    let phase = AtomicU8::new(PHASE_RESOLVE);
    let host_key_failure = Arc::new(Mutex::new(None));
    let handler = make_handler(flight, node, known_path, Arc::clone(&host_key_failure));
    let future = async {
        flight.progress(node, Stage::Connect);
        let stream =
            dial_tcp_for(&ctx, &node.host, node.port, prefix, &phase, Stage::Connect).await?;
        flight.progress(node, Stage::Handshake);
        phase.store(PHASE_HANDSHAKE, Ordering::SeqCst);
        let stream = wrap_stream(flight, cancel, stream);
        match russh::client::connect_stream(config, stream, handler).await {
            Ok(handle) => Ok(handle),
            Err(error) => {
                if flight.is_cancelled() {
                    return Err(ConnectFailure::stopped());
                }
                let host_key = host_key_failure
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .take();
                Err(handshake_failure(&ctx, prefix, error, host_key))
            }
        }
    };
    match wait_network(flight, ready_timeout, future).await {
        Ok(handle) => Ok(handle),
        Err(WaitFailure::Stopped) => Err(ConnectFailure::stopped()),
        Err(WaitFailure::Timeout) => {
            let stage = timeout_stage(phase.load(Ordering::SeqCst), Stage::Connect);
            Err(ctx.timeout("SSH 网络连接超时".to_string(), stage))
        }
        Err(WaitFailure::Inner(failure)) => {
            if failure.stopped || flight.is_cancelled() {
                Err(ConnectFailure::stopped())
            } else {
                Err(failure)
            }
        }
    }
}

async fn connect_over_stream<S>(
    config: Arc<russh::client::Config>,
    stream: S,
    node: &NodeInfo,
    known_path: Option<String>,
    flight: &Flight,
    cancel: &CancelToken,
    ready_timeout: Duration,
) -> Result<Handle<SquallHandler>, ConnectFailure>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let ctx = DiagCtx::new(node);
    let prefix = match node.role {
        Role::Hop => format!("跳板握手失败 {}: ", node.host),
        _ => format!("目标握手失败 {}: ", node.host),
    };
    let host_key_failure = Arc::new(Mutex::new(None));
    let handler = make_handler(flight, node, known_path, Arc::clone(&host_key_failure));
    let future = async {
        flight.progress(node, Stage::Handshake);
        let stream = wrap_stream(flight, cancel, stream);
        match russh::client::connect_stream(config, stream, handler).await {
            Ok(handle) => Ok(handle),
            Err(error) => {
                if flight.is_cancelled() {
                    return Err(ConnectFailure::stopped());
                }
                let host_key = host_key_failure
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .take();
                Err(handshake_failure(&ctx, &prefix, error, host_key))
            }
        }
    };
    match wait_network(flight, ready_timeout, future).await {
        Ok(handle) => Ok(handle),
        Err(WaitFailure::Stopped) => Err(ConnectFailure::stopped()),
        Err(WaitFailure::Timeout) => {
            Err(ctx.timeout("SSH 网络连接超时".to_string(), Stage::Handshake))
        }
        Err(WaitFailure::Inner(failure)) => {
            if failure.stopped || flight.is_cancelled() {
                Err(ConnectFailure::stopped())
            } else {
                Err(failure)
            }
        }
    }
}

async fn open_forward_channel(
    handle: &Handle<SquallHandler>,
    node: &NodeInfo,
    prefix: &str,
    flight: &Flight,
    ready_timeout: Duration,
) -> Result<russh::Channel<russh::client::Msg>, ConnectFailure> {
    let ctx = DiagCtx::new(node);
    let future = async {
        flight.progress(node, Stage::Forward);
        match handle
            .channel_open_direct_tcpip(&node.host, node.port as u32, "127.0.0.1", 0)
            .await
        {
            Ok(channel) => Ok(channel),
            Err(error) => {
                let error = ScError::new(codes::CONNECT_FAILED, format!("{prefix}{error}"));
                Err(ConnectFailure::new(
                    error,
                    ctx.diag("forward", Stage::Forward),
                ))
            }
        }
    };
    guarded(
        flight,
        ready_timeout,
        "SSH 网络连接超时",
        &ctx,
        Stage::Forward,
        future,
    )
    .await
}

struct ProxySpec {
    scheme: String,
    host: String,
    port: u16,
}

fn parse_proxy(proxy: &str) -> Result<ProxySpec, ConnectFailure> {
    let config_error = |message: &str| {
        ConnectFailure::new(
            ScError::new(codes::INVALID_CONFIG, message),
            Diagnostic::new(
                codes::INVALID_CONFIG,
                "invalid_config",
                Stage::Config,
                Role::Proxy,
            ),
        )
    };
    let (scheme, rest) = proxy
        .split_once("://")
        .ok_or_else(|| config_error("代理地址需为 scheme://host:port"))?;
    if rest.contains('@') {
        return Err(config_error("代理地址不支持认证信息"));
    }
    let (host, port) = rest
        .rsplit_once(':')
        .ok_or_else(|| config_error("代理缺少端口"))?;
    let port: u16 = port
        .parse()
        .map_err(|_| config_error("代理端口非法"))?;
    let scheme_lower = scheme.to_ascii_lowercase();
    if !matches!(
        scheme_lower.as_str(),
        "socks5" | "socks5h" | "http" | "https" | "http-connect"
    ) {
        let error = ScError::new(
            codes::INVALID_CONFIG,
            "不支持的代理类型",
        );
        return Err(ConnectFailure::new(
            error,
            Diagnostic::new(
                codes::INVALID_CONFIG,
                "invalid_config",
                Stage::Config,
                Role::Proxy,
            ),
        ));
    }
    Ok(ProxySpec {
        scheme: scheme_lower,
        host: host.to_string(),
        port,
    })
}

async fn negotiate_proxy<S>(
    stream: &mut S,
    spec: &ProxySpec,
    target: &NodeInfo,
    ctx: &DiagCtx,
) -> Result<(), ConnectFailure>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    use tokio::io::AsyncReadExt;
    use tokio::io::AsyncWriteExt;
    let proxy_failure = |message: String| {
        ConnectFailure::new(
            ScError::new(codes::CONNECT_FAILED, message),
            ctx.diag("proxy", Stage::Proxy),
        )
    };
    match spec.scheme.as_str() {
        "socks5" | "socks5h" => {
            // 问候：无认证
            stream
                .write_all(&[0x05, 0x01, 0x00])
                .await
                .map_err(|e| proxy_failure(format!("代理握手失败: {e}")))?;
            let mut method = [0u8; 2];
            stream
                .read_exact(&mut method)
                .await
                .map_err(|e| proxy_failure(format!("代理应答失败: {e}")))?;
            if method[0] != 5 || method[1] != 0 {
                return Err(proxy_failure(
                    "SOCKS5 代理要求认证（暂不支持）".to_string(),
                ));
            }
            // CONNECT（域名型）
            let host = target.host.as_bytes();
            let mut request = vec![0x05, 0x01, 0x00, 0x03, host.len() as u8];
            request.extend_from_slice(host);
            request.extend_from_slice(&target.port.to_be_bytes());
            stream
                .write_all(&request)
                .await
                .map_err(|e| proxy_failure(format!("代理请求失败: {e}")))?;
            let mut head = [0u8; 4];
            stream
                .read_exact(&mut head)
                .await
                .map_err(|e| proxy_failure(format!("代理应答失败: {e}")))?;
            if head[1] != 0 {
                return Err(proxy_failure(format!(
                    "SOCKS5 CONNECT 被拒: {}",
                    head[1]
                )));
            }
            // 跳过绑定地址
            match head[3] {
                0x01 => {
                    let mut skip = [0u8; 4 + 2];
                    stream
                        .read_exact(&mut skip)
                        .await
                        .map_err(|e| proxy_failure(format!("代理应答失败: {e}")))?;
                }
                0x03 => {
                    let mut len = [0u8; 1];
                    stream
                        .read_exact(&mut len)
                        .await
                        .map_err(|e| proxy_failure(format!("代理应答失败: {e}")))?;
                    let mut skip = vec![0u8; len[0] as usize + 2];
                    stream
                        .read_exact(&mut skip)
                        .await
                        .map_err(|e| proxy_failure(format!("代理应答失败: {e}")))?;
                }
                0x04 => {
                    let mut skip = [0u8; 16 + 2];
                    stream
                        .read_exact(&mut skip)
                        .await
                        .map_err(|e| proxy_failure(format!("代理应答失败: {e}")))?;
                }
                _ => return Err(proxy_failure("SOCKS5 应答地址类型非法".to_string())),
            }
        }
        _ => {
            let request =
                format!("CONNECT {}:{} HTTP/1.1\r\nHost: {}:{}\r\n\r\n", target.host, target.port, target.host, target.port);
            stream
                .write_all(request.as_bytes())
                .await
                .map_err(|e| proxy_failure(format!("代理请求失败: {e}")))?;
            let mut buf = Vec::new();
            let mut byte = [0u8; 1];
            loop {
                stream
                    .read_exact(&mut byte)
                    .await
                    .map_err(|e| proxy_failure(format!("代理应答失败: {e}")))?;
                buf.push(byte[0]);
                if buf.ends_with(b"\r\n\r\n") {
                    break;
                }
                if buf.len() > 8192 {
                    return Err(proxy_failure("HTTP 代理应答过长".to_string()));
                }
            }
            let head = String::from_utf8_lossy(&buf);
            if !head.starts_with("HTTP/1.1 2") && !head.starts_with("HTTP/1.0 2") {
                return Err(proxy_failure("HTTP CONNECT 被拒".to_string()));
            }
        }
    }
    Ok(())
}

async fn connect_via_proxy_path(
    config: Arc<russh::client::Config>,
    proxy: &str,
    target_node: &NodeInfo,
    known_path: Option<String>,
    flight: &Flight,
    cancel: &CancelToken,
    ready_timeout: Duration,
) -> Result<Handle<SquallHandler>, ConnectFailure> {
    let spec = parse_proxy(proxy)?;
    let proxy_node = NodeInfo::proxy(spec.host.clone(), spec.port);
    let proxy_ctx = DiagCtx::new(&proxy_node);
    let target_ctx = DiagCtx::new(target_node);
    let phase = AtomicU8::new(PHASE_RESOLVE);
    let host_key_failure = Arc::new(Mutex::new(None));
    let handler = make_handler(
        flight,
        target_node,
        known_path,
        Arc::clone(&host_key_failure),
    );
    let future = async {
        flight.progress(&proxy_node, Stage::Proxy);
        let stream = dial_tcp_for(
            &proxy_ctx,
            &spec.host,
            spec.port,
            "连接代理失败: ",
            &phase,
            Stage::Proxy,
        )
        .await?;
        phase.store(PHASE_PROXY, Ordering::SeqCst);
        let mut stream = wrap_stream(flight, cancel, stream);
        negotiate_proxy(&mut stream, &spec, target_node, &proxy_ctx).await?;
        phase.store(PHASE_HANDSHAKE, Ordering::SeqCst);
        flight.progress(target_node, Stage::Handshake);
        match russh::client::connect_stream(config, stream, handler).await {
            Ok(handle) => Ok(handle),
            Err(error) => {
                if flight.is_cancelled() {
                    return Err(ConnectFailure::stopped());
                }
                let host_key = host_key_failure
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .take();
                Err(handshake_failure(
                    &target_ctx,
                    "代理内 SSH 握手失败: ",
                    error,
                    host_key,
                ))
            }
        }
    };
    match wait_network(flight, ready_timeout, future).await {
        Ok(handle) => Ok(handle),
        Err(WaitFailure::Stopped) => Err(ConnectFailure::stopped()),
        Err(WaitFailure::Timeout) => {
            let phase = phase.load(Ordering::SeqCst);
            if phase == PHASE_HANDSHAKE {
                Err(target_ctx.timeout("SSH 网络连接超时".to_string(), Stage::Handshake))
            } else {
                Err(proxy_ctx.timeout(
                    "SSH 网络连接超时".to_string(),
                    timeout_stage(phase, Stage::Proxy),
                ))
            }
        }
        Err(WaitFailure::Inner(failure)) => {
            if failure.stopped || flight.is_cancelled() {
                Err(ConnectFailure::stopped())
            } else {
                Err(failure)
            }
        }
    }
}

/// 共享建连与认证：返回已完成目标主机身份认证的 SSH 连接，不打开终端通道。
pub(crate) async fn connect_authenticated(
    cfg: &crate::session::SessionConfig,
    ssh_cfg: &SshConfig,
    flight: &Flight,
    cancel: &CancelToken,
) -> Result<Handle<SquallHandler>, ConnectFailure> {
    let result = connect_authenticated_inner(cfg, ssh_cfg, flight, cancel).await;
    if result.is_err() {
        // 自然失败也释放已建立的上游连接与在途驱动。
        cancel.cancel();
    }
    result
}

async fn connect_authenticated_inner(
    cfg: &crate::session::SessionConfig,
    ssh_cfg: &SshConfig,
    flight: &Flight,
    cancel: &CancelToken,
) -> Result<Handle<SquallHandler>, ConnectFailure> {
    let host = ssh_cfg.host.clone();
    let port = ssh_cfg.port.unwrap_or(22);
    let ready_timeout = Duration::from_millis(cfg.ssh_ready_timeout);
    let username = ssh_cfg.username.clone();
    let config = Arc::new(russh::client::Config {
        keepalive_interval: Some(Duration::from_millis(cfg.keepalive_interval_ms)),
        keepalive_max: cfg.keepalive_count_max as usize,
        ..Default::default()
    });
    let known_path = ssh_cfg.known_hosts_path.clone();
    let target_node = NodeInfo::target(host.clone(), port);

    if ssh_cfg.hops.is_empty() {
        let mut handle = if let Some(proxy) = ssh_cfg.proxy.as_deref() {
            connect_via_proxy_path(
                Arc::clone(&config),
                proxy,
                &target_node,
                known_path.clone(),
                flight,
                cancel,
                ready_timeout,
            )
            .await?
        } else {
            connect_direct(
                Arc::clone(&config),
                &target_node,
                known_path.clone(),
                "SSH 连接失败: ",
                flight,
                cancel,
                ready_timeout,
            )
            .await?
        };
        authenticate(
            &mut handle,
            &ssh_cfg.auth,
            &username,
            flight,
            &target_node,
            ready_timeout,
        )
        .await?;
        return Ok(handle);
    }

    // 首跳沿用现有直拨规则（配置代理时也不串到跳板前）。
    let hop0 = &ssh_cfg.hops[0];
    let hop0_port = hop0.port.unwrap_or(22);
    let hop0_node = NodeInfo::hop(1, hop0.host.clone(), hop0_port);
    let hop0_known = hop0
        .known_hosts_path
        .clone()
        .or_else(|| known_path.clone());
    let mut handle = connect_direct(
        Arc::clone(&config),
        &hop0_node,
        hop0_known,
        &format!("跳板连接失败 {}: ", hop0.host),
        flight,
        cancel,
        ready_timeout,
    )
    .await?;
    authenticate(
        &mut handle,
        &hop0.auth,
        &hop0.username,
        flight,
        &hop0_node,
        ready_timeout,
    )
    .await?;

    for (idx, hop) in ssh_cfg.hops.iter().enumerate().skip(1) {
        let hop_port = hop.port.unwrap_or(22);
        let node = NodeInfo::hop((idx + 1) as u32, hop.host.clone(), hop_port);
        let known = hop
            .known_hosts_path
            .clone()
            .or_else(|| known_path.clone());
        let channel = open_forward_channel(
            &handle,
            &node,
            &format!("跳板通道失败 {}: ", hop.host),
            flight,
            ready_timeout,
        )
        .await?;
        let mut next = connect_over_stream(
            Arc::clone(&config),
            channel.into_stream(),
            &node,
            known,
            flight,
            cancel,
            ready_timeout,
        )
        .await?;
        authenticate(
            &mut next,
            &hop.auth,
            &hop.username,
            flight,
            &node,
            ready_timeout,
        )
        .await?;
        handle = next;
    }

    let channel = open_forward_channel(
        &handle,
        &target_node,
        &format!("目标通道失败 {}: ", host),
        flight,
        ready_timeout,
    )
    .await?;
    let mut target = connect_over_stream(
        Arc::clone(&config),
        channel.into_stream(),
        &target_node,
        known_path,
        flight,
        cancel,
        ready_timeout,
    )
    .await?;
    authenticate(
        &mut target,
        &ssh_cfg.auth,
        &username,
        flight,
        &target_node,
        ready_timeout,
    )
    .await?;
    Ok(target)
}

/// 连接全过程（在后台 tokio 任务中执行）；认证通过后按正式流程打开 PTY 与 shell。
async fn run_ssh_connect(
    cfg: &crate::session::SessionConfig,
    ssh_cfg: &SshConfig,
    session: &Arc<Session>,
    cancel: &CancelToken,
) -> Result<
    (
        Handle<SquallHandler>,
        russh::ChannelWriteHalf<russh::client::Msg>,
        russh::ChannelReadHalf,
    ),
    ConnectFailure,
> {
    let result = run_ssh_connect_inner(cfg, ssh_cfg, session, cancel).await;
    if result.is_err() {
        cancel.cancel();
    }
    result
}

async fn run_ssh_connect_inner(
    cfg: &crate::session::SessionConfig,
    ssh_cfg: &SshConfig,
    session: &Arc<Session>,
    cancel: &CancelToken,
) -> Result<
    (
        Handle<SquallHandler>,
        russh::ChannelWriteHalf<russh::client::Msg>,
        russh::ChannelReadHalf,
    ),
    ConnectFailure,
> {
    let flight = Flight::Formal(Arc::clone(session));
    let ready_timeout = Duration::from_millis(cfg.ssh_ready_timeout);
    let handle = connect_authenticated(cfg, ssh_cfg, &flight, cancel).await?;
    let target_node = NodeInfo::target(ssh_cfg.host.clone(), ssh_cfg.port.unwrap_or(22));
    let ctx = DiagCtx::new(&target_node);

    // 打开 shell 通道
    let channel = match tokio::time::timeout(ready_timeout, handle.channel_open_session()).await {
        Err(_) => return Err(ctx.timeout("打开通道超时".to_string(), Stage::Channel)),
        Ok(Err(error)) => {
            let error = ScError::new(codes::CONNECT_FAILED, format!("打开通道失败: {error}"));
            return Err(ctx.fail(error, "other", Stage::Channel));
        }
        Ok(Ok(channel)) => channel,
    };
    guarded(
        &flight,
        ready_timeout,
        "SSH 网络连接超时",
        &ctx,
        Stage::Pty,
        async {
            channel
                .request_pty(
                    false,
                    &ssh_cfg.term,
                    cfg.cols as u32,
                    cfg.rows as u32,
                    0,
                    0,
                    &[],
                )
                .await
                .map_err(|error| {
                    ctx.fail(
                        ScError::new(codes::CONNECT_FAILED, format!("请求 PTY 失败: {error}")),
                        "other",
                        Stage::Pty,
                    )
                })
        },
    )
    .await?;
    guarded(
        &flight,
        ready_timeout,
        "SSH 网络连接超时",
        &ctx,
        Stage::Shell,
        async {
            channel.request_shell(true).await.map_err(|error| {
                ctx.fail(
                    ScError::new(codes::CONNECT_FAILED, format!("请求 shell 失败: {error}")),
                    "other",
                    Stage::Shell,
                )
            })
        },
    )
    .await?;

    let (read_half, write_half) = channel.split();
    Ok((handle, write_half, read_half))
}

#[cfg(all(test, unix))]
pub(crate) static TEST_AGENT_PATH: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);
/// 连接本机 ssh-agent：Unix 走 SSH_AUTH_SOCK；Windows 优先 OpenSSH 命名管道，退回 Pageant。
async fn connect_agent() -> Result<
    russh::keys::agent::client::AgentClient<
        Box<dyn russh::keys::agent::client::AgentStream + Send + Unpin + 'static>,
    >,
    ScError,
> {
    #[cfg(unix)]
    {
        #[cfg(not(test))]
        let connection = russh::keys::agent::client::AgentClient::connect_env();
        #[cfg(test)]
        let connection = {
            let path = TEST_AGENT_PATH.lock().unwrap().clone()
                .ok_or_else(|| ScError::new(codes::CONNECT_FAILED, "未配置测试代理"))?;
            russh::keys::agent::client::AgentClient::connect_uds(path)
        };
        let client = connection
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
        None => Err(ScError::new(
            codes::AUTH_FAILED,
            "服务器不支持 RSA SHA-2 签名",
        )),
    }
}

fn key_format_invalid() -> ScError {
    ScError::new(
        codes::KEY_FORMAT_INVALID,
        "私钥格式不受支持或文件已损坏",
    )
}

fn key_passphrase_required() -> ScError {
    ScError::new(codes::KEY_PASSPHRASE_REQUIRED, "请输入私钥口令")
}

fn key_decrypt_failed() -> ScError {
    ScError::new(
        codes::KEY_DECRYPT_FAILED,
        "私钥解密失败，请检查口令和文件",
    )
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
    flight: &Flight,
    node: &NodeInfo,
    ready_timeout: Duration,
) -> Result<(), ConnectFailure> {
    flight.progress(node, Stage::Auth);
    let timeout_message = format!("认证超时 {}:{}", node.host, node.port);
    match auth {
        SshAuth::Password { password } => {
            let mut pw = password.clone();
            let ctx = DiagCtx::auth(node, "password");
            let step = guarded(
                flight,
                ready_timeout,
                &timeout_message,
                &ctx,
                Stage::Auth,
                async {
                    handle
                        .authenticate_password(username, &pw)
                        .await
                        .map_err(|error| {
                            transport_failure(
                                &ctx,
                                "SSH 传输错误: ",
                                error,
                                "auth_failed",
                                Stage::Auth,
                            )
                        })
                },
            )
            .await;
            let result = match step {
                Ok(AuthResult::Success) => Ok(()),
                Ok(AuthResult::Failure { .. }) => {
                    interactive_auth(
                        handle,
                        flight,
                        username,
                        Some(&pw),
                        ready_timeout,
                        node,
                    )
                    .await
                }
                Err(failure) => Err(failure),
            };
            crate::zeroize::zeroize_string(&mut pw);
            result
        }
        SshAuth::Key {
            private_key,
            passphrase,
        } => {
            let ctx = DiagCtx::auth(node, "key");
            let key = parse_private_key(private_key, passphrase.as_deref()).map_err(|error| {
                let kind = match error.code {
                    codes::KEY_FORMAT_INVALID => "key_format",
                    codes::KEY_PASSPHRASE_REQUIRED => "key_passphrase_required",
                    codes::KEY_DECRYPT_FAILED => "key_decrypt",
                    _ => "other",
                };
                ctx.fail(error, kind, Stage::Auth)
            })?;
            guarded(
                flight,
                ready_timeout,
                &timeout_message,
                &ctx,
                Stage::Auth,
                async {
                    let hash = match signature_hash(
                        key.algorithm(),
                        &mut None,
                        handle.best_supported_rsa_hash(),
                    )
                    .await
                    {
                        Ok(hash) => hash,
                        Err(error) => return Err(signature_hash_failure(&ctx, error)),
                    };
                    let with_alg = PrivateKeyWithHashAlg::new(Arc::new(key), hash);
                    match handle.authenticate_publickey(username, with_alg).await {
                        Ok(AuthResult::Success) => Ok(()),
                        Ok(AuthResult::Failure { .. }) => {
                            let kind = if handle.is_closed() {
                                "auth_failed"
                            } else {
                                "auth_rejected"
                            };
                            Err(ctx.fail(
                                ScError::new(codes::AUTH_FAILED, "公钥认证被拒绝"),
                                kind,
                                Stage::Auth,
                            ))
                        }
                        Err(error) => Err(transport_failure(
                            &ctx,
                            "SSH 传输错误: ",
                            error,
                            "auth_failed",
                            Stage::Auth,
                        )),
                    }
                },
            )
            .await
        }
        SshAuth::Agent => {
            let ctx = DiagCtx::auth(node, "agent");
            let mut agent = guarded(
                flight,
                ready_timeout,
                &timeout_message,
                &ctx,
                Stage::Auth,
                async {
                    connect_agent().await.map_err(|error| {
                        agent_failure(&ctx, error, "unavailable", "无法连接 ssh-agent")
                    })
                },
            )
            .await?;
            let identities = guarded(
                flight,
                ready_timeout,
                &timeout_message,
                &ctx,
                Stage::Auth,
                async {
                    agent.request_identities().await.map_err(|error| {
                        let error = ScError::new(
                            codes::CONNECT_FAILED,
                            format!("枚举 agent 身份失败: {error}"),
                        );
                        agent_failure(
                            &ctx,
                            error,
                            "enumeration",
                            "读取 ssh-agent 身份列表失败",
                        )
                    })
                },
            )
            .await?;
            let mut keys = Vec::new();
            for identity in identities {
                if let russh::keys::agent::AgentIdentity::PublicKey { key, .. } = identity {
                    keys.push(key);
                }
            }
            if keys.is_empty() {
                let error = ScError::new(
                    codes::AUTH_FAILED,
                    "ssh-agent 无可用身份或全部被拒",
                );
                return Err(agent_failure(
                    &ctx,
                    error,
                    "no_identity",
                    "ssh-agent 无可用身份",
                ));
            }

            let mut rsa_hash = None;
            let mut attempted = false;
            let mut unsupported: Option<ScError> = None;
            let mut causes: Vec<&'static str> = Vec::new();
            for key in keys {
                let step = guarded(
                    flight,
                    ready_timeout,
                    &timeout_message,
                    &ctx,
                    Stage::Auth,
                    async {
                        let hash = match signature_hash(
                            key.algorithm(),
                            &mut rsa_hash,
                            handle.best_supported_rsa_hash(),
                        )
                        .await
                        {
                            Ok(hash) => hash,
                            Err(error) => return Err(signature_hash_failure(&ctx, error)),
                        };
                        attempted = true;
                        let outcome = handle
                            .authenticate_publickey_with(username, key, hash, &mut agent)
                            .await;
                        Ok(outcome)
                    },
                )
                .await;
                match step {
                    Err(failure) => {
                        if failure.stopped {
                            return Err(failure);
                        }
                        if failure.diagnostic.kind == "rsa_sha2" {
                            if unsupported.is_none() {
                                unsupported = Some(failure.error);
                            }
                            causes.push("rsa_sha2");
                            continue;
                        }
                        // 超时与传输/查询失败保留原即时返回语义。
                        return Err(failure);
                    }
                    Ok(Ok(AuthResult::Success)) => return Ok(()),
                    Ok(Ok(AuthResult::Failure { .. })) => {
                        if handle.is_closed() {
                            causes.push("auth_failed");
                        } else {
                            causes.push("auth_rejected");
                        }
                    }
                    Ok(Err(russh::AgentAuthError::Key(_))) => {
                        causes.push("sign_failed");
                    }
                    Ok(Err(russh::AgentAuthError::Send(_))) => {
                        causes.push("auth_failed");
                    }
                }
            }

            if !attempted
                && let Some(error) = unsupported
            {
                return Err(ctx.fail(error, "rsa_sha2", Stage::Auth));
            }
            let mut unique: Vec<&'static str> = Vec::new();
            for cause in &causes {
                if !unique.contains(cause) {
                    unique.push(*cause);
                }
            }
            let generic_message = "ssh-agent 无可用身份或全部被拒";
            if unique.len() == 1 {
                match unique[0] {
                    "auth_rejected" => {
                        return Err(ctx.fail(
                            ScError::new(codes::AUTH_FAILED, generic_message),
                            "auth_rejected",
                            Stage::Auth,
                        ));
                    }
                    "sign_failed" => {
                        return Err(agent_failure(
                            &ctx,
                            ScError::new(codes::AUTH_FAILED, generic_message),
                            "sign_failed",
                            "ssh-agent 本地签名失败",
                        ));
                    }
                    _ => {}
                }
            }
            if unique.len() == 1 && unique[0] == "rsa_sha2"
                && let Some(error) = unsupported
            {
                return Err(ctx.fail(error, "rsa_sha2", Stage::Auth));
            }
            Err(ctx.fail(
                ScError::new(codes::AUTH_FAILED, generic_message),
                "auth_failed",
                Stage::Auth,
            ))
        }
    }
}

/// 键盘交互认证循环：每个 InfoRequest 发 auth_prompt 事件并等待回答
async fn interactive_auth(
    handle: &mut Handle<SquallHandler>,
    flight: &Flight,
    username: &str,
    initial_password: Option<&str>,
    ready_timeout: Duration,
    node: &NodeInfo,
) -> Result<(), ConnectFailure> {
    let ctx = DiagCtx::auth(node, "password");
    let timeout_message = format!("认证超时 {}:{}", node.host, node.port);
    let mut first = true;
    let mut resp = guarded(
        flight,
        ready_timeout,
        &timeout_message,
        &ctx,
        Stage::Auth,
        async {
            handle
                .authenticate_keyboard_interactive_start(username, None)
                .await
                .map_err(|error| {
                    transport_failure(
                        &ctx,
                        "键盘交互启动失败: ",
                        error,
                        "auth_failed",
                        Stage::Auth,
                    )
                })
        },
    )
    .await?;
    loop {
        match resp {
            KeyboardInteractiveAuthResponse::Success => return Ok(()),
            KeyboardInteractiveAuthResponse::Failure { .. } => {
                let kind = if handle.is_closed() {
                    "auth_failed"
                } else {
                    "auth_rejected"
                };
                return Err(ctx.fail(
                    ScError::new(codes::AUTH_FAILED, "认证被拒绝"),
                    kind,
                    Stage::Auth,
                ));
            }
            KeyboardInteractiveAuthResponse::InfoRequest {
                name,
                instructions,
                prompts,
            } => {
                let prefill = first && initial_password.is_some();
                let answers = flight
                    .ask_auth_prompt(&ctx, &name, &instructions, &prompts, prefill)
                    .await?;
                first = false;
                if answers.is_empty() && !prompts.is_empty() {
                    return Err(ctx.fail(
                        ScError::new(codes::AUTH_FAILED, "认证已取消"),
                        "auth_failed",
                        Stage::Auth,
                    ));
                }
                resp = guarded(
                    flight,
                    ready_timeout,
                    &timeout_message,
                    &ctx,
                    Stage::Auth,
                    async {
                        handle
                            .authenticate_keyboard_interactive_respond(answers)
                            .await
                            .map_err(|error| {
                                transport_failure(
                                    &ctx,
                                    "认证应答失败: ",
                                    error,
                                    "auth_failed",
                                    Stage::Auth,
                                )
                            })
                    },
                )
                .await?;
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
        text.replace("\r\n", "\n").replace('\n', "\r\n")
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

    #[derive(Clone, Copy)]
    enum ShellEnd {
        KeepOpen,
        StatusFirst,
        EofFirst,
        StatusThenData,
        EofOnly,
        StatusThenClose,
        SignalThenClose,
        CloseOnly,
    }

    #[derive(Clone)]
    struct PromptServer { shell_end: ShellEnd }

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
            match self.shell_end {
                ShellEnd::KeepOpen => {}
                ShellEnd::StatusFirst => {
                    session.exit_status_request(channel, 7)?;
                    session.eof(channel)?;
                    session.close(channel)?;
                }
                ShellEnd::EofFirst => {
                    // 无待发数据，避免库因输出缓冲而推迟 EOF。
                    session.eof(channel)?;
                    session.exit_status_request(channel, 7)?;
                    session.close(channel)?;
                }
                ShellEnd::StatusThenData => {
                    session.exit_status_request(channel, 7)?;
                    session.data(channel, b"tail-output".to_vec())?;
                    session.extended_data(channel, 1, b"tail-error".to_vec())?;
                    session.eof(channel)?;
                    session.close(channel)?;
                }
                ShellEnd::EofOnly => session.eof(channel)?,
                ShellEnd::StatusThenClose => {
                    session.exit_status_request(channel, 7)?;
                    session.close(channel)?;
                }
                ShellEnd::SignalThenClose => {
                    session.exit_signal_request(channel, russh::Sig::TERM, false, "", "")?;
                    session.close(channel)?;
                }
                ShellEnd::CloseOnly => session.close(channel)?,
            }
            Ok(())
        }

        // 客户端确认读到 EOF 后，才通过仍开放的反向通道触发下一步。
        async fn data(
            &mut self, channel: russh::ChannelId, data: &[u8], session: &mut russh::server::Session,
        ) -> Result<(), Self::Error> {
            match data {
                b"status" => session.exit_status_request(channel, 0)?,
                b"eof" => session.eof(channel)?,
                b"close" => session.close(channel)?,
                b"disconnect" => session.disconnect(russh::Disconnect::ByApplication, "", "")?,
                // 模拟服务端停止处理消息，覆盖探针的一轮发送和等待。
                b"stall" => tokio::time::sleep(Duration::from_secs(3)).await,
                _ => unreachable!(),
            }
            Ok(())
        }
    }

    async fn prompt_server(shell_end: ShellEnd) -> (u16, tokio::task::JoinHandle<()>) {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_cfg = Arc::new(russh::server::Config {
            keys: vec![PrivateKey::from_openssh(TEST_KEY).unwrap()],
            auth_rejection_time: Duration::ZERO,
            ..Default::default()
        });
        let server = runtime().spawn(async move {
            let _ = PromptServer { shell_end }.run_on_socket(server_cfg, &listener).await;
        });
        (port, server)
    }

    #[tokio::test]
    async fn 关闭早于最终挂接时晚成功不重新装入传输() {
        let (port, server) = prompt_server(ShellEnd::KeepOpen).await;
        let mut cfg = config(port);
        cfg.ssh_ready_timeout = 500;
        let session = Session::new_shell_state(80, 24);
        let cancel = CancelToken::new();
        let cancel_run = cancel.clone();
        let worker = Arc::clone(&session);
        let connect = runtime().spawn(async move {
            run_ssh_connect(&cfg, cfg.ssh.as_ref().unwrap(), &worker, &cancel_run).await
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

    async fn start_shell(shell_end: ShellEnd, probe: bool) -> (Arc<Session>, tokio::task::JoinHandle<()>) {
        let (port, server) = prompt_server(shell_end).await;
        let mut cfg = config(port);
        cfg.ssh_ready_timeout = 1000;
        if probe {
            // 禁用库自身的断线阈值，只让应用探针在一次无应答后判死。
            cfg.keepalive_interval_ms = 1000;
            cfg.keepalive_count_max = 0;
        }
        let session = Session::new_ssh(&cfg, cfg.ssh.clone().unwrap());
        wait_for(&session, || has_event(&session, "host_key_prompt")).await;
        session.confirm_host_key(true, false).unwrap();
        wait_for(&session, || has_event(&session, "auth_prompt")).await;
        session.answer_interactive(vec!["123456".into()]).unwrap();
        if matches!(shell_end, ShellEnd::EofOnly) {
            tokio::time::timeout(Duration::from_secs(2), session.ssh_eof_received.notified()).await.unwrap();
            assert!(!session.is_closed());
            assert!(!has_event(&session, "session_closed"));
        }
        (session, server)
    }

    async fn check_shell_end(shell_end: ShellEnd, reason: &str, code: u32, expected_data: &[u8]) {
        let (session, server) = start_shell(shell_end, false).await;
        check_closed(session, server, reason, code, expected_data).await;
    }

    async fn check_closed(
        session: Arc<Session>, server: tokio::task::JoinHandle<()>,
        reason: &str, code: u32, expected_data: &[u8],
    ) {
        wait_for(&session, || has_event(&session, "session_closed")).await;
        let closed = session.is_closed();
        let ready = session.ssh_ready();
        let events: Vec<serde_json::Value> = session.test_pending_events().iter()
            .map(|event| serde_json::from_str(event).unwrap())
            .filter(|event: &serde_json::Value| event["type"] == "session_closed")
            .collect();
        extern "C" fn collect(user: *mut std::ffi::c_void, bytes: *const u8, len: usize) {
            // 安全：捕获器存活到关闭返回，数据仅在回调期间复制。
            let output = unsafe { &*(user as *const std::sync::Mutex<Vec<u8>>) };
            // 安全：字节指针与长度由核心在当前回调期间保证有效。
            let data = unsafe { std::slice::from_raw_parts(bytes, len) };
            output.lock().unwrap().extend_from_slice(data);
        }
        let output = std::sync::Mutex::new(Vec::<u8>::new());
        // 自然关闭后补投缓冲，核对尾部数据仍可供晚注册的宿主读取。
        session.set_data_cb(collect, std::ptr::from_ref(&output).cast_mut().cast());
        // 先释放资源再断言，旧实现失败时也不遗留连接或回调上下文。
        session.close();
        session.close();
        wait_for(&session, || Arc::strong_count(&session) == 1).await;
        server.abort();
        assert!(closed);
        assert!(!ready);
        assert_eq!(events.len(), 1, "关闭事件：{events:?}");
        assert_eq!(events[0]["payload"]["reason"], reason, "关闭事件：{events:?}");
        assert_eq!(events[0]["payload"]["code"], code);
        assert_eq!(*output.lock().unwrap(), expected_data);
    }

    #[tokio::test]
    async fn 远端正常退出只发一次退出码并回收传输() {
        check_shell_end(ShellEnd::StatusFirst, "normal", 7, b"").await;
    }

    #[tokio::test]
    async fn 先收到eof再收到退出码仍按正常退出处理() {
        check_shell_end(ShellEnd::EofFirst, "normal", 7, b"").await;
    }

    #[tokio::test]
    async fn 退出状态后的普通与扩展尾部数据完整保留() {
        check_shell_end(ShellEnd::StatusThenData, "normal", 7, b"tail-outputtail-error").await;
    }

    #[tokio::test]
    async fn 收到eof后分批返回退出状态或断开均立即收尾() {
        for (command, reason) in [
            ("status", "normal"), ("close", "peer_closed"), ("disconnect", "peer_closed"),
        ] {
            let (session, server) = start_shell(ShellEnd::EofOnly, false).await;
            session.write_async(command.as_bytes()).await.unwrap();
            tokio::time::timeout(Duration::from_secs(2), check_closed(session, server, reason, 0, b""))
                .await.unwrap();
        }
    }

    #[tokio::test]
    async fn 重复eof不延长首次等待的三秒期限() {
        let (session, server) = start_shell(ShellEnd::EofOnly, false).await;
        let start = tokio::time::Instant::now();
        // 在期限中点再次发送 EOF，若重置计时则需等待约四秒半。
        tokio::time::sleep_until(start + Duration::from_millis(1500)).await;
        session.write_async(b"eof").await.unwrap();
        tokio::time::timeout(Duration::from_secs(1), session.ssh_eof_received.notified()).await.unwrap();
        tokio::time::timeout_at(start + Duration::from_secs(4), check_closed(session, server, "peer_closed", 0, b""))
            .await.unwrap();
        assert!(start.elapsed() >= Duration::from_millis(2900));
    }

    #[tokio::test]
    async fn 等待退出码时显式关闭立即释放且无迟到事件() {
        let (session, server) = start_shell(ShellEnd::EofOnly, false).await;
        session.close();
        assert!(!session.ssh_ready());
        tokio::time::timeout(Duration::from_secs(1), wait_for(&session, || Arc::strong_count(&session) == 1))
            .await.unwrap();
        assert!(session.test_pending_events().is_empty());
        server.abort();
    }

    #[tokio::test]
    async fn 等待退出码时保活先判死只发一次探针错误() {
        let (session, server) = start_shell(ShellEnd::EofOnly, true).await;
        session.write_async(b"stall").await.unwrap();
        check_closed(session, server, "peer_closed", codes::PEER_CLOSED as u32, b"").await;
    }

    #[tokio::test]
    async fn 无eof直接关闭时只有退出码能判定正常登出() {
        check_shell_end(ShellEnd::StatusThenClose, "normal", 7, b"").await;
        check_shell_end(ShellEnd::SignalThenClose, "peer_closed", 0, b"").await;
        check_shell_end(ShellEnd::CloseOnly, "peer_closed", 0, b"").await;
    }

    #[tokio::test]
    async fn 主机保存失败反馈错误且本次仍接受() {
        let (port, server) = prompt_server(ShellEnd::KeepOpen).await;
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
        let (port, server) = prompt_server(ShellEnd::KeepOpen).await;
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
        let mut handler = make_handler(
            &Flight::Formal(Arc::clone(&session)),
            &NodeInfo::target("127.0.0.1", 1),
            Some(
                std::env::temp_dir()
                    .join("unused-known-hosts")
                    .to_string_lossy()
                    .into_owned(),
            ),
            Arc::new(Mutex::new(None)),
        );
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
        let (port, server) = prompt_server(ShellEnd::KeepOpen).await;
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
