//! 隧道子系统（M3）：本地/远程/动态（SOCKS5）三向端口转发。
//!
//! 契约对齐设计文档 4.2 与 events.schema.json：
//! - `sc_tunnel_new`：{"kind":"L"|"R"|"D","bind_host","bind_port","dest_host","dest_port"}
//!   L：本地监听，每连接开 direct_tcpip 通道；
//!   R：tcpip_forward 请求服务端监听，回连通道经 Handler 路由到本地目标；
//!   D：本地 SOCKS5 代理（CONNECT），解析目标后走 direct_tcpip。
//! - `sc_tunnel_close`：停监听/撤销转发，幂等；
//! - 事件 `tunnel_state`：{tunnel_id, state: active|failed|closed, message}；
//! - 会话关闭连坐取消全部隧道（与 SFTP 任务同一生命周期语义）。

use crate::error::codes;
use crate::error::ScError;
use crate::session::Session;
use serde_json::json;
use std::collections::HashMap;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::sync::Mutex;
use tokio::io::AsyncReadExt;
use tokio::io::AsyncWriteExt;

/// 隧道种类
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum TunnelKind {
    /// 本地转发：本地监听 → SSH 通道 → 远端目标
    Local,
    /// 远程转发：服务端监听 → SSH 通道 → 本地目标
    Remote,
    /// 动态转发：本地 SOCKS5 → SSH 通道 → 任意目标
    Dynamic,
}

impl TunnelKind {
    fn parse(s: &str) -> Option<Self> {
        match s {
            "L" | "local" => Some(Self::Local),
            "R" | "remote" => Some(Self::Remote),
            "D" | "dynamic" | "socks" => Some(Self::Dynamic),
            _ => None,
        }
    }
}

/// 隧道运行态资源
enum TunnelResource {
    /// L/D 监听由注册表中的状态持有，取消时直接释放端口。
    Listener(tokio::net::TcpListener),
    /// R：已向服务端注册的转发（地址 + 实际端口）
    RemoteForward { addr: String, port: u32 },
}

/// 单条隧道状态
pub(crate) struct TunnelState {
    pub id: u64,
    kind: TunnelKind,
    /// 目标地址（L/D 为远端目标；R 为本地回连目标）
    pub dest_host: String,
    pub dest_port: u16,
    /// 实际监听/注册端口（bind_port 为 0 时由系统分配）
    pub actual_port: Mutex<u32>,
    /// 取消广播：L/D 的 accept 循环直接等待，关闭会话或单停时无须流量即可唤醒
    cancel_tx: tokio::sync::watch::Sender<bool>,
    resource: Mutex<Option<TunnelResource>>,
}

impl TunnelState {
    /// 取消与登记共用一把锁。立即释放本地监听，远端注册交给调用方异步撤销。
    fn cancel(&self) -> Option<(String, u32)> {
        let mut resource = self.resource.lock().unwrap();
        self.cancel_tx.send_replace(true);
        match resource.take() {
            Some(TunnelResource::RemoteForward { addr, port }) => Some((addr, port)),
            _ => None,
        }
    }

    fn is_cancelled(&self) -> bool {
        *self.cancel_tx.borrow()
    }

    async fn accept(&self) -> Option<tokio::net::TcpStream> {
        // 一次非阻塞轮询结束就释放锁，等待下一次唤醒时不持有监听或锁。
        std::future::poll_fn(|cx| {
            let resource = self.resource.lock().unwrap();
            match resource.as_ref() {
                Some(TunnelResource::Listener(listener)) => {
                    listener.poll_accept(cx).map(|result| result.ok().map(|(tcp, _)| tcp))
                }
                _ => std::task::Poll::Ready(None),
            }
        }).await
    }

    /// R 转发回连路由：远程监听端口匹配
    pub fn matches_remote_port(&self, port: u32) -> bool {
        self.kind == TunnelKind::Remote
            && *self.actual_port.lock().unwrap() == port
    }
}

/// 会话的隧道注册表
pub(crate) struct TunnelRegistry {
    tunnels: Mutex<HashMap<u64, Arc<TunnelState>>>,
    next_id: AtomicU64,
}

impl TunnelRegistry {
    pub(crate) fn new() -> Self {
        Self { tunnels: Mutex::new(HashMap::new()), next_id: AtomicU64::new(1) }
    }

    pub(crate) fn register(&self, state: Arc<TunnelState>) {
        self.tunnels.lock().unwrap().insert(state.id, state);
    }

    #[cfg(test)]
    pub(crate) fn get(&self, id: u64) -> Option<Arc<TunnelState>> {
        self.tunnels.lock().unwrap().get(&id).cloned()
    }

    pub(crate) fn remove(&self, id: u64) -> Option<Arc<TunnelState>> {
        self.tunnels.lock().unwrap().remove(&id)
    }

    pub(crate) fn cancel_all(&self) {
        let mut guard = self.tunnels.lock().unwrap();
        for t in guard.values() {
            t.cancel();
        }
        guard.clear();
    }

    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::SeqCst)
    }

    /// 按远程监听端口反查 R 转发隧道（Handler 回连路由）
    pub(crate) fn find_by_remote_port(&self, port: u32) -> Option<Arc<TunnelState>> {
        self.tunnels
            .lock()
            .unwrap()
            .values()
            .find(|t| t.matches_remote_port(port))
            .cloned()
    }
}

fn invalid(msg: &str) -> ScError {
    ScError::new(codes::INVALID_ARG, msg.to_string())
}

/// 建立隧道入口（sc_tunnel_new 后端）
pub(crate) fn tunnel_new(session: &'static Session, cfg: &serde_json::Value) -> Result<u64, ScError> {
    tunnel_start(session, cfg)
}

/// Arc 共享版（Tauri 等宿主直接调用）：转发任务持有 Arc 保活
pub fn tunnel_new_shared(session: std::sync::Arc<Session>, cfg: serde_json::Value) -> Result<u64, ScError> {
    tunnel_start(session, &cfg)
}

