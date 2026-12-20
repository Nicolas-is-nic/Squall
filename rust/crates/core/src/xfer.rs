//! 字节流嗅探改道（M4c）：终端流上的 zmodem/trzsz 协议接管。
//!
//! 检测：
//! - zmodem 远端发起："**\x18B00"（ZRQINIT，远端 sz 要发文件 → 本地接收）与
//!   "**\x18B01"（ZRINIT，远端 rz 要收文件 → 本地发送；未预置文件则自动中止）
//! - trzsz 远端发起：行内 "::TRZSZ:TRANSFER:"（本地接收）与 "::TRZSZ:SAVE:"（本地发送）
//!
//! 激活后协议字节不再进终端；本地接收落盘到下载目录；取消经
//! sc_zmodem_cancel / sc_trzsz_cancel（发协议中止序列并恢复字节流转发）。
//!
//! 状态机只在一处持锁修改状态并收集 [`XferOp`]，锁外统一执行回包、事件和终端投递，
//! 避免同一把 `session.xfer` 锁的重入，也避免在 SSH 读泵内嵌套 `block_on`。

use crate::error::codes;
use crate::error::ScError;
use crate::session::Session;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::time::Duration;

/// zmodem 触发前缀（前 5 字节），第 6 字节为类型标记。
const ZMODEM_PREFIX: &[u8] = b"**\x18B0";
/// trzsz 行内触发标记。
const TRZSZ_TRANSFER: &[u8] = b"::TRZSZ:TRANSFER:";
const TRZSZ_SAVE: &[u8] = b"::TRZSZ:SAVE:";
/// 尾部疑似前缀无后续输入时的透传延迟。
const SNIFF_FLUSH_DELAY: Duration = Duration::from_millis(80);

pub(crate) enum XferMode {
    Idle,
    /// zmodem 接收（远端 sz）
    ZmodemRecv { zm: squall_zmodem::Receiver, dir: String, file: Option<std::fs::File> },
    /// zmodem 发送（远端 rz；本地文件经独立通道喂给驱动线程）
    ZmodemSend { input: mpsc::Sender<Vec<u8>>, cancel: Arc<AtomicBool>, token: u64 },
    /// trzsz 接收（::TRZSZ:TRANSFER:）
    TrzszRecv { tz: squall_trzsz::TrzszReceiver, dir: String },
    /// trzsz 发送（::TRZSZ:SAVE:）
    TrzszSend { input: mpsc::Sender<Vec<u8>>, cancel: Arc<AtomicBool>, token: u64 },
}

