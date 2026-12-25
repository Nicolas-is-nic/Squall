//! Windows 前端的最小会话适配层。
//!
//! Phase 0 只接本地 PTY：数据批量投递、写入串行化、关闭幂等。
//! SSH/SFTP/隧道后续接核心 host 适配层，界面命令不变。

use squall_core::error::codes;
use squall_core::error::ScError;
use squall_core::session::Session;
use squall_core::session::SessionConfig;
use std::collections::HashMap;
use std::ffi::c_void;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::sync::mpsc::Receiver;
use std::sync::mpsc::Sender;
use std::sync::Arc;
use std::sync::Mutex;
use std::thread;
use std::time::Duration;
use tauri::ipc::Channel;
use tauri::ipc::InvokeResponseBody;
use tauri::AppHandle;
use tauri::Emitter;

const FLUSH_INTERVAL: Duration = Duration::from_millis(8);
const FLUSH_BYTES: usize = 64 * 1024;

/// 会话注册表：每个会话一条写线程、一条数据泵。
pub struct SessionHub {
    inner: Mutex<HashMap<u64, Arc<SessionEntry>>>,
    next_id: AtomicU64,
}

struct SessionEntry {
    session: Arc<Session>,
    writer: Sender<WriterCmd>,
    // 两个回调借用堆内地址。写线程持有条目，直到核心关闭并等待在途回调退出。
    data_ctx: Box<DataCtx>,
    event_ctx: Box<EventCtx>,
}

enum WriterCmd {
    Data(Vec<u8>),
    Resize(u16, u16),
    Close,
}

struct DataCtx {
    tx: Sender<Vec<u8>>,
}

struct EventCtx {
    app: AppHandle,
    session_id: u64,
    client_key: String,
}

#[derive(Clone, serde::Serialize)]
struct EventPayload {
    session_id: u64,
    client_key: String,
    event: String,
}

#[cfg(any(windows, test))]
fn windows_shell_args(shell: &str) -> Vec<String> {
    let name = shell.rsplit(['\\', '/']).next().unwrap_or_default();
    if name.eq_ignore_ascii_case("cmd") || name.eq_ignore_ascii_case("cmd.exe") {
        vec!["/K".into(), "chcp 65001>nul".into()]
    } else {
        Vec::new()
    }
}

#[test]
fn 仅命令提示符使用代码页启动参数() {
    for shell in ["cmd", "cmd.exe", r"C:\Windows\System32\CMD.EXE", "C:/Windows/cmd.exe"] {
        assert_eq!(windows_shell_args(shell), ["/K", "chcp 65001>nul"]);
    }
    for shell in ["powershell.exe", "pwsh", "mycmd.exe", r"D:\应用\终端.exe"] {
        assert!(windows_shell_args(shell).is_empty());
    }
}

/// 正式关闭日志只允许记录会话标识、原因和错误码，排除诊断详情、提示原文和远端消息。
fn closed_event_log(session_id: u64, event: &str) -> Option<String> {
    let value: serde_json::Value = serde_json::from_str(event).ok()?;
    if value.get("type").and_then(|item| item.as_str()) != Some("session_closed") {
        return None;
    }
    let payload = value.get("payload")?;
    let reason = payload
        .get("reason")
        .and_then(|item| item.as_str())
        .filter(|reason| {
            matches!(
                *reason,
                "normal" | "error" | "peer_closed" | "panic" | "buffer_overflow"
            )
        })
        .unwrap_or("unknown");
    let code = payload.get("code").and_then(|item| item.as_i64()).unwrap_or(0);
    Some(format!(
        "[event] session={session_id} type=session_closed reason={reason} code={code}"
    ))
}

