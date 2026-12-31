//! 会话实现：本地 PTY（M0）与 SSH（M1）双传输。
//!
//! 契约对齐设计文档 3/4 章：
//! - 回调未注册期间数据进有界缓冲、事件进待发队列；注册后按「先事件后数据」补投
//! - close 幂等：回调门保证返回后静默；资源清理与自然终止分开记录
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
use std::sync::Weak;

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

/// 一次主机确认只使用发出提示的那一跳的地址、公钥和保存路径。
pub(crate) struct PendingHostKey {
    pub host: String,
    pub port: u16,
    pub known_hosts_path: Option<String>,
    pub key: russh::keys::PublicKey,
    pub tx: tokio::sync::oneshot::Sender<bool>,
}

pub(crate) struct PendingConfirm {
    pub host_key: Mutex<Option<PendingHostKey>>,
    pub answer_tx: Mutex<Option<tokio::sync::oneshot::Sender<Vec<String>>>>,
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
    write_half: Arc<russh::ChannelWriteHalf<russh::client::Msg>>,
    pub(crate) handle: std::sync::Arc<russh::client::Handle<SquallHandler>>,
    pump: tokio::task::JoinHandle<()>,
    watchdog: tokio::task::AbortHandle,
}

/// 会话对象；跨 FFI 句柄即 `*mut Session`
pub struct Session {
    state: Mutex<SessionState>,
    /// 仅用于 xfer 尾部疑似前缀延时回写等需要弱引用的后台任务。
    pub(crate) self_weak: Mutex<Weak<Session>>,
    /// 与关闭共享的回调门；回调在状态锁外执行，关闭等待已进入的回调退出。
    callbacks: Mutex<()>,
    callbacks_stopped: std::sync::atomic::AtomicBool,
    cleanup: Mutex<bool>,
    pub(crate) stopping: tokio::sync::watch::Sender<bool>,
    pub(crate) prompting: tokio::sync::watch::Sender<bool>,
    // 本地 PTY 传输
    writer: Mutex<Option<Box<dyn Write + Send>>>,
    master: Mutex<Option<Box<dyn MasterPty + Send>>>,
    child: Mutex<Option<Box<dyn Child + Send + Sync>>>,
    pub(crate) closed: std::sync::atomic::AtomicBool,
    /// session_closed 是否已发过：读泵、保活看门狗、溢出路径可能同时发现断开，
    /// 只允许第一条生效（否则 UI 会收到两次断开，重连计数被打乱）
    close_emitted: std::sync::atomic::AtomicBool,
    /// 本地 PTY 读泵线程句柄（关闭传输后退出，避免从读泵自身 join）
    pump: Mutex<Option<std::thread::JoinHandle<()>>>,
    // SSH 传输
    pub(crate) ssh: Mutex<Option<SshTransport>>,
    #[cfg(test)]
    pub(crate) ssh_eof_received: tokio::sync::Notify,
    // SFTP 子系统（懒初始化；close 时取消全部任务）
    pub(crate) sftp: Mutex<Option<Arc<crate::sftp::SftpState>>>,
    // 隧道注册表（close 时取消全部隧道）
    pub(crate) tunnels: crate::tunnel::TunnelRegistry,
    // 字节流嗅探改道（M4：zmodem/trzsz）
    pub(crate) xfer: Mutex<crate::xfer::XferState>,
    /// 发送驱动写入与中止序列串行，避免旧尾包越过取消边界。
    pub(crate) xfer_writes: Mutex<()>,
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
        let session = Arc::new(Session {
            self_weak: Mutex::new(Weak::new()),
            callbacks: Mutex::new(()),
            callbacks_stopped: std::sync::atomic::AtomicBool::new(false),
            cleanup: Mutex::new(false),
            stopping: tokio::sync::watch::channel(false).0,
            prompting: tokio::sync::watch::channel(false).0,
            state: Mutex::new(SessionState {
                data_cb: None,
                event_cb: None,
                pending_events: Vec::new(),
                buffer: BoundedBuffer::new(BoundedBuffer::DEFAULT_CAP),
                overflowed: false,
                pending_confirm: Some(Arc::new(PendingConfirm {
                    host_key: Mutex::new(None),
                    answer_tx: Mutex::new(None),
                })),
            }),
            writer: Mutex::new(None),
            master: Mutex::new(None),
            child: Mutex::new(None),
            closed: std::sync::atomic::AtomicBool::new(false),
            close_emitted: std::sync::atomic::AtomicBool::new(false),
            pump: Mutex::new(None),
            ssh: Mutex::new(None),
            #[cfg(test)]
            ssh_eof_received: tokio::sync::Notify::new(),
            sftp: Mutex::new(None),
            tunnels: crate::tunnel::TunnelRegistry::new(),
            xfer: Mutex::new(crate::xfer::XferState::new()),
            xfer_writes: Mutex::new(()),
            telemetry: Mutex::new(None),
        });
        *session.self_weak.lock().unwrap() = Arc::downgrade(&session);
        session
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
        let cleanup = session.cleanup.lock().unwrap();
        let handle = std::thread::Builder::new()
            .name("squall-pty-pump".into())
            .spawn(move || pump_session.run_pump(reader))
            .map_err(|e| ScError::new(codes::PTY_SPAWN_FAILED, format!("启动读泵线程失败: {e}")))?;
        *session.pump.lock().unwrap() = Some(handle);
        drop(cleanup);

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
        // 挂接和清理在同一临界区，关闭后晚成功不能重新挂入传输。
        let cleaned = self.cleanup.lock().unwrap();
        if *cleaned || self.is_closed() {
            crate::ssh::runtime().spawn(async move {
                let _ = tokio::time::timeout(
                    std::time::Duration::from_secs(1),
                    handle.disconnect(russh::Disconnect::ByApplication, "", "en"),
                ).await;
            });
            return;
        }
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
        let watchdog = crate::ssh::runtime().spawn(async move {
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
                    ping_session.mark_closed();
                    ping_session.emit_closed_once("peer_closed", codes::PEER_CLOSED as u32, None);
                    return;
                }
            }
        });
        // 读泵可能立即收到握手，首次回包须等写端登记完成。
        let mut transport = self.ssh.lock().unwrap();
        let pump = crate::ssh::runtime().spawn(async move {
            use russh::ChannelMsg;
            use tokio::time::{Duration, Instant, sleep_until};

            let mut last_exit = None;
            let mut exit_deadline = None;
            loop {
                let message = if let Some(deadline) = exit_deadline {
                    tokio::select! {
                        biased;
                        _ = sleep_until(deadline) => break,
                        message = read_half.wait() => message,
                    }
                } else {
                    read_half.wait().await
                };
                match message {
                    Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                        session.dispatch_bytes_async(&data).await;
                    }
                    Some(ChannelMsg::ExitStatus { exit_status }) => {
                        // 退出码可能先于最后一段输出到达，等输出结束后再清理。
                        last_exit = Some(exit_status);
                        if exit_deadline.is_some() {
                            break;
                        }
                    }
                    Some(ChannelMsg::Eof) => {
                        if last_exit.is_some() {
                            break;
                        }
                        // EOF 只结束输出，退出码仍可随后到达。重复 EOF 不延长等待。
                        exit_deadline.get_or_insert_with(|| Instant::now() + Duration::from_secs(3));
                        #[cfg(test)]
                        session.ssh_eof_received.notify_one();
                    }
                    Some(ChannelMsg::Close) | None => break,
                    _ => {}
                }
            }
            // 信号终止、断流或超时且没有退出码时，沿用异常断线策略。
            let reason = if last_exit.is_some() { "normal" } else { "peer_closed" };
            session.flush_pending_suffix();
            session.mark_closed();
            session.emit_closed_once(reason, last_exit.unwrap_or(0), None);
        });
        *transport = Some(SshTransport {
            write_half: Arc::new(write_half), handle: ping_handle, pump, watchdog: watchdog.abort_handle(),
        });
    }

    /// 注册数据回调；注册后补投缓冲数据（先发待发事件保证 opened 先行）
    pub fn set_data_cb(&self, cb: DataCallback, user: *mut c_void) {
        let buffered = {
            let mut st = self.state.lock().unwrap();
            if self.callbacks_stopped.load(std::sync::atomic::Ordering::SeqCst) {
                return;
            }
            st.data_cb = Some((cb, user));
            if st.overflowed {
                None
            } else {
                Some(st.buffer.drain())
            }
        };
        let _callback = self.callbacks.lock().unwrap();
        if self.callbacks_stopped.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        if let Some(data) = buffered
            && !data.is_empty()
        {
            cb(user, data.as_ptr(), data.len());
        }
    }

    /// 注册事件回调；注册后补投待发事件
    pub fn set_event_cb(&self, cb: EventCallback, user: *mut c_void) {
        let _callback = self.callbacks.lock().unwrap();
        if self.callbacks_stopped.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        let pending: Vec<String> = {
            let mut st = self.state.lock().unwrap();
            st.event_cb = Some((cb, user));
            std::mem::take(&mut st.pending_events)
        };
        for json in pending {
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

    /// 异步写回（SSH 读泵等已在 Tokio 运行时内的路径使用；不得嵌套 block_on）。
    /// 先克隆写入端再释放锁，多个调用方共享同一通道写端时由 russh 内部保序。
    pub(crate) async fn write_async(&self, bytes: &[u8]) -> Result<(), ScError> {
        if self.is_closed() {
            return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭"));
        }
        let write_half = {
            let ssh_guard = self.ssh.lock().unwrap();
            ssh_guard.as_ref().map(|ssh| Arc::clone(&ssh.write_half))
        };
        if let Some(write_half) = write_half {
            return write_half
                .data_bytes(bytes.to_vec())
                .await
                .map_err(|e| ScError::new(codes::LOCAL_IO, format!("SSH 写入失败: {e}")));
        }
        Err(ScError::new(codes::PEER_CLOSED, "SSH 写端已回收"))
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
        {
            let _callback = self.callbacks.lock().unwrap();
            self.callbacks_stopped.store(true, std::sync::atomic::Ordering::SeqCst);
            let mut st = self.state.lock().unwrap();
            st.data_cb = None;
            st.event_cb = None;
            st.pending_events.clear();
            st.buffer.drain();
        }
        self.mark_closed();
    }

    /// 不可用与清理完成分别记录；自然结束也走清理，且不等待当前读泵自身。
    pub(crate) fn mark_closed(&self) {
        self.closed.store(true, std::sync::atomic::Ordering::SeqCst);
        // 读泵结束后不会再有应答，释放发送通道，唤醒仍持有待发文件的驱动。
        {
            let mut state = self.xfer.lock().unwrap();
            state.mode = crate::xfer::XferMode::Idle;
            state.sniff.clear();
        }
        self.stopping.send_replace(true);
        self.cancel_prompts();
        let mut cleaned = self.cleanup.lock().unwrap();
        if *cleaned {
            return;
        }
        *cleaned = true;
        // SSH 分支：断开连接并停止泵任务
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
            ssh.watchdog.abort();
            ssh.pump.abort();
            crate::ssh::runtime().spawn(async move {
                let _ = tokio::time::timeout(
                    std::time::Duration::from_secs(1),
                    ssh.handle.disconnect(russh::Disconnect::ByApplication, "", "en"),
                ).await;
            });
            return;
        }
        // 本地 PTY 分支
        if let Some(child) = self.child.lock().unwrap().as_mut() {
            let _ = child.kill();
        }
        *self.writer.lock().unwrap() = None;
        *self.master.lock().unwrap() = None;
        // 不 join：自然结束可能从本线程进入；回调门已保证显式关闭的静默边界。
        self.pump.lock().unwrap().take();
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

    /// 断开通知只发一次（读泵/看门狗/溢出路径竞争时以先到者为准）
    pub(crate) fn emit_closed_once(&self, reason: &str, code: u32, message: Option<&str>) {
        self.emit_closed_once_with_diagnostic(reason, code, message, None);
    }

    /// 正式 SSH 建连失败时附带第 5 版诊断；其余断开路径保持原载荷。
    pub(crate) fn emit_closed_once_with_diagnostic(
        &self,
        reason: &str,
        code: u32,
        message: Option<&str>,
        diagnostic: Option<&crate::diagnostic::Diagnostic>,
    ) {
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
        if reason == "error"
            && let Some(diagnostic) = diagnostic
        {
            payload["diagnostic"] = diagnostic.to_json();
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
    /// 提示登记与取消共用状态锁，russh 独立处理器晚到时也不会留下等待者。
    pub(crate) fn register_host_prompt(&self, prompt: PendingHostKey) -> bool {
        let st = self.state.lock().unwrap();
        if self.is_closed() { return false; }
        let Some(pending) = st.pending_confirm.as_ref() else { return false; };
        *pending.host_key.lock().unwrap() = Some(prompt);
        self.prompting.send_replace(true);
        true
    }

    pub(crate) fn register_auth_prompt(
        &self,
        tx: tokio::sync::oneshot::Sender<Vec<String>>,
    ) -> bool {
        let st = self.state.lock().unwrap();
        if self.is_closed() { return false; }
        let Some(pending) = st.pending_confirm.as_ref() else { return false; };
        *pending.answer_tx.lock().unwrap() = Some(tx);
        self.prompting.send_replace(true);
        true
    }

    fn cancel_prompts(&self) {
        let st = self.state.lock().unwrap();
        if let Some(pending) = st.pending_confirm.as_ref() {
            pending.host_key.lock().unwrap().take();
            pending.answer_tx.lock().unwrap().take();
        }
        self.prompting.send_replace(false);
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
        let prompt = pending.host_key.lock().unwrap().take().ok_or_else(|| {
            ScError::new(codes::ANSWER_WITHOUT_PROMPT, "当前无待确认的主机密钥")
        })?;
        let saved = if accept && write_known_hosts {
            crate::ssh::known_hosts_append(&prompt.host, prompt.port, prompt.known_hosts_path.as_deref(), &prompt.key)
        } else {
            Ok(())
        };
        // 保存失败仍按用户选择接受本次连接，写入结果单独反馈给界面。
        let _ = prompt.tx.send(accept);
        saved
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

    /// 数据分发共用路径：先过 xfer 嗅探，状态机锁外执行回包与通知。
    pub(crate) fn dispatch_bytes(&self, bytes: &[u8]) {
        if self.is_closed() {
            return;
        }
        let ops = crate::xfer::on_incoming(self, bytes);
        crate::xfer::apply_ops_sync(self, ops);
    }

    /// SSH 读泵专用的异步分发：回包按序 await，避免在 Tokio 任务内 block_on。
    pub(crate) async fn dispatch_bytes_async(&self, bytes: &[u8]) {
        if self.is_closed() {
            return;
        }
        let ops = crate::xfer::on_incoming(self, bytes);
        crate::xfer::apply_ops_async(self, ops).await;
    }

    /// 把终端字节交给数据回调；未注册时进入有界缓冲（调用方不得持有 xfer 锁）。
    pub(crate) fn deliver_terminal(&self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        let _callback = self.callbacks.lock().unwrap();
        self.deliver_terminal_locked(bytes);
    }

    /// 调用方已持有 callbacks 锁（用于关闭屏障与嗅探延时回写排序）。
    fn deliver_terminal_locked(&self, bytes: &[u8]) {
        if self.callbacks_stopped.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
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
            // 安全：调用方保证 user_data 存活到回调返回，回调内只读本次字节。
            cb(user, bytes.as_ptr(), bytes.len());
        }
    }

    /// 自然结束时不再等待下一块，先把未匹配的末尾字节交还终端。
    fn flush_pending_suffix(&self) {
        let generation = self.xfer.lock().unwrap().sniff_gen;
        self.flush_stale_suffix(generation);
    }

    /// 嗅探尾部疑似前缀在无后续输入时的延时透传；回调门保证关闭后静默与顺序。
    pub(crate) fn flush_stale_suffix(&self, generation: u64) {
        let _callback = self.callbacks.lock().unwrap();
        if self.callbacks_stopped.load(std::sync::atomic::Ordering::SeqCst) || self.is_closed() {
            return;
        }
        let data = {
            let mut state = self.xfer.lock().unwrap();
            if state.sniff_gen != generation
                || state.sniff.is_empty()
                || !matches!(state.mode, crate::xfer::XferMode::Idle)
            {
                return;
            }
            state.sniff_gen = state.sniff_gen.wrapping_add(1);
            std::mem::take(&mut state.sniff)
        };
        self.deliver_terminal_locked(&data);
    }

    /// 测试专用：把本地写端替换为可控替身（不接触真实 PTY/个人目录）。
    #[cfg(test)]
    pub(crate) fn install_test_writer(&self, writer: Box<dyn Write + Send>) {
        *self.writer.lock().unwrap() = Some(writer);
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
                // 溢出也要先关闭读端，避免子进程等待读取剩余输出。
                drop(reader);
                self.finish_with_overflow();
                return;
            }
        }
        // 关闭线程可能持有清理锁等待子进程退出。读泵停止读取后，先释放主端副本再竞争该锁。
        drop(reader);
        // 正常 EOF 或 close 触发退出（与看门狗竞争时只发一次）
        self.flush_pending_suffix();
        let reason = if self.state.lock().unwrap().overflowed { "buffer_overflow" } else { "peer_closed" };
        self.mark_closed();
        self.emit_closed_once(reason, 0, None);
    }

    /// 溢出路径：发 session_closed(buffer_overflow) 后结束
    fn finish_with_overflow(&self) {
        self.mark_closed();
        self.emit_closed_once("buffer_overflow", codes::BUFFER_OVERFLOW as u32, None);
    }

    /// 投递事件：回调已注册则直发，否则入待发队列
    pub(crate) fn emit_event(&self, type_name: &str, payload: &serde_json::Value) {
        // 信封版本（契约 2）：与 common/events.schema.json 同步，v5 起与测试通道共用构造
        let envelope = crate::diagnostic::event_envelope(type_name, payload.clone());
        let json = envelope.to_string();
        let _callback = self.callbacks.lock().unwrap();
        if self.callbacks_stopped.load(std::sync::atomic::Ordering::SeqCst)
            || (self.is_closed() && type_name != "session_closed")
        {
            return;
        }
        let direct = {
            let mut st = self.state.lock().unwrap();
            match st.event_cb {
                Some(cb) => Some(cb),
                None => {
                    st.pending_events.push(json.clone());
                    None
                }
            }
        };
        if let Some((cb, user)) = direct
            && let Ok(cstr) = std::ffi::CString::new(json)
        {
            let bytes = cstr.as_bytes_with_nul();
            cb(user, bytes.as_ptr() as *const c_char, bytes.len() - 1);
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.close();
    }
}

#[cfg(test)]
mod lifecycle_tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    extern "C" fn capture(user: *mut c_void, json: *const c_char, len: usize) {
        // 安全：测试持有捕获器直到关闭返回，JSON 仅在本回调内读取。
        let events = unsafe { &*(user as *const Mutex<Vec<serde_json::Value>>) };
        let bytes = unsafe { std::slice::from_raw_parts(json.cast::<u8>(), len) };
        if let Ok(value) = serde_json::from_slice(bytes) {
            events.lock().unwrap().push(value);
        }
    }

    #[test]
    fn 自然失败注册前后及并发注册均只投递一次() {
        for mode in 0..3 {
            for _ in 0..100 {
                let session = Session::new_shell_state(80, 24);
                let events = Mutex::new(Vec::<serde_json::Value>::new());
                let user = &events as *const _ as *mut c_void;
                let fail = || {
                    session.mark_closed();
                    session.emit_closed_once("error", codes::CONNECT_FAILED as u32, Some("测试失败"));
                    session.emit_closed_once("peer_closed", 0, None);
                };
                match mode {
                    0 => { fail(); session.set_event_cb(capture, user); }
                    1 => { session.set_event_cb(capture, user); fail(); }
                    _ => std::thread::scope(|scope| {
                        let thread = scope.spawn(fail);
                        session.set_event_cb(capture, user);
                        thread.join().unwrap();
                    }),
                }
                let captured = events.lock().unwrap();
                assert_eq!(captured.len(), 1);
                assert_eq!(captured[0]["payload"]["code"], codes::CONNECT_FAILED);
                drop(captured);
                session.close();
                assert!(*session.cleanup.lock().unwrap());
            }
        }
    }

    #[test]
    fn 读泵先释放读端再清理且终态正确() {
        use std::io::{Cursor, Read};
        struct NotifyReader {
            inner: Cursor<Vec<u8>>,
            dropped: std::sync::mpsc::Sender<()>,
        }
        impl Read for NotifyReader {
            fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
                self.inner.read(buf)
            }
        }
        impl Drop for NotifyReader {
            fn drop(&mut self) {
                let _ = self.dropped.send(());
            }
        }

        let cases: [(&[u8], Option<usize>, &str, u32); 2] = [
            (&b""[..], None, "peer_closed", 0),
            (&b"hello overflow"[..], Some(1), "buffer_overflow", codes::BUFFER_OVERFLOW as u32),
        ];
        for (input, cap, reason, code) in cases {
            let session = Session::new_shell_state(80, 24);
            if let Some(cap) = cap {
                session.state.lock().unwrap().buffer = crate::ringbuf::BoundedBuffer::new(cap);
            }
            let (drop_tx, drop_rx) = std::sync::mpsc::channel();
            let reader = Box::new(NotifyReader { inner: Cursor::new(input.to_vec()), dropped: drop_tx });
            let cleanup = session.cleanup.lock().unwrap();
            let pump_session = Arc::clone(&session);
            let pump = std::thread::spawn(move || pump_session.run_pump(reader));
            let dropped_while_locked = drop_rx.recv_timeout(Duration::from_secs(1)).is_ok();
            drop(cleanup);
            pump.join().unwrap();
            assert!(dropped_while_locked, "读端须在清理锁释放前 Drop: {reason}");
            let closed: Vec<serde_json::Value> = session
                .test_pending_events()
                .iter()
                .filter_map(|raw| serde_json::from_str::<serde_json::Value>(raw).ok())
                .filter(|event| event["type"] == "session_closed")
                .collect();
            assert_eq!(closed.len(), 1, "{reason}");
            assert_eq!(closed[0]["payload"]["reason"], reason);
            assert_eq!(closed[0]["payload"]["code"], code);
        }
    }

    #[cfg(unix)]
    #[test]
    fn 本地自然退出清理资源且晚注册仍能收到积压() {
        let cfg: SessionConfig = serde_json::from_value(serde_json::json!({
            "kind": "local", "command": "/bin/sh",
            "args": ["-c", "printf isolated-local-output"],
            "cwd": std::env::temp_dir(),
            "env": [["HOME", std::env::temp_dir().to_str().unwrap()], ["ENV", "/dev/null"], ["BASH_ENV", "/dev/null"]],
        })).unwrap();
        let session = Session::new_local(&cfg).unwrap();
        let start = std::time::Instant::now();
        while !session.test_pending_events().iter().any(|e| e.contains("session_closed")) {
            assert!(start.elapsed() < Duration::from_secs(3));
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(*session.cleanup.lock().unwrap());
        assert!(session.child.lock().unwrap().is_none());
        assert!(session.master.lock().unwrap().is_none());
        assert!(session.writer.lock().unwrap().is_none());
        assert!(session.pump.lock().unwrap().is_none());
        extern "C" fn data(user: *mut c_void, bytes: *const u8, len: usize) {
            // 安全：捕获器活到关闭返回，数据仅在回调期间复制。
            let output = unsafe { &*(user as *const Mutex<Vec<u8>>) };
            let bytes = unsafe { std::slice::from_raw_parts(bytes, len) };
            output.lock().unwrap().extend_from_slice(bytes);
        }
        let output = Mutex::new(Vec::<u8>::new());
        let events = Mutex::new(Vec::<serde_json::Value>::new());
        session.set_event_cb(capture, &events as *const _ as *mut c_void);
        session.set_data_cb(data, &output as *const _ as *mut c_void);
        assert_eq!(*output.lock().unwrap(), b"isolated-local-output");
        assert_eq!(events.lock().unwrap().iter().filter(|e| e["type"] == "session_closed").count(), 1);
        session.close();
        session.close();
    }

    #[test]
    fn 自然结束后显式关闭不补投且拒绝迟到注册() {
        let session = Session::new_shell_state(80, 24);
        session.emit_closed_once("normal", 0, None);
        session.mark_closed();
        session.close();
        session.close();
        // 故意传无效上下文：关闭后任何回调都不能解引用它。
        session.set_event_cb(capture, std::ptr::null_mut());
        session.emit_event("session_closed", &serde_json::json!({}));
        assert!(session.test_pending_events().is_empty());
        assert!(session.state.lock().unwrap().event_cb.is_none());
    }

    #[tokio::test]
    async fn 关闭取消两类提示且独立处理器不能晚注册() {
        let session = Session::new_shell_state(80, 24);
        let (auth_tx, auth_rx) = tokio::sync::oneshot::channel();
        assert!(session.register_auth_prompt(auth_tx));
        let (host_tx, host_rx) = tokio::sync::oneshot::channel();
        assert!(session.register_host_prompt(crate::ssh::lifecycle_tests::test_host_prompt(host_tx)));
        session.close();
        assert!(auth_rx.await.is_err());
        assert!(host_rx.await.is_err());
        let (late_tx, late_rx) = tokio::sync::oneshot::channel();
        assert!(!session.register_auth_prompt(late_tx));
        assert!(late_rx.await.is_err());
        assert_eq!(session.answer_interactive(vec!["迟到回答".into()]).unwrap_err().code, codes::ANSWER_WITHOUT_PROMPT);
        assert_eq!(session.confirm_host_key(true, false).unwrap_err().code, codes::ANSWER_WITHOUT_PROMPT);
    }

    struct InFlight {
        entered: std::sync::mpsc::Sender<()>,
        release: Mutex<std::sync::mpsc::Receiver<()>>,
        calls: AtomicUsize,
    }

    extern "C" fn blocked_event(user: *mut c_void, _: *const c_char, _: usize) {
        // 安全：测试拥有上下文，关闭返回前不释放；阻塞仅用于验证关闭屏障。
        let state = unsafe { &*(user as *const InFlight) };
        state.calls.fetch_add(1, Ordering::SeqCst);
        let _ = state.entered.send(());
        let _ = state.release.lock().unwrap().recv_timeout(Duration::from_secs(3));
    }

    fn check_callback_barrier(data: bool) {
        let session = Session::new_shell_state(80, 24);
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let state = Box::new(InFlight {
            entered: entered_tx, release: Mutex::new(release_rx), calls: AtomicUsize::new(0),
        });
        extern "C" fn blocked_data(user: *mut c_void, _: *const u8, len: usize) {
            blocked_event(user, std::ptr::null(), len);
        }
        let user = &*state as *const _ as *mut c_void;
        if data { session.set_data_cb(blocked_data, user); }
        else { session.set_event_cb(blocked_event, user); }
        let emitter = Arc::clone(&session);
        let emit = std::thread::spawn(move || {
            if data { emitter.dispatch_bytes(b"test"); }
            else { emitter.emit_event("session_opened", &serde_json::json!({})); }
        });
        entered_rx.recv_timeout(Duration::from_secs(3)).unwrap();
        let closer = Arc::clone(&session);
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let close = std::thread::spawn(move || { closer.close(); done_tx.send(()).unwrap(); });
        assert!(done_rx.recv_timeout(Duration::from_millis(30)).is_err());
        release_tx.send(()).unwrap();
        done_rx.recv_timeout(Duration::from_secs(3)).unwrap();
        close.join().unwrap();
        emit.join().unwrap();
        assert_eq!(state.calls.load(Ordering::SeqCst), 1);
        drop(state);
        session.emit_closed_once("error", 3002, None);
        session.dispatch_bytes(b"late");
        session.close();
    }

    #[test]
    fn 关闭等待在途事件回调并允许立即释放上下文() {
        check_callback_barrier(false);
    }

    #[test]
    fn 关闭等待在途数据回调并允许立即释放上下文() {
        check_callback_barrier(true);
    }
}