/// 隧道建立主体（S 兼容 &'static Session 与 Arc<Session>，两版入口共用）
fn tunnel_start<S>(session: S, cfg: &serde_json::Value) -> Result<u64, ScError>
where
    S: std::ops::Deref<Target = Session> + Clone + Send + 'static,
{
    let kind_str = cfg.get("kind").and_then(|v| v.as_str()).ok_or_else(|| invalid("缺少 kind 字段"))?;
    let kind = TunnelKind::parse(kind_str).ok_or_else(|| invalid("kind 需为 L/R/D"))?;
    let bind_host = cfg
        .get("bind_host")
        .and_then(|v| v.as_str())
        .unwrap_or("127.0.0.1")
        .to_string();
    let bind_port = cfg.get("bind_port").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
    let dest_host = cfg
        .get("dest_host")
        .and_then(|v| v.as_str())
        .ok_or_else(|| invalid("缺少 dest_host 字段"))?
        .to_string();
    let dest_port = cfg.get("dest_port").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
    if kind != TunnelKind::Dynamic && dest_port == 0 {
        return Err(invalid("dest_port 不能为 0"));
    }

    if session.is_closed() {
        return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭"));
    }
    let handle = {
        let ssh_guard = session.ssh.lock().unwrap();
        match ssh_guard.as_ref() {
            Some(t) => t.handle.clone(),
            None => return Err(ScError::new(codes::PEER_CLOSED, "SSH 未连接")),
        }
    };

    let id = session.tunnels.alloc_id();
    let state = Arc::new(TunnelState {
        id,
        kind,
        dest_host: dest_host.clone(),
        dest_port,
        actual_port: Mutex::new(0),
        cancel_tx: tokio::sync::watch::channel(false).0,
        resource: Mutex::new(None),
    });
    session.tunnels.register(Arc::clone(&state));
    if session.is_closed() {
        // 建连返回前会话已关闭：避免登记表已清空后漏掉本次取消。
        session.tunnels.remove(id);
        state.cancel();
        return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭"));
    }

    match kind {
        TunnelKind::Local | TunnelKind::Dynamic => {
            crate::ssh::runtime().spawn(async move {
                let result = run_local(
                    session.clone(), Arc::clone(&state), handle, &bind_host, bind_port,
                    &dest_host, dest_port, kind == TunnelKind::Dynamic,
                ).await;
                if let Err(e) = result
                    && session.tunnels.remove(id).is_some()
                {
                    session.emit_event("tunnel_state", &json!({
                        "tunnel_id": id, "state": "failed", "message": e.message,
                    }));
                }
            });
        }
        TunnelKind::Remote => {
            let session_arc = session.clone();
            let state_arc = Arc::clone(&state);
            crate::ssh::runtime().spawn(async move {
                match handle.tcpip_forward(&bind_host, bind_port as u32).await {
                    Ok(bound) => {
                        // 固定端口成功应答可能不带端口号，此时使用请求端口。
                        let actual = if bound == 0 { bind_port as u32 } else { bound };
                        // 注册结果与取消共用资源锁：先成功则发布 active 后由停止撤销一次；
                        // 已取消则跳过 active，并由本任务撤销迟到的远端注册一次。
                        let published = {
                            let mut resource = state_arc.resource.lock().unwrap();
                            if state_arc.is_cancelled() || session_arc.is_closed() {
                                false
                            } else {
                                *state_arc.actual_port.lock().unwrap() = actual;
                                *resource = Some(TunnelResource::RemoteForward {
                                    addr: bind_host.clone(), port: actual,
                                });
                                session_arc.emit_event("tunnel_state", &json!({
                                    "tunnel_id": id, "state": "active", "message": format!("{bind_host}:{actual}"),
                                }));
                                true
                            }
                        };
                        if !published {
                            let _ = handle.cancel_tcpip_forward(&bind_host, actual).await;
                        }
                    }
                    Err(e) => {
                        if session_arc.tunnels.remove(id).is_some() {
                            session_arc.emit_event("tunnel_state", &json!({
                                "tunnel_id": id, "state": "failed", "message": format!("远程转发注册失败: {e}"),
                            }));
                        }
                    }
                }
            });
        }
    }
    Ok(id)
}

/// 关闭隧道（sc_tunnel_close 后端；幂等）
pub(crate) fn tunnel_close(session: &'static Session, id: u64) -> Result<(), ScError> {
    tunnel_shutdown(session, id)
}

/// Arc 共享版（Tauri 等宿主直接调用）
pub fn tunnel_close_shared(session: std::sync::Arc<Session>, id: u64) -> Result<(), ScError> {
    tunnel_shutdown(session, id)
}

/// 隧道关闭主体（S 兼容 &'static Session 与 Arc<Session>）
fn tunnel_shutdown<S>(session: S, id: u64) -> Result<(), ScError>
where
    S: std::ops::Deref<Target = Session> + Clone + Send + 'static,
{
    let Some(state) = session.tunnels.remove(id) else {
        return Ok(()); // 不存在视为已关闭（幂等）
    };
    if let Some((addr, port)) = state.cancel()
        && let Some(handle) = session.ssh.lock().unwrap().as_ref().map(|ssh| ssh.handle.clone())
    {
        let session_arc = session.clone();
        crate::ssh::runtime().spawn(async move {
            let _ = handle.cancel_tcpip_forward(&addr, port).await;
            session_arc.emit_event("tunnel_state", &json!({
                "tunnel_id": id, "state": "closed",
            }));
        });
        return Ok(());
    }
    // L/D：取消广播已直接唤醒 accept 并释放监听；R 注册尚未完成时同样直接报告关闭，
    // 迟到成功由注册任务按取消结果撤销。
    let session_arc = session.clone();
    crate::ssh::runtime().spawn(async move {
        session_arc.emit_event("tunnel_state", &json!({
            "tunnel_id": id, "state": "closed",
        }));
    });
    Ok(())
}

