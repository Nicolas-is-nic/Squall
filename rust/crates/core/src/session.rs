//! 会话实现：本地 PTY（M0）与 SSH（M1）双传输。
//!
//! 契约对齐设计文档 3/4 章：
//! - 回调未注册期间数据进有界缓冲、事件进待发队列；注册后按「先事件后数据」补投
//! - close 幂等：返回后保证该句柄回调静默（PTY join 读泵 / SSH abort 并等待泵任务）
//! - 回调内严格短平快，禁止重入 sc_*
//! - SSH 的 host key 确认与键盘交互经 PendingConfirm 与 Swift 往返

use crate::error::codes;
use crate::error::ScError;
use crate::ringbuf::BoundedBuffer;
use crate::ssh::SquallHandler;
use portable_pty::Child;
use portable_pty::CommandBuilder;
use portable_pty::MasterPty;
use portable_pty::NativePtySystem;
use portable_pty::PtySize;
use portable_pty::PtySystem;
use serde::Deserialize;
use std::ffi::c_char;
use std::ffi::c_void;
use std::io::Read;
use std::io::Write;
use std::sync::Arc;
use std::sync::Mutex;

/// 终端数据回调：热路径，参数为用户上下文、字节指针与长度
pub type DataCallback = extern "C" fn(user: *mut c_void, data: *const u8, len: usize);
/// 控制事件回调：冷路径，参数为用户上下文、JSON 文本指针与长度
pub type EventCallback = extern "C" fn(user: *mut c_void, json: *const c_char, len: usize);

/// 会话配置（cfg_json 的 Rust 形态；kind=ssh 时 ssh 字段必填）
#[derive(Clone, Debug, Deserialize)]
pub struct SessionConfig {
    /// 会话种类："local" | "ssh"
    pub kind: String,
    #[serde(default)]
    pub command: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: Vec<(String, String)>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default = "default_cols")]
    pub cols: u16,
    #[serde(default = "default_rows")]
    pub rows: u16,
    /// SSH 连接参数（kind=ssh 时必填）
    #[serde(default)]
    pub ssh: Option<crate::ssh::SshConfig>,
    /// 连接就绪超时（毫秒），默认 50000（对齐参考实现 sshReadyTimeout）
    /// 连接就绪超时（毫秒），默认 50000（对齐参考实现 sshReadyTimeout）
    #[serde(default = "default_ready_timeout")]
    pub ssh_ready_timeout: u64,
    /// keepalive 间隔毫秒（对齐参考实现 keepaliveInterval）
    #[serde(default = "default_keepalive_interval")]
    pub keepalive_interval_ms: u64,
    /// keepalive 无应答上限（对齐参考实现 keepaliveCountMax）
    #[serde(default = "default_keepalive_max")]
    pub keepalive_count_max: u32,
}

fn default_cols() -> u16 {
    80
}
fn default_rows() -> u16 {
    24
}
fn default_ready_timeout() -> u64 {
    50000
}
fn default_keepalive_interval() -> u64 {
    10000
}
fn default_keepalive_max() -> u32 {
    // 10s × 3 ≈ 30s 判定死亡。旧值 10（≈100s）在 Wi-Fi 掉线时窗口过长：
    // TCP 不报错、终端看着还活着，用户敲的字进缓冲，网络恢复后被补执行
    3
}

/// 交互挂起句柄：host key 确认与键盘交互答案的 Swift 回填通道
pub(crate) struct PendingConfirm {
    pub host_key_tx: Mutex<Option<tokio::sync::oneshot::Sender<bool>>>,
    pub answer_tx: Mutex<Option<tokio::sync::oneshot::Sender<Vec<String>>>>,
    /// 服务端公钥快照（确认接受且要求写入 known_hosts 时使用）
    pub server_key: Mutex<Option<russh::keys::PublicKey>>,
    /// known_hosts 追加所需的主机信息
    pub host: String,
    pub port: u16,
    pub known_hosts_path: Option<String>,
}