/// 锁外执行的副作用（保持产生顺序）。
pub(crate) enum XferOp {
    /// 交给终端的普通输出
    Deliver(Vec<u8>),
    /// 写回会话通道的协议字节
    Write(Vec<u8>),
    /// 发给宿主的控制事件
    Event(&'static str, serde_json::Value),
}

pub(crate) struct XferState {
    pub(crate) mode: XferMode,
    /// 仅保留可能构成协议标记前缀的尾部字节
    pub(crate) sniff: Vec<u8>,
    /// 尾部疑似前缀的版本号：延时透传任务据此避免冲刷更新后的前缀
    pub(crate) sniff_gen: u64,
    /// 每次发送请求分配递增编号，旧驱动收尾不得改写新传输状态
    pub(crate) next_token: u64,
    /// 取消作用于本会话当时所有预读请求，后续请求使用更新后的代次。
    cancel_generation: u64,
}

impl XferState {
    pub(crate) fn new() -> Self {
        Self {
            mode: XferMode::Idle,
            sniff: Vec::new(),
            sniff_gen: 0,
            next_token: 0,
            cancel_generation: 0,
        }
    }
}

/// 下载目录（接收文件落盘；单元测试使用隔离临时目录，不触碰个人目录）
fn download_dir() -> String {
    #[cfg(test)]
    {
        std::env::temp_dir().join("squall-xfer-tests").to_string_lossy().into_owned()
    }
    #[cfg(not(test))]
    {
        crate::platform::downloads_dir().to_string_lossy().into_owned()
    }
}

enum Trigger {
    Zmodem(u8),
    Trzsz(&'static str, usize),
}

impl Trigger {
    fn len(&self) -> usize {
        match self {
            Trigger::Zmodem(_) => ZMODEM_PREFIX.len() + 1,
            Trigger::Trzsz(_, len) => *len,
        }
    }
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

/// 触发串检测：返回（起始字节下标，类型）。
fn detect_zmodem(buf: &[u8]) -> Option<(usize, u8)> {
    for (i, w) in buf.windows(ZMODEM_PREFIX.len() + 1).enumerate() {
        if w.starts_with(ZMODEM_PREFIX) && matches!(w[ZMODEM_PREFIX.len()], b'0' | b'1') {
            return Some((i, w[ZMODEM_PREFIX.len()]));
        }
    }
    None
}

fn detect_trzsz(buf: &[u8]) -> Option<(usize, &'static str, usize)> {
    let mut found: Option<(usize, &'static str, usize)> = None;
    for (marker, kind) in [
        (TRZSZ_TRANSFER, "TRANSFER"),
        (TRZSZ_SAVE, "SAVE"),
    ] {
        if let Some(i) = find_subslice(buf, marker)
            && found.is_none_or(|(best, _, _)| i < best)
        {
            found = Some((i, kind, marker.len()));
        }
    }
    found
}

/// 末尾仍可能成为协议标记前缀的最大长度（其余字节立即透传）。
fn pending_suffix_len(buf: &[u8]) -> usize {
    let mut best = 0usize;
    for k in (1..=ZMODEM_PREFIX.len()).rev() {
        if buf.ends_with(&ZMODEM_PREFIX[..k]) {
            best = best.max(k);
            break;
        }
    }
    for marker in [TRZSZ_TRANSFER, TRZSZ_SAVE] {
        for k in (1..marker.len()).rev() {
            if buf.ends_with(&marker[..k]) {
                best = best.max(k);
                break;
            }
        }
    }
    best
}

fn finish_ops(ops: &mut Vec<XferOp>, zmodem: bool, ok: bool, message: &str) {
    ops.push(XferOp::Event(
        if zmodem { "zmodem_end" } else { "trzsz_end" },
        serde_json::json!({ "ok": ok, "message": message }),
    ));
}

/// 中止/取消产生的协议回包与事件。
fn abort_ops(ops: &mut Vec<XferOp>, zmodem: bool, message: &str) {
    if zmodem {
        ops.push(XferOp::Write(vec![0x18u8; 8]));
        ops.push(XferOp::Write(vec![24u8, 24u8]));
        if !message.is_empty() {
            ops.push(XferOp::Event(
                "zmodem_end",
                serde_json::json!({ "ok": false, "message": message }),
            ));
        }
    } else {
        let msg = squall_trzsz::encode_buffer(b"cancelled");
        let line = format!("#fail:{msg}\n");
        ops.push(XferOp::Write(line.into_bytes()));
        if !message.is_empty() {
            ops.push(XferOp::Event(
                "trzsz_end",
                serde_json::json!({ "ok": false, "message": message }),
            ));
        }
    }
}

/// 同步执行副作用（本地 PTY、FFI 调用方与驱动线程）。
pub(crate) fn apply_ops_sync(session: &Session, ops: Vec<XferOp>) {
    for op in ops {
        match op {
            XferOp::Deliver(data) => session.deliver_terminal(&data),
            XferOp::Write(data) => {
                let _ = session.write(&data);
            }
            XferOp::Event(name, payload) => session.emit_event(name, &payload),
        }
    }
}

/// 异步按序执行副作用（SSH 读泵）：回包 await 而不阻塞运行时。
pub(crate) async fn apply_ops_async(session: &Session, ops: Vec<XferOp>) {
    for op in ops {
        match op {
            XferOp::Deliver(data) => session.deliver_terminal(&data),
            XferOp::Write(data) => {
                let _ = session.write_async(&data).await;
            }
            XferOp::Event(name, payload) => session.emit_event(name, &payload),
        }
    }
}

/// 数据入口：锁内推进状态并生成副作用，锁外按顺序执行。
pub(crate) fn on_incoming(session: &Session, bytes: &[u8]) -> Vec<XferOp> {
    let (ops, flush_gen) = {
        let mut state = session.xfer.lock().unwrap();
        let mode = std::mem::replace(&mut state.mode, XferMode::Idle);
        let (next, ops) = step(mode, &mut state, bytes);
        state.mode = next;
        let flush_gen = if matches!(state.mode, XferMode::Idle) && !state.sniff.is_empty() {
            Some(state.sniff_gen)
        } else {
            None
        };
        (ops, flush_gen)
    };
    if let Some(generation) = flush_gen {
        schedule_sniff_flush(session, generation);
    }
    ops
}

fn schedule_sniff_flush(session: &Session, generation: u64) {
    let weak = session.self_weak.lock().unwrap().clone();
    crate::ssh::runtime().spawn(async move {
        tokio::time::sleep(SNIFF_FLUSH_DELAY).await;
        let Some(session) = weak.upgrade() else {
            return;
        };
        session.flush_stale_suffix(generation);
    });
}

fn step(mode: XferMode, state: &mut XferState, bytes: &[u8]) -> (XferMode, Vec<XferOp>) {
    let mut ops = Vec::new();
    match mode {
        XferMode::Idle => {
            let next = step_idle(state, bytes, &mut ops);
            (next, ops)
        }
        XferMode::ZmodemRecv { mut zm, dir, mut file } => {
            match feed_zmodem_receiver(&mut zm, &dir, &mut file, bytes, &mut ops) {
                Ok(true) => {
                    clear_sniff(state);
                    // 接收按文件报告完成，收到会话结束帧时不再重复报告。
                    (XferMode::Idle, ops)
                }
                Ok(false) => (XferMode::ZmodemRecv { zm, dir, file }, ops),
                Err(message) => {
                    clear_sniff(state);
                    finish_ops(&mut ops, true, false, &message);
                    (XferMode::Idle, ops)
                }
            }
        }
        XferMode::ZmodemSend { input, cancel, token } => {
            if input.send(bytes.to_vec()).is_ok() {
                (XferMode::ZmodemSend { input, cancel, token }, ops)
            } else {
                // 驱动已退出且未来得及收尾：当前字节按普通输出交还终端，不吞输入。
                ops.push(XferOp::Deliver(bytes.to_vec()));
                (XferMode::Idle, ops)
            }
        }
        XferMode::TrzszRecv { mut tz, dir } => {
            match feed_trzsz_receiver(&mut tz, &dir, bytes, &mut ops) {
                Ok(true) => {
                    clear_sniff(state);
                    finish_ops(&mut ops, false, true, "");
                    (XferMode::Idle, ops)
                }
                Ok(false) => (XferMode::TrzszRecv { tz, dir }, ops),
                Err(message) => {
                    clear_sniff(state);
                    finish_ops(&mut ops, false, false, &message);
                    (XferMode::Idle, ops)
                }
            }
        }
        XferMode::TrzszSend { input, cancel, token } => {
            if input.send(bytes.to_vec()).is_ok() {
                (XferMode::TrzszSend { input, cancel, token }, ops)
            } else {
                ops.push(XferOp::Deliver(bytes.to_vec()));
                (XferMode::Idle, ops)
            }
        }
    }
}

fn clear_sniff(state: &mut XferState) {
    state.sniff.clear();
    state.sniff_gen = state.sniff_gen.wrapping_add(1);
}

fn step_idle(state: &mut XferState, bytes: &[u8], ops: &mut Vec<XferOp>) -> XferMode {
    let mut buf = std::mem::take(&mut state.sniff);
    buf.extend_from_slice(bytes);

    let zmodem = detect_zmodem(&buf);
    let trzsz = detect_trzsz(&buf);
    let trigger: Option<(usize, Trigger)> = match (zmodem, trzsz) {
        (Some((zi, kind)), Some((ti, tkind, tlen))) => {
            if zi <= ti {
                Some((zi, Trigger::Zmodem(kind)))
            } else {
                Some((ti, Trigger::Trzsz(tkind, tlen)))
            }
        }
        (Some((zi, kind)), None) => Some((zi, Trigger::Zmodem(kind))),
        (None, Some((ti, tkind, tlen))) => Some((ti, Trigger::Trzsz(tkind, tlen))),
        (None, None) => None,
    };

    if let Some((index, trigger)) = trigger {
        if index > 0 {
            ops.push(XferOp::Deliver(buf[..index].to_vec()));
        }
        let start = index + trigger.len();
        let after = buf[start..].to_vec();
        clear_sniff(state);
        return match trigger {
            Trigger::Zmodem(kind) => {
                if kind == b'0' {
                    let dir = download_dir();
                    let _ = std::fs::create_dir_all(&dir);
                    let mut zm = squall_zmodem::Receiver::new();
                    let mut file = None;
                    match feed_zmodem_receiver(&mut zm, &dir, &mut file, &after, ops) {
                        Ok(true) => XferMode::Idle,
                        Ok(false) => XferMode::ZmodemRecv { zm, dir, file },
                        Err(message) => {
                            finish_ops(ops, true, false, &message);
                            XferMode::Idle
                        }
                    }
                } else {
                    abort_ops(ops, true, "未预置文件，已发送中止序列");
                    XferMode::Idle
                }
            }
            Trigger::Trzsz(kind, _) => {
                if kind == "TRANSFER" {
                    let dir = download_dir();
                    let _ = std::fs::create_dir_all(&dir);
                    ops.push(XferOp::Event(
                        "trzsz_start",
                        serde_json::json!({ "direction": "receive" }),
                    ));
                    let mut tz = squall_trzsz::TrzszReceiver::new(Default::default());
                    match feed_trzsz_receiver(&mut tz, &dir, &after, ops) {
                        Ok(true) => {
                            finish_ops(ops, false, true, "");
                            XferMode::Idle
                        }
                        Ok(false) => XferMode::TrzszRecv { tz, dir },
                        Err(message) => {
                            finish_ops(ops, false, false, &message);
                            XferMode::Idle
                        }
                    }
                } else {
                    abort_ops(ops, false, "未预置文件，已发送中止");
                    XferMode::Idle
                }
            }
        };
    }

    // 未触发：仅保留可能构成标记前缀的后缀，其余立即交给终端。
    let hold = pending_suffix_len(&buf);
    let split = buf.len() - hold;
    if split > 0 {
        ops.push(XferOp::Deliver(buf[..split].to_vec()));
    }
    state.sniff = if hold > 0 { buf[split..].to_vec() } else { Vec::new() };
    state.sniff_gen = state.sniff_gen.wrapping_add(1);
    XferMode::Idle
}

/// 处理一帧 zmodem 接收数据，返回是否会话完成或错误信息。
fn feed_zmodem_receiver(
    zm: &mut squall_zmodem::Receiver,
    dir: &str,
    file: &mut Option<std::fs::File>,
    mut bytes: &[u8],
    ops: &mut Vec<XferOp>,
) -> Result<bool, String> {
    use squall_zmodem::transmission::ReceiverEvent::*;
    use std::io::Write;
    loop {
        // 同一读块可能含多个子包，协议库交出一包后必须继续处理余下字节。
        let consumed = zm.feed_incoming(bytes).map_err(|e| e.to_string())?;
        let data = zm.drain_file();
        if !data.is_empty() {
            let target = file.as_mut().ok_or("未收到文件头")?;
            target.write_all(&data).map_err(|e| format!("接收文件写入失败: {e}"))?;
        }
        let mut complete = false;
        while let Some(event) = zm.poll_event() {
            match event {
                FileStart => {
                    let name = sanitize(zm.file_name());
                    let target = std::path::Path::new(dir).join(&name);
                    *file = Some(std::fs::File::create(target).map_err(|e| format!("接收文件创建失败: {e}"))?);
                    ops.push(XferOp::Event("zmodem_start", serde_json::json!({
                        "direction": "receive", "file": name, "size": zm.file_size(),
                    })));
                }
                FileComplete => {
                    file.take();
                    let name = sanitize(zm.file_name());
                    ops.push(XferOp::Event("zmodem_end", serde_json::json!({
                        "ok": true, "file": name, "path": format!("{dir}/{name}"),
                    })));
                }
                SessionComplete => complete = true,
            }
        }
        let reply = zm.drain_outgoing();
        if !reply.is_empty() {
            ops.push(XferOp::Write(reply));
        }
        if complete || consumed == 0 || consumed == bytes.len() {
            return Ok(complete);
        }
        bytes = &bytes[consumed..];
    }
}

fn feed_trzsz_receiver(
    tz: &mut squall_trzsz::TrzszReceiver,
    dir: &str,
    bytes: &[u8],
    ops: &mut Vec<XferOp>,
) -> Result<bool, String> {
    if let Err(e) = tz.feed_incoming(bytes) {
        let reply = tz.drain_outgoing();
        if !reply.is_empty() {
            ops.push(XferOp::Write(reply));
        }
        return Err(format!("{e}"));
    }
    let reply = tz.drain_outgoing();
    if !reply.is_empty() {
        ops.push(XferOp::Write(reply));
    }
    if tz.is_done() {
        let failed: Vec<_> = persist_tz_files(tz, dir).into_iter()
            .filter_map(|(name, ok)| (!ok).then_some(name))
            .collect();
        if !failed.is_empty() {
            return Err(format!("接收文件保存失败: {}", failed.join("、")));
        }
        return Ok(true);
    }
    Ok(false)
}

fn persist_tz_files(tz: &mut squall_trzsz::TrzszReceiver, dir: &str) -> Vec<(String, bool)> {
    tz.files_drain()
        .into_iter()
        .map(|f| {
            let path = format!("{dir}/{}", sanitize(&f.name));
            if f.is_dir {
                return (f.name, std::fs::create_dir_all(&path).is_ok());
            }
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

type SendFiles = Vec<(String, Vec<u8>)>;

/// 预读不占用协议模式。取消与挂载通过同一把写锁排序，旧请求不能影响重发。
fn prepare_send(
    session: &Session,
    paths: &[String],
    zmodem: bool,
) -> Result<Option<(SendFiles, ArmedSend)>, ScError> {
    let generation = session.xfer.lock().unwrap().cancel_generation;
    let files = read_files(paths, || {
        session.is_closed() || session.xfer.lock().unwrap().cancel_generation != generation
    });
    let prepared = files.map(|files| (!files.is_empty()).then_some(files));
    commit_send(session, zmodem, generation, prepared, |files| {
        if zmodem {
            emit_zmodem_start(session, files);
        } else {
            emit_trzsz_start(session, files.len());
        }
    })
}

fn commit_send<T>(
    session: &Session,
    zmodem: bool,
    generation: u64,
    prepared: Result<Option<T>, ScError>,
    on_start: impl FnOnce(&T),
) -> Result<Option<(T, ArmedSend)>, ScError> {
    let write = session.xfer_writes.lock().unwrap();
    let mut state = session.xfer.lock().unwrap();
    if session.is_closed() {
        return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭"));
    }
    if state.cancel_generation != generation {
        return Ok(None);
    }
    let prepared = prepared?;
    if !matches!(state.mode, XferMode::Idle) {
        return Err(ScError::new(codes::INVALID_ARG, "已有传输在进行"));
    }
    let Some(items) = prepared else {
        drop(state);
        let mut ops = Vec::new();
        abort_ops(&mut ops, zmodem, "无可发送文件");
        apply_ops_sync(session, ops);
        return Ok(None);
    };
    let (tx, rx) = mpsc::channel();
    let cancel = Arc::new(AtomicBool::new(false));
    state.next_token = state.next_token.wrapping_add(1).max(1);
    let token = state.next_token;
    let pending = mount_send_locked(&mut state, zmodem, tx, Arc::clone(&cancel), token);
    drop(state);
    // 已释放协议状态锁，仍持有写锁，取消的结束通知不能抢在启动通知前面。
    on_start(&items);
    drop(write);
    #[cfg(test)]
    pass_send_gate(SendPhase::Mounted);
    if !pending.is_empty() {
        session.deliver_terminal(&pending);
    }
    Ok(Some((items, (rx, cancel, token))))
}

/// 本地发起 zmodem 发送（sc_zmodem_send 后端）：spawn 驱动线程逐块推文件
pub(crate) fn zmodem_send(session: &'static Session, paths: &[String]) -> Result<(), ScError> {
    let Some((files, (rx, cancel, token))) = prepare_send(session, paths, true)? else {
        return Ok(());
    };
    if let Err(e) = std::thread::Builder::new()
        .name("squall-zm-send".into())
        .spawn(move || zmodem_send_drive(session, files, rx, cancel, token))
    {
        disarm_send(session, true, token);
        return Err(spawn_err(e));
    }
    Ok(())
}

/// Arc 共享版（Tauri 等宿主直接调用）：驱动线程持有 Arc 保活，行为与 FFI 版一致
pub fn zmodem_send_shared(session: Arc<Session>, paths: Vec<String>) -> Result<(), ScError> {
    let Some((files, (rx, cancel, token))) = prepare_send(&session, &paths, true)? else {
        return Ok(());
    };
    let driver_session = Arc::clone(&session);
    if let Err(e) = std::thread::Builder::new()
        .name("squall-zm-send".into())
        .spawn(move || zmodem_send_drive(&driver_session, files, rx, cancel, token))
    {
        disarm_send(&session, true, token);
        return Err(spawn_err(e));
    }
    Ok(())
}

/// 驱动线程独立输入通道 + 取消标记 + 传输编号
type ArmedSend = (mpsc::Receiver<Vec<u8>>, Arc<AtomicBool>, u64);

/// 在已持有 `xfer_writes` 与 `xfer` 锁且确认空闲、未关闭时挂载发送模式并取走嗅探尾部。
fn mount_send_locked(
    state: &mut XferState,
    zmodem: bool,
    tx: mpsc::Sender<Vec<u8>>,
    cancel: Arc<AtomicBool>,
    token: u64,
) -> Vec<u8> {
    let pending = std::mem::take(&mut state.sniff);
    state.sniff_gen = state.sniff_gen.wrapping_add(1);
    state.mode = if zmodem {
        XferMode::ZmodemSend { input: tx, cancel, token }
    } else {
        XferMode::TrzszSend { input: tx, cancel, token }
    };
    pending
}

/// 测试辅助：Idle 检查 + 直接挂载驱动独立通道（不经过文件预读）。
#[cfg(test)]
fn arm_send_channel(session: &Session, zmodem: bool) -> Result<ArmedSend, ScError> {
    let generation = session.xfer.lock().unwrap().cancel_generation;
    let (_, armed) = commit_send(session, zmodem, generation, Ok(Some(())), |_| {})?.unwrap();
    Ok(armed)
}

/// 驱动启动线程失败时撤销刚挂载的状态；token 防止误清新传输。
fn disarm_send(session: &Session, zmodem: bool, token: u64) {
    let mut state = session.xfer.lock().unwrap();
    let is_current = match (&state.mode, zmodem) {
        (XferMode::ZmodemSend { token: t, .. }, true) => *t == token,
        (XferMode::TrzszSend { token: t, .. }, false) => *t == token,
        _ => false,
    };
    if is_current {
        state.mode = XferMode::Idle;
        state.sniff.clear();
        state.sniff_gen = state.sniff_gen.wrapping_add(1);
    }
}

/// 测试可在最后一次读取后或释放写锁后暂停发送线程。
#[cfg(test)]
#[derive(PartialEq)]
enum SendPhase { Read, Mounted }

#[cfg(test)]
struct SendGate {
    phase: SendPhase,
    reached: mpsc::Sender<()>,
    release: mpsc::Receiver<()>,
}

#[cfg(test)]
thread_local! {
    static SEND_GATE: std::cell::RefCell<Option<SendGate>> = const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
fn pass_send_gate(phase: SendPhase) {
    let gate = SEND_GATE.with(|slot| slot.borrow_mut().take_if(|gate| gate.phase == phase));
    if let Some(gate) = gate {
        let _ = gate.reached.send(());
        let _ = gate.release.recv_timeout(Duration::from_secs(10));
    }
}

/// 读取待发文件：全部成功才返回；任一不可读即汇总失败并返回既有 ScError。
fn read_files(paths: &[String], cancelled: impl Fn() -> bool) -> Result<Vec<(String, Vec<u8>)>, ScError> {
    let mut files = Vec::with_capacity(paths.len());
    let mut failed = Vec::new();
    for path in paths {
        if cancelled() {
            return Ok(Vec::new());
        }
        match std::fs::read(path) {
            Ok(data) => {
                let name = std::path::Path::new(path).file_name().and_then(|n| n.to_str()).unwrap_or("file");
                files.push((sanitize(name), data));
            }
            Err(e) => failed.push(format!("{path}（{e}）")),
        }
    }
    #[cfg(test)]
    pass_send_gate(SendPhase::Read);
    if failed.is_empty() {
        Ok(files)
    } else {
        Err(ScError::new(
            codes::LOCAL_IO,
            format!("以下文件无法读取，已停止发送: {}", failed.join("；")),
        ))
    }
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

/// 一次持锁收尾：仅在 token 仍是当前传输时恢复空闲并生成完成事件。
fn finish_send(session: &Session, zmodem: bool, token: u64, ok: bool, message: &str) -> bool {
    let mut ops = Vec::new();
    let matched = {
        let mut state = session.xfer.lock().unwrap();
        let is_current = match (&state.mode, zmodem) {
            (XferMode::ZmodemSend { token: t, .. }, true) => *t == token,
            (XferMode::TrzszSend { token: t, .. }, false) => *t == token,
            _ => false,
        };
        if is_current {
            state.mode = XferMode::Idle;
            state.sniff.clear();
            state.sniff_gen = state.sniff_gen.wrapping_add(1);
            finish_ops(&mut ops, zmodem, ok, message);
        }
        is_current
    };
    if matched {
        apply_ops_sync(session, ops);
    }
    matched
}

/// 驱动退出前把本轮生成的待发字节（含尾包）写尽并检查结果。
fn flush_outgoing(session: &Session, cancel: &AtomicBool, bytes: Vec<u8>, message: &mut String) -> bool {
    if bytes.is_empty() {
        return true;
    }
    let _write = session.xfer_writes.lock().unwrap();
    if cancel.load(Ordering::SeqCst) {
        return false;
    }
    if session.write(&bytes).is_err() {
        *message = "会话写入失败".into();
        return false;
    }
    true
}

/// zmodem 发送驱动线程体（借用 Session；由 'static 引用或 Arc 保活）
fn zmodem_send_drive(
    session: &Session,
    files: Vec<(String, Vec<u8>)>,
    rx: mpsc::Receiver<Vec<u8>>,
    cancel: Arc<AtomicBool>,
    token: u64,
) {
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
    let mut cancelled = false;
    for _ in 0..2_000_000 {
        if cancel.load(Ordering::SeqCst) {
            cancelled = true;
            break;
        }
        let out = sender.drain_outgoing();
        if !flush_outgoing(session, &cancel, out, &mut msg) {
            break;
        }
        let incoming = match rx.recv_timeout(Duration::from_millis(2)) {
            Ok(data) => data,
            Err(mpsc::RecvTimeoutError::Timeout) => Vec::new(),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                cancelled = true;
                break;
            }
        };
        if cancel.load(Ordering::SeqCst) {
            cancelled = true;
            break;
        }
        if !incoming.is_empty()
            && let Err(e) = sender.feed_incoming(&incoming)
        {
            msg = format!("{e}");
            let tail = sender.drain_outgoing();
            if !flush_outgoing(session, &cancel, tail, &mut msg) {
                msg = format!("{e}，会话写入失败");
            }
            break;
        }
        if let Some((offset, len)) = sender.poll_file()
            && let Some((_, data)) = &sending
        {
            let start = offset as usize;
            let end = (start + len).min(data.len());
            if end > start
                && sender.feed_file(&data[start..end]).is_err()
            {
                msg = "文件数据喂入失败".into();
                let tail = sender.drain_outgoing();
                if !flush_outgoing(session, &cancel, tail, &mut msg) {
                    msg = "文件数据喂入失败，会话写入失败".into();
                }
                break;
            }
        }
        let mut session_complete = false;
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
                SessionComplete => session_complete = true,
            }
        }
        // 写尽最终应答生成的 ZFIN 或 OO，再判定传输成功。
        let tail = sender.drain_outgoing();
        if !flush_outgoing(session, &cancel, tail, &mut msg) {
            break;
        }
        if session_complete {
            ok = true;
            break;
        }
    }
    if !cancelled {
        let matched = finish_send(session, true, token, ok, &msg);
        if matched {
            let mut leftover = Vec::new();
            while let Ok(chunk) = rx.try_recv() {
                leftover.extend_from_slice(&chunk);
            }
            if !leftover.is_empty() {
                session.deliver_terminal(&leftover);
            }
        }
    }
}

/// 本地发起 trzsz 发送（sc_trzsz_send 后端）
pub(crate) fn trzsz_send(session: &'static Session, paths: &[String]) -> Result<(), ScError> {
    let Some((files, (rx, cancel, token))) = prepare_send(session, paths, false)? else {
        return Ok(());
    };
    let items = trzsz_items(files);
    if let Err(e) = std::thread::Builder::new()
        .name("squall-tz-send".into())
        .spawn(move || trzsz_send_drive(session, items, rx, cancel, token))
    {
        disarm_send(session, false, token);
        return Err(spawn_err(e));
    }
    Ok(())
}

/// Arc 共享版（Tauri 等宿主直接调用）：驱动线程持有 Arc 保活，行为与 FFI 版一致
pub fn trzsz_send_shared(session: Arc<Session>, paths: Vec<String>) -> Result<(), ScError> {
    let Some((files, (rx, cancel, token))) = prepare_send(&session, &paths, false)? else {
        return Ok(());
    };
    let items = trzsz_items(files);
    let driver_session = Arc::clone(&session);
    if let Err(e) = std::thread::Builder::new()
        .name("squall-tz-send".into())
        .spawn(move || trzsz_send_drive(&driver_session, items, rx, cancel, token))
    {
        disarm_send(&session, false, token);
        return Err(spawn_err(e));
    }
    Ok(())
}

fn trzsz_items(files: Vec<(String, Vec<u8>)>) -> Vec<squall_trzsz::TrzszSendItem> {
    files
        .into_iter()
        .map(|(name, data)| squall_trzsz::TrzszSendItem {
            rel_path: vec![name],
            is_dir: false,
            size: data.len() as u64,
            data,
        })
        .collect()
}

fn emit_trzsz_start(session: &Session, count: usize) {
    session.emit_event("trzsz_start", &serde_json::json!({
        "direction": "send", "count": count,
    }));
}

/// trzsz 发送驱动线程体（借用 Session；由 'static 引用或 Arc 保活）
fn trzsz_send_drive(
    session: &Session,
    items: Vec<squall_trzsz::TrzszSendItem>,
    rx: mpsc::Receiver<Vec<u8>>,
    cancel: Arc<AtomicBool>,
    token: u64,
) {
    let mut tz = squall_trzsz::TrzszSender::new(items, Default::default());
    tz.start();
    let mut ok = false;
    let mut msg = String::new();
    let mut cancelled = false;
    for _ in 0..2_000_000 {
        if cancel.load(Ordering::SeqCst) {
            cancelled = true;
            break;
        }
        let out = tz.drain_outgoing();
        if !flush_outgoing(session, &cancel, out, &mut msg) {
            break;
        }
        let incoming = match rx.recv_timeout(Duration::from_millis(2)) {
            Ok(data) => data,
            Err(mpsc::RecvTimeoutError::Timeout) => Vec::new(),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                cancelled = true;
                break;
            }
        };
        if cancel.load(Ordering::SeqCst) {
            cancelled = true;
            break;
        }
        if !incoming.is_empty()
            && let Err(e) = tz.feed_incoming(&incoming)
        {
            msg = format!("{e}");
            let tail = tz.drain_outgoing();
            if !flush_outgoing(session, &cancel, tail, &mut msg) {
                msg = format!("{e}，会话写入失败");
            }
            break;
        }
        // feed_incoming/最后应答可能刚排入尾包 EXIT，完成前先写尽并检查结果。
        let tail = tz.drain_outgoing();
        if !flush_outgoing(session, &cancel, tail, &mut msg) {
            break;
        }
        if tz.is_done() {
            ok = true;
            break;
        }
    }
    if !cancelled {
        let matched = finish_send(session, false, token, ok, &msg);
        if matched {
            let mut leftover = Vec::new();
            while let Ok(chunk) = rx.try_recv() {
                leftover.extend_from_slice(&chunk);
            }
            if !leftover.is_empty() {
                session.deliver_terminal(&leftover);
            }
        }
    }
}

/// 会话级取消（sc_zmodem_cancel / sc_trzsz_cancel 共用入口）
pub fn cancel(session: &Session, _kind: &str) -> Result<(), ScError> {
    let _write = session.xfer_writes.lock().unwrap();
    let mut ops = Vec::new();
    {
        let mut state = session.xfer.lock().unwrap();
        state.cancel_generation = state.cancel_generation.wrapping_add(1);
        let old = std::mem::replace(&mut state.mode, XferMode::Idle);
        let zmodem = match old {
            XferMode::Idle => return Ok(()),
            XferMode::ZmodemRecv { .. } => true,
            XferMode::ZmodemSend { ref cancel, .. } => {
                cancel.store(true, Ordering::SeqCst);
                true
            }
            XferMode::TrzszRecv { .. } => false,
            XferMode::TrzszSend { ref cancel, .. } => {
                cancel.store(true, Ordering::SeqCst);
                false
            }
        };
        clear_sniff(&mut state);
        abort_ops(&mut ops, zmodem, "已取消传输");
        drop(old);
    }
    apply_ops_sync(session, ops);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::c_char;
    use std::ffi::c_void;
    use std::io::Write;
    use std::path::PathBuf;
    use std::sync::Mutex;
    use std::time::Instant;

    struct SharedSink {
        data: Arc<Mutex<Vec<u8>>>,
        fail_on: Option<Vec<u8>>,
    }

    impl Write for SharedSink {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            if let Some(marker) = &self.fail_on
                && find_subslice(buf, marker).is_some()
            {
                return Err(std::io::Error::other("测试写入失败"));
            }
            self.data.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    struct Capture {
        data: Mutex<Vec<u8>>,
        chunks: Mutex<Vec<Vec<u8>>>,
        events: Mutex<Vec<serde_json::Value>>,
    }

    extern "C" fn on_data(user: *mut c_void, bytes: *const u8, len: usize) {
        // 安全：捕获器存活到关闭完成，回调内立即复制字节。
        let cap = unsafe { &*(user as *const Capture) };
        let bytes = unsafe { std::slice::from_raw_parts(bytes, len) };
        cap.data.lock().unwrap().extend_from_slice(bytes);
        cap.chunks.lock().unwrap().push(bytes.to_vec());
    }

    extern "C" fn on_event(user: *mut c_void, json: *const c_char, len: usize) {
        // 安全：捕获器存活到关闭完成，回调内立即解析。
        let cap = unsafe { &*(user as *const Capture) };
        let bytes = unsafe { std::slice::from_raw_parts(json.cast::<u8>(), len) };
        if let Ok(v) = serde_json::from_slice::<serde_json::Value>(bytes) {
            cap.events.lock().unwrap().push(v);
        }
    }

    fn capture_session() -> (Arc<Session>, Arc<Capture>, Arc<Mutex<Vec<u8>>>) {
        let session = Session::new_shell_state(80, 24);
        let cap = Arc::new(Capture {
            data: Mutex::new(Vec::new()),
            chunks: Mutex::new(Vec::new()),
            events: Mutex::new(Vec::new()),
        });
        let sink = Arc::new(Mutex::new(Vec::new()));
        session.install_test_writer(Box::new(SharedSink {
            data: Arc::clone(&sink),
            fail_on: None,
        }));
        let user = Arc::as_ptr(&cap) as *mut c_void;
        session.set_data_cb(on_data, user);
        session.set_event_cb(on_event, user);
        (session, cap, sink)
    }

    fn wait_until(timeout: Duration, mut condition: impl FnMut() -> bool) {
        let start = Instant::now();
        while !condition() {
            assert!(start.elapsed() < timeout, "等待条件超时");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "squall-xfer-{tag}-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn header_bytes(header: squall_zmodem::header::Header) -> Vec<u8> {
        header.encode()
    }

    fn assert_no_protocol_left(session: &Session) {
        let state = session.xfer.lock().unwrap();
        assert!(matches!(state.mode, XferMode::Idle));
        assert!(state.sniff.is_empty());
    }

    #[test]
    fn xfer_普通大块逐字节透传且不漏前缀() {
        for size in [4095usize, 4096, 4097, 8192] {
            let (session, cap, _) = capture_session();
            let input: Vec<u8> = (0..size).map(|i| b'a' + (i % 26) as u8).collect();
            session.dispatch_bytes(&input);
            assert_eq!(*cap.data.lock().unwrap(), input, "size {size}");
            assert_no_protocol_left(&session);
            session.close();
        }
    }

    #[test]
    fn xfer_无效帧类型和误匹配标记完整透传() {
        let (session, cap, sink) = capture_session();
        session.dispatch_bytes(b"before**\x18B0");
        session.dispatch_bytes(b"Xafter::TRZSZ:TRAN");
        session.dispatch_bytes(b"script");
        assert_eq!(*cap.data.lock().unwrap(), b"before**\x18B0Xafter::TRZSZ:TRANscript");
        assert!(sink.lock().unwrap().is_empty());
        assert_no_protocol_left(&session);
        session.close();
    }

    #[test]
    fn xfer_关闭时唤醒应答等待且拒绝迟到挂载() {
        for zmodem in [true, false] {
            let (session, _cap, _) = capture_session();
            let (rx, _, _) = arm_send_channel(&session, zmodem).unwrap();
            session.close();
            assert_eq!(rx.recv_timeout(Duration::from_secs(1)), Err(mpsc::RecvTimeoutError::Disconnected));
            assert_eq!(arm_send_channel(&session, zmodem).unwrap_err().code, codes::PEER_CLOSED);
        }
    }

    #[test]
    fn xfer_分段标记跨块识别且前置普通输出不丢() {
        let (session, cap, sink) = capture_session();
        let zrqinit = header_bytes(squall_zmodem::header::zrqinit_header());
        // 先发普通文本与半截标记
        let first = b"hello **\x18B";
        session.dispatch_bytes(first);
        assert_eq!(*cap.data.lock().unwrap(), b"hello ");
        // 再发剩余触发字节与帧内容
        let mut rest = vec![b'0'];
        rest.extend_from_slice(&zrqinit[5..]);
        session.dispatch_bytes(&rest);
        assert_eq!(*sink.lock().unwrap(), squall_zmodem::Receiver::new().drain_outgoing());
        assert_eq!(*cap.data.lock().unwrap(), b"hello ");
        assert_eq!(
            cap.events.lock().unwrap().iter().filter(|e| e["type"] == "zmodem_start" || e["type"] == "zmodem_end").count(),
            0
        );
        // 协议状态下取消，恢复普通输出
        cancel(&session, "zmodem").unwrap();
        sink.lock().unwrap().clear();
        session.dispatch_bytes(b"after");
        assert_eq!(*cap.data.lock().unwrap(), b"hello after");
        assert!(cap.events.lock().unwrap().iter().any(|e| e["type"] == "zmodem_end" && e["payload"]["ok"] == false));
        session.close();
    }

    #[test]
    fn xfer_trzsz分段标记前缀透传且初始行喂入状态机() {
        let (session, cap, sink) = capture_session();
        session.dispatch_bytes(b"pre::TRZ");
        assert_eq!(*cap.data.lock().unwrap(), b"pre");
        let act = squall_trzsz::encode_buffer(b"{}");
        session.dispatch_bytes(format!("SZ:TRANSFER:#ACT:{act}\n").as_bytes());
        let written = String::from_utf8(sink.lock().unwrap().clone()).unwrap();
        assert!(written.contains("#ACT:"), "应回应 ACT: {written}");
        assert!(cap.events.lock().unwrap().iter().any(|e| e["type"] == "trzsz_start"));
        assert_eq!(*cap.data.lock().unwrap(), b"pre");
        cancel(&session, "trzsz").unwrap();
        session.close();
    }

    #[test]
    fn xfer_末尾疑似前缀无后续输入及时透传() {
        for (prefix, expected) in [
            (b"prompt".as_slice(), b"prompt*".to_vec()),
            (b"line".as_slice(), b"line::TRZSZ:TRANS".to_vec()),
        ] {
            let (session, cap, _) = capture_session();
            session.dispatch_bytes(prefix);
            assert_eq!(*cap.data.lock().unwrap(), prefix);
            let suffix = &expected[prefix.len()..];
            session.dispatch_bytes(suffix);
            // 后缀是疑似前缀，先暂留；无后续输入时须在超时内透传
            assert_eq!(*cap.data.lock().unwrap(), prefix);
            wait_until(Duration::from_secs(2), || {
                cap.data.lock().unwrap().as_slice() == expected.as_slice()
            });
            assert_no_protocol_left(&session);
            session.close();
        }
    }

    #[test]
    fn xfer_协议启动与收尾不重复取锁() {
        // 覆盖原实现中 on_incoming 持锁调用 start/finish 的重入死锁路径。
        let (session, cap, sink) = capture_session();
        let (done_tx, done_rx) = mpsc::channel();
        let encoded = squall_trzsz::encode_buffer(b"{}");
        let wire = format!("::TRZSZ:TRANSFER:#ACT:{encoded}\n#CFG:{encoded}\n#NUM:0\n");
        let worker = Arc::clone(&session);
        let spawn = std::thread::spawn(move || {
            worker.dispatch_bytes(wire.as_bytes());
            done_tx.send(()).unwrap();
        });
        done_rx.recv_timeout(Duration::from_secs(3)).expect("发现协议不应死锁");
        spawn.join().unwrap();
        assert!(cap.events.lock().unwrap().iter().any(|e| e["type"] == "trzsz_start"));
        assert!(cap.events.lock().unwrap().iter().any(|e| e["type"] == "trzsz_end" && e["payload"]["ok"] == true));
        assert!(!sink.lock().unwrap().is_empty());
        // 收尾后普通输出仍能到达终端
        session.dispatch_bytes(b"plain-after");
        assert_eq!(*cap.data.lock().unwrap(), b"plain-after");
        assert_no_protocol_left(&session);
        session.close();
    }

    #[test]
    fn xfer_zmodem接收应答与取消后新输入归属() {
        let (session, cap, sink) = capture_session();
        let zrqinit = header_bytes(squall_zmodem::header::zrqinit_header());
        session.dispatch_bytes(&zrqinit);
        assert_eq!(*sink.lock().unwrap(), squall_zmodem::Receiver::new().drain_outgoing());
        sink.lock().unwrap().clear();
        cancel(&session, "zmodem").unwrap();
        assert!(!sink.lock().unwrap().is_empty(), "取消应写中止序列");
        sink.lock().unwrap().clear();
        session.dispatch_bytes(b"new-output");
        assert_eq!(*cap.data.lock().unwrap(), b"new-output");
        assert_no_protocol_left(&session);
        session.close();
    }

    #[test]
    fn xfer_zmodem同块多子包落盘后仍能接收终端输出() {
        let (session, cap, sink) = capture_session();
        let name = format!("multi-{}.bin", std::process::id());
        let path = PathBuf::from(download_dir()).join(&name);
        let payload: Vec<_> = (0..24000).map(|i| (i % 251) as u8).collect();
        let mut sender = squall_zmodem::Sender::new(true);
        sender.start_file(&name, payload.len() as u64, 0).unwrap();
        for _ in 0..20 {
            let mut wire = sender.drain_outgoing();
            while let Some((offset, len)) = sender.poll_file() {
                let start = offset as usize;
                sender.feed_file(&payload[start..start + len]).unwrap();
                wire.extend(sender.drain_outgoing());
            }
            if wire == b"OO" { break; }
            session.dispatch_bytes(&wire);
            let reply = std::mem::take(&mut *sink.lock().unwrap());
            sender.feed_incoming(&reply).unwrap();
            if let Some(squall_zmodem::transmission::SenderEvent::FileComplete) = sender.poll_event() {
                sender.finish_session().unwrap();
            }
        }
        assert_no_protocol_left(&session);
        assert_eq!(std::fs::read(&path).unwrap(), payload);
        assert_eq!(cap.events.lock().unwrap().iter().filter(|e| e["type"] == "zmodem_end").count(), 1);
        session.dispatch_bytes(b"ready");
        assert_eq!(*cap.data.lock().unwrap(), b"ready");
        session.close();
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn xfer_空清单只结束一次且不干扰在途传输() {
        let (session, cap, _) = capture_session();
        zmodem_send_shared(session.clone(), vec![]).unwrap();
        trzsz_send_shared(session.clone(), vec![]).unwrap();
        let (rx, _, _) = arm_send_channel(&session, true).unwrap();
        assert!(trzsz_send_shared(session.clone(), vec![]).is_err());
        session.dispatch_bytes(b"reply");
        assert_eq!(rx.recv_timeout(Duration::from_secs(1)).unwrap(), b"reply");
        let events = cap.events.lock().unwrap();
        assert_eq!(events.len(), 2);
        assert_eq!(events[0]["type"], "zmodem_end");
        assert_eq!(events[1]["type"], "trzsz_end");
        assert!(events.iter().all(|e| e["payload"]["ok"] == false));
        drop(events);
        session.close();
    }

    #[test]
    fn xfer_多文件预读失败整批停止且两条入口一致() {
        let dir = temp_dir("prep");
        let good = dir.join("good.txt");
        std::fs::write(&good, b"hello").unwrap();
        let missing = dir.join("missing.txt");
        let paths = vec![
            good.to_string_lossy().into_owned(),
            missing.to_string_lossy().into_owned(),
        ];

        // Arc 入口
        let (session, cap, sink) = capture_session();
        let err = zmodem_send_shared(Arc::clone(&session), paths.clone()).unwrap_err();
        assert_eq!(err.code, codes::LOCAL_IO);
        assert!(err.message.contains("missing.txt"));
        assert!(sink.lock().unwrap().is_empty(), "准备失败不得启动协议");
        assert!(cap.events.lock().unwrap().is_empty());
        assert_no_protocol_left(&session);
        let err_tz = trzsz_send_shared(Arc::clone(&session), paths.clone()).unwrap_err();
        assert_eq!(err_tz.code, codes::LOCAL_IO);
        assert!(cap.events.lock().unwrap().is_empty());
        assert_no_protocol_left(&session);
        // 失败后仍可正常发起下一次发送
        zmodem_send_shared(Arc::clone(&session), vec![good.to_string_lossy().into_owned()]).unwrap();
        wait_until(Duration::from_secs(2), || {
            cap.events.lock().unwrap().iter().any(|e| e["type"] == "zmodem_start")
        });
        cancel(&session, "zmodem").unwrap();
        wait_until(Duration::from_secs(2), || Arc::strong_count(&session) == 1);
        session.close();

        // C ABI 入口（与 Arc 路径共用准备逻辑，错误一致）
        let raw = Arc::into_raw(Session::new_shell_state(80, 24));
        // 安全：测试持有唯一 Arc 并在此后立即收回。
        let stat: &'static Session = unsafe { &*raw };
        let err_static = zmodem_send(stat, &paths).unwrap_err();
        assert_eq!(err_static.code, err.code);
        assert_eq!(err_static.message, err.message);
        let err_static_tz = trzsz_send(stat, &paths).unwrap_err();
        assert_eq!(err_static_tz.code, err_tz.code);
        assert_eq!(err_static_tz.message, err_tz.message);
        // 安全：收回上面 into_raw 的唯一所有权。
        let arc = unsafe { Arc::from_raw(raw) };
        arc.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn xfer_zmodem发送完成写尽尾包且不需后续输入() {
        let dir = temp_dir("zm-tail");
        let file = dir.join("tail.bin");
        let payload: Vec<u8> = (0..4000u32).map(|i| (i % 251) as u8).collect();
        std::fs::write(&file, &payload).unwrap();

        let (session, cap, sink) = capture_session();
        zmodem_send_shared(Arc::clone(&session), vec![file.to_string_lossy().into_owned()]).unwrap();
        wait_until(Duration::from_secs(2), || !sink.lock().unwrap().is_empty());

        let mut peer = squall_zmodem::Receiver::new();
        let mut sent = 0usize;
        let mut received = Vec::new();
        let mut peer_complete = false;
        let start = Instant::now();
        while !(peer_complete && Arc::strong_count(&session) == 1) {
            assert!(start.elapsed() < Duration::from_secs(4), "zmodem 发送未自行结束");
            let out = {
                let buf = sink.lock().unwrap();
                let chunk = buf[sent..].to_vec();
                sent = buf.len();
                chunk
            };
            if !out.is_empty() {
                peer.feed_incoming(&out).unwrap();
            }
            received.extend_from_slice(&peer.drain_file());
            while let Some(ev) = peer.poll_event() {
                if matches!(ev, squall_zmodem::transmission::ReceiverEvent::SessionComplete) {
                    peer_complete = true;
                }
            }
            let reply = peer.drain_outgoing();
            if !reply.is_empty() {
                session.dispatch_bytes(&reply);
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        assert!(sink.lock().unwrap().ends_with(b"OO"), "完成前应写尽 OO 尾包");
        let events = cap.events.lock().unwrap();
        let ends: Vec<_> = events.iter().filter(|e| e["type"] == "zmodem_end").collect();
        assert_eq!(ends.len(), 1);
        assert_eq!(ends[0]["payload"]["ok"], true);
        drop(events);
        assert_eq!(received, payload);
        assert_no_protocol_left(&session);
        session.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn xfer_trzsz发送完成写尽尾包且无尾分支可结束() {
        let dir = temp_dir("tz-tail");
        let file = dir.join("tail.txt");
        let payload = b"trzsz tail payload".to_vec();
        std::fs::write(&file, &payload).unwrap();

        // 1) 完整会话：对端等待 EXIT，尾包写尽后才结束
        let session = Session::new_shell_state(80, 24);
        let sink = Arc::new(Mutex::new(Vec::new()));
        session.install_test_writer(Box::new(SharedSink { data: Arc::clone(&sink), fail_on: None }));
        trzsz_send_shared(Arc::clone(&session), vec![file.to_string_lossy().into_owned()]).unwrap();
        let mut peer = FakeTrzPeer::default();
        let mut sent = 0usize;
        let start = Instant::now();
        while Arc::strong_count(&session) > 1 {
            assert!(start.elapsed() < Duration::from_secs(4), "trzsz 发送未自行结束");
            let out = {
                let buf = sink.lock().unwrap();
                let chunk = buf[sent..].to_vec();
                sent = buf.len();
                chunk
            };
            if !out.is_empty() {
                peer.feed(&out);
            }
            let reply = peer.take_reply();
            if !reply.is_empty() {
                session.dispatch_bytes(&reply);
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        {
            let buf = sink.lock().unwrap();
            peer.feed(&buf[sent..]);
        }
        assert!(peer.saw_exit, "完成前应写尽 EXIT 尾包");
        assert_eq!(peer.saved, vec![("tail.txt".to_string(), payload.clone())]);
        assert_no_protocol_left(&session);
        session.close();

        // 2) 无需尾包的分支：对端主动 EXIT 直接完成
        let session2 = Session::new_shell_state(80, 24);
        let sink2 = Arc::new(Mutex::new(Vec::new()));
        session2.install_test_writer(Box::new(SharedSink { data: Arc::clone(&sink2), fail_on: None }));
        let cap2 = Arc::new(Capture { data: Mutex::new(Vec::new()), chunks: Mutex::new(Vec::new()), events: Mutex::new(Vec::new()) });
        let user2 = Arc::as_ptr(&cap2) as *mut c_void;
        session2.set_event_cb(on_event, user2);
        trzsz_send_shared(Arc::clone(&session2), vec![file.to_string_lossy().into_owned()]).unwrap();
        wait_until(Duration::from_secs(2), || !sink2.lock().unwrap().is_empty());
        let before = sink2.lock().unwrap().len();
        session2.dispatch_bytes(b"#EXIT:eA==\n");
        wait_until(Duration::from_secs(2), || Arc::strong_count(&session2) == 1);
        assert_eq!(sink2.lock().unwrap().len(), before, "对端 EXIT 无需再发尾包");
        assert!(cap2.events.lock().unwrap().iter().any(|e| e["type"] == "trzsz_end" && e["payload"]["ok"] == true));
        session2.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn xfer_尾包写失败时以错误收口() {
        // zmodem：OO 尾包写入失败，事件应上报失败
        let dir = temp_dir("tail-fail");
        let file = dir.join("tail.txt");
        std::fs::write(&file, b"tail failure payload").unwrap();
        let session = Session::new_shell_state(80, 24);
        let sink = Arc::new(Mutex::new(Vec::new()));
        session.install_test_writer(Box::new(SharedSink {
            data: Arc::clone(&sink),
            fail_on: Some(b"OO".to_vec()),
        }));
        let cap = Arc::new(Capture { data: Mutex::new(Vec::new()), chunks: Mutex::new(Vec::new()), events: Mutex::new(Vec::new()) });
        let user = Arc::as_ptr(&cap) as *mut c_void;
        session.set_event_cb(on_event, user);
        zmodem_send_shared(Arc::clone(&session), vec![file.to_string_lossy().into_owned()]).unwrap();
        wait_until(Duration::from_secs(2), || !sink.lock().unwrap().is_empty());
        let mut peer = squall_zmodem::Receiver::new();
        let mut sent = 0usize;
        let start = Instant::now();
        while Arc::strong_count(&session) > 1 {
            assert!(start.elapsed() < Duration::from_secs(4), "尾包写失败后驱动未退出");
            let out = {
                let buf = sink.lock().unwrap();
                let chunk = buf[sent..].to_vec();
                sent = buf.len();
                chunk
            };
            if !out.is_empty() {
                peer.feed_incoming(&out).unwrap();
            }
            let _ = peer.drain_file();
            received_peer_events(&mut peer);
            let reply = peer.drain_outgoing();
            if !reply.is_empty() {
                session.dispatch_bytes(&reply);
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        assert!(cap.events.lock().unwrap().iter().any(|e| {
            e["type"] == "zmodem_end" && e["payload"]["ok"] == false && e["payload"]["message"] == "会话写入失败"
        }));
        session.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn received_peer_events(peer: &mut squall_zmodem::Receiver) {
        while peer.poll_event().is_some() {}
    }

    #[test]
    fn xfer_旧驱动延迟写入不得越过中止序列() {
        for zmodem in [true, false] {
            let (session, _cap, sink) = capture_session();
            let (old_rx, old_cancel, old_token) = arm_send_channel(&session, zmodem).unwrap();
            cancel(&session, if zmodem { "zmodem" } else { "trzsz" }).unwrap();
            let aborted = sink.lock().unwrap().clone();
            assert!(!aborted.is_empty());
            let (new_rx, _, _) = arm_send_channel(&session, zmodem).unwrap();
            let mut message = String::new();
            assert!(!flush_outgoing(&session, &old_cancel, b"old".to_vec(), &mut message));
            assert!(!finish_send(&session, zmodem, old_token, true, ""));
            assert_eq!(*sink.lock().unwrap(), aborted);
            session.dispatch_bytes(b"new");
            assert_eq!(old_rx.try_recv(), Err(mpsc::TryRecvError::Disconnected));
            assert_eq!(new_rx.try_recv().unwrap(), b"new");
            session.close();
        }
    }

    #[test]
    fn xfer_取消旧驱动并立即重发不争用应答() {
        let dir = temp_dir("cancel-resend");
        let file = dir.join("a.txt");
        std::fs::write(&file, b"first file payload").unwrap();
        let (session, _cap, sink) = capture_session();
        let path = file.to_string_lossy().into_owned();
        zmodem_send_shared(Arc::clone(&session), vec![path.clone()]).unwrap();
        wait_until(Duration::from_secs(2), || !sink.lock().unwrap().is_empty());
        assert_eq!(Arc::strong_count(&session), 2);
        cancel(&session, "zmodem").unwrap();
        // 不等待旧线程退出就发起第二次发送。
        sink.lock().unwrap().clear();

        // 立即重发，新驱动独立通道
        zmodem_send_shared(Arc::clone(&session), vec![path]).unwrap();
        wait_until(Duration::from_secs(2), || Arc::strong_count(&session) == 2);
        wait_until(Duration::from_secs(2), || !sink.lock().unwrap().is_empty());
        let before = sink.lock().unwrap().len();
        let zrinit = header_bytes(squall_zmodem::header::create_zrinit(
            8192,
            squall_zmodem::header::zrinit_flags::CANOVIO | squall_zmodem::header::zrinit_flags::CANFC32,
        ));
        // 对端 ZRINIT 只应作用于新驱动（旧驱动已退出）
        session.dispatch_bytes(&zrinit);
        wait_until(Duration::from_secs(2), || sink.lock().unwrap().len() > before);
        let written = sink.lock().unwrap().clone();
        assert!(written.len() > before);
        cancel(&session, "zmodem").unwrap();
        wait_until(Duration::from_secs(2), || Arc::strong_count(&session) == 1);
        assert_no_protocol_left(&session);
        session.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn xfer_本地pty双协议握手取消后恢复普通输出() {
        let dir = temp_dir("pty-protocol");
        let act = squall_trzsz::encode_buffer(b"{}");
        let mut trz = squall_trzsz::TrzszReceiver::new(Default::default());
        trz.feed_incoming(format!("#ACT:{act}\n").as_bytes()).unwrap();
        let tz_reply = trz.drain_outgoing();
        let zm_reply = squall_zmodem::Receiver::new().drain_outgoing();
        let fail = format!("#fail:{}\n", squall_trzsz::encode_buffer(b"cancelled"));
        let script = format!(
            "stty raw -echo; printf '**\\030B00'; dd bs=1 count={} of=zm 2>/dev/null; \
             printf 'first'; printf '::TRZSZ:TRANSFER:#ACT:{act}\\n'; \
             dd bs=1 count={} of=tz 2>/dev/null; printf 'second'",
            zm_reply.len() + 10, tz_reply.len() + fail.len(),
        );
        let cfg = serde_json::from_value(serde_json::json!({
            "kind":"local", "command":"/bin/sh", "args":["-c",script], "cwd":dir,
            "env":[["HOME",dir],["ENV","/dev/null"],["BASH_ENV","/dev/null"]],
        })).unwrap();
        let session = Session::new_local(&cfg).unwrap();
        let cap = Arc::new(Capture {
            data: Mutex::new(Vec::new()), chunks: Mutex::new(Vec::new()), events: Mutex::new(Vec::new()),
        });
        struct CloseOnDrop<'a>(&'a Session);
        impl Drop for CloseOnDrop<'_> {
            fn drop(&mut self) { self.0.close(); }
        }
        let _guard = CloseOnDrop(&session);
        session.set_data_cb(on_data, Arc::as_ptr(&cap) as *mut c_void);
        let limit = Duration::from_secs(4);
        for (name, reply, abort) in [("zm", zm_reply, vec![24; 10]), ("tz", tz_reply, fail.into_bytes())] {
            let path = dir.join(name);
            wait_until(limit, || std::fs::read(&path).is_ok_and(|data| data == reply));
            cancel(&session, name).unwrap();
            wait_until(limit, || std::fs::read(&path).is_ok_and(|data| data.len() == reply.len() + abort.len()));
            assert_eq!(std::fs::read(path).unwrap(), [reply, abort].concat());
        }
        wait_until(limit, || *cap.data.lock().unwrap() == b"firstsecond");
        session.close();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[test]
    fn xfer_本地pty大块输出与疑似前缀延时透传() {
        let dir = temp_dir("pty");
        let payload = "a".repeat(8192);
        let script = format!("printf '%s' '{payload}tail*'; sleep 0.4; printf '%s' 'eof::TRZ'");
        let cfg: crate::session::SessionConfig = serde_json::from_value(serde_json::json!({
            "kind": "local", "command": "/bin/sh", "args": ["-c", script],
            "cwd": dir.to_str().unwrap(),
            "env": [
                ["HOME", dir.to_str().unwrap()],
                ["ENV", "/dev/null"],
                ["BASH_ENV", "/dev/null"],
            ],
        }))
        .unwrap();
        let session = Session::new_local(&cfg).unwrap();
        let cap = Arc::new(Capture {
            data: Mutex::new(Vec::new()),
            chunks: Mutex::new(Vec::new()),
            events: Mutex::new(Vec::new()),
        });
        let user = Arc::as_ptr(&cap) as *mut c_void;
        session.set_data_cb(on_data, user);
        session.set_event_cb(on_event, user);
        let expected = format!("{payload}tail*eof::TRZ");
        wait_until(Duration::from_secs(4), || {
            cap.data.lock().unwrap().len() >= expected.len()
        });
        assert_eq!(String::from_utf8_lossy(&cap.data.lock().unwrap()), expected);
        assert_no_protocol_left(&session);
        session.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 简化远端 trz 服务端，用于驱动发送尾包回放（复用协议文本模式）。
    #[derive(Default)]
    struct FakeTrzPeer {
        buf: Vec<u8>,
        reply: Vec<u8>,
        saved: Vec<(String, Vec<u8>)>,
        current: Option<(String, Vec<u8>)>,
        saw_exit: bool,
    }

    impl FakeTrzPeer {
        fn take_reply(&mut self) -> Vec<u8> {
            std::mem::take(&mut self.reply)
        }

        fn feed(&mut self, data: &[u8]) {
            self.buf.extend_from_slice(data);
            while let Some(idx) = self.buf.iter().position(|&b| b == b'\n') {
                let line: Vec<u8> = self.buf.drain(..=idx).collect();
                let mut text = String::from_utf8_lossy(&line).to_string();
                if text.ends_with('\n') {
                    text.pop();
                    if text.ends_with('\r') {
                        text.pop();
                    }
                }
                self.on_line(&text);
            }
        }

        fn on_line(&mut self, text: &str) {
            let Some(colon) = text.find(':') else { return };
            if colon == 0 {
                return;
            }
            let typ = &text[1..colon];
            let payload = &text[colon + 1..];
            match typ {
                "ACT" | "CFG" => self.reply.extend_from_slice(b"#SUCC:1\n"),
                "NUM" => {
                    let n = payload.trim().parse::<usize>().unwrap_or(0);
                    self.reply.extend_from_slice(format!("#SUCC:{n}\n").as_bytes());
                }
                "NAME" => {
                    let name = squall_trzsz::decode_buffer(payload)
                        .ok()
                        .map(|b| String::from_utf8_lossy(&b).to_string())
                        .unwrap_or_default();
                    let name = name.trim_matches('"').to_string();
                    self.current = Some((name.clone(), Vec::new()));
                    self.reply.extend_from_slice(
                        format!("#SUCC:{}\n", squall_trzsz::encode_buffer(name.as_bytes())).as_bytes(),
                    );
                }
                "SIZE" => {
                    self.reply.extend_from_slice(format!("#SUCC:{}\n", payload.trim()).as_bytes());
                }
                "DATA" => {
                    if let Ok(data) = squall_trzsz::decode_buffer(payload) {
                        if let Some((_, buf)) = self.current.as_mut() {
                            buf.extend_from_slice(&data);
                        }
                        self.reply.extend_from_slice(format!("#SUCC:{}\n", data.len()).as_bytes());
                    }
                }
                "MD5" => {
                    if let Some(done) = self.current.take() {
                        self.saved.push(done);
                    }
                    self.reply.extend_from_slice(format!("#SUCC:{payload}\n").as_bytes());
                }
                "EXIT" => self.saw_exit = true,
                _ => {}
            }
        }
    }

    #[test]
    fn xfer_trzsz尾包写失败收口且不等待后续输入() {
        let dir = temp_dir("tz-tail-fail");
        let file = dir.join("f.txt");
        std::fs::write(&file, b"trzsz failure payload").unwrap();
        let session = Session::new_shell_state(80, 24);
        let sink = Arc::new(Mutex::new(Vec::new()));
        session.install_test_writer(Box::new(SharedSink {
            data: Arc::clone(&sink),
            fail_on: Some(b"#EXIT:".to_vec()),
        }));
        let cap = Arc::new(Capture { data: Mutex::new(Vec::new()), chunks: Mutex::new(Vec::new()), events: Mutex::new(Vec::new()) });
        let user = Arc::as_ptr(&cap) as *mut c_void;
        session.set_event_cb(on_event, user);
        trzsz_send_shared(Arc::clone(&session), vec![file.to_string_lossy().into_owned()]).unwrap();
        let mut peer = FakeTrzPeer::default();
        let mut sent = 0usize;
        let start = Instant::now();
        while Arc::strong_count(&session) > 1 {
            assert!(start.elapsed() < Duration::from_secs(4), "尾包写失败后未结束");
            let out = {
                let buf = sink.lock().unwrap();
                let chunk = buf[sent..].to_vec();
                sent = buf.len();
                chunk
            };
            if !out.is_empty() {
                peer.feed(&out);
            }
            let reply = peer.take_reply();
            if !reply.is_empty() {
                session.dispatch_bytes(&reply);
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        assert!(cap.events.lock().unwrap().iter().any(|e| {
            e["type"] == "trzsz_end" && e["payload"]["ok"] == false && e["payload"]["message"] == "会话写入失败"
        }));
        session.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    type GatedSend = (mpsc::Receiver<()>, mpsc::Sender<()>, std::thread::JoinHandle<Result<(), ScError>>);
    fn gated_send(
        session: Arc<Session>,
        paths: Vec<String>,
        zmodem: bool,
        phase: SendPhase,
    ) -> GatedSend {
        let (reached, reached_rx) = mpsc::channel();
        let (release_tx, release) = mpsc::channel();
        let handle = std::thread::spawn(move || {
            SEND_GATE.with(|slot| *slot.borrow_mut() = Some(SendGate { phase, reached, release }));
            if zmodem {
                zmodem_send_shared(session, paths)
            } else {
                trzsz_send_shared(session, paths)
            }
        });
        (reached_rx, release_tx, handle)
    }

    fn active_send_token(session: &Session, zmodem: bool) -> Option<u64> {
        match (&session.xfer.lock().unwrap().mode, zmodem) {
            (XferMode::ZmodemSend { token, .. }, true) => Some(*token),
            (XferMode::TrzszSend { token, .. }, false) => Some(*token),
            _ => None,
        }
    }

    #[test]
    fn xfer_挂载后立即取消仍先启动再结束() {
        let dir = temp_dir("mounted-cancel");
        let file = dir.join("send.txt");
        std::fs::write(&file, b"data").unwrap();
        for (zmodem, kind) in [(false, "trzsz"), (true, "zmodem")] {
            let (session, cap, _) = capture_session();
            let (mounted, release, handle) = gated_send(
                Arc::clone(&session), vec![file.to_string_lossy().into_owned()], zmodem, SendPhase::Mounted,
            );
            mounted.recv_timeout(Duration::from_secs(3)).unwrap();
            cancel(&session, "zmodem").unwrap();
            release.send(()).unwrap();
            handle.join().unwrap().unwrap();
            wait_until(Duration::from_secs(2), || Arc::strong_count(&session) == 1);
            session.close();
            let events = cap.events.lock().unwrap();
            let types: Vec<_> = events.iter().map(|event| event["type"].as_str().unwrap()).collect();
            assert_eq!(types, [format!("{kind}_start"), format!("{kind}_end")]);
            assert_eq!(events[1]["payload"]["ok"], false);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn xfer_预读期间取消阻止两种协议启动() {
        for (zmodem, kind, start_event, end_event) in [
            (true, "zmodem", "zmodem_start", "zmodem_end"),
            (false, "trzsz", "trzsz_start", "trzsz_end"),
        ] {
            let dir = temp_dir(if zmodem { "prep-cancel-zm" } else { "prep-cancel-tz" });
            let old_file = dir.join("old.txt");
            std::fs::write(&old_file, b"prepared payload").unwrap();
            let old_path = old_file.to_string_lossy().into_owned();
            let (session, cap, sink) = capture_session();

            let (reached_rx, release_tx, handle) =
                gated_send(Arc::clone(&session), vec![old_path], zmodem, SendPhase::Read);
            reached_rx.recv_timeout(Duration::from_secs(3)).expect("预读应停在闸门");
            // 准备期不得吞终端字节，也不得提前发事件或写协议字节。
            session.dispatch_bytes(b"prompt");
            assert_eq!(*cap.data.lock().unwrap(), b"prompt");
            assert!(cap.events.lock().unwrap().is_empty(), "预读期间不得提前发事件");
            assert!(sink.lock().unwrap().is_empty(), "预读期间不得写字节");

            // Windows 菜单两种协议均发送同一个会话级取消请求。
            cancel(&session, "zmodem").unwrap();
            release_tx.send(()).unwrap();
            let old = handle.join().unwrap();

            let events = cap.events.lock().unwrap().clone();
            let old_started = events.iter().any(|e| e["type"] == start_event || e["type"] == end_event);
            let old_bytes = sink.lock().unwrap().clone();
            if old_started {
                // 缺陷路径（修复前）：旧请求已启动，先收尾停止驱动再断言，避免失败后残留后台线程。
                let _ = cancel(&session, kind);
                wait_until(Duration::from_secs(2), || Arc::strong_count(&session) == 1);
            }
            assert!(old.is_ok(), "预读期间取消应静默结束: {old:?}");
            assert!(!old_started, "取消后的旧请求不得启动或收尾: {events:?}");
            assert!(old_bytes.is_empty(), "取消后的旧请求不得写发送字节");
            assert_no_protocol_left(&session);

            // 立即重发：新请求正常发启动事件并开始写协议字节。
            let next_file = dir.join("next.txt");
            std::fs::write(&next_file, b"resent payload").unwrap();
            let next_path = next_file.to_string_lossy().into_owned();
            let sent = if zmodem {
                zmodem_send_shared(Arc::clone(&session), vec![next_path])
            } else {
                trzsz_send_shared(Arc::clone(&session), vec![next_path])
            };
            assert!(sent.is_ok());
            wait_until(Duration::from_secs(2), || {
                cap.events.lock().unwrap().iter().filter(|e| e["type"] == start_event).count() == 1
            });
            wait_until(Duration::from_secs(2), || !sink.lock().unwrap().is_empty());
            assert_eq!(Arc::strong_count(&session), 2, "重发驱动应持有会话");
            cancel(&session, kind).unwrap();
            wait_until(Duration::from_secs(2), || Arc::strong_count(&session) == 1);
            assert_no_protocol_left(&session);
            session.close();
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn xfer_预读取消后立即重发不受旧请求影响() {
        for (zmodem, kind, start_event) in [
            (true, "zmodem", "zmodem_start"),
            (false, "trzsz", "trzsz_start"),
        ] {
            let dir = temp_dir(if zmodem { "prep-resend-zm" } else { "prep-resend-tz" });
            let old_file = dir.join("old.txt");
            let new_file = dir.join("new.txt");
            std::fs::write(&old_file, b"old payload").unwrap();
            std::fs::write(&new_file, b"new payload").unwrap();
            let old_path = old_file.to_string_lossy().into_owned();
            let new_path = new_file.to_string_lossy().into_owned();
            let (session, cap, sink) = capture_session();

            let (reached_rx, release_tx, handle) =
                gated_send(Arc::clone(&session), vec![old_path], zmodem, SendPhase::Read);
            reached_rx.recv_timeout(Duration::from_secs(3)).expect("预读应停在闸门");
            cancel(&session, kind).unwrap();

            // 旧请求仍停在预读时立即重发。
            let sent = if zmodem {
                zmodem_send_shared(Arc::clone(&session), vec![new_path])
            } else {
                trzsz_send_shared(Arc::clone(&session), vec![new_path])
            };
            assert!(sent.is_ok());
            wait_until(Duration::from_secs(2), || {
                cap.events.lock().unwrap().iter().filter(|e| e["type"] == start_event).count() == 1
            });
            wait_until(Duration::from_secs(2), || !sink.lock().unwrap().is_empty());
            let token_before = active_send_token(&session, zmodem).expect("新请求应已挂载发送模式");

            // 放行旧请求：不得追加事件、字节，也不得改动新请求的协议状态。
            release_tx.send(()).unwrap();
            let old = handle.join().unwrap();
            let token_after = active_send_token(&session, zmodem);
            let events_after = cap.events.lock().unwrap().clone();
            let bytes_after = sink.lock().unwrap().clone();

            // 先收尾新传输再断言，避免缺陷路径失败后遗留驱动线程。
            cancel(&session, kind).unwrap();
            wait_until(Duration::from_secs(2), || Arc::strong_count(&session) == 1);
            assert!(old.is_ok(), "取消后的旧请求应静默结束: {old:?}");
            assert_eq!(token_after, Some(token_before), "旧请求不得改动新传输状态");
            assert_eq!(events_after.iter().filter(|e| e["type"] == start_event).count(), 1);
            assert!(
                events_after.iter().all(|e| e["type"] != "zmodem_end" && e["type"] != "trzsz_end"),
                "旧请求不得追加收尾事件: {events_after:?}"
            );
            assert!(!bytes_after.is_empty(), "新请求应已发送协议字节");
            assert_no_protocol_left(&session);
            session.close();
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn xfer_预读期间关闭会话阻止启动() {
        for (zmodem, start_event) in [(true, "zmodem_start"), (false, "trzsz_start")] {
            let dir = temp_dir(if zmodem { "prep-close-zm" } else { "prep-close-tz" });
            let file = dir.join("close.txt");
            std::fs::write(&file, b"close payload").unwrap();
            let path = file.to_string_lossy().into_owned();
            let (session, cap, sink) = capture_session();
            let (reached_rx, release_tx, handle) =
                gated_send(Arc::clone(&session), vec![path], zmodem, SendPhase::Read);
            reached_rx.recv_timeout(Duration::from_secs(3)).expect("预读应停在闸门");
            session.close();
            release_tx.send(()).unwrap();
            let old = handle.join().unwrap();
            assert_eq!(old.unwrap_err().code, codes::PEER_CLOSED);
            assert!(sink.lock().unwrap().is_empty(), "关闭后旧请求不得写发送字节");
            assert!(cap.events.lock().unwrap().iter().all(|e| e["type"] != start_event));
            assert_no_protocol_left(&session);
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn xfer_预读期间取消空清单不发中止序列() {
        for (zmodem, kind) in [(true, "zmodem"), (false, "trzsz")] {
            let (session, cap, sink) = capture_session();
            let (reached_rx, release_tx, handle) =
                gated_send(Arc::clone(&session), Vec::new(), zmodem, SendPhase::Read);
            reached_rx.recv_timeout(Duration::from_secs(3)).expect("预读应停在闸门");
            cancel(&session, kind).unwrap();
            release_tx.send(()).unwrap();
            let old = handle.join().unwrap();
            let bytes = sink.lock().unwrap().clone();
            let events = cap.events.lock().unwrap().clone();
            assert_no_protocol_left(&session);
            session.close();

            assert!(old.is_ok(), "取消后的空清单请求应静默结束: {old:?}");
            assert!(bytes.is_empty(), "取消后不得补发中止序列: {bytes:?}");
            assert!(events.is_empty(), "取消后不得补发结束事件: {events:?}");
        }
    }
}
