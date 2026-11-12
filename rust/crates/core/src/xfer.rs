//! 字节流嗅探改道（M4c）：终端流上的 zmodem/trzsz 协议接管。
//!
//! 检测：
//! - zmodem 远端发起："**\x18B00"（ZRQINIT，远端 sz 要发文件 → 本地接收）与
//!   "**\x18B01"（ZRINIT，远端 rz 要收文件 → 本地发送；未预置文件则自动中止）
//! - trzsz 远端发起：行内 "::TRZSZ:TRANSFER:"（本地接收）与 "::TRZSZ:SAVE:"（本地发送）
//!
//! 激活后协议字节不再进终端；本地接收落盘到下载目录；取消经
//! sc_zmodem_cancel / sc_trzsz_cancel（发协议中止序列并恢复字节流转发）。

use crate::error::codes;
use crate::error::ScError;
use crate::session::Session;
use std::sync::Arc;
use std::sync::mpsc;

/// 嗅探窗口上限（触发串极短，超窗未命中即回放）
const SNIFF_WINDOW: usize = 4096;

pub(crate) enum XferMode {
    Idle,
    /// zmodem 接收（远端 sz）
    ZmodemRecv { zm: squall_zmodem::Receiver, dir: String },
    /// zmodem 发送（远端 rz；本地文件经通道喂给驱动线程）
    ZmodemSend { rx: mpsc::Receiver<DriverMsg> },
    /// trzsz 接收（::TRZSZ:TRANSFER:）
    TrzszRecv { tz: squall_trzsz::TrzszReceiver, dir: String },
    /// trzsz 发送（::TRZSZ:SAVE:）
    TrzszSend { rx: mpsc::Receiver<DriverMsg> },
}

pub(crate) enum DriverMsg {
    Done(bool, String),
}

pub(crate) struct XferState {
    pub mode: XferMode,
    /// 嗅探缓冲（未激活时滚动窗口）
    pub sniff: Vec<u8>,
}

impl XferState {
    pub(crate) fn new() -> Self {
        Self { mode: XferMode::Idle, sniff: Vec::new() }
    }
}

/// 下载目录（接收文件落盘）
fn download_dir() -> String {
    crate::platform::downloads_dir().to_string_lossy().into_owned()
}

/// 触发串检测
fn detect_zmodem(sniff: &[u8]) -> Option<u8> {
    // "**\x18B0" 后一位：'0'=ZRQINIT(远端发) '1'=ZRINIT(远端收)
    for w in sniff.windows(6) {
        if w[..5] == [0x2A, 0x2A, 0x18, 0x42, 0x30] {
            return Some(w[5]);
        }
    }
    None
}

fn detect_trzsz(sniff: &[u8]) -> Option<&'static str> {
    let text = String::from_utf8_lossy(sniff);
    if text.contains("::TRZSZ:TRANSFER:") {
        return Some("TRANSFER");
    }
    if text.contains("::TRZSZ:SAVE:") {
        return Some("SAVE");
    }
    None
}