/// 会话内部共享状态
struct SessionState {
    /// 数据回调（注册后恒定）
    data_cb: Option<(DataCallback, *mut c_void)>,
    /// 事件回调
    event_cb: Option<(EventCallback, *mut c_void)>,
    /// 回调注册前的待发事件队列（JSON 文本）
    pending_events: Vec<String>,
    /// 回调注册前的数据缓冲
    buffer: BoundedBuffer,
    /// 缓冲溢出标记（溢出后会话应断开）
    overflowed: bool,
    /// SSH 交互挂起句柄（本地会话为 None）
    pending_confirm: Option<Arc<PendingConfirm>>,
}

/// SSH 传输持有物
pub(crate) struct SshTransport {
    write_half: russh::ChannelWriteHalf<russh::client::Msg>,
    pub(crate) handle: std::sync::Arc<russh::client::Handle<SquallHandler>>,
    pump: tokio::task::JoinHandle<()>,
}

/// 会话对象；跨 FFI 句柄即 `*mut Session`
pub struct Session {
    state: Mutex<SessionState>,
    // 本地 PTY 传输
    writer: Mutex<Option<Box<dyn Write + Send>>>,
    master: Mutex<Option<Box<dyn MasterPty + Send>>>,
    child: Mutex<Option<Box<dyn Child + Send + Sync>>>,
    pub(crate) closed: std::sync::atomic::AtomicBool,
    /// session_closed 是否已发过：读泵、保活看门狗、溢出路径可能同时发现断开，
    /// 只允许第一条生效（否则 UI 会收到两次断开，重连计数被打乱）
    close_emitted: std::sync::atomic::AtomicBool,
    /// 本地 PTY 读泵线程句柄（close 时 join）
    pump: Mutex<Option<std::thread::JoinHandle<()>>>,
    // SSH 传输
    pub(crate) ssh: Mutex<Option<SshTransport>>,
    // SFTP 子系统（懒初始化；close 时取消全部任务）
    pub(crate) sftp: Mutex<Option<Arc<crate::sftp::SftpState>>>,
    // 隧道注册表（close 时取消全部隧道）
    pub(crate) tunnels: crate::tunnel::TunnelRegistry,
    // 字节流嗅探改道（M4：zmodem/trzsz）
    pub(crate) xfer: Mutex<crate::xfer::XferState>,
    // 发送驱动桥接（协议应答字节：pump 推入，发送线程取走）
    pub(crate) xfer_bridge: Mutex<Vec<u8>>,
    // 遥测采样状态（M-T2；close 时置停；本地 PTY 会话为 None）
    pub(crate) telemetry: Mutex<Option<Arc<crate::telemetry::TelemetryState>>>,
}


// 安全：Session 跨 FFI 传递给 Swift，Swift 侧只经 C ABI 访问；
// 回调中的裸指针 user_data 由 Swift 侧保证存活期覆盖会话生命周期。
unsafe impl Send for Session {}
unsafe impl Sync for Session {}

impl Session {
    /// 构造仅含状态的会话骨架（SSH 用；PTY 路径由 new_local 填充传输）
    pub(crate) fn new_shell_state(cols: u16, rows: u16) -> Arc<Session> {
        let _ = (cols, rows); // PTY 尺寸由 SSH 通道自身持有，这里只留状态
        Arc::new(Session {
            state: Mutex::new(SessionState {
                data_cb: None,
                event_cb: None,
                pending_events: Vec::new(),
                buffer: BoundedBuffer::new(BoundedBuffer::DEFAULT_CAP),
                overflowed: false,
                pending_confirm: Some(Arc::new(PendingConfirm {
                    host_key_tx: Mutex::new(None),
                    answer_tx: Mutex::new(None),
                    server_key: Mutex::new(None),
                    host: String::new(),
                    port: 22,
                    known_hosts_path: None,
                })),
            }),
            writer: Mutex::new(None),
            master: Mutex::new(None),
            child: Mutex::new(None),
            closed: std::sync::atomic::AtomicBool::new(false),
            close_emitted: std::sync::atomic::AtomicBool::new(false),
            pump: Mutex::new(None),
            ssh: Mutex::new(None),
            sftp: Mutex::new(None),
            tunnels: crate::tunnel::TunnelRegistry::new(),
            xfer: Mutex::new(crate::xfer::XferState::new()),
            xfer_bridge: Mutex::new(Vec::new()),
            telemetry: Mutex::new(None),
        })
    }