#[test]
fn 正式关闭日志只记录白名单字段() {
    let event = serde_json::json!({
        "ver": 5,
        "type": "session_closed",
        "payload": {
            "reason": "error",
            "code": 2003,
            "message": "SECRET_MESSAGE",
            "diagnostic": {
                "code": 2003,
                "kind": "key_passphrase_required",
                "stage": "auth",
                "role": "hop",
                "hop_index": 1,
                "host": "SECRET_HOST",
                "detail": "SECRET_DETAIL"
            }
        }
    })
    .to_string();
    let line = closed_event_log(7, &event).unwrap();
    assert_eq!(line, "[event] session=7 type=session_closed reason=error code=2003");
    for secret in ["SECRET_MESSAGE", "SECRET_HOST", "SECRET_DETAIL", "diagnostic"] {
        assert!(!line.contains(secret));
    }
    // 正常退出码保留原值
    let normal = serde_json::json!({
        "ver": 5,
        "type": "session_closed",
        "payload": { "reason": "normal", "code": 42 }
    })
    .to_string();
    assert_eq!(
        closed_event_log(1, &normal).unwrap(),
        "[event] session=1 type=session_closed reason=normal code=42"
    );
    // 旧版无诊断字段仍按原字段记录
    let legacy = serde_json::json!({
        "ver": 4,
        "type": "session_closed",
        "payload": { "reason": "peer_closed", "code": 3003 }
    })
    .to_string();
    assert_eq!(
        closed_event_log(2, &legacy).unwrap(),
        "[event] session=2 type=session_closed reason=peer_closed code=3003"
    );
    // 非关闭事件（即便消息里含 session_closed 字样）不落盘
    assert!(closed_event_log(
        3,
        r#"{"ver":5,"type":"log","payload":{"message":"session_closed"}}"#
    )
    .is_none());
    // 畸形原因不写入日志
    let weird = serde_json::json!({
        "ver": 5,
        "type": "session_closed",
        "payload": { "reason": "evil\ninject", "code": 1 }
    })
    .to_string();
    assert_eq!(
        closed_event_log(4, &weird).unwrap(),
        "[event] session=4 type=session_closed reason=unknown code=1"
    );
}
impl SessionHub {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
        }
    }

    /// 创建本地 PTY 会话并把输出流接到前端 Channel。
    pub fn create_local(
        self: &Arc<Self>,
        app: AppHandle,
        cols: u16,
        rows: u16,
        command: String,
        terminal_type: String,
        client_key: String,
        channel: Channel<InvokeResponseBody>,
    ) -> Result<u64, ScError> {
        let shell = if command.trim().is_empty() {
            squall_core::platform::default_shell()
        } else {
            command.trim().to_string()
        };
        #[cfg(windows)]
        let args = windows_shell_args(&shell);
        #[cfg(not(windows))]
        let args: Vec<String> = Vec::new();

        let cols = if cols == 0 { 80 } else { cols };
        let rows = if rows == 0 { 24 } else { rows };
        let cfg: SessionConfig = serde_json::from_value(serde_json::json!({
            "kind": "local",
            "command": shell,
            "args": args,
            "cols": cols,
            "rows": rows,
            // 终端类型由设置下发；空值交给核心兜底 xterm-256color
            "env": [[ "TERM", if terminal_type.trim().is_empty() { "xterm-256color" } else { terminal_type.trim() } ]],
        }))
        .map_err(|e| ScError::new(codes::INVALID_CONFIG, format!("本地会话配置解析失败: {e}")))?;

        let session = Session::new_local(&cfg)?;
        self.register(app, session, client_key, channel)
    }

    /// 创建 SSH 会话：cfg_json 与 Swift 侧同形，认证与 host key 经事件往返。
    pub fn create_ssh(
        self: &Arc<Self>,
        app: AppHandle,
        cols: u16,
        rows: u16,
        cfg_json: String,
        client_key: String,
        channel: Channel<InvokeResponseBody>,
    ) -> Result<u64, ScError> {
        let mut cfg: SessionConfig = serde_json::from_str(&cfg_json)
            .map_err(|e| ScError::new(codes::INVALID_CONFIG, format!("SSH 配置解析失败: {e}")))?;
        if cfg.kind != "ssh" {
            return Err(ScError::new(codes::INVALID_CONFIG, "SSH 配置 kind 必须为 ssh"));
        }
        cfg.cols = if cols == 0 { 80 } else { cols };
        cfg.rows = if rows == 0 { 24 } else { rows };
        let ssh_cfg = cfg
            .ssh
            .clone()
            .ok_or_else(|| ScError::new(codes::INVALID_CONFIG, "SSH 配置缺少 ssh 字段"))?;
        let session = Session::new_ssh(&cfg, ssh_cfg);
        self.register(app, session, client_key, channel)
    }

    fn register(
        self: &Arc<Self>,
        app: AppHandle,
        session: Arc<Session>,
        client_key: String,
        channel: Channel<InvokeResponseBody>,
    ) -> Result<u64, ScError> {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);

        let (data_tx, data_rx) = mpsc::channel::<Vec<u8>>();
        spawn_data_pump(channel, data_rx);
        let data_ctx = Box::new(DataCtx { tx: data_tx });
        let event_ctx = Box::new(EventCtx { app, session_id: id, client_key });

        let (writer_tx, writer_rx) = mpsc::channel::<WriterCmd>();
        let entry = Arc::new(SessionEntry {
            session: session.clone(),
            writer: writer_tx,
            data_ctx,
            event_ctx,
        });
        let writer_entry = entry.clone();
        thread::Builder::new()
            .name(format!("squall-writer-{id}"))
            .spawn(move || writer_loop(writer_entry, writer_rx))
            .map_err(|e| {
                session.close();
                ScError::new(codes::LOCAL_IO, format!("写线程启动失败: {e}"))
            })?;

        session.set_data_cb(data_trampoline, std::ptr::from_ref(entry.data_ctx.as_ref()).cast_mut().cast());
        session.set_event_cb(event_trampoline, std::ptr::from_ref(entry.event_ctx.as_ref()).cast_mut().cast());
        self.inner.lock().unwrap().insert(id, entry);
        Ok(id)
    }

    pub fn write(&self, id: u64, data: String) -> Result<(), ScError> {
        let entry = self.get(id)?;
        entry
            .writer
            .send(WriterCmd::Data(data.into_bytes()))
            .map_err(|_| ScError::new(codes::PEER_CLOSED, "会话写线程已退出"))
    }

    pub fn resize(&self, id: u64, cols: u16, rows: u16) -> Result<(), ScError> {
        let entry = self.get(id)?;
        entry
            .writer
            .send(WriterCmd::Resize(cols, rows))
            .map_err(|_| ScError::new(codes::PEER_CLOSED, "会话写线程已退出"))
    }

    /// 幂等关闭：先摘除注册表，写线程负责真正 close 并释放上下文。
    pub fn close(&self, id: u64) {
        if let Some(entry) = self.inner.lock().unwrap().remove(&id) {
            let _ = entry.writer.send(WriterCmd::Close);
        }
    }

    pub fn confirm_host_key(
        &self,
        id: u64,
        accept: bool,
        write_known_hosts: bool,
    ) -> Result<(), ScError> {
        self.get(id)?.session.confirm_host_key(accept, write_known_hosts)
    }

    pub fn answer(&self, id: u64, answers: Vec<String>) -> Result<(), ScError> {
        self.get(id)?.session.answer_interactive(answers)
    }

    /// 本地发起 zmodem 发送（远端已运行 rz）：驱动线程持有 Arc 保活
    pub fn zmodem_send(&self, id: u64, paths: Vec<String>) -> Result<(), ScError> {
        let entry = self.get(id)?;
        squall_core::xfer::zmodem_send_shared(entry.session.clone(), paths)
    }

    /// 本地发起 trzsz 发送（远端已运行 trz）
    pub fn trzsz_send(&self, id: u64, paths: Vec<String>) -> Result<(), ScError> {
        let entry = self.get(id)?;
        squall_core::xfer::trzsz_send_shared(entry.session.clone(), paths)
    }

    /// 会话级取消（zmodem 发恢复序列；trzsz 发 fail 行）
    pub fn xfer_cancel(&self, id: u64, zmodem: bool) -> Result<(), ScError> {
        let entry = self.get(id)?;
        squall_core::xfer::cancel(&entry.session, if zmodem { "zmodem" } else { "trzsz" })
    }

    /// 建立隧道（L/R/D）：cfg_json 为 {kind,bind_host,bind_port,dest_host,dest_port}
    pub fn tunnel_new(&self, id: u64, cfg_json: String) -> Result<u64, ScError> {
        let entry = self.get(id)?;
        let cfg: serde_json::Value = serde_json::from_str(&cfg_json)
            .map_err(|e| ScError::new(codes::INVALID_ARG, format!("隧道参数解析失败: {e}")))?;
        squall_core::tunnel::tunnel_new_shared(entry.session.clone(), cfg)
    }

    /// 关闭隧道（幂等）
    pub fn tunnel_close(&self, id: u64, tunnel_id: u64) -> Result<(), ScError> {
        let entry = self.get(id)?;
        squall_core::tunnel::tunnel_close_shared(entry.session.clone(), tunnel_id)
    }

    pub fn sftp_call(&self, id: u64, op_json: String) -> Result<String, ScError> {
        let entry = self.get(id)?;
        let op: serde_json::Value = serde_json::from_str(&op_json)
            .map_err(|e| ScError::new(codes::INVALID_ARG, format!("SFTP 参数解析失败: {e}")))?;
        let out = squall_core::sftp::sftp_call(&entry.session, &op)?;
        Ok(out.to_string())
    }

    pub fn sftp_task_new(&self, id: u64, task_json: String) -> Result<u64, ScError> {
        let entry = self.get(id)?;
        let task: serde_json::Value = serde_json::from_str(&task_json)
            .map_err(|e| ScError::new(codes::INVALID_ARG, format!("SFTP 任务解析失败: {e}")))?;
        squall_core::sftp::task_new(&entry.session, &task)
    }

    pub fn transfer_cancel(&self, id: u64, task_id: i64) -> Result<(), ScError> {
        self.get(id)?.session.sftp_cancel(task_id as u64)
    }

    pub fn telemetry_start(&self, id: u64, interval_secs: u32) -> Result<(), ScError> {
        let entry = self.get(id)?;
        if entry.session.is_closed() {
            return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭，无法启动遥测"));
        }
        squall_core::telemetry::start(&entry.session, interval_secs)
    }

    pub fn telemetry_stop(&self, id: u64) -> Result<(), ScError> {
        squall_core::telemetry::stop(&self.get(id)?.session);
        Ok(())
    }

    fn get(&self, id: u64) -> Result<Arc<SessionEntry>, ScError> {
        self.inner
            .lock()
            .unwrap()
            .get(&id)
            .cloned()
            .ok_or_else(|| ScError::new(codes::NULL_HANDLE, "会话不存在或已关闭"))
    }
}