/// L/D 共用主体：本地监听 → 每连接 SSH 通道转发
#[allow(clippy::too_many_arguments)]
async fn run_local<S>(
    session: S,
    state: Arc<TunnelState>,
    handle: Arc<russh::client::Handle<crate::ssh::SquallHandler>>,
    bind_host: &str,
    bind_port: u16,
    dest_host: &str,
    dest_port: u16,
    socks: bool,
) -> Result<(), ScError>
where
    S: std::ops::Deref<Target = Session> + Clone + Send + 'static,
{
    let mut cancel_rx = state.cancel_tx.subscribe();
    // 停止可能早于本任务调度，先检查已保留的取消值。
    if state.is_cancelled() || session.is_closed() {
        return Ok(());
    }
    let listener = tokio::select! {
        biased;
        _ = cancel_rx.wait_for(|cancelled| *cancelled) => return Ok(()),
        bound = tokio::net::TcpListener::bind((bind_host, bind_port)) => {
            bound.map_err(|e| ScError::new(codes::LOCAL_IO, format!("隧道监听失败: {e}")))?
        }
    };
    let actual = listener.local_addr().map_err(|e| ScError::new(codes::LOCAL_IO, e.to_string()))?.port();

    {
        let mut resource = state.resource.lock().unwrap();
        if state.is_cancelled() || session.is_closed() {
            return Ok(());
        }
        *resource = Some(TunnelResource::Listener(listener));
        *state.actual_port.lock().unwrap() = actual as u32;
        session.emit_event("tunnel_state", &json!({
            "tunnel_id": state.id, "state": "active", "message": format!("{bind_host}:{actual}"),
        }));
    }

    loop {
        if state.is_cancelled() || session.is_closed() {
            break;
        }
        tokio::select! {
            biased;
            _ = cancel_rx.wait_for(|cancelled| *cancelled) => break,
            accepted = state.accept() => {
                let Some(tcp) = accepted else { break };
                if state.is_cancelled() || session.is_closed() {
                    break;
                }
                let handle = Arc::clone(&handle);
                let state_arc = Arc::clone(&state);
                let session_ref = session.clone();
                let dest_host = dest_host.to_string();
                crate::ssh::runtime().spawn(async move {
                    if state_arc.is_cancelled() || session_ref.is_closed() {
                        return;
                    }
                    let (target_host, target_port, mut tcp) = if socks {
                        match socks5_handshake(tcp).await {
                            Ok(v) => v,
                            Err(_) => return,
                        }
                    } else {
                        (dest_host.clone(), dest_port, tcp)
                    };
                    let channel = match handle
                        .channel_open_direct_tcpip(&target_host, target_port as u32, "127.0.0.1", 0)
                        .await
                    {
                        Ok(c) => c,
                        Err(_) => return,
                    };
                    let mut chan_stream = channel.into_stream();
                    let _ = tokio::io::copy_bidirectional(&mut tcp, &mut chan_stream).await;
                });
            }
        }
    }
    state.resource.lock().unwrap().take();
    Ok(())
}

/// SOCKS5 握手：无认证 CONNECT，返回解析出的目标
async fn socks5_handshake(
    mut tcp: tokio::net::TcpStream,
) -> Result<(String, u16, tokio::net::TcpStream), ()> {
    // 问候：VER NMETHODS METHODS...
    let mut head = [0u8; 2];
    tcp.read_exact(&mut head).await.map_err(|_| ())?;
    if head[0] != 5 {
        return Err(());
    }
    let mut methods = vec![0u8; head[1] as usize];
    tcp.read_exact(&mut methods).await.map_err(|_| ())?;
    // 仅支持无认证（00）
    tcp.write_all(&[0x05, 0x00]).await.map_err(|_| ())?;

    // 请求：VER CMD RSV ATYP ADDR PORT
    let mut req = [0u8; 4];
    tcp.read_exact(&mut req).await.map_err(|_| ())?;
    if req[0] != 5 || req[1] != 1 {
        // 仅支持 CONNECT（01）
        let _ = tcp.write_all(&[0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0]).await;
        return Err(());
    }
    let host = match req[3] {
        0x01 => {
            let mut b = [0u8; 4];
            tcp.read_exact(&mut b).await.map_err(|_| ())?;
            std::net::Ipv4Addr::from(b).to_string()
        }
        0x03 => {
            let mut len = [0u8; 1];
            tcp.read_exact(&mut len).await.map_err(|_| ())?;
            let mut name = vec![0u8; len[0] as usize];
            tcp.read_exact(&mut name).await.map_err(|_| ())?;
            String::from_utf8_lossy(&name).to_string()
        }
        0x04 => {
            let mut b = [0u8; 16];
            tcp.read_exact(&mut b).await.map_err(|_| ())?;
            std::net::Ipv6Addr::from(b).to_string()
        }
        _ => return Err(()),
    };
    let mut port_b = [0u8; 2];
    tcp.read_exact(&mut port_b).await.map_err(|_| ())?;
    let port = u16::from_be_bytes(port_b);

    // 成功应答（绑定地址填 0）
    tcp.write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        .await
        .map_err(|_| ())?;
    Ok((host, port, tcp))
}

/// R 转发回连处理（SquallHandler::server_channel_open_forwarded_tcpip 调用）：
/// 接受通道 → 连接本地目标 → 双向搬运
pub(crate) async fn handle_forwarded_channel(
    tunnel: Arc<TunnelState>,
    channel: russh::Channel<russh::client::Msg>,
) {
    let mut chan_stream = channel.into_stream();
    let mut tcp = match tokio::net::TcpStream::connect((tunnel.dest_host.as_str(), tunnel.dest_port)).await {
        Ok(t) => t,
        Err(_) => return,
    };
    let _ = tokio::io::copy_bidirectional(&mut tcp, &mut chan_stream).await;
}

// ---- 进程内 SSH 服务器集成测试（M3：L/R/D 三向转发）----

#[cfg(test)]
mod tests {
    use super::*;
    use russh::server::Server as _;
    use russh::server::Session as SrvSession;
    use std::sync::atomic::AtomicUsize;
    use std::time::Duration;