/// 数据入口：返回应交给终端的字节（协议字节被吞）
pub(crate) fn on_incoming(session: &Session, bytes: &[u8]) -> Vec<u8> {
    let mut state = session.xfer.lock().unwrap();
    match &mut state.mode {
        XferMode::Idle => {
            state.sniff.extend_from_slice(bytes);
            if state.sniff.len() > SNIFF_WINDOW {
                let overflow = state.sniff.len() - SNIFF_WINDOW;
                state.sniff.drain(..overflow);
            }
            if let Some(kind) = detect_zmodem(&state.sniff) {
                let sniff = std::mem::take(&mut state.sniff);
                // 触发串之后到达的协议字节保留喂给状态机
                let after = tail_after(&sniff, 6);
                start_zmodem(session, kind, after);
                return Vec::new();
            }
            if let Some(kind) = detect_trzsz(&state.sniff) {
                let sniff = std::mem::take(&mut state.sniff);
                let after = tail_after_marker(&sniff, kind);
                start_trzsz(session, kind, after);
                return Vec::new();
            }
            // 未触发：原样透传（保持终端显示）
            std::mem::take(&mut state.sniff)
        }
        XferMode::ZmodemRecv { zm, dir } => {
            let pass = Vec::new();
            if let Err(e) = zm.feed_incoming(bytes) {
                finish_zmodem(session, false, &format!("{e}"), dir);
                return pass;
            }
            let file = zm.drain_file();
            if !file.is_empty() {
                let name = sanitize(zm.file_name());
                let path = format!("{dir}/{name}");
                let ok = std::fs::write(&path, &file).is_ok();
                _ = ok;
            }
            while let Some(ev) = zm.poll_event() {
                use squall_zmodem::transmission::ReceiverEvent::*;
                match ev {
                    FileStart => {
                        session.emit_event("zmodem_start", &serde_json::json!({
                            "direction": "receive", "file": zm.file_name(),
                            "size": zm.file_size(),
                        }));
                    }
                    FileComplete => {
                        let name = sanitize(zm.file_name());
                        let path = format!("{dir}/{name}");
                        session.emit_event("zmodem_end", &serde_json::json!({
                            "ok": true, "file": name, "path": path,
                        }));
                    }
                    SessionComplete => {
                        finish_zmodem(session, true, "", dir);
                        return pass;
                    }
                }
            }
            let reply = zm.drain_outgoing();
            if !reply.is_empty() {
                let _ = session.write(&reply);
            }
            pass
        }
        XferMode::ZmodemSend { rx } => {
            // 发送驱动线程处理协议应答；应答经会话写通道由驱动自行读取
            // 应答字节桥接：暂存到驱动输入（经 xfer_send_bridge）
            session.bridge_push(bytes);
            if let Ok(DriverMsg::Done(ok, msg)) = rx.try_recv() {
                finish_zmodem(session, ok, &msg, "");
            }
            Vec::new()
        }
        XferMode::TrzszRecv { tz, dir } => {
            if let Err(e) = tz.feed_incoming(bytes) {
                finish_trzsz(session, false, &format!("{e}"), dir);
                return Vec::new();
            }
            let reply = tz.drain_outgoing();
            if !reply.is_empty() {
                let _ = session.write(&reply);
            }
            if tz.is_done() {
                let files = {
                    // trzsz 接收：完成的文件统一落盘并回报
                    let mut tz_taken = std::mem::replace(
                        tz,
                        squall_trzsz::TrzszReceiver::new(Default::default()),
                    );
                    let dir_clone = dir.clone();
                    persist_tz_files(&mut tz_taken, &dir_clone)
                };
                for (name, ok) in files {
                    session.emit_event("zmodem_end", &serde_json::json!({
                        "ok": ok, "file": name,
                    }));
                }
                finish_trzsz(session, true, "", dir);
            }
            Vec::new()
        }
        XferMode::TrzszSend { rx } => {
            session.bridge_push(bytes);
            if let Ok(DriverMsg::Done(ok, msg)) = rx.try_recv() {
                finish_trzsz(session, ok, &msg, "");
            }
            Vec::new()
        }
    }
}

fn persist_tz_files(tz: &mut squall_trzsz::TrzszReceiver, dir: &str) -> Vec<(String, bool)> {
    tz.files_drain()
        .into_iter()
        .map(|f| {
            if f.is_dir {
                let path = format!("{dir}/{}", sanitize(&f.name));
                let _ = std::fs::create_dir_all(&path);
                return (f.name, true);
            }
            let path = format!("{dir}/{}", sanitize(&f.name));
            let ok = std::fs::write(&path, &f.data).is_ok();
            (f.name, ok)
        })
        .collect()
}

fn sanitize(name: &str) -> String {
    name.rsplit('/')
        .next()
        .unwrap_or("file")
        .chars()
        .filter(|c| !matches!(c, '/' | '\\'))
        .collect()
}

fn tail_after(sniff: &[u8], marker_len: usize) -> Vec<u8> {
    // 找到 "**\x18B0?" 的位置，返回其后的字节
    for (i, w) in sniff.windows(6).enumerate() {
        if w[..5] == [0x2A, 0x2A, 0x18, 0x42, 0x30] {
            return sniff[i + marker_len..].to_vec();
        }
    }
    Vec::new()
}