    /// 创建本地 PTY 会话：spawn 进程、启动读泵、发 session_opened 事件
    pub fn new_local(cfg: &SessionConfig) -> Result<Arc<Session>, ScError> {
        let program = cfg
            .command
            .clone()
            .unwrap_or_else(crate::platform::default_shell);

        let pty_system = NativePtySystem::default();
        let pair = pty_system
            .openpty(PtySize { rows: cfg.rows, cols: cfg.cols, pixel_width: 0, pixel_height: 0 })
            .map_err(|e| ScError::new(codes::PTY_SPAWN_FAILED, format!("打开 PTY 失败: {e}")))?;

        let mut cmd = CommandBuilder::new(&program);
        cmd.args(&cfg.args);
        for (k, v) in &cfg.env {
            cmd.env(k, v);
        }
        // 本地会话补默认 TERM：GUI 启动的 app 环境没有 TERM，zsh 取不到 terminfo
        // 就发不出光标左移序列，Backspace 只回显一个空格（删字成功但视觉像插入空格，2026-11-10）
        if !cfg.env.iter().any(|(k, _)| k == "TERM") {
            cmd.env("TERM", "xterm-256color");
        }
        if let Some(dir) = &cfg.cwd {
            cmd.cwd(dir);
        }

        let child = pair
            .slave
            .spawn_command(cmd)
            .map_err(|e| ScError::new(codes::PTY_SPAWN_FAILED, format!("启动子进程失败: {e}")))?;
        let writer = pair
            .master
            .take_writer()
            .map_err(|e| ScError::new(codes::PTY_SPAWN_FAILED, format!("获取 PTY 写端失败: {e}")))?;
        let reader = pair
            .master
            .try_clone_reader()
            .map_err(|e| ScError::new(codes::PTY_SPAWN_FAILED, format!("获取 PTY 读端失败: {e}")))?;

        // slave fd 在 spawn 后关闭
        drop(pair.slave);

        let session = Session::new_shell_state(cfg.cols, cfg.rows);
        {
            let mut st = session.state.lock().unwrap();
            st.pending_confirm = None; // 本地会话无交互挂起
            *session.writer.lock().unwrap() = Some(writer);
            *session.master.lock().unwrap() = Some(pair.master);
            *session.child.lock().unwrap() = Some(child);
        }

        // session_opened 事件先行入队（回调未注册则等待补投）
        session.emit_event("session_opened", &serde_json::json!({ "kind": "local", "program": program }));

        // 读泵：持有 Arc<Self> 与 reader，直到 EOF/关闭
        let pump_session = Arc::clone(&session);
        let handle = std::thread::Builder::new()
            .name("squall-pty-pump".into())
            .spawn(move || pump_session.run_pump(reader))
            .map_err(|e| ScError::new(codes::PTY_SPAWN_FAILED, format!("启动读泵线程失败: {e}")))?;
        *session.pump.lock().unwrap() = Some(handle);

        Ok(session)
    }