    /// 远程转发测试控制：可延迟应答、拒绝注册，并记录注册/撤销次数与端口
    #[derive(Default)]
    struct ForwardControl {
        reject: bool,
        attempts: AtomicUsize,
        cancels: AtomicUsize,
        forwarded_ports: Mutex<Vec<u32>>,
        cancel_ports: Mutex<Vec<u32>>,
        /// 处理 tcpip_forward 前释放一次，测试据此确认服务端已收到请求
        started: Option<std::sync::Arc<tokio::sync::Semaphore>>,
        /// 延迟应答门：处理 tcpip_forward 时等待一个许可后再返回
        gate: Option<std::sync::Arc<tokio::sync::Semaphore>>,
    }

    /// 测试服务器共享态：远程转发监听任务登记
    #[derive(Clone, Default)]
    struct Shared {
        forwards: std::sync::Arc<Mutex<HashMap<u32, tokio::task::JoinHandle<()>>>>,
        replies: Option<tokio::sync::mpsc::UnboundedSender<Vec<u8>>>,
        ctl: std::sync::Arc<ForwardControl>,
    }

    #[derive(Clone)]
    struct TestServer {
        shared: Shared,
    }

    impl russh::server::Server for TestServer {
        type Handler = Self;
        fn new_client(&mut self, _addr: Option<std::net::SocketAddr>) -> Self {
            self.clone()
        }
    }