fn tail_after_marker(sniff: &[u8], kind: &str) -> Vec<u8> {
    let marker = format!("::TRZSZ:{kind}:");
    let text = String::from_utf8_lossy(sniff);
    if let Some(idx) = text.find(&marker) {
        let byte_idx = text.len().min(idx + marker.len());
        return sniff[byte_idx..].to_vec();
    }
    Vec::new()
}

fn start_zmodem(session: &Session, kind: u8, initial: Vec<u8>) {
    // kind '0' = 远端 sz → 本地接收；其余（ZRINIT）按无预置文件中止
    if kind == b'0' {
        let dir = download_dir();
        let _ = std::fs::create_dir_all(&dir);
        let mut zm = squall_zmodem::Receiver::new();
        let reply = zm.drain_outgoing();
        if !reply.is_empty() {
            let _ = session.write(&reply);
        }
        if !initial.is_empty() {
            let _ = zm.feed_incoming(&initial);
        }
        session.xfer.lock().unwrap().mode = XferMode::ZmodemRecv { zm, dir };
    } else {
        // 远端 rz：本地发送（无预置文件自动中止）
        send_abort(session);
    }
}

fn start_trzsz(session: &Session, kind: &str, _initial: Vec<u8>) {
    if kind == "TRANSFER" {
        let dir = download_dir();
        let _ = std::fs::create_dir_all(&dir);
        let tz = squall_trzsz::TrzszReceiver::new(Default::default());
        session.emit_event("trzsz_start", &serde_json::json!({ "direction": "receive" }));
        session.xfer.lock().unwrap().mode = XferMode::TrzszRecv { tz, dir };
    } else {
        // ::TRZSZ:SAVE: 远端等待我们上传；无预置文件自动中止
        trzsz_abort(session);
    }
}

/// zmodem 会话级中止（8×CAN + ZDLE×2 恢复序列）
fn send_abort(session: &Session) {
    let seq = [0x18u8; 8];
    let _ = session.write(&seq);
    let seq2 = [24u8, 24u8];
    let _ = session.write(&seq2);
    session.emit_event("zmodem_end", &serde_json::json!({
        "ok": false, "message": "未预置文件，已发送中止序列",
    }));
}

/// trzsz 会话级中止（发送 fail 行）
fn trzsz_abort(session: &Session) {
    let msg = squall_trzsz::encode_buffer(b"cancelled");
    let line = format!("#fail:{msg}\n");
    let _ = session.write(line.as_bytes());
    session.emit_event("trzsz_end", &serde_json::json!({
        "ok": false, "message": "未预置文件，已发送中止",
    }));
}

fn finish_zmodem(session: &Session, ok: bool, message: &str, _dir: &str) {
    session.xfer.lock().unwrap().mode = XferMode::Idle;
    session.xfer.lock().unwrap().sniff.clear();
    if !message.is_empty() || !ok {
        session.emit_event("zmodem_end", &serde_json::json!({
            "ok": ok, "message": message,
        }));
    }
}

fn finish_trzsz(session: &Session, ok: bool, message: &str, _dir: &str) {
    session.xfer.lock().unwrap().mode = XferMode::Idle;
    session.xfer.lock().unwrap().sniff.clear();
    session.emit_event("trzsz_end", &serde_json::json!({
        "ok": ok, "message": message,
    }));
}

/// 本地发起 zmodem 发送（sc_zmodem_send 后端）：spawn 驱动线程逐块推文件
pub(crate) fn zmodem_send(session: &'static Session, paths: &[String]) -> Result<(), ScError> {
    let tx = arm_send_channel(session, true)?;
    let files = read_files(paths);
    if files.is_empty() {
        send_abort(session);
        finish_zmodem(session, false, "无可发送文件", "");
        return Ok(());
    }
    emit_zmodem_start(session, &files);
    std::thread::Builder::new()
        .name("squall-zm-send".into())
        .spawn(move || zmodem_send_drive(session, files, tx))
        .map_err(spawn_err)?;
    Ok(())
}

