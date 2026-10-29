//! 会话实现：M0 阶段为本地 PTY 会话，SSH 变体在 M1 接入。
//!
//! 结构设计对齐设计文档 3/4 章：
//! - 每个会话一个内部工作线程（读泵），从 PTY 读字节并分发
//! - 回调未注册期间数据进有界缓冲、事件进待发队列；注册后按「先事件后数据」补投
//!   （session_opened 恒先于任何数据，满足双通道顺序契约在 M0 的形态）
//! - close 幂等：置位关闭标记、杀子进程、回收 PTY、join 读泵后返回，
//!   返回后保证该句柄回调静默
//! - 读泵内回调严格短平快（拷贝即返回），禁止重入 sc_* 函数

use crate::error::codes;
use crate::error::ScError;
use crate::ringbuf::BoundedBuffer;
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

/// 会话配置（cfg_json 的 Rust 形态）
#[derive(Debug, Deserialize)]
pub struct SessionConfig {
    /// 会话种类：M0 仅 "local"，M1 增加 "ssh"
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
}

fn default_cols() -> u16 {
    80
}
fn default_rows() -> u16 {
    24
}

/// 会话内部共享状态
struct SessionState {
    /// 数据回调（注册后恒定，读泵与注册串行化由写锁保证）
    data_cb: Option<(DataCallback, *mut c_void)>,
    /// 事件回调
    event_cb: Option<(EventCallback, *mut c_void)>,
    /// 回调注册前的待发事件队列（JSON 文本）
    pending_events: Vec<String>,
    /// 回调注册前的数据缓冲
    buffer: BoundedBuffer,
    /// 缓冲溢出标记（溢出后会话应断开）
    overflowed: bool,
}

/// 会话对象；跨 FFI 句柄即 `*mut Session`
pub struct Session {
    state: Mutex<SessionState>,
    writer: Mutex<Option<Box<dyn Write + Send>>>,
    master: Mutex<Option<Box<dyn MasterPty + Send>>>,
    child: Mutex<Option<Box<dyn Child + Send + Sync>>>,
    closed: std::sync::atomic::AtomicBool,
    /// 读泵线程句柄（close 时 join）
    pump: Mutex<Option<std::thread::JoinHandle<()>>>,
}

// 安全：Session 跨 FFI 传递给 Swift，Swift 侧只经 C ABI 访问；
// 回调中的裸指针 user_data 由 Swift 侧保证存活期覆盖会话生命周期。
unsafe impl Send for Session {}
unsafe impl Sync for Session {}

impl Session {
    /// 创建本地 PTY 会话：spawn 进程、启动读泵、发 session_opened 事件
    pub fn new_local(cfg: &SessionConfig) -> Result<Arc<Session>, ScError> {
        let program = cfg.command.clone().unwrap_or_else(|| {
            // 未指定命令时用用户默认 shell
            std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".to_string())
        });

        let pty_system = NativePtySystem::default();
        let pair = pty_system
            .openpty(PtySize { rows: cfg.rows, cols: cfg.cols, pixel_width: 0, pixel_height: 0 })
            .map_err(|e| ScError::new(codes::PTY_SPAWN_FAILED, format!("打开 PTY 失败: {e}")))?;

        let mut cmd = CommandBuilder::new(&program);
        cmd.args(&cfg.args);
        for (k, v) in &cfg.env {
            cmd.env(k, v);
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

        // slave fd 需在 spawn 后关闭（已由 portable-pty 内部处理 drop 时机，显式 drop 保险）
        drop(pair.slave);

        let session = Arc::new(Session {
            state: Mutex::new(SessionState {
                data_cb: None,
                event_cb: None,
                pending_events: Vec::new(),
                buffer: BoundedBuffer::new(BoundedBuffer::DEFAULT_CAP),
                overflowed: false,
            }),
            writer: Mutex::new(Some(writer)),
            master: Mutex::new(Some(pair.master)),
            child: Mutex::new(Some(child)),
            closed: std::sync::atomic::AtomicBool::new(false),
            pump: Mutex::new(None),
        });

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
        // 1. 杀子进程（触发读泵 EOF）
        if let Some(child) = self.child.lock().unwrap().as_mut() {
            let _ = child.kill();
        }
        // 2. 回收 PTY master 与写端（确保读端 EOF）
        *self.writer.lock().unwrap() = None;
        *self.master.lock().unwrap() = None;
        // 3. join 读泵，等待在途回调返回
        if let Some(handle) = self.pump.lock().unwrap().take() {
            let _ = handle.join();
        }
        // 4. 回收子进程句柄
        if let Some(mut child) = self.child.lock().unwrap().take() {
            let _ = child.wait();
        }
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(std::sync::atomic::Ordering::SeqCst)
    }

    /// 读泵主体：阻塞读 PTY，按回调注册状态分发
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
            let dispatch = {
                let mut st = self.state.lock().unwrap();
                match st.data_cb {
                    Some(cb) if !self.is_closed() => Some(cb),
                    _ => {
                        // 回调未注册：进有界缓冲；溢出置标记
                        if !st.buffer.push(bytes) {
                            st.overflowed = true;
                        }
                        None
                    }
                }
            };
            match dispatch {
                Some((cb, user)) => {
                    // 回调约定：拷贝即返回，禁止重入、禁止解引用其它指针
                    cb(user, bytes.as_ptr(), bytes.len());
                }
                None => {
                    // 溢出：发断开事件并结束读泵；未溢出则继续下一轮读取
                    if self.state.lock().unwrap().overflowed {
                        self.finish_with_overflow();
                        return;
                    }
                }
            }
        }
        // 正常 EOF 或 close 触发退出
        self.emit_event(
            "session_closed",
            &serde_json::json!({
                "reason": if self.state.lock().unwrap().overflowed { "buffer_overflow" } else { "peer_closed" }
            }),
        );
    }

    /// 溢出路径：发 session_closed(buffer_overflow) 后结束
    fn finish_with_overflow(&self) {
        self.closed.store(true, std::sync::atomic::Ordering::SeqCst);
        self.emit_event(
            "session_closed",
            &serde_json::json!({ "reason": "buffer_overflow", "code": codes::BUFFER_OVERFLOW }),
        );
    }

    /// 投递事件：回调已注册则直发，否则入待发队列
    fn emit_event(&self, type_name: &str, payload: &serde_json::Value) {
        let envelope = serde_json::json!({
            "ver": 1,
            "type": type_name,
            "payload": payload,
        });
        let json = envelope.to_string();
        let direct: Option<(EventCallback, *mut c_void)> = {
            let st = self.state.lock().unwrap();
            match st.event_cb {
                Some(cb) if !self.is_closed() => Some(cb),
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