    impl russh::server::Handler for TestServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _user: &str, _pw: &str) -> Result<russh::server::Auth, Self::Error> {
            Ok(russh::server::Auth::Accept)
        }

        async fn channel_open_session(
            &mut self,
            _channel: russh::Channel<russh::server::Msg>,
            reply: russh::server::ChannelOpenHandle,
            _session: &mut SrvSession,
        ) -> Result<(), Self::Error> {
            reply.accept().await;
            Ok(())
        }

        async fn pty_request(
            &mut self,
            channel: russh::ChannelId,
            _term: &str,
            _col: u32,
            _row: u32,
            _pixw: u32,
            _pixh: u32,
            _modes: &[(russh::Pty, u32)],
            session: &mut SrvSession,
        ) -> Result<(), Self::Error> {
            let _ = session.channel_success(channel);
            Ok(())
        }

        async fn shell_request(
            &mut self,
            channel: russh::ChannelId,
            session: &mut SrvSession,
        ) -> Result<(), Self::Error> {
            let _ = session.channel_success(channel);
            Ok(())
        }

        // 测试客户端在挂接后写入指令，服务端才发送协议首帧。
        async fn data(
            &mut self,
            channel: russh::ChannelId,
            data: &[u8],
            session: &mut SrvSession,
        ) -> Result<(), Self::Error> {
            match data {
                b"start-zmodem" => {
                    session.data(channel, squall_zmodem::header::zrqinit_header().encode())?;
                }
                b"start-trzsz" => {
                    let act = squall_trzsz::encode_buffer(b"{}");
                    session.data(channel, format!("::TRZSZ:TRANSFER:#ACT:{act}\n").into_bytes())?;
                }
                b"resume-terminal" => session.data(channel, b"terminal-ready".to_vec())?,
                _ => {
                    if let Some(tx) = &self.shared.replies {
                        let _ = tx.send(data.to_vec());
                    }
                }
            }
            Ok(())
        }

        async fn channel_open_direct_tcpip(
            &mut self,
            channel: russh::Channel<russh::server::Msg>,
            host_to_connect: &str,
            port_to_connect: u32,
            _originator_address: &str,
            _originator_port: u32,
            reply: russh::server::ChannelOpenHandle,
            _session: &mut SrvSession,
        ) -> Result<(), Self::Error> {
            reply.accept().await;
            let host = host_to_connect.to_string();
            let port = port_to_connect;
            tokio::spawn(async move {
                if let Ok(mut tcp) = tokio::net::TcpStream::connect((host.as_str(), port as u16)).await {
                    let mut stream = channel.into_stream();
                    let _ = tokio::io::copy_bidirectional(&mut tcp, &mut stream).await;
                }
            });
            Ok(())
        }

        async fn tcpip_forward(
            &mut self,
            address: &str,
            port: &mut u32,
            session: &mut SrvSession,
        ) -> Result<bool, Self::Error> {
            let ctl = std::sync::Arc::clone(&self.shared.ctl);
            ctl.attempts.fetch_add(1, Ordering::SeqCst);
            if let Some(started) = &ctl.started {
                started.add_permits(1);
            }
            if let Some(gate) = &ctl.gate {
                let permit = gate.acquire().await.expect("测试门不应关闭");
                permit.forget();
            }
            if ctl.reject {
                return Ok(false);
            }
            // 测试服务器：回调即返（保证转发应答先行），accept 循环后台经 Handle 开回连通道
            let listener = tokio::net::TcpListener::bind((address, *port as u16)).await?;
            let bound = listener.local_addr()?.port();
            if *port == 0 {
                *port = bound as u32;
            }
            ctl.forwarded_ports.lock().unwrap().push(bound as u32);
            let addr = address.to_string();
            let handle = session.handle();
            let shared = self.shared.clone();
            let task = tokio::spawn(async move {
                loop {
                    let Ok((mut tcp, _)) = listener.accept().await else { break };
                    let Ok(channel) = handle
                        .channel_open_forwarded_tcpip(&addr, bound as u32, "127.0.0.1", 0)
                        .await
                    else {
                        continue;
                    };
                    let mut stream = channel.into_stream();
                    tokio::spawn(async move {
                        let _ = tokio::io::copy_bidirectional(&mut tcp, &mut stream).await;
                    });
                }
            });
            shared.forwards.lock().unwrap().insert(bound as u32, task);
            Ok(true)
        }

        async fn cancel_tcpip_forward(
            &mut self,
            _address: &str,
            port: u32,
            _session: &mut SrvSession,
        ) -> Result<bool, Self::Error> {
            let ctl = std::sync::Arc::clone(&self.shared.ctl);
            ctl.cancel_ports.lock().unwrap().push(port);
            ctl.cancels.fetch_add(1, Ordering::SeqCst);
            let task = self.shared.forwards.lock().unwrap().remove(&port);
            if let Some(task) = task {
                task.abort();
                let _ = task.await;
            }
            Ok(true)
        }
    }

    /// 测试专用一次性 ed25519 私钥（无 passphrase，勿用于别处）
    const TEST_KEY: &str = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nQyNTUxOQAAACAaa6OP4UTLxDuh3wO+roQU2fkqADgYF7isaKs/u5fdoAAAAJAHAVD+BwFQ\n/gAAAAtzc2gtZWQyNTUxOQAAACAaa6OP4UTLxDuh3wO+roQU2fkqADgYF7isaKs/u5fdoA\nAAAECqMbEvX2M26CUN+7i1gso0hlLWtsFpmjCISuIeGm7vjBpro4/hRMvEO6HfA76uhBTZ\n+SoAOBgXuKxoqz+7l92gAAAAC3NxdWFsbC10ZXN0AQI=\n-----END OPENSSH PRIVATE KEY-----";

    /// 起一个回显 TCP 服务，返回端口
    async fn echo_server() -> u16 {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            loop {
                let Ok((mut tcp, _)) = listener.accept().await else { break };
                tokio::spawn(async move {
                    let mut buf = [0u8; 1024];
                    while let Ok(n) = tcp.read(&mut buf).await {
                        if n == 0 || tcp.write_all(&buf[..n]).await.is_err() {
                            break;
                        }
                    }
                });
            }
        });
        port
    }

    /// 起进程内 SSH 服务器，返回端口与关停句柄
    async fn ssh_server() -> (u16, ()) {
        ssh_server_with(Shared::default()).await
    }

    async fn ssh_server_with(shared: Shared) -> (u16, ()) {
        let config = Arc::new(russh::server::Config {
            keys: vec![russh::keys::PrivateKey::from_openssh(TEST_KEY).unwrap()],
            ..Default::default()
        });
        let socket = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = socket.local_addr().unwrap().port();
        let mut sh = TestServer { shared };
        tokio::spawn(async move {
            let server = sh.run_on_socket(config, &socket);
            let _ = server.await;
        });
        (port, ())
    }

    /// 建立 SSH 会话（测试服务器任意认证），泄露为 'static 供隧道使用
    async fn make_session_with(hops: Vec<serde_json::Value>, port: u16) -> &'static Session {
        // 预置 known_hosts：测试服务器公钥写入临时文件（静默接受路径）
        let key = russh::keys::PrivateKey::from_openssh(TEST_KEY).unwrap();
        let openssh = key.public_key().to_openssh().unwrap();
        let mut parts = openssh.split_whitespace();
        let (algo, blob) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
        let kh = std::env::temp_dir().join(format!("squall-tunnel-kh-{}-{}", std::process::id(), port));
        std::fs::write(&kh, format!("127.0.0.1:{port} {algo} {blob}\n")).unwrap();
        let mut ssh_obj = serde_json::json!({
            "host": "127.0.0.1",
            "port": port,
            "username": "test",
            "auth": {"Password": {"password": "x"}},
            "known_hosts_path": kh.to_str(),
        });
        if !hops.is_empty() {
            ssh_obj["hops"] = serde_json::json!(hops);
            // 跳板与目标的 known_hosts 同文件（按 host:port 区分条目）
        }
        let cfg = serde_json::json!({
            "kind": "ssh",
            "ssh": ssh_obj,
        });
        let config: crate::session::SessionConfig = serde_json::from_value(cfg).unwrap();
        let ssh_cfg = config.ssh.clone().unwrap();
        let session = Session::new_ssh(&config, ssh_cfg);
        for _ in 0..200 {
            if session.ssh_ready() || session.is_closed() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(session.ssh_ready(), "SSH 会话应在 4 秒内就绪");
        let leaked: &'static Arc<Session> = Box::leak(Box::new(session));
        leaked.as_ref()
    }

    async fn make_session(port: u16) -> &'static Session {
        make_session_with(vec![], port).await
    }

    /// 等隧道就绪并返回实际监听端口
    async fn wait_active(session: &Session, id: u64) -> u16 {
        for _ in 0..200 {
            if let Some(t) = session.tunnels.get(id) {
                let port = *t.actual_port.lock().unwrap();
                if port > 0 {
                    return port as u16;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        panic!("隧道应在 4 秒内激活");
    }

    /// 捕获 tunnel_state 负载；列表经 Box::leak 保活到进程结束，后台回调晚到也安全。
    fn capture_tunnel_events(session: &'static Session) -> &'static Mutex<Vec<serde_json::Value>> {
        let events: &'static Mutex<Vec<serde_json::Value>> =
            Box::leak(Box::new(Mutex::new(Vec::new())));
        extern "C" fn collect(user: *mut std::ffi::c_void, bytes: *const std::ffi::c_char, len: usize) {
            // 安全：user 指向 Box::leak 保活的互斥列表，回调期间列表有效。
            type EventList = Mutex<Vec<serde_json::Value>>;
            let events = unsafe { &*user.cast::<EventList>() };
            // 安全：回调契约保证 bytes 在 len 范围内可读，且内容仅在本次回调有效。
            let text = unsafe { std::slice::from_raw_parts(bytes.cast::<u8>(), len) };
            if let Ok(value) = serde_json::from_slice::<serde_json::Value>(text)
                && value.get("type").and_then(|v| v.as_str()) == Some("tunnel_state")
                && let Some(payload) = value.get("payload")
            {
                events.lock().unwrap().push(payload.clone());
            }
        }
        session.set_event_cb(collect, std::ptr::from_ref(events).cast_mut().cast());
        events
    }

    fn tunnel_states(events: &Mutex<Vec<serde_json::Value>>, id: u64) -> Vec<String> {
        events
            .lock()
            .unwrap()
            .iter()
            .filter(|event| event["tunnel_id"].as_u64() == Some(id))
            .filter_map(|event| event["state"].as_str().map(str::to_string))
            .collect()
    }

    async fn wait_tunnel_state(
        events: &Mutex<Vec<serde_json::Value>>,
        id: u64,
        state: &str,
    ) -> serde_json::Value {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(found) = events
                .lock()
                .unwrap()
                .iter()
                .find(|event| event["tunnel_id"].as_u64() == Some(id) && event["state"].as_str() == Some(state))
            {
                return found.clone();
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "等待隧道 {id} 状态 {state} 超时，现有状态: {:?}",
                tunnel_states(events, id),
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    async fn wait_until<F: FnMut() -> bool>(mut condition: F, what: &str) {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            if condition() {
                return;
            }
            assert!(tokio::time::Instant::now() < deadline, "等待超时: {what}");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    fn port_is_bindable(port: u16) -> bool {
        std::net::TcpListener::bind(("127.0.0.1", port)).is_ok()
    }

    async fn wait_port_bindable(port: u16) {
        wait_until(|| port_is_bindable(port), &format!("端口 {port} 释放")).await;
    }

    async fn acquire_async_signal(semaphore: &tokio::sync::Semaphore) {
        let permit = tokio::time::timeout(Duration::from_secs(3), semaphore.acquire())
            .await
            .expect("等待测试信号超时")
            .expect("测试信号量不应关闭");
        permit.forget();
    }

    fn close_session(session: &'static Session) {
        // close 可能等待运行时任务，测试在 tokio 上下文中放到独立线程执行。
        std::thread::spawn(move || session.close()).join().unwrap();
    }

    #[tokio::test]
    async fn 已挂接通道异步协议回包与取消后输出() {
        type Output = tokio::sync::mpsc::UnboundedSender<Vec<u8>>;
        extern "C" fn collect(user: *mut std::ffi::c_void, bytes: *const u8, len: usize) {
            // 安全：上下文由测试持有到关闭完成，立即复制回调内有效的数据。
            let (tx, data) = unsafe { (&*user.cast::<Output>(), std::slice::from_raw_parts(bytes, len)) };
            let _ = tx.send(data.to_vec());
        }
        let (answers, mut replies) = tokio::sync::mpsc::unbounded_channel();
        let (port, _) = ssh_server_with(Shared { replies: Some(answers), ..Default::default() }).await;
        let session = make_session(port).await;
        let (tx, mut output) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
        struct CloseOnDrop(&'static Session);
        impl Drop for CloseOnDrop {
            fn drop(&mut self) {
                self.0.close();
            }
        }
        // 即便断言失败，也先关闭回调入口，再释放发送端。
        let _guard = CloseOnDrop(session);
        session.set_data_cb(collect, std::ptr::from_ref(&tx).cast_mut().cast());
        let limit = std::time::Duration::from_secs(3);
        tokio::task::spawn_blocking(move || session.write(b"start-zmodem")).await.unwrap().unwrap();
        let reply = tokio::time::timeout(limit, replies.recv()).await.unwrap().unwrap();
        assert_eq!(reply, squall_zmodem::Receiver::new().drain_outgoing());
        tokio::task::spawn_blocking(move || {
            crate::xfer::cancel(session, "zmodem").unwrap();
            session.write(b"resume-terminal").unwrap();
        }).await.unwrap();
        assert_eq!(tokio::time::timeout(limit, output.recv()).await.unwrap().unwrap(), b"terminal-ready");
        assert!(!session.is_closed());
        tokio::task::spawn_blocking(move || session.write(b"start-trzsz")).await.unwrap().unwrap();
        tokio::time::timeout(limit, async {
            loop {
                let reply = replies.recv().await.unwrap();
                if reply.starts_with(b"#ACT:") { break; }
            }
        }).await.unwrap();
        tokio::task::spawn_blocking(move || {
            crate::xfer::cancel(session, "trzsz").unwrap();
            session.write(b"resume-terminal").unwrap();
        }).await.unwrap();
        assert_eq!(tokio::time::timeout(limit, output.recv()).await.unwrap().unwrap(), b"terminal-ready");
    }

    #[tokio::test]
    async fn 本地转发全链路() {
        let (srv_port, _srv) = ssh_server().await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let id = tunnel_new(
            session,
            &json!({"kind": "L", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        let local_port = wait_active(session, id).await;

        let mut tcp = tokio::net::TcpStream::connect(("127.0.0.1", local_port)).await.unwrap();
        tcp.write_all(b"squall-l-tunnel").await.unwrap();
        let mut buf = [0u8; 64];
        let n = tokio::time::timeout(std::time::Duration::from_secs(5), tcp.read(&mut buf))
            .await
            .expect("回显不应超时")
            .unwrap();
        assert_eq!(&buf[..n], b"squall-l-tunnel");

        tunnel_close(session, id).unwrap();
    }

    #[tokio::test]
    async fn 动态转发走代理() {
        let (srv_port, _srv) = ssh_server().await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let id = tunnel_new(
            session,
            &json!({"kind": "D", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "", "dest_port": 0}),
        )
        .unwrap();
        let local_port = wait_active(session, id).await;

        let mut tcp = tokio::net::TcpStream::connect(("127.0.0.1", local_port)).await.unwrap();
        // SOCKS5 问候
        tcp.write_all(&[0x05, 0x01, 0x00]).await.unwrap();
        let mut m = [0u8; 2];
        tcp.read_exact(&mut m).await.unwrap();
        assert_eq!(m, [0x05, 0x00]);
        // CONNECT 127.0.0.1:echo
        let port_b = echo.to_be_bytes();
        tcp.write_all(&[0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, port_b[0], port_b[1]])
            .await
            .unwrap();
        let mut rep = [0u8; 10];
        tcp.read_exact(&mut rep).await.unwrap();
        assert_eq!(rep[1], 0x00, "CONNECT 应成功");
        tcp.write_all(b"d-tunnel-ok").await.unwrap();
        let mut buf = [0u8; 64];
        let n = tokio::time::timeout(std::time::Duration::from_secs(5), tcp.read(&mut buf))
            .await
            .expect("回显不应超时")
            .unwrap();
        assert_eq!(&buf[..n], b"d-tunnel-ok");
        tunnel_close(session, id).unwrap();
    }

    #[tokio::test]
    async fn 远程转发回连本地() {
        let (srv_port, _srv) = ssh_server().await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let id = tunnel_new(
            session,
            &json!({"kind": "R", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        let remote_port = wait_active(session, id).await;

        // 连接"服务端监听口"（进程内同机模拟）：服务端回开 forwarded 通道，
        // 客户端路由到本地 echo
        let mut tcp = tokio::net::TcpStream::connect(("127.0.0.1", remote_port)).await.unwrap();
        tcp.write_all(b"r-tunnel-echo").await.unwrap();
        let mut buf = [0u8; 64];
        let n = tokio::time::timeout(std::time::Duration::from_secs(5), tcp.read(&mut buf))
            .await
            .expect("回显不应超时")
            .unwrap();
        assert_eq!(&buf[..n], b"r-tunnel-echo");
        tunnel_close(session, id).unwrap();
    }

    #[tokio::test]
    async fn 跳板链两级级联() {
        let (target_port, _t) = ssh_server().await;
        let (hop_port, _h) = ssh_server().await;
        // 目标与跳板各自 known_hosts：make_session_with 写的是目标的；
        // 跳板条目预先补进同一文件（按 host:port 区分）
        let key = russh::keys::PrivateKey::from_openssh(TEST_KEY).unwrap();
        let openssh = key.public_key().to_openssh().unwrap();
        let mut parts = openssh.split_whitespace();
        let (algo, blob) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
        let kh = std::env::temp_dir().join(format!("squall-tunnel-kh-hop-{}", std::process::id()));
        std::fs::write(&kh, format!("127.0.0.1:{hop_port} {algo} {blob}\n")).unwrap();
        let session = make_session_with(
            vec![serde_json::json!({
                "host": "127.0.0.1",
                "port": hop_port,
                "username": "jump",
                "auth": {"Password": {"password": "x"}},
                "known_hosts_path": kh.to_str(),
            })],
            target_port,
        )
        .await;
        assert!(session.ssh_ready(), "经跳板连接目标应成功");
        // 链路验证：建 L 隧道走完整链（经跳板到目标再回连 echo）
        let echo = echo_server().await;
        let id = tunnel_new(
            session,
            &json!({"kind": "L", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        let local_port = wait_active(session, id).await;
        let mut tcp = tokio::net::TcpStream::connect(("127.0.0.1", local_port)).await.unwrap();
        tcp.write_all(b"via-jump-chain").await.unwrap();
        let mut buf = [0u8; 64];
        let n = tokio::time::timeout(std::time::Duration::from_secs(5), tcp.read(&mut buf))
            .await
            .expect("回显不应超时")
            .unwrap();
        assert_eq!(&buf[..n], b"via-jump-chain");
        tunnel_close(session, id).unwrap();
    }

    #[tokio::test]
    async fn 会话关闭连坐取消隧道() {
        let (srv_port, _srv) = ssh_server().await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let id = tunnel_new(
            session,
            &json!({"kind": "L", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        let _ = wait_active(session, id).await;
        // close 内部 block_on 全局 runtime，须在独立阻塞线程执行（测试已在 tokio 上下文）
        std::thread::spawn(move || session.close()).join().unwrap();
        assert!(session.is_closed());
        assert!(session.tunnels.get(id).is_none(), "关闭后注册表应清空");
    }

    #[tokio::test]
    async fn 远程转发延迟注册先停止后撤销一次且不报告活动() {
        let started = std::sync::Arc::new(tokio::sync::Semaphore::new(0));
        let gate = std::sync::Arc::new(tokio::sync::Semaphore::new(0));
        let ctl = std::sync::Arc::new(ForwardControl {
            started: Some(std::sync::Arc::clone(&started)),
            gate: Some(std::sync::Arc::clone(&gate)),
            ..Default::default()
        });
        let shared = Shared { ctl: std::sync::Arc::clone(&ctl), ..Default::default() };
        let (srv_port, _srv) = ssh_server_with(shared).await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let events = capture_tunnel_events(session);
        let id = tunnel_new(
            session,
            &json!({"kind": "R", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        acquire_async_signal(&started).await;

        // 服务端应答仍被延迟门挡住时先停止，释放门后迟到成功必须撤销一次且不报 active。
        tunnel_close(session, id).unwrap();
        gate.add_permits(1);
        wait_until(|| ctl.cancels.load(Ordering::SeqCst) == 1, "迟到注册应被撤销一次").await;
        wait_tunnel_state(events, id, "closed").await;
        let forwarded = ctl.forwarded_ports.lock().unwrap().clone();
        let cancelled = ctl.cancel_ports.lock().unwrap().clone();
        assert_eq!(forwarded.len(), 1);
        assert_eq!(cancelled, forwarded, "远端撤销端口应与注册端口一致");
        let states = tunnel_states(events, id);
        assert!(
            !states.iter().any(|state| state == "active" || state == "failed"),
            "迟到成功不应报告活动或失败: {states:?}"
        );
        assert_eq!(states.iter().filter(|state| *state == "closed").count(), 1, "{states:?}");
        assert!(!session.is_closed(), "应保持原 SSH 会话在线");
        assert!(session.ssh.lock().unwrap().is_some(), "SSH 传输仍应挂接");
        assert!(session.tunnels.get(id).is_none());
        wait_port_bindable(forwarded[0] as u16).await;
        close_session(session);
    }

    #[tokio::test]
    async fn 远程转发先成功后停止撤销一次并可复用端口() {
        let shared = Shared::default();
        let ctl = std::sync::Arc::clone(&shared.ctl);
        let (srv_port, _srv) = ssh_server_with(shared).await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let events = capture_tunnel_events(session);
        let id = tunnel_new(
            session,
            &json!({"kind": "R", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        let port = wait_active(session, id).await;
        wait_tunnel_state(events, id, "active").await;
        tunnel_close(session, id).unwrap();
        wait_until(|| ctl.cancels.load(Ordering::SeqCst) == 1, "首次停止应撤销一次").await;
        wait_tunnel_state(events, id, "closed").await;
        assert_eq!(*ctl.cancel_ports.lock().unwrap(), vec![port as u32]);
        assert!(session.tunnels.get(id).is_none());
        assert!(!session.is_closed());
        wait_port_bindable(port).await;

        // 使用首次分配的固定端口再次注册，覆盖固定端口应答归一化与端口复用。
        let id2 = tunnel_new(
            session,
            &json!({"kind": "R", "bind_host": "127.0.0.1", "bind_port": port,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        let port2 = wait_active(session, id2).await;
        assert_eq!(port2, port, "固定端口注册应归一化为请求端口");
        wait_tunnel_state(events, id2, "active").await;
        tunnel_close(session, id2).unwrap();
        wait_until(|| ctl.cancels.load(Ordering::SeqCst) == 2, "复用后停止应再次撤销一次").await;
        wait_tunnel_state(events, id2, "closed").await;
        assert_eq!(*ctl.cancel_ports.lock().unwrap(), vec![port as u32, port as u32]);
        assert_eq!(*ctl.forwarded_ports.lock().unwrap(), vec![port as u32, port as u32]);
        assert!(session.tunnels.get(id2).is_none());
        assert!(!session.is_closed());
        wait_port_bindable(port).await;
        close_session(session);
    }

    #[tokio::test]
    async fn 远程转发拒绝注册报告失败且不撤销() {
        let ctl = std::sync::Arc::new(ForwardControl { reject: true, ..Default::default() });
        let shared = Shared { ctl: std::sync::Arc::clone(&ctl), ..Default::default() };
        let (srv_port, _srv) = ssh_server_with(shared).await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let events = capture_tunnel_events(session);
        let id = tunnel_new(
            session,
            &json!({"kind": "R", "bind_host": "127.0.0.1", "bind_port": 0,
                    "dest_host": "127.0.0.1", "dest_port": echo}),
        )
        .unwrap();
        let failed = wait_tunnel_state(events, id, "failed").await;
        assert!(
            failed["message"].as_str().is_some_and(|message| message.contains("远程转发注册失败")),
            "失败事件应说明注册失败: {failed}"
        );
        let states = tunnel_states(events, id);
        assert!(!states.iter().any(|state| state == "active" || state == "closed"), "{states:?}");
        assert!(session.tunnels.get(id).is_none(), "拒绝后应移除登记");
        assert_eq!(ctl.attempts.load(Ordering::SeqCst), 1);
        assert_eq!(ctl.cancels.load(Ordering::SeqCst), 0);
        assert!(ctl.forwarded_ports.lock().unwrap().is_empty());
        assert!(!session.is_closed());

        // 已拒绝后再关闭保持幂等，不触发远端撤销。
        tunnel_close(session, id).unwrap();
        assert_eq!(ctl.cancels.load(Ordering::SeqCst), 0);
        close_session(session);
    }

    async fn stop_and_session_close_release(kind: &str) {
        let shared = Shared::default();
        let (srv_port, _srv) = ssh_server_with(shared).await;
        let echo = echo_server().await;
        let session = make_session(srv_port).await;
        let events = capture_tunnel_events(session);
        let cfg = |port: u16| {
            json!({
                "kind": kind,
                "bind_host": "127.0.0.1",
                "bind_port": port,
                "dest_host": if kind == "D" { "" } else { "127.0.0.1" },
                "dest_port": if kind == "D" { 0 } else { echo },
            })
        };

        // 单停：无任何流量时关闭，直接唤醒 accept 并释放监听。
        let id = tunnel_new(session, &cfg(0)).unwrap();
        let port = wait_active(session, id).await;
        wait_tunnel_state(events, id, "active").await;
        tunnel_close(session, id).unwrap();
        assert!(port_is_bindable(port), "单停返回后应能立即绑定原端口");
        wait_tunnel_state(events, id, "closed").await;
        assert!(session.tunnels.get(id).is_none());
        assert!(!session.is_closed(), "单停不应关闭会话");
        assert!(session.ssh.lock().unwrap().is_some());

        // 会话关闭：无流量仍在监听时关闭会话，cancel_all 直接唤醒并释放监听。
        let id2 = tunnel_new(session, &cfg(0)).unwrap();
        let port2 = wait_active(session, id2).await;
        wait_tunnel_state(events, id2, "active").await;
        close_session(session);
        assert!(session.is_closed());
        assert!(session.tunnels.get(id2).is_none(), "关闭后注册表应清空");
        assert!(port_is_bindable(port2), "会话关闭返回后应能立即绑定原端口");
    }

    #[tokio::test]
    async fn 本地隧道无流量单停与关闭会话均释放监听() {
        stop_and_session_close_release("L").await;
    }

    #[tokio::test]
    async fn 动态隧道无流量单停与关闭会话均释放监听() {
        stop_and_session_close_release("D").await;
    }

    #[tokio::test]
    async fn 取消先于监听任务调度时不遗失信号() {
        let shared = Shared::default();
        let (srv_port, _srv) = ssh_server_with(shared).await;
        let session = make_session(srv_port).await;
        let handle = {
            let ssh = session.ssh.lock().unwrap();
            ssh.as_ref().unwrap().handle.clone()
        };
        let state = std::sync::Arc::new(TunnelState {
            id: 999,
            kind: TunnelKind::Local,
            dest_host: "127.0.0.1".to_string(),
            dest_port: 1,
            actual_port: Mutex::new(0),
            cancel_tx: tokio::sync::watch::channel(false).0,
            resource: Mutex::new(None),
        });
        let observed = std::sync::Arc::clone(&state);
        state.cancel();
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            run_local(session, state, handle, "127.0.0.1", 0, "127.0.0.1", 1, false),
        )
        .await
        .expect("预取消应直接返回而不等待连接");
        assert!(result.is_ok());
        assert_eq!(*observed.actual_port.lock().unwrap(), 0, "预取消不应发布活动端口");
        close_session(session);
    }
}