/// Arc 共享版（Tauri 等宿主直接调用）：驱动线程持有 Arc 保活，行为与 FFI 版一致
pub fn zmodem_send_shared(session: Arc<Session>, paths: Vec<String>) -> Result<(), ScError> {
    let tx = arm_send_channel(&session, true)?;
    let files = read_files(&paths);
    if files.is_empty() {
        send_abort(&session);
        finish_zmodem(&session, false, "无可发送文件", "");
        return Ok(());
    }
    emit_zmodem_start(&session, &files);
    std::thread::Builder::new()
        .name("squall-zm-send".into())
        .spawn(move || zmodem_send_drive(&session, files, tx))
        .map_err(spawn_err)?;
    Ok(())
}

/// 发送前置：Idle 检查 + 驱动通道挂载（zmodem=true 挂 ZmodemSend，否则 TrzszSend）
fn arm_send_channel(session: &Session, zmodem: bool) -> Result<mpsc::Sender<DriverMsg>, ScError> {
    let (tx, rx) = mpsc::channel::<DriverMsg>();
    let mut state = session.xfer.lock().unwrap();
    if !matches!(state.mode, XferMode::Idle) {
        return Err(ScError::new(codes::INVALID_ARG, "已有传输在进行"));
    }
    state.mode = if zmodem {
        XferMode::ZmodemSend { rx }
    } else {
        XferMode::TrzszSend { rx }
    };
    Ok(tx)
}

/// 读取待发文件（读不到的路径跳过，返回（文件名，内容））
fn read_files(paths: &[String]) -> Vec<(String, Vec<u8>)> {
    paths
        .iter()
        .filter_map(|p| {
            std::fs::read(p).ok().map(|data| {
                let name = sanitize(p);
                (name, data)
            })
        })
        .collect()
}

fn emit_zmodem_start(session: &Session, files: &[(String, Vec<u8>)]) {
    session.emit_event("zmodem_start", &serde_json::json!({
        "direction": "send", "files": files.iter().map(|(n, d)| serde_json::json!({
            "name": n, "size": d.len(),
        })).collect::<Vec<_>>(),
    }));
}

fn spawn_err(e: std::io::Error) -> ScError {
    ScError::new(codes::LOCAL_IO, format!("发送线程启动失败: {e}"))
}

