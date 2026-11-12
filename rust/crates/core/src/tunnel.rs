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
use std::sync::atomic::AtomicBool;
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
    /// 监听地址（L/D 关闭时自拨唤醒 accept 用）
    pub bind_host: String,
    /// 实际监听/注册端口（bind_port 为 0 时由系统分配）
    pub actual_port: Mutex<u32>,
    cancel: AtomicBool,
    resource: Mutex<Option<TunnelResource>>,
}

impl TunnelState {
    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::SeqCst);
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancel.load(Ordering::SeqCst)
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
        bind_host: bind_host.clone(),
        actual_port: Mutex::new(0),
        cancel: AtomicBool::new(false),
        resource: Mutex::new(None),
    });
    session.tunnels.register(Arc::clone(&state));

    match kind {
        TunnelKind::Local => {
            let session_arc = session.clone();
            let state_arc = Arc::clone(&state);
            crate::ssh::runtime().spawn(async move {
                if let Err(e) = run_local(session_arc.clone(), state_arc, handle, &bind_host, bind_port, &dest_host, dest_port, false).await {
                    session_arc.emit_event("tunnel_state", &json!({
                        "tunnel_id": id, "state": "failed", "message": e.message,
                    }));
                }
            });
        }
        TunnelKind::Dynamic => {
            let session_arc = session.clone();
            let state_arc = Arc::clone(&state);
            crate::ssh::runtime().spawn(async move {
                if let Err(e) = run_local(session_arc.clone(), state_arc, handle, &bind_host, bind_port, &dest_host, dest_port, true).await {
                    session_arc.emit_event("tunnel_state", &json!({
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
                        *state_arc.actual_port.lock().unwrap() = bound;
                        *state_arc.resource.lock().unwrap() =
                            Some(TunnelResource::RemoteForward { addr: bind_host.clone(), port: bound });
                        session_arc.emit_event("tunnel_state", &json!({
                            "tunnel_id": id, "state": "active", "message": format!("{bind_host}:{bound}"),
                        }));
                    }
                    Err(e) => {
                        session_arc.tunnels.remove(id);
                        session_arc.emit_event("tunnel_state", &json!({
                            "tunnel_id": id, "state": "failed", "message": format!("远程转发注册失败: {e}"),
                        }));
                    }
                }
            });
        }
    }
    Ok(id)
}

/// 关闭隧道（sc_tunnel_close 后端；幂等）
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
    state.cancel();
    let resource = state.resource.lock().unwrap().take();
    if let Some(TunnelResource::RemoteForward { addr, port }) = resource
        && let Some(ssh) = session.ssh.lock().unwrap().as_ref()
    {
        let handle = ssh.handle.clone();
        let session_arc = session.clone();
        crate::ssh::runtime().spawn(async move {
            let _ = handle.cancel_tcpip_forward(&addr, port).await;
            session_arc.emit_event("tunnel_state", &json!({
                "tunnel_id": id, "state": "closed",
            }));
        });
        return Ok(());
    }
    // L/D：自拨一次监听端口唤醒 accept 循环（其检视取消位后退出）
    let host = state.bind_host.clone();
    let port = *state.actual_port.lock().unwrap();
    crate::ssh::runtime().spawn(async move {
        if port > 0 {
            let _ = tokio::net::TcpStream::connect((host.as_str(), port as u16)).await;
        }
        session.emit_event("tunnel_state", &json!({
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
    let listener = tokio::net::TcpListener::bind((bind_host, bind_port))
        .await
        .map_err(|e| ScError::new(codes::LOCAL_IO, format!("隧道监听失败: {e}")))?;
    let actual = listener.local_addr().map_err(|e| ScError::new(codes::LOCAL_IO, e.to_string()))?.port();
    *state.actual_port.lock().unwrap() = actual as u32;

    session.emit_event("tunnel_state", &json!({
        "tunnel_id": state.id, "state": "active", "message": format!("{bind_host}:{actual}"),
    }));

    loop {
        let (tcp, _peer) = match listener.accept().await {
            Ok(v) => v,
            Err(_) => break,
        };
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

    /// 测试服务器共享态：远程转发监听任务登记
    #[derive(Clone, Default)]
    struct Shared {
        forwards: std::sync::Arc<Mutex<HashMap<u32, tokio::task::JoinHandle<()>>>>,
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
            // 测试服务器：回调即返（保证转发应答先行），accept 循环后台经 Handle 开回连通道
            let listener = tokio::net::TcpListener::bind((address, *port as u16)).await?;
            let bound = listener.local_addr()?.port();
            if *port == 0 {
                *port = bound as u32;
            }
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
            if let Some(task) = self.shared.forwards.lock().unwrap().remove(&port) {
                task.abort();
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
        let config = Arc::new(russh::server::Config {
            keys: vec![russh::keys::PrivateKey::from_openssh(TEST_KEY).unwrap()],
            ..Default::default()
        });
        let socket = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = socket.local_addr().unwrap().port();
        let mut sh = TestServer { shared: Shared::default() };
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
}