    /// 挂接 SSH 传输（连接与认证成功后由 ssh.rs 调用）
    pub(crate) fn attach_ssh(
        self: &Arc<Self>,
        handle: russh::client::Handle<SquallHandler>,
        write_half: russh::ChannelWriteHalf<russh::client::Msg>,
        mut read_half: russh::ChannelReadHalf,
        keepalive_interval: std::time::Duration,
        keepalive_max: u32,
    ) {
        let session = Arc::clone(self);
        // 保活探针：russh 自带的 keepalive 只负责最终断开，中间不给任何信号。
        // Wi-Fi 掉线时 TCP 不报错，终端看起来还活着、敲字没反应、网络回来自动补执行，
        // 因此这里主动 ping：连续 2 次无应答先发 session_unstable（UI 出琥珀色提示），
        // 达到 keepalive_max 次则判定断开（emit_closed_once 保证只发一次）
        let ping_session = Arc::clone(self);
        let ping_handle = Arc::new(handle);
        let ping_handle_inner = Arc::clone(&ping_handle);
        let interval = keepalive_interval.max(std::time::Duration::from_secs(1));
        let max_miss = keepalive_max.max(1);
        crate::ssh::runtime().spawn(async move {
            let mut streak: u32 = 0;
            let mut warned = false;
            loop {
                tokio::time::sleep(interval).await;
                if ping_session.is_closed() {
                    return;
                }
                // 应答等待上限取 1 个间隔：keepalive 应答只该花一个 RTT，
                // 等满一个间隔还没回音就已经说明链路有问题（旧值 2 个间隔让提示最晚到 60s 才出现）
                let pong = tokio::time::timeout(interval, ping_handle_inner.send_ping()).await;
                if matches!(pong, Ok(Ok(()))) && !ping_session.is_closed() {
                    if warned {
                        warned = false;
                        ping_session.emit_event(
                            "session_unstable",
                            &serde_json::json!({ "unstable": false }),
                        );
                    }
                    streak = 0;
                    continue;
                }
                streak += 1;
                if streak >= 2 && !warned {
                    warned = true;
                    ping_session.emit_event(
                        "session_unstable",
                        &serde_json::json!({ "unstable": true, "missed": streak }),
                    );
                }
                if streak >= max_miss {
                    ping_session.emit_closed_once("peer_closed", codes::PEER_CLOSED as u32, None);
                    ping_session.closed.store(true, std::sync::atomic::Ordering::SeqCst);
                    if let Some(state) = ping_session.sftp.lock().unwrap().as_ref() {
                        state.cancel_all();
                    }
                    return;
                }
            }
        });
        let pump = crate::ssh::runtime().spawn(async move {
            // 远端退出码（收到即视为远端主动结束，reason=normal）
            let mut last_exit: Option<u32> = None;
            loop {
                match read_half.wait().await {
                    Some(russh::ChannelMsg::Data { data }) => {
                        session.dispatch_bytes(&data);
                    }
                    Some(russh::ChannelMsg::ExtendedData { data, .. }) => {
                        session.dispatch_bytes(&data);
                    }
                    Some(russh::ChannelMsg::ExitStatus { exit_status }) => {
                        // 退出码只在远端主动结束时出现；记下来用于区分「正常登出」与「网络断开」
                        // （Swift 侧据此决定是否自动重连：normal 不重连）
                        last_exit = Some(exit_status);
                    }
                    Some(russh::ChannelMsg::ExitSignal { .. }) => {
                        // 信号结束（被 kill 等）不记退出码，按异常断开处理
                    }
                    Some(russh::ChannelMsg::Eof) | Some(russh::ChannelMsg::Close) | None => {
                        let reason = if last_exit.is_some() { "normal" } else { "peer_closed" };
                        session.emit_closed_once(reason, last_exit.unwrap_or(0), None);
                        session.closed.store(true, std::sync::atomic::Ordering::SeqCst);
                        break;
                    }
                    _ => {}
                }
            }
        });
        *self.ssh.lock().unwrap() = Some(SshTransport { write_half, handle: ping_handle, pump });
    }

    /// 注册数据回调；注册后补投缓冲数据（先发待发事件保证 opened 先行）
    pub fn set_data_cb(&self, cb: DataCallback, user: *mut c_void) {
        let buffered = {
            let mut st = self.state.lock().unwrap();
            st.data_cb = Some((cb, user));
            if st.overflowed {
                None
            } else {
                Some(st.buffer.drain())
            }
        };
        if let Some(data) = buffered
            && !data.is_empty()
            && !self.is_closed()
        {
            cb(user, data.as_ptr(), data.len());
        }
    }

    /// 注册事件回调；注册后补投待发事件
    pub fn set_event_cb(&self, cb: EventCallback, user: *mut c_void) {
        let pending: Vec<String> = {
            let mut st = self.state.lock().unwrap();
            st.event_cb = Some((cb, user));
            std::mem::take(&mut st.pending_events)
        };
        for json in pending {
            if self.is_closed() {
                break;
            }
            if let Ok(cstr) = std::ffi::CString::new(json) {
                let bytes = cstr.as_bytes_with_nul();
                cb(user, bytes.as_ptr() as *const c_char, bytes.len() - 1);
            }
        }
    }