/// zmodem 发送驱动线程体（借用 Session；由 'static 引用或 Arc 保活）
fn zmodem_send_drive(session: &Session, files: Vec<(String, Vec<u8>)>, tx: mpsc::Sender<DriverMsg>) {
    let mut sender = squall_zmodem::Sender::new(true);
    let mut pending: Vec<(String, Vec<u8>)> = files;
    pending.reverse();
    let mut sending: Option<(String, Vec<u8>)> = None;
    if let Some((name, data)) = pending.pop() {
        let _ = sender.start_file(&name, data.len() as u64, 0);
        sending = Some((name, data));
    } else {
        let _ = sender.finish_session();
    }
    let mut ok = false;
    let mut msg = String::new();
    for _ in 0..2_000_000 {
        let out = sender.drain_outgoing();
        if !out.is_empty() && session.write(&out).is_err() {
            msg = "会话写入失败".into();
            break;
        }
        let incoming = session.bridge_take();
        if !incoming.is_empty() && let Err(e) = sender.feed_incoming(&incoming) {
            msg = format!("{e}");
            break;
        }
        if let Some((offset, len)) = sender.poll_file()
            && let Some((_, data)) = &sending
        {
            let start = offset as usize;
            let end = (start + len).min(data.len());
            if end > start && sender.feed_file(&data[start..end]).is_err() {
                msg = "文件数据喂入失败".into();
                break;
            }
        }
        while let Some(ev) = sender.poll_event() {
            use squall_zmodem::transmission::SenderEvent::*;
            match ev {
                FileComplete => {
                    sending = None;
                    if let Some((name, data)) = pending.pop() {
                        let _ = sender.start_file(&name, data.len() as u64, 0);
                        sending = Some((name, data));
                    } else {
                        let _ = sender.finish_session();
                    }
                }
                SessionComplete => {
                    ok = true;
                }
            }
        }
        if ok {
            break;
        }
        if incoming.is_empty() && out.is_empty() {
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
    }
    let _ = tx.send(DriverMsg::Done(ok, msg));
}

/// 本地发起 trzsz 发送（sc_trzsz_send 后端）
pub(crate) fn trzsz_send(session: &'static Session, paths: &[String]) -> Result<(), ScError> {
    let tx = arm_send_channel(session, false)?;
    let items = read_trzsz_items(paths);
    if items.is_empty() {
        trzsz_abort(session);
        finish_trzsz(session, false, "无可发送文件", "");
        return Ok(());
    }
    emit_trzsz_start(session, items.len());
    std::thread::Builder::new()
        .name("squall-tz-send".into())
        .spawn(move || trzsz_send_drive(session, items, tx))
        .map_err(spawn_err)?;
    Ok(())
}

/// Arc 共享版（Tauri 等宿主直接调用）：驱动线程持有 Arc 保活，行为与 FFI 版一致
pub fn trzsz_send_shared(session: Arc<Session>, paths: Vec<String>) -> Result<(), ScError> {
    let tx = arm_send_channel(&session, false)?;
    let items = read_trzsz_items(&paths);
    if items.is_empty() {
        trzsz_abort(&session);
        finish_trzsz(&session, false, "无可发送文件", "");
        return Ok(());
    }
    emit_trzsz_start(&session, items.len());
    std::thread::Builder::new()
        .name("squall-tz-send".into())
        .spawn(move || trzsz_send_drive(&session, items, tx))
        .map_err(spawn_err)?;
    Ok(())
}

/// 读取 trzsz 待发条目（读不到的路径跳过）
fn read_trzsz_items(paths: &[String]) -> Vec<squall_trzsz::TrzszSendItem> {
    paths
        .iter()
        .filter_map(|p| {
            std::fs::read(p).ok().map(|data| squall_trzsz::TrzszSendItem {
                rel_path: vec![sanitize(p)],
                is_dir: false,
                size: data.len() as u64,
                data,
            })
        })
        .collect()
}

fn emit_trzsz_start(session: &Session, count: usize) {
    session.emit_event("trzsz_start", &serde_json::json!({
        "direction": "send", "count": count,
    }));
}

/// trzsz 发送驱动线程体（借用 Session；由 'static 引用或 Arc 保活）
fn trzsz_send_drive(session: &Session, items: Vec<squall_trzsz::TrzszSendItem>, tx: mpsc::Sender<DriverMsg>) {
    let mut tz = squall_trzsz::TrzszSender::new(items, Default::default());
    tz.start();
    let mut ok = false;
    let mut msg = String::new();
    for _ in 0..2_000_000 {
        let out = tz.drain_outgoing();
        if !out.is_empty() && session.write(&out).is_err() {
            msg = "会话写入失败".into();
            break;
        }
        let incoming = session.bridge_take();
        if !incoming.is_empty() && let Err(e) = tz.feed_incoming(&incoming) {
            msg = format!("{e}");
            break;
        }
        if tz.is_done() {
            ok = true;
            break;
        }
        if incoming.is_empty() && out.is_empty() {
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
    }
    let _ = tx.send(DriverMsg::Done(ok, msg));
}

/// 会话级取消（sc_zmodem_cancel / sc_trzsz_cancel 共用入口）
pub fn cancel(session: &Session, _kind: &str) -> Result<(), ScError> {
    let mut state = session.xfer.lock().unwrap();
    match &mut state.mode {
        XferMode::Idle => Ok(()),
        XferMode::ZmodemRecv { .. } | XferMode::ZmodemSend { .. } => {
            state.mode = XferMode::Idle;
            state.sniff.clear();
            drop(state);
            send_abort(session);
            Ok(())
        }
        XferMode::TrzszRecv { .. } | XferMode::TrzszSend { .. } => {
            state.mode = XferMode::Idle;
            state.sniff.clear();
            drop(state);
            trzsz_abort(session);
            Ok(())
        }
    }
}