impl Drop for SessionHub {
    fn drop(&mut self) {
        let entries: Vec<Arc<SessionEntry>> =
            self.inner.lock().unwrap().drain().map(|(_, v)| v).collect();
        for entry in entries {
            let _ = entry.writer.send(WriterCmd::Close);
        }
    }
}

fn writer_loop(entry: Arc<SessionEntry>, rx: Receiver<WriterCmd>) {
    while let Ok(cmd) = rx.recv() {
        match cmd {
            WriterCmd::Data(bytes) => {
                let _ = entry.session.write(&bytes);
            }
            WriterCmd::Resize(cols, rows) => {
                let _ = entry.session.resize(cols, rows);
            }
            WriterCmd::Close => {
                entry.session.close();
                break;
            }
        }
    }
}

fn spawn_data_pump(channel: Channel<InvokeResponseBody>, rx: Receiver<Vec<u8>>) {
    let _ = thread::Builder::new()
        .name("squall-data-pump".into())
        .spawn(move || {
            let mut buf: Vec<u8> = Vec::with_capacity(FLUSH_BYTES);
            loop {
                match rx.recv_timeout(FLUSH_INTERVAL) {
                    Ok(chunk) => {
                        buf.extend_from_slice(&chunk);
                        if buf.len() >= FLUSH_BYTES && !flush(&channel, &mut buf) {
                            break;
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {
                        if !buf.is_empty() && !flush(&channel, &mut buf) {
                            break;
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Disconnected) => {
                        if !buf.is_empty() {
                            let _ = flush(&channel, &mut buf);
                        }
                        break;
                    }
                }
            }
        });
}

fn flush(channel: &Channel<InvokeResponseBody>, buf: &mut Vec<u8>) -> bool {
    if buf.is_empty() {
        return true;
    }
    let chunk = std::mem::replace(buf, Vec::with_capacity(FLUSH_BYTES));
    channel.send(InvokeResponseBody::Raw(chunk)).is_ok()
}

extern "C" fn data_trampoline(user: *mut c_void, data: *const u8, len: usize) {
    if user.is_null() || (data.is_null() && len > 0) {
        return;
    }
    let ctx = unsafe { &*(user as *const DataCtx) };
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    // 无界队列 + 8ms 批量；不在这里阻塞，避免拖住 PTY/SSH 读泵。
    let _ = ctx.tx.send(bytes.to_vec());
}

extern "C" fn event_trampoline(user: *mut c_void, json: *const std::ffi::c_char, len: usize) {
    if user.is_null() || (json.is_null() && len > 0) {
        return;
    }
    let ctx = unsafe { &*(user as *const EventCtx) };
    let bytes = unsafe { std::slice::from_raw_parts(json as *const u8, len) };
    let event = String::from_utf8_lossy(bytes).into_owned();
    // 断线事件落盘（含原因，排障刚需）；其余事件高频不写
    if let Some(line) = closed_event_log(ctx.session_id, &event) {
        crate::logging::log(&line);
    }
    let _ = ctx.app.emit(
        "squall://event",
        EventPayload {
            session_id: ctx.session_id,
            client_key: ctx.client_key.clone(),
            event,
        },
    );
}