    /// 向终端写入（键盘输入热路径）
    pub fn write(&self, bytes: &[u8]) -> Result<(), ScError> {
        if self.is_closed() {
            return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭"));
        }
        // SSH 分支
        {
            let ssh_guard = self.ssh.lock().unwrap();
            if let Some(ssh) = ssh_guard.as_ref() {
                let wh = &ssh.write_half;
                let data = bytes.to_vec();
                return crate::ssh::runtime()
                    .block_on(wh.data_bytes(data))
                    .map_err(|e| ScError::new(codes::LOCAL_IO, format!("SSH 写入失败: {e}")));
            }
        }
        // 本地 PTY 分支
        let mut guard = self.writer.lock().unwrap();
        if let Some(w) = guard.as_mut() {
            w.write_all(bytes)
                .and_then(|_| w.flush())
                .map_err(|e| ScError::new(codes::LOCAL_IO, format!("PTY 写入失败: {e}")))
        } else {
            Err(ScError::new(codes::PEER_CLOSED, "PTY 写端已回收"))
        }
    }

    /// 调整终端尺寸
    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), ScError> {
        {
            let ssh_guard = self.ssh.lock().unwrap();
            if let Some(ssh) = ssh_guard.as_ref() {
                let wh = &ssh.write_half;
                return crate::ssh::runtime()
                    .block_on(wh.window_change(cols as u32, rows as u32, 0, 0))
                    .map_err(|e| ScError::new(codes::LOCAL_IO, format!("SSH 尺寸调整失败: {e}")));
            }
        }
        let guard = self.master.lock().unwrap();
        if let Some(m) = guard.as_ref() {
            m.resize(PtySize { rows, cols, pixel_width: 0, pixel_height: 0 })
                .map_err(|e| ScError::new(codes::LOCAL_IO, format!("PTY 尺寸调整失败: {e}")))
        } else {
            Err(ScError::new(codes::PEER_CLOSED, "PTY 已回收"))
        }
    }

    /// 关闭会话：幂等；返回后保证回调静默
    pub fn close(&self) {
        if self.closed.swap(true, std::sync::atomic::Ordering::SeqCst) {
            return; // 已关闭，幂等返回
        }
        // SSH 分支：断开连接并等待泵任务退出
        // 隧道：取消全部（与 SFTP 任务同一生命周期语义）
        self.tunnels.cancel_all();
        // 遥测采样：置停（在途轮经 running 检查自然退出，不留 4s 尾巴）
        if let Some(state) = self.telemetry.lock().unwrap().as_ref() {
            state.stop();
        }
        // SFTP：先取消全部在途任务（任务将经 sftp_task_done 上报取消；
        // close 即取消是 4.2 契约：task_id 与会话生命周期绑定）
        if let Some(state) = self.sftp.lock().unwrap().as_ref() {
            state.cancel_all();
        }
        if let Some(ssh) = self.ssh.lock().unwrap().take() {
            ssh.pump.abort();
            crate::ssh::runtime().block_on(async {
                use russh::Disconnect;
                let _ = ssh.pump.await;
                let _ = ssh.handle.disconnect(Disconnect::ByApplication, "", "en").await;
            });
            return;
        }
        // 本地 PTY 分支
        if let Some(child) = self.child.lock().unwrap().as_mut() {
            let _ = child.kill();
        }
        *self.writer.lock().unwrap() = None;
        *self.master.lock().unwrap() = None;
        if let Some(handle) = self.pump.lock().unwrap().take() {
            let _ = handle.join();
        }
        if let Some(mut child) = self.child.lock().unwrap().take() {
            let _ = child.wait();
        }
    }

    /// 按远程监听端口反查 R 转发隧道（Handler 回连路由用）
    pub(crate) fn tunnel_for_remote_port(&self, port: u32) -> Option<Arc<crate::tunnel::TunnelState>> {
        self.tunnels.find_by_remote_port(port)
    }

    /// SSH 传输是否已挂接（测试轮询用）
    #[cfg(test)]
    pub(crate) fn ssh_ready(&self) -> bool {
        self.ssh.lock().unwrap().is_some()
    }

    /// 发送驱动桥接：推入协议应答字节（pump 侧调用）
    pub(crate) fn bridge_push(&self, bytes: &[u8]) {
        self.xfer_bridge.lock().unwrap().extend_from_slice(bytes);
    }

    /// 发送驱动桥接：取走并清空（发送线程调用）
    pub(crate) fn bridge_take(&self) -> Vec<u8> {
        std::mem::take(&mut self.xfer_bridge.lock().unwrap())
    }

    /// 断开通知只发一次（读泵/看门狗/溢出路径竞争时以先到者为准）
    pub(crate) fn emit_closed_once(&self, reason: &str, code: u32, message: Option<&str>) {
        if self
            .close_emitted
            .swap(true, std::sync::atomic::Ordering::SeqCst)
        {
            return;
        }
        let mut payload = serde_json::json!({ "reason": reason, "code": code });
        if let Some(message) = message {
            payload["message"] = serde_json::json!(message);
        }
        self.emit_event("session_closed", &payload);
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(std::sync::atomic::Ordering::SeqCst)
    }

    /// 测试辅助：待发事件快照（telemetry 单测断言用；生产勿调）
    #[cfg(test)]
    pub(crate) fn test_pending_events(&self) -> Vec<String> {
        self.state.lock().unwrap().pending_events.clone()
    }
    /// 交互挂起句柄（SSH 会话）
    pub(crate) fn pending_confirm(&self) -> Option<Arc<PendingConfirm>> {
        self.state.lock().unwrap().pending_confirm.clone()
    }

    /// host key 确认回流（C ABI 与 Windows host 共用）。
    pub fn confirm_host_key(&self, accept: bool, write_known_hosts: bool) -> Result<(), ScError> {
        let pending = self.pending_confirm().ok_or_else(|| {
            ScError::new(codes::ANSWER_WITHOUT_PROMPT, "会话无交互上下文")
        })?;
        let tx = pending.host_key_tx.lock().unwrap().take();
        let Some(tx) = tx else {
            return Err(ScError::new(
                codes::ANSWER_WITHOUT_PROMPT,
                "当前无待确认的 host key",
            ));
        };
        if accept
            && write_known_hosts
            && let Some(key) = pending.server_key.lock().unwrap().clone()
        {
            crate::ssh::known_hosts_append(
                &pending.host,
                pending.port,
                pending.known_hosts_path.as_deref(),
                &key,
            );
        }
        let _ = tx.send(accept);
        Ok(())
    }

    /// 键盘交互（2FA）应答回流（C ABI 与 Windows host 共用）。
    pub fn answer_interactive(&self, answers: Vec<String>) -> Result<(), ScError> {
        let pending = self.pending_confirm().ok_or_else(|| {
            ScError::new(codes::ANSWER_WITHOUT_PROMPT, "会话无交互上下文")
        })?;
        let tx = pending.answer_tx.lock().unwrap().take();
        let Some(tx) = tx else {
            return Err(ScError::new(
                codes::ANSWER_WITHOUT_PROMPT,
                "当前无待应答的认证提示",
            ));
        };
        let _ = tx.send(answers);
        Ok(())
    }

    /// 取消 SFTP 大任务（会话内 task_id）。
    pub fn sftp_cancel(&self, task_id: u64) -> Result<(), ScError> {
        let state = self.sftp.lock().unwrap();
        match state.as_ref() {
            Some(st) if st.cancel(task_id) => Ok(()),
            Some(_) => Err(ScError::new(codes::SFTP_CANCELLED, "任务不存在或已结束")),
            None => Err(ScError::new(codes::SFTP_NO_SESSION, "会话未初始化 SFTP")),
        }
    }

    /// 填充交互挂起句柄的主机信息（new_ssh 早期调用；经状态锁保证唯一引用可变）
    pub(crate) fn set_pending_host_info(&self, host: String, port: u16, path: Option<String>) {
        let mut st = self.state.lock().unwrap();
        if let Some(pc) = st.pending_confirm.as_mut().and_then(Arc::get_mut) {
            pc.host = host;
            pc.port = port;
            pc.known_hosts_path = path;
        }
    }

    /// 数据分发共用路径：先过 xfer 嗅探（协议字节被吞，回包直接写会话）
    pub(crate) fn dispatch_bytes(&self, bytes: &[u8]) {
        if self.is_closed() {
            return;
        }
        // M4c：嗅探窗口内检测 zmodem/trzsz 触发；激活后协议字节不再进终端
        let passthrough = crate::xfer::on_incoming(self, bytes);
        if passthrough.is_empty() && !self.xfer.lock().unwrap().sniff.is_empty() {
            // 已被嗅探消费（可能未触发也可能已激活）：仅在完全吞掉时短路
            // 未触发时 sniff 会积累并在后续透传（on_incoming Idle 分支处理）
        }
        let terminal_bytes: &[u8] = if passthrough.is_empty() {
            &[]
        } else {
            &passthrough
        };
        if terminal_bytes.is_empty() {
            return;
        }
        let bytes = terminal_bytes;
        let dispatch = {
            let mut st = self.state.lock().unwrap();
            match st.data_cb {
                Some(cb) if !self.is_closed() => Some(cb),
                _ => {
                    if !st.buffer.push(bytes) {
                        st.overflowed = true;
                    }
                    None
                }
            }
        };
        if let Some((cb, user)) = dispatch {
            // 回调约定：拷贝即返回，禁止重入、禁止解引用其它指针
            cb(user, bytes.as_ptr(), bytes.len());
        }
    }

    /// 本地 PTY 读泵主体
    fn run_pump(&self, mut reader: Box<dyn Read + Send>) {
        let mut chunk = [0u8; 8192];
        loop {
            if self.is_closed() {
                break;
            }
            let n = match reader.read(&mut chunk) {
                Ok(0) => break, // EOF：对端关闭
                Ok(n) => n,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            };
            let bytes = &chunk[..n];
            self.dispatch_bytes(bytes);
            if self.state.lock().unwrap().overflowed {
                self.finish_with_overflow();
                return;
            }
        }
        // 正常 EOF 或 close 触发退出（与看门狗竞争时只发一次）
        let reason = if self.state.lock().unwrap().overflowed { "buffer_overflow" } else { "peer_closed" };
        self.emit_closed_once(reason, 0, None);
    }

    /// 溢出路径：发 session_closed(buffer_overflow) 后结束
    fn finish_with_overflow(&self) {
        self.closed.store(true, std::sync::atomic::Ordering::SeqCst);
        self.emit_closed_once("buffer_overflow", codes::BUFFER_OVERFLOW as u32, None);
    }

    /// 投递事件：回调已注册则直发，否则入待发队列
    pub(crate) fn emit_event(&self, type_name: &str, payload: &serde_json::Value) {
        let envelope = serde_json::json!({
            // 信封版本（契约 2）：与 common/events.schema.json 同步
            // （2026-11-14 升 4：新增 telemetry_disks，session_closed 开始实际发 normal）
            "ver": 4,
            "type": type_name,
            "payload": payload,
        });
        let json = envelope.to_string();
        let direct: Option<(EventCallback, *mut c_void)> = {
            let st = self.state.lock().unwrap();
            match st.event_cb {
                // session_closed 豁免抑制：断开通知必须在关闭后仍可送达
                Some(cb) if !self.is_closed() || type_name == "session_closed" => Some(cb),
                _ => None,
            }
        };
        match direct {
            Some((cb, user)) => {
                if let Ok(cstr) = std::ffi::CString::new(json) {
                    let bytes = cstr.as_bytes_with_nul();
                    cb(user, bytes.as_ptr() as *const c_char, bytes.len() - 1);
                }
            }
            None => {
                self.state.lock().unwrap().pending_events.push(json);
            }
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.close();
    }
}
