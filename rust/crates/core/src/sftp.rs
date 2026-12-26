//! SFTP 子系统（M2）：russh-sftp 3.0 集成。
//!
//! 契约对齐设计文档 4.2 与 common/events.schema.json（ver 2）：
//! - `sc_sftp_call`：stat/mkdir/rename 等轻量操作，同步返回（仅可在后台线程调用）
//! - `sc_sftp_task_new`：list/upload/download 大任务，task_id 与会话生命周期绑定
//!   （close 即取消），进度按 100ms 或 1% 步进节流，块粒度原始事件不外发
//! - `sc_transfer_cancel`：任务级取消（与 zmodem/trzsz 的会话级取消分界明确）
//! - 续传：SFTP v3 无标准原语，以 offset 追加读写自实现（设计文档 9.3 风险决策）

use crate::error::codes;
use crate::error::ScError;
use crate::session::Session;
use russh_sftp::protocol::FileType;
use russh_sftp::client::SftpSession;
use russh_sftp::protocol::FileAttributes;
use russh_sftp::protocol::OpenFlags;
use std::collections::HashMap;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Instant;
use tokio::io::AsyncReadExt;
use tokio::io::AsyncSeekExt;
use tokio::io::AsyncWriteExt;

/// 单个传输任务的取消标记
pub(crate) struct TaskFlag {
    cancelled: AtomicBool,
}

impl TaskFlag {
    fn new() -> Self {
        Self { cancelled: AtomicBool::new(false) }
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }
}

/// 会话的 SFTP 状态：客户端句柄 + 任务注册表
pub(crate) struct SftpState {
    pub client: Arc<SftpSession>,
    tasks: Mutex<HashMap<u64, Arc<TaskFlag>>>,
    next_id: AtomicU64,
    partials: PartialDownloads,
}

impl SftpState {
    fn new(client: SftpSession) -> Self {
        Self {
            client: Arc::new(client),
            tasks: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
            partials: Mutex::default(),
        }
    }

    /// 分配任务号并登记取消标记
    fn register(&self) -> (u64, Arc<TaskFlag>) {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let flag = Arc::new(TaskFlag::new());
        self.tasks.lock().unwrap().insert(id, Arc::clone(&flag));
        (id, flag)
    }

    /// 任务结束后注销（供幂等取消）
    fn finish(&self, id: u64) {
        self.tasks.lock().unwrap().remove(&id);
    }

    /// 任务级取消：命中返回 true
    pub fn cancel(&self, id: u64) -> bool {
        self.tasks.lock().unwrap().get(&id).map(|f| f.cancel()).is_some()
    }

    /// 会话关闭路径：取消全部在途任务
    pub fn cancel_all(&self) {
        for flag in self.tasks.lock().unwrap().values() {
            flag.cancel();
        }
    }
}

/// russh-sftp 错误统一映射到 4xxx（SFTP 协议层）
fn sftp_err(e: russh_sftp::client::error::Error) -> ScError {
    ScError::new(codes::SFTP_OP_FAILED, format!("SFTP 操作失败: {e}"))
}

/// 确保会话已初始化 SFTP 客户端（懒初始化；幂等）
///
/// 锁序约定：本函数先取 ssh 句柄（速放）再持 sftp 锁做网络初始化，
/// 与 Session::close 的 ssh->sftp 顺序无环。
pub(crate) fn ensure_client(session: &Session) -> Result<Arc<SftpSession>, ScError> {
    {
        let guard = session.sftp.lock().unwrap();
        if let Some(state) = guard.as_ref() {
            return Ok(Arc::clone(&state.client));
        }
    }
    if session.is_closed() {
        return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭"));
    }
    let handle = {
        let ssh_guard = session.ssh.lock().unwrap();
        match ssh_guard.as_ref() {
            Some(transport) => transport.handle.clone(),
            None => {
                return Err(ScError::new(
                    codes::SFTP_NO_SESSION,
                    "SFTP 仅在已连接的 SSH 会话可用",
                ))
            }
        }
    };
    let client = crate::ssh::runtime()
        .block_on(async {
            let channel = handle
                .channel_open_session()
                .await
                .map_err(|e| ScError::new(codes::SFTP_INIT_FAILED, format!("打开 SFTP 通道失败: {e}")))?;
            channel
                .request_subsystem(true, "sftp")
                .await
                .map_err(|e| ScError::new(codes::SFTP_INIT_FAILED, format!("请求 sftp 子系统失败: {e}")))?;
            // 大文件传输的每请求默认超时仅 10s：网络抖动或并发会话抢占事件泵时易误判阵亡
            // （实测同主机开第二条连接触发下载 SFTP 读取失败 Timeout），放宽到 60s
            let cfg = russh_sftp::client::Config {
                request_timeout_secs: 60,
                ..Default::default()
            };
            SftpSession::new_with_config(channel.into_stream(), cfg)
                .await
                .map_err(sftp_err)
        })
        .map_err(|e: ScError| {
            // 初始化失败细化到 4002（通道/协议握手层）
            if e.code == codes::SFTP_OP_FAILED {
                ScError::new(codes::SFTP_INIT_FAILED, e.message)
            } else {
                e
            }
        })?;

    let mut guard = session.sftp.lock().unwrap();
    if let Some(state) = guard.as_ref() {
        // 并发初始化竞争：后到者复用先到者，丢弃自己刚建立的连接
        return Ok(Arc::clone(&state.client));
    }
    let arc = Arc::new(SftpState::new(client));
    let client = Arc::clone(&arc.client);
    *guard = Some(arc);
    Ok(client)
}

// ---- 轻量操作（sc_sftp_call）----

/// 轻量操作入口：op_json 形如 {"op":"stat","path":"/tmp"}
pub fn sftp_call(session: &Session, op: &serde_json::Value) -> Result<serde_json::Value, ScError> {
    let client = ensure_client(session)?;
    crate::ssh::runtime().block_on(call_inner(&client, op))
}

/// 取操作目标路径字段
fn op_path(op: &serde_json::Value) -> Result<String, ScError> {
    op.get("path")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .ok_or_else(|| ScError::new(codes::INVALID_ARG, "缺少 path 字段"))
}

/// FileAttributes 序列化为契约 JSON（字段与 events.schema.json 对齐）
fn attrs_json(attrs: &FileAttributes) -> serde_json::Value {
    serde_json::json!({
        "is_dir": attrs.is_dir(),
        "is_symlink": attrs.is_symlink(),
        "size": attrs.size.unwrap_or(0),
        "permissions": attrs.permissions.unwrap_or(0),
        "uid": attrs.uid.unwrap_or(0),
        "gid": attrs.gid.unwrap_or(0),
        "mtime": attrs.mtime.unwrap_or(0),
        "atime": attrs.atime.unwrap_or(0),
    })
}

async fn call_inner(
    client: &SftpSession,
    op: &serde_json::Value,
) -> Result<serde_json::Value, ScError> {
    let kind = op
        .get("op")
        .and_then(|v| v.as_str())
        .ok_or_else(|| ScError::new(codes::INVALID_ARG, "缺少 op 字段"))?;
    match kind {
        "realpath" | "canonicalize" => {
            let path = op_path(op)?;
            let abs = client.canonicalize(&path).await.map_err(sftp_err)?;
            Ok(serde_json::json!({ "path": abs }))
        }
        "stat" => {
            let path = op_path(op)?;
            let attrs = client.metadata(&path).await.map_err(sftp_err)?;
            Ok(attrs_json(&attrs))
        }
        "lstat" => {
            let path = op_path(op)?;
            let attrs = client.symlink_metadata(&path).await.map_err(sftp_err)?;
            Ok(attrs_json(&attrs))
        }
        "probe" => {
            use russh_sftp::{client::error::Error, protocol::StatusCode};
            match client.symlink_metadata(op_path(op)?).await {
                Ok(attrs) => Ok(serde_json::json!({ "entry": attrs_json(&attrs) })),
                Err(Error::Status(s)) if s.status_code == StatusCode::NoSuchFile => {
                    Ok(serde_json::json!({ "entry": null }))
                }
                Err(e) => Err(sftp_err(e)),
            }
        }
        "exists" => {
            let path = op_path(op)?;
            let exists = client.try_exists(&path).await.map_err(sftp_err)?;
            Ok(serde_json::json!({ "exists": exists }))
        }
        "mkdir" => {
            let path = op_path(op)?;
            client.create_dir(&path).await.map_err(sftp_err)?;
            Ok(serde_json::json!({}))
        }
        "rmdir" => {
            let path = op_path(op)?;
            client.remove_dir(&path).await.map_err(sftp_err)?;
            Ok(serde_json::json!({}))
        }
        "remove" => {
            let path = op_path(op)?;
            client.remove_file(&path).await.map_err(sftp_err)?;
            Ok(serde_json::json!({}))
        }
        "rename" => {
            let old = op
                .get("old")
                .and_then(|v| v.as_str())
                .ok_or_else(|| ScError::new(codes::INVALID_ARG, "缺少 old 字段"))?;
            let new = op
                .get("new")
                .and_then(|v| v.as_str())
                .ok_or_else(|| ScError::new(codes::INVALID_ARG, "缺少 new 字段"))?;
            client.rename(old, new).await.map_err(sftp_err)?;
            Ok(serde_json::json!({}))
        }
        "readlink" => {
            let path = op_path(op)?;
            let target = client.read_link(&path).await.map_err(sftp_err)?;
            Ok(serde_json::json!({ "target": target }))
        }
        "symlink" => {
            let path = op_path(op)?;
            let target = op
                .get("target")
                .and_then(|v| v.as_str())
                .ok_or_else(|| ScError::new(codes::INVALID_ARG, "缺少 target 字段"))?;
            client.symlink(&path, target).await.map_err(sftp_err)?;
            Ok(serde_json::json!({}))
        }
        "setstat" => {
            let path = op_path(op)?;
            let attrs = FileAttributes {
                size: op.get("size").and_then(|v| v.as_u64()),
                permissions: op.get("permissions").and_then(|v| v.as_u64()).map(|p| p as u32),
                mtime: op.get("mtime").and_then(|v| v.as_u64()).map(|t| t as u32),
                atime: op.get("atime").and_then(|v| v.as_u64()).map(|t| t as u32),
                ..Default::default()
            };
            if attrs.size.is_none()
                && attrs.permissions.is_none()
                && attrs.mtime.is_none()
                && attrs.atime.is_none()
            {
                return Err(ScError::new(codes::INVALID_ARG, "setstat 需要至少一个属性字段"));
            }
            client.set_metadata(&path, attrs).await.map_err(sftp_err)?;
            Ok(serde_json::json!({}))
        }
        other => Err(ScError::new(codes::INVALID_ARG, format!("未知 op: {other}"))),
    }
}

// ---- 大任务（sc_sftp_task_new）----

/// 进度节流器：100ms 或 1% 步进才外发（设计文档 4.4 契约）
struct Throttle {
    last_time: Instant,
    last_transferred: u64,
    last_pct: u64,
}

impl Throttle {
    fn new() -> Self {
        Self {
            last_time: Instant::now(),
            last_transferred: 0,
            last_pct: 0,
        }
    }

    /// 满足节流条件则发 sftp_task_progress；返回是否外发
    fn tick(&mut self, session: &Session, task_id: u64, transferred: u64, total: u64) -> bool {
        let now = Instant::now();
        let pct = transferred.checked_mul(100).and_then(|v| v.checked_div(total)).unwrap_or(100);
        let elapsed_ms = now.duration_since(self.last_time).as_millis();
        if elapsed_ms < 100 && pct.saturating_sub(self.last_pct) < 1 {
            return false;
        }
        let speed = {
            let dt = now.duration_since(self.last_time).as_secs_f64().max(0.001);
            ((transferred.saturating_sub(self.last_transferred)) as f64 / dt) as u64
        };
        session.emit_event(
            "sftp_task_progress",
            &serde_json::json!({
                "task_id": task_id,
                "transferred": transferred,
                "total": total,
                "speed_bps": speed,
            }),
        );
        self.last_time = now;
        self.last_transferred = transferred;
        self.last_pct = pct;
        true
    }
}

/// 任务中断（取消或会话关闭）
fn cancelled_err() -> ScError {
    ScError::new(codes::SFTP_CANCELLED, "传输已取消")
}
fn should_stop(session: &Session, flag: &TaskFlag) -> bool {
    flag.is_cancelled() || session.is_closed()
}

/// 大任务入口：登记任务号、后台执行、完成时发 sftp_task_done
pub fn task_new(session: &Arc<Session>, task: &serde_json::Value) -> Result<u64, ScError> {
    let kind = task
        .get("kind")
        .and_then(|v| v.as_str())
        .ok_or_else(|| ScError::new(codes::INVALID_ARG, "缺少 kind 字段"))?;
    if !matches!(kind, "list" | "upload" | "download") {
        return Err(ScError::new(codes::INVALID_ARG, format!("未知任务类型: {kind}")));
    }
    let client = ensure_client(session)?;
    let state = Arc::clone(session.sftp.lock().unwrap().as_ref().expect("ensure_client 后必有状态"));
    let (task_id, flag) = state.register();
    let mut task = task.clone();
    // 把分配号写回任务副本：run_* 的进度事件需要任务号
    if let Some(obj) = task.as_object_mut() {
        obj.insert("__task_id".into(), serde_json::json!(task_id));
    }

    let state_for_finish = Arc::clone(&state);
    let session = Arc::clone(session);
    crate::ssh::runtime().spawn(async move {
        let result = run_task(&session, &client, &flag, &task, &state_for_finish.partials).await;
        state_for_finish.finish(task_id);
        match result {
            Ok(Some(data)) => {
                session.emit_event(
                    "sftp_task_done",
                    &serde_json::json!({ "task_id": task_id, "ok": true, "data": data }),
                );
            }
            Ok(None) => {
                session.emit_event(
                    "sftp_task_done",
                    &serde_json::json!({ "task_id": task_id, "ok": true }),
                );
            }
            Err(e) => {
                session.emit_event(
                    "sftp_task_done",
                    &serde_json::json!({
                        "task_id": task_id, "ok": false, "code": e.code, "message": e.message,
                    }),
                );
            }
        }
    });
    Ok(task_id)
}

async fn run_task(
    session: &Session,
    client: &SftpSession,
    flag: &TaskFlag,
    task: &serde_json::Value,
    partials: &PartialDownloads,
) -> Result<Option<serde_json::Value>, ScError> {
    let kind = task.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    match kind {
        "list" => run_list(session, client, flag, task).await,
        "upload" => run_upload(session, client, flag, task).await,
        "download" => run_download(session, client, flag, task, partials).await,
        other => Err(ScError::new(codes::INVALID_ARG, format!("未知任务类型: {other}"))),
    }
}

/// 目录列表：结果经 sftp_task_done.data.entries 送达
async fn run_list(
    session: &Session,
    client: &SftpSession,
    flag: &TaskFlag,
    task: &serde_json::Value,
) -> Result<Option<serde_json::Value>, ScError> {
    let path = task
        .get("path")
        .and_then(|v| v.as_str())
        .ok_or_else(|| ScError::new(codes::INVALID_ARG, "缺少 path 字段"))?
        .to_string();
    let read_dir = client.read_dir(&path).await.map_err(sftp_err)?;
    let mut entries = Vec::new();
    for entry in read_dir {
        if should_stop(session, flag) {
            return Err(cancelled_err());
        }
        let metadata = entry.metadata();
        entries.push(serde_json::json!({
            "name": entry.file_name(),
            "is_dir": entry.file_type().is_dir(),
            "is_symlink": matches!(entry.file_type(), FileType::Symlink),
            "size": metadata.size.unwrap_or(0),
            "permissions": metadata.permissions.unwrap_or(0),
            "mtime": metadata.mtime.unwrap_or(0),
        }));
    }
    Ok(Some(serde_json::json!({ "path": path, "entries": entries })))
}

/// 上传：本地 -> 远程；offset>0 时先对账远端实际大小再追加写（续传）
async fn run_upload(
    session: &Session,
    client: &SftpSession,
    flag: &TaskFlag,
    task: &serde_json::Value,
) -> Result<Option<serde_json::Value>, ScError> {
    let local = str_field(task, "local")?;
    let remote = str_field(task, "remote")?;
    let mut offset = task.get("offset").and_then(|v| v.as_u64()).unwrap_or(0);

    let mut local_file = tokio::fs::File::open(&local)
        .await
        .map_err(|e| ScError::new(codes::LOCAL_IO, format!("打开本地文件失败: {e}")))?;
    let total_local = local_file
        .metadata()
        .await
        .map_err(|e| ScError::new(codes::LOCAL_IO, format!("读取本地文件属性失败: {e}")))?
        .len();
    if should_stop(session, flag) {
        return Err(cancelled_err());
    }
    if offset > 0 {
        // 对账远端实际大小：进度事件 100ms 节流 + 取消生效有窗口，内存 offset
        // 可能滞后于远端 EOF（曾致续传后远端中段重复字节）。以远端真实大小为
        // 写入起点：多写则跳过已写段、被外部截断则回退、文件已删则从头传。
        match client.metadata(&remote).await {
            Ok(attrs) => {
                let remote_len = attrs.size.unwrap_or(0);
                if remote_len >= total_local {
                    return Ok(None); // 远端已写满（或超出），无需再传
                }
                offset = remote_len;
            }
            Err(_) => offset = 0, // 远端不存在：从头传，避免在新文件中部跳写空洞
        }
    }
    if offset > 0 {
        local_file
            .seek(std::io::SeekFrom::Start(offset))
            .await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("本地文件定位失败: {e}")))?;
    }
    let flags = if offset > 0 {
        OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::APPEND
    } else {
        OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::TRUNCATE
    };
    let mut remote_file = client
        .open_with_flags(&remote, flags)
        .await
        .map_err(sftp_err)?;

    let total = total_local - offset;
    let mut transferred: u64 = 0;
    let mut throttle = Throttle::new();
    let mut buffer = vec![0u8; 256 * 1024];
    loop {
        if should_stop(session, flag) {
            break;
        }
        let n = local_file
            .read(&mut buffer)
            .await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("本地文件读取失败: {e}")))?;
        if n == 0 {
            break;
        }
        remote_file
            .write_all(&buffer[..n])
            .await
            .map_err(|e| ScError::new(codes::SFTP_OP_FAILED, format!("SFTP 写入失败: {e}")))?;
        transferred += n as u64;
        throttle.tick(session, session_task_id(task), offset + transferred, total_local);
    }
    // 取消时已派发写入须等服务器确认后才能结束；未派发写入或会话已断开则直接取消。
    // 与正常结束共用末尾 flush，写入确认失败仍按传输错误上报。
    let stopped = should_stop(session, flag);
    if stopped && (transferred == 0 || session.is_closed()) {
        return Err(cancelled_err());
    }
    if let Err(e) = remote_file.flush().await {
        if session.is_closed() {
            return Err(cancelled_err());
        }
        return Err(ScError::new(
            codes::SFTP_OP_FAILED,
            format!("SFTP 刷盘失败: {e}"),
        ));
    }
    if stopped || should_stop(session, flag) {
        return Err(cancelled_err());
    }
    // 最后一跳进度补齐（终值 100%）
    session.emit_event(
        "sftp_task_progress",
        &serde_json::json!({
            "task_id": session_task_id(task),
            "transferred": total_local,
            "total": total_local,
            "speed_bps": 0,
        }),
    );
    let _ = total;
    Ok(None)
}

/// 只有同一 SFTP 会话中已停止写入的任务能交还续传凭据。会话结束后磁盘残片原样保留。
type PartialDownloads = Mutex<HashMap<(String, String), PartialDownload>>;

struct PartialDownload {
    path: String,
    version: (u64, u32),
    len: u64,
    modified: std::time::SystemTime,
}

impl PartialDownload {
    /// 重新打开并校验残片元数据。文件已变化返回 `Ok(None)`，其他读写失败返回 `Err`。
    async fn reopen(&self) -> Result<Option<tokio::fs::File>, ScError> {
        let info = match tokio::fs::symlink_metadata(&self.path).await {
            Ok(info) => info,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(ScError::new(codes::LOCAL_IO, format!("读取残片属性失败: {e}"))),
        };
        if !info.is_file() || self.len > self.version.0 {
            return Ok(None);
        }
        let file = match tokio::fs::OpenOptions::new().read(true).append(true).open(&self.path).await {
            Ok(file) => file,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(ScError::new(codes::LOCAL_IO, format!("打开残片失败: {e}"))),
        };
        let info = file
            .metadata()
            .await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("读取残片属性失败: {e}")))?;
        let modified = info
            .modified()
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("读取残片修改时间失败: {e}")))?;
        Ok((info.len() == self.len && modified == self.modified).then_some(file))
    }
}

/// SFTP v3 修改时间只精确到秒。逐块核对全部前缀，只有确认不匹配才另起残片。
async fn verified_partial(
    old: &PartialDownload,
    remote: &mut (impl tokio::io::AsyncRead + Unpin),
    session: &Session,
    flag: &TaskFlag,
) -> Result<Option<tokio::fs::File>, ScError> {
    let Some(mut local) = old.reopen().await? else { return Ok(None); };
    let mut remaining = old.len;
    let mut left = vec![0; remaining.min(256 * 1024) as usize];
    let mut right = vec![0; left.len()];
    while remaining > 0 {
        if should_stop(session, flag) {
            return Err(cancelled_err());
        }
        let n = remaining.min(left.len() as u64) as usize;
        local
            .read_exact(&mut left[..n])
            .await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("核对本地残片前缀失败: {e}")))?;
        remote
            .read_exact(&mut right[..n])
            .await
            .map_err(|e| ScError::new(codes::SFTP_OP_FAILED, format!("核对远端文件前缀失败: {e}")))?;
        if left[..n] != right[..n] {
            return Ok(None);
        }
        remaining -= n as u64;
    }
    Ok(Some(local))
}

/// 登记已停写残片（中断交还或本次停止）；若同键已有更新记录则保留更新记录，不并发覆盖。
fn register_partial(partials: &PartialDownloads, key: (String, String), old: PartialDownload) {
    partials.lock().unwrap().entry(key).or_insert(old);
}

/// 旧版残片、其他会话的残片和正在写入的文件均不能直接打开截断。
async fn create_part(local: &str) -> Result<(String, tokio::fs::File), ScError> {
    if let Some(parent) = std::path::Path::new(local).parent() {
        tokio::fs::create_dir_all(parent).await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("创建下载目录失败: {e}")))?;
    }
    let mut path = format!("{local}.part");
    for n in 1u64.. {
        match tokio::fs::OpenOptions::new().write(true).create_new(true).open(&path).await {
            Ok(file) => return Ok((path, file)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                path = format!("{local}.{n}.part");
            }
            Err(e) => return Err(ScError::new(codes::LOCAL_IO, format!("创建下载残片失败: {e}"))),
        }
    }
    Err(ScError::new(codes::LOCAL_IO, "没有可用的下载临时名"))
}

async fn run_download(
    session: &Session,
    client: &SftpSession,
    flag: &TaskFlag,
    task: &serde_json::Value,
    partials: &PartialDownloads,
) -> Result<Option<serde_json::Value>, ScError> {
    let remote = str_field(task, "remote")?;
    let local = str_field(task, "local")?;
    let key = (local.clone(), remote.clone());

    let mut remote_file = client
        .open_with_flags(&remote, OpenFlags::READ)
        .await
        .map_err(sftp_err)?;
    let attrs = remote_file.metadata().await.map_err(sftp_err)?;
    let total_remote = attrs.size.unwrap_or(0);
    let version = attrs.size.zip(attrs.mtime);
    let saved = partials.lock().unwrap().remove(&key);
    let resume = match saved {
        Some(old) if Some(old.version) == version => {
            match verified_partial(&old, &mut remote_file, session, flag).await {
                Ok(Some(file)) => Some((old.path, file, old.len)),
                Ok(None) => None,
                Err(error) => {
                    register_partial(partials, key, old);
                    return Err(if should_stop(session, flag) { cancelled_err() } else { error });
                }
            }
        }
        _ => None,
    };
    let (part, mut local_file, offset) = match resume {
        Some(resume) => resume,
        None => {
            if should_stop(session, flag) { return Err(cancelled_err()); }
            remote_file.seek(std::io::SeekFrom::Start(0)).await
                .map_err(|e| ScError::new(codes::SFTP_OP_FAILED, format!("远程文件定位失败: {e}")))?;
            let (path, file) = create_part(&local).await?;
            (path, file, 0)
        }
    };

    let mut transferred: u64 = 0;
    let mut throttle = Throttle::new();
    let mut buffer = vec![0u8; 256 * 1024];
    loop {
        if should_stop(session, flag) {
            break;
        }
        let n = remote_file
            .read(&mut buffer)
            .await
            .map_err(|e| ScError::new(codes::SFTP_OP_FAILED, format!("SFTP 读取失败: {e}")))?;
        if n == 0 {
            break;
        }
        local_file
            .write_all(&buffer[..n])
            .await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("本地文件写入失败: {e}")))?;
        transferred += n as u64;
        throttle.tick(session, session_task_id(task), offset + transferred, total_remote);
    }
    local_file.flush().await
        .map_err(|e| ScError::new(codes::LOCAL_IO, format!("本地文件刷盘失败: {e}")))?;
    let len = offset + transferred;
    let stopped = should_stop(session, flag);
    let stamp = local_file.metadata().await.ok();
    drop(local_file);
    let result = if stopped {
        Err(cancelled_err())
    } else if attrs.size.is_some_and(|size| len != size) {
        return Err(ScError::new(codes::SFTP_OP_FAILED, "下载期间远端文件长度发生变化"));
    } else {
        finalize_part(&part, &local).await
    };
    if let Err(error) = result {
        if let (Some(version), Some(info)) = (version, stamp)
            && info.len() == len && len > 0
            && let Ok(modified) = info.modified()
        {
            register_partial(partials, key, PartialDownload { path: part, version, len, modified });
        }
        return Err(error);
    }
    emit_done_progress(session, task, total_remote);
    Ok(None)
}

/// 残片收尾：改名到最终名（Unix rename 对普通文件原子替换）；失败保留残片并报错
async fn finalize_part(part: &str, local: &str) -> Result<(), ScError> {
    tokio::fs::rename(part, local).await.map_err(|e| {
        ScError::new(
            codes::LOCAL_IO,
            format!("数据已完整，改名失败: {e}，处理同名目标后重新派发即可收尾"),
        )
    })
}

/// 下载完成：进度事件拉满到 100%
fn emit_done_progress(session: &Session, task: &serde_json::Value, total: u64) {
    session.emit_event(
        "sftp_task_progress",
        &serde_json::json!({
            "task_id": session_task_id(task),
            "transferred": total,
            "total": total,
            "speed_bps": 0,
        }),
    );
}

fn str_field(task: &serde_json::Value, key: &str) -> Result<String, ScError> {
    task.get(key)
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .ok_or_else(|| ScError::new(codes::INVALID_ARG, format!("缺少 {key} 字段")))
}

/// 上传/下载路径里的临时 task_id 提取：进度事件需要任务号，
/// run_* 仅有原始 task_json，故 task_new 时把分配号写回 task_json 副本
fn session_task_id(task: &serde_json::Value) -> u64 {
    task.get("__task_id").and_then(|v| v.as_u64()).unwrap_or(0)
}

// ---- 进程内 SFTP 服务器集成测试（M2）----

#[cfg(test)]
mod tests {
    use super::*;
    use russh_sftp::protocol::{Attrs, Data, File, Handle, Name, Status, StatusCode};
    use russh_sftp::server::{Handler, StatusReply};
    use std::collections::HashMap as StdHashMap;
    use std::io::Read as _;
    use std::io::Seek;
    use std::io::SeekFrom;
    use std::io::Write as _;
    use std::path::PathBuf;

    /// 等待上限，避免服务端写入屏障或回调异常时测试挂死
    const WAIT_LIMIT: std::time::Duration = std::time::Duration::from_secs(5);

    /// 虚拟路径 -> 临时根目录映射的进程内服务器
    struct FsServer {
        root: PathBuf,
        files: StdHashMap<String, std::fs::File>,
        dirs: StdHashMap<String, Vec<(String, PathBuf)>>,
        next: u32,
        omit_time: bool,
        probe: Option<ReadProbe>,
        write_barrier: Option<WriteBarrier>,
    }

    /// 服务端读取探针：按偏移注入任务取消、读取失败或阻塞点，并记录实际读取位置
    #[derive(Clone, Default)]
    struct ReadProbe {
        state: Arc<Mutex<ReadProbeState>>,
    }

    #[derive(Default)]
    struct ReadProbeState {
        cancel_at: Option<(Arc<TaskFlag>, u64)>,
        fail_at: Option<u64>,
        hold_at: Option<u64>,
        held: Option<tokio::sync::oneshot::Sender<()>>,
        release: Option<tokio::sync::oneshot::Receiver<()>>,
        seen: Vec<(u64, usize)>,
    }

    enum ReadStep {
        Continue,
        Fail,
        Hold(tokio::sync::oneshot::Sender<()>, tokio::sync::oneshot::Receiver<()>),
    }

    impl ReadProbe {
        fn arm_cancel(&self, flag: &Arc<TaskFlag>, offset: u64) {
            self.state.lock().unwrap().cancel_at = Some((Arc::clone(flag), offset));
        }

        fn arm_fail(&self, offset: u64) {
            self.state.lock().unwrap().fail_at = Some(offset);
        }

        fn arm_hold(
            &self,
            offset: u64,
        ) -> (
            tokio::sync::oneshot::Receiver<()>,
            tokio::sync::oneshot::Sender<()>,
        ) {
            let (started_tx, started_rx) = tokio::sync::oneshot::channel();
            let (release_tx, release_rx) = tokio::sync::oneshot::channel();
            let mut state = self.state.lock().unwrap();
            state.hold_at = Some(offset);
            state.held = Some(started_tx);
            state.release = Some(release_rx);
            (started_rx, release_tx)
        }

        fn seen(&self) -> Vec<(u64, usize)> {
            self.state.lock().unwrap().seen.clone()
        }

        fn clear_seen(&self) {
            self.state.lock().unwrap().seen.clear();
        }
    }

    /// 服务端一次性写入屏障：首次写入时通知并等待释放，可选返回失败
    struct WriteBarrier {
        started: tokio::sync::oneshot::Sender<()>,
        release: tokio::sync::oneshot::Receiver<()>,
        fail: bool,
    }

    fn io_err(e: std::io::Error) -> StatusReply {
        StatusCode::Failure.with_message(e.to_string())
    }

    impl FsServer {
        fn real(&self, virtual_path: &str) -> PathBuf {
            let rel = virtual_path.trim_start_matches('/');
            if rel.is_empty() || rel == "." {
                self.root.clone()
            } else {
                self.root.join(rel)
            }
        }

        fn abs(&self, virtual_path: &str) -> String {
            let real = self.real(virtual_path);
            let suffix = real
                .strip_prefix(&self.root)
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_default();
            format!("/{suffix}")
        }

        fn next_handle(&mut self) -> String {
            self.next += 1;
            format!("h{}", self.next)
        }
    }

    impl Handler for FsServer {
        type Error = StatusReply;

        fn unimplemented(&self) -> Self::Error {
            StatusCode::OpUnsupported.into()
        }

        async fn realpath(&mut self, _id: u32, path: String) -> Result<Name, Self::Error> {
            Ok(Name { id: _id, files: vec![File::dummy(self.abs(&path))] })
        }

        async fn stat(&mut self, _id: u32, path: String) -> Result<Attrs, Self::Error> {
            let meta = std::fs::metadata(self.real(&path)).map_err(io_err)?;
            Ok(Attrs { id: _id, attrs: FileAttributes::from(&meta) })
        }

        async fn lstat(&mut self, _id: u32, path: String) -> Result<Attrs, Self::Error> {
            if path == "/denied" { return Err(StatusCode::PermissionDenied.into()); }
            let meta = std::fs::symlink_metadata(self.real(&path)).map_err(|err| {
                if err.kind() == std::io::ErrorKind::NotFound { StatusCode::NoSuchFile.into() } else { io_err(err) }
            })?;
            Ok(Attrs { id: _id, attrs: FileAttributes::from(&meta) })
        }

        async fn opendir(&mut self, _id: u32, path: String) -> Result<Handle, Self::Error> {
            let real = self.real(&path);
            let mut entries = Vec::new();
            for entry in std::fs::read_dir(&real).map_err(io_err)? {
                let entry = entry.map_err(io_err)?;
                entries.push((entry.file_name().to_string_lossy().to_string(), entry.path()));
            }
            let handle = self.next_handle();
            self.dirs.insert(handle.clone(), entries);
            Ok(Handle { id: _id, handle })
        }

        async fn readdir(&mut self, _id: u32, handle: String) -> Result<Name, Self::Error> {
            let entries = self
                .dirs
                .get_mut(&handle)
                .ok_or_else(|| StatusCode::Failure.with_message("bad handle"))?;
            if entries.is_empty() {
                return Err(StatusCode::Eof.into());
            }
            let mut files = Vec::new();
            while !entries.is_empty() && files.len() < 64 {
                let (name, path) = entries.remove(0);
                let meta = std::fs::metadata(&path).map_err(io_err)?;
                files.push(File {
                    longname: name.clone(),
                    filename: name,
                    attrs: FileAttributes::from(&meta),
                });
            }
            Ok(Name { id: _id, files })
        }

        async fn open(
            &mut self,
            _id: u32,
            filename: String,
            pflags: OpenFlags,
            _attrs: FileAttributes,
        ) -> Result<Handle, Self::Error> {
            let real = self.real(&filename);
            let file = if pflags.contains(OpenFlags::READ) {
                std::fs::File::open(&real).map_err(io_err)?
            } else if pflags.contains(OpenFlags::APPEND) {
                std::fs::OpenOptions::new().create(true).append(true).open(&real).map_err(io_err)?
            } else {
                std::fs::OpenOptions::new()
                    .create(true)
                    .write(true)
                    .truncate(pflags.contains(OpenFlags::TRUNCATE))
                    .open(&real)
                    .map_err(io_err)?
            };
            let handle = self.next_handle();
            self.files.insert(handle.clone(), file);
            Ok(Handle { id: _id, handle })
        }

        async fn read(&mut self, _id: u32, handle: String, offset: u64, len: u32) -> Result<Data, Self::Error> {
            if let Some(probe) = &self.probe {
                let step = {
                    let mut state = probe.state.lock().unwrap();
                    state.seen.push((offset, len as usize));
                    if state.cancel_at.as_ref().is_some_and(|(_, at)| *at == offset)
                        && let Some((flag, _)) = state.cancel_at.take()
                    {
                        flag.cancel();
                    }
                    if state.fail_at == Some(offset) {
                        state.fail_at = None;
                        ReadStep::Fail
                    } else {
                        let hold = if state.hold_at == Some(offset) {
                            state.hold_at = None;
                            match (state.held.take(), state.release.take()) {
                                (Some(started), Some(release)) => Some((started, release)),
                                _ => None,
                            }
                        } else {
                            None
                        };
                        match hold {
                            Some((started, release)) => ReadStep::Hold(started, release),
                            None => ReadStep::Continue,
                        }
                    }
                };
                match step {
                    ReadStep::Continue => {}
                    ReadStep::Fail => return Err(StatusCode::Failure.with_message("注入读取失败")),
                    ReadStep::Hold(started, release) => {
                        let _ = started.send(());
                        let _ = release.await;
                    }
                }
            }
            let file = self
                .files
                .get_mut(&handle)
                .ok_or_else(|| StatusCode::Failure.with_message("bad handle"))?;
            file.seek(SeekFrom::Start(offset)).map_err(io_err)?;
            let mut buf = vec![0u8; len as usize];
            let n = file.read(&mut buf).map_err(io_err)?;
            if n == 0 {
                return Err(StatusCode::Eof.into());
            }
            buf.truncate(n);
            Ok(Data { id: _id, data: buf })
        }

        async fn write(
            &mut self,
            _id: u32,
            handle: String,
            offset: u64,
            data: Vec<u8>,
        ) -> Result<Status, Self::Error> {
            if let Some(barrier) = self.write_barrier.take() {
                let _ = barrier.started.send(());
                let _ = barrier.release.await;
                if barrier.fail {
                    return Err(StatusCode::Failure.with_message("注入写入失败"));
                }
            }
            let file = self
                .files
                .get_mut(&handle)
                .ok_or_else(|| StatusCode::Failure.with_message("bad handle"))?;
            file.seek(SeekFrom::Start(offset)).map_err(io_err)?;
            file.write_all(&data).map_err(io_err)?;
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }

        async fn close(&mut self, _id: u32, handle: String) -> Result<Status, Self::Error> {
            self.files.remove(&handle);
            self.dirs.remove(&handle);
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }

        async fn fstat(&mut self, _id: u32, handle: String) -> Result<Attrs, Self::Error> {
            let file = self
                .files
                .get(&handle)
                .ok_or_else(|| StatusCode::Failure.with_message("bad handle"))?;
            let meta = file.metadata().map_err(io_err)?;
            let mut attrs = FileAttributes::from(&meta);
            if self.omit_time { attrs.atime = None; attrs.mtime = None; }
            Ok(Attrs { id: _id, attrs })
        }

        async fn fsetstat(&mut self, _id: u32, handle: String, attrs: FileAttributes) -> Result<Status, Self::Error> {
            if let Some(size) = attrs.size {
                let file = self
                    .files
                    .get(&handle)
                    .ok_or_else(|| StatusCode::Failure.with_message("bad handle"))?;
                file.set_len(size).map_err(io_err)?;
            }
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }

        async fn mkdir(&mut self, _id: u32, path: String, _attrs: FileAttributes) -> Result<Status, Self::Error> {
            std::fs::create_dir(self.real(&path)).map_err(io_err)?;
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }

        async fn rmdir(&mut self, _id: u32, path: String) -> Result<Status, Self::Error> {
            std::fs::remove_dir(self.real(&path)).map_err(io_err)?;
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }

        async fn remove(&mut self, _id: u32, filename: String) -> Result<Status, Self::Error> {
            std::fs::remove_file(self.real(&filename)).map_err(io_err)?;
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }

        async fn rename(&mut self, _id: u32, oldpath: String, newpath: String) -> Result<Status, Self::Error> {
            std::fs::rename(self.real(&oldpath), self.real(&newpath)).map_err(io_err)?;
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }

        async fn setstat(&mut self, _id: u32, path: String, attrs: FileAttributes) -> Result<Status, Self::Error> {
            let real = self.real(&path);
            if let Some(perms) = attrs.permissions {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    std::fs::set_permissions(&real, std::fs::Permissions::from_mode(perms)).map_err(io_err)?;
                }
                #[cfg(not(unix))]
                {
                    let _ = (perms, &real);
                }
            }
            if let Some(size) = attrs.size {
                let file = std::fs::OpenOptions::new().write(true).open(&real).map_err(io_err)?;
                file.set_len(size).map_err(io_err)?;
            }
            Ok(Status {
                id: _id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            })
        }
    }

    /// 起一对进程内 client/server，返回客户端会话与服务器根目录
    async fn make_pair() -> (SftpSession, PathBuf) {
        make_pair_with_attrs(false).await
    }

    async fn make_pair_with_attrs(omit_time: bool) -> (SftpSession, PathBuf) {
        make_pair_impl(omit_time, None, None).await
    }

    async fn make_pair_with_probe(omit_time: bool, probe: ReadProbe) -> (SftpSession, PathBuf) {
        make_pair_impl(omit_time, Some(probe), None).await
    }

    async fn make_pair_with_write_barrier(
        fail: bool,
    ) -> (
        SftpSession,
        PathBuf,
        tokio::sync::oneshot::Receiver<()>,
        tokio::sync::oneshot::Sender<()>,
    ) {
        let (started_tx, started_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = tokio::sync::oneshot::channel();
        let (client, root) = make_pair_impl(
            false,
            None,
            Some(WriteBarrier { started: started_tx, release: release_rx, fail }),
        )
        .await;
        (client, root, started_rx, release_tx)
    }

    async fn make_pair_impl(
        omit_time: bool,
        probe: Option<ReadProbe>,
        write_barrier: Option<WriteBarrier>,
    ) -> (SftpSession, PathBuf) {
        static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let n = SEQ.fetch_add(1, Ordering::SeqCst);
        let root = std::env::temp_dir().join(format!("squall-sftp-test-{}-{}", std::process::id(), n));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).expect("创建测试根目录失败");
        let (client_side, server_side) = tokio::io::duplex(64 * 1024);
        let server_root = root.clone();
        tokio::spawn(async move {
            let _ = russh_sftp::server::run(server_side, FsServer {
                root: server_root,
                files: StdHashMap::new(),
                dirs: StdHashMap::new(),
                next: 0,
                omit_time,
                probe,
                write_barrier,
            })
            .await;
        });
        let client = SftpSession::new(client_side).await.expect("SFTP 客户端初始化失败");
        (client, root)
    }

    /// 造一个泄露生命周期的事件宿主会话（无传输，仅承载事件回调）
    fn leak_shell_session() -> &'static Session {
        Box::leak(Box::new(Session::new_shell_state(80, 24)))
    }

    fn json_op(op: &str, extra: &str) -> serde_json::Value {
        serde_json::from_str(&format!("{{\"op\":\"{op}\",{extra}}}")).unwrap()
    }

    #[tokio::test]
    async fn 轻量操作全集() {
        let (client, root) = make_pair().await;
        // realpath
        let out = call_inner(&client, &json_op("realpath", "\"path\":\"/\"")).await.unwrap();
        assert_eq!(out["path"], "/");
        // mkdir
        call_inner(&client, &json_op("mkdir", "\"path\":\"/d1\"")).await.unwrap();
        assert!(root.join("d1").is_dir());
        let probe = |path| serde_json::json!({"op": "probe", "path": path});
        assert_eq!(call_inner(&client, &probe("/d1")).await.unwrap()["entry"]["is_dir"], true);
        assert!(call_inner(&client, &probe("/missing")).await.unwrap()["entry"].is_null());
        assert!(call_inner(&client, &probe("/denied")).await.is_err());
        // stat
        let out = call_inner(&client, &json_op("stat", "\"path\":\"/d1\"")).await.unwrap();
        assert_eq!(out["is_dir"], true);
        // rename
        call_inner(&client, &serde_json::json!({"op":"rename","old":"/d1","new":"/d2"})).await.unwrap();
        assert!(root.join("d2").is_dir());
        // setstat 改权限
        std::fs::write(root.join("f0"), b"x").unwrap();
        #[cfg(unix)]
        {
            call_inner(&client, &serde_json::json!({"op":"setstat","path":"/f0","permissions":420})).await.unwrap();
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(root.join("f0")).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o644);
        }
        // exists / remove
        let out = call_inner(&client, &json_op("exists", "\"path\":\"/f0\"")).await.unwrap();
        assert_eq!(out["exists"], true);
        call_inner(&client, &json_op("remove", "\"path\":\"/f0\"")).await.unwrap();
        assert!(!root.join("f0").exists());
        // rmdir
        call_inner(&client, &json_op("rmdir", "\"path\":\"/d2\"")).await.unwrap();
        assert!(!root.join("d2").exists());
        // 未知 op 报参数错
        let err = call_inner(&client, &json_op("bogus", "\"path\":\"/\"")).await.unwrap_err();
        assert_eq!(err.code, codes::INVALID_ARG);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 目录列表任务() {
        let (client, root) = make_pair().await;
        std::fs::write(root.join("a.txt"), b"hello").unwrap();
        std::fs::create_dir(root.join("sub")).unwrap();
        let session = leak_shell_session();
        let task = serde_json::json!({"kind":"list","path":"/","__task_id":9});
        let out = run_list(session, &client, &TaskFlag::new(), &task).await.unwrap().unwrap();
        let entries = out["entries"].as_array().unwrap();
        assert_eq!(entries.len(), 2);
        let names: Vec<&str> = entries.iter().map(|e| e["name"].as_str().unwrap()).collect();
        assert!(names.contains(&"a.txt") && names.contains(&"sub"));
        let sub = entries.iter().find(|e| e["name"] == "sub").unwrap();
        assert_eq!(sub["is_dir"], true);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 上传与续传() {
        let (client, root) = make_pair().await;
        let local = root.join("local.bin");
        let payload: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
        std::fs::write(&local, &payload).unwrap();
        let session = leak_shell_session();

        // 首传：写一半取消，验证远端已有部分数据
        let flag = TaskFlag::new();
        let half = serde_json::json!({"kind":"upload","local":local.to_str().unwrap(),"remote":"/up.bin","__task_id":1});
        flag.cancel();
        let err = run_upload(session, &client, &flag, &half).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);

        // 续传：手工预置半份文件，offset 对齐后应补齐为完整内容
        std::fs::write(root.join("up.bin"), &payload[..100_000]).unwrap();
        let task = serde_json::json!({
            "kind":"upload","local":local.to_str().unwrap(),
            "remote":"/up.bin","offset":100_000,"__task_id":2
        });
        run_upload(session, &client, &TaskFlag::new(), &task).await.unwrap();
        let remote = std::fs::read(root.join("up.bin")).unwrap();
        assert_eq!(remote, payload, "续传后远端内容应与本地完全一致");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 上传续传对账远端实际大小() {
        let (client, root) = make_pair().await;
        let local = root.join("local2.bin");
        let payload: Vec<u8> = (0..300_000u32).map(|i| (i % 239) as u8).collect();
        std::fs::write(&local, &payload).unwrap();
        let session = leak_shell_session();
        let local_str = local.to_str().unwrap();

        // 场景一：远端比内存 offset 多（取消生效前多写过 chunk）——
        // 旧实现直接 APPEND 会在中段重复 50k 字节
        std::fs::write(root.join("s1.bin"), &payload[..150_000]).unwrap();
        let t1 = serde_json::json!({
            "kind":"upload","local":local_str,
            "remote":"/s1.bin","offset":100_000,"__task_id":11
        });
        run_upload(session, &client, &TaskFlag::new(), &t1).await.unwrap();
        assert_eq!(std::fs::read(root.join("s1.bin")).unwrap(), payload,
            "远端多写场景：续传后应跳过已写段，内容与本地完全一致");

        // 场景二：远端比内存 offset 少（被外部截断）——写入起点回退到远端 EOF
        std::fs::write(root.join("s2.bin"), &payload[..60_000]).unwrap();
        let t2 = serde_json::json!({
            "kind":"upload","local":local_str,
            "remote":"/s2.bin","offset":100_000,"__task_id":12
        });
        run_upload(session, &client, &TaskFlag::new(), &t2).await.unwrap();
        assert_eq!(std::fs::read(root.join("s2.bin")).unwrap(), payload,
            "远端被截断场景：应回退到远端 EOF 续写，内容与本地完全一致");

        // 场景三：远端文件已删——从头传，不得在新文件中部跳写空洞
        let t3 = serde_json::json!({
            "kind":"upload","local":local_str,
            "remote":"/s3.bin","offset":100_000,"__task_id":13
        });
        run_upload(session, &client, &TaskFlag::new(), &t3).await.unwrap();
        assert_eq!(std::fs::read(root.join("s3.bin")).unwrap(), payload,
            "远端已删场景：应从头重传，内容与本地完全一致");

        // 场景四：远端已完整——空传返回，文件保持原样
        std::fs::write(root.join("s4.bin"), &payload).unwrap();
        let t4 = serde_json::json!({
            "kind":"upload","local":local_str,
            "remote":"/s4.bin","offset":1,"__task_id":14
        });
        let out = run_upload(session, &client, &TaskFlag::new(), &t4).await.unwrap();
        assert!(out.is_none(), "远端已完整时应空传返回");
        assert_eq!(std::fs::read(root.join("s4.bin")).unwrap(), payload);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 空文件上传必须新建或截断并返回写入错误() {
        let (client, root) = make_pair().await;
        let session = leak_shell_session();
        let local = root.join("draft");
        std::fs::write(&local, []).unwrap();
        let task = serde_json::json!({"local": local, "remote": "/target", "offset": 0});
        let target = root.join("target");
        for existing in [false, true] {
            if existing {
                std::fs::write(&target, b"before").unwrap();
            }
            run_upload(session, &client, &TaskFlag::new(), &task).await.unwrap();
            assert_eq!(std::fs::metadata(&target).unwrap().len(), 0);
        }
        let invalid = serde_json::json!({"local": local, "remote": "/missing/target"});
        let err = run_upload(session, &client, &TaskFlag::new(), &invalid).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_OP_FAILED);
        assert!(local.exists());
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn 下载临时名收尾与续传() {
        let (client, root) = make_pair().await;
        let payload: Vec<u8> = (0..300_000u32).map(|i| (i % 241) as u8).collect();
        std::fs::write(root.join("remote.bin"), &payload).unwrap();
        let local = root.join("down.bin");
        let part = root.join("down.bin.part");
        let session = Session::new_shell_state(80, 24);
        let partials = PartialDownloads::default();
        let flag = TaskFlag::new();
        extern "C" fn pause(user: *mut std::ffi::c_void, _: *const std::ffi::c_char, _: usize) {
            // 安全：仅本测试同步发送进度，关闭会话之前标记始终有效。
            unsafe { &*user.cast::<TaskFlag>() }.cancel();
        }
        session.set_event_cb(pause, std::ptr::from_ref(&flag).cast_mut().cast());
        let task = serde_json::json!({"remote":"/remote.bin", "local":local, "offset":0});
        let err = run_download(&session, &client, &flag, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        assert!(!local.exists());
        let len = std::fs::metadata(&part).unwrap().len();
        assert!(len > 0 && len < payload.len() as u64);
        assert_eq!(partials.lock().unwrap().len(), 1);
        run_download(&session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
        assert!(partials.lock().unwrap().is_empty());
        assert_eq!(std::fs::read(&local).unwrap(), payload);
        assert!(!part.exists(), "应复用原残片并完成改名");
        session.close();
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn 下载改名重试核对会话路径版本与残片内容() {
        let (client, root) = make_pair().await;
        let session = Session::new_shell_state(80, 24);
        for scenario in ["valid", "session", "path", "local", "remote"] {
            let target = root.join(scenario);
            std::fs::create_dir(&target).unwrap();
            let source = root.join("source");
            std::fs::write(&source, b"first").unwrap();
            let stamp = std::fs::metadata(&source).unwrap().modified().unwrap();
            let mut task = serde_json::json!({"remote":"/source", "local":target});
            let mut partials = PartialDownloads::default();
            let err = run_download(&session, &client, &TaskFlag::new(), &task, &partials).await.unwrap_err();
            assert_eq!(err.code, codes::LOCAL_IO);
            let part = target.with_extension("part");
            std::fs::remove_dir(&target).unwrap();
            match scenario {
                "session" => partials = PartialDownloads::default(),
                "path" => {
                    std::fs::copy(&source, root.join("second")).unwrap();
                    task["remote"] = serde_json::json!("/second");
                }
                "local" => std::fs::write(&part, b"modified").unwrap(),
                "remote" => {
                    std::fs::write(&source, b"other").unwrap();
                    std::fs::OpenOptions::new()
                        .write(true)
                        .open(&source)
                        .unwrap()
                        .set_modified(stamp)
                        .unwrap();
                }
                _ => {}
            }
            run_download(&session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
            assert_eq!(std::fs::read(&target).unwrap(), std::fs::read(&source).unwrap());
            if scenario == "valid" {
                assert!(!part.exists());
            } else {
                let expected: &[u8] = if scenario == "local" { b"modified" } else { b"first" };
                assert_eq!(std::fs::read(&part).unwrap(), expected, "{scenario}");
            }
        }
        session.close();
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn 下载同秒同长度中段替换或缺少时间均保留旧残片() {
        for omit_time in [false, true] {
            let (client, root) = make_pair_with_attrs(omit_time).await;
            let session = Session::new_shell_state(80, 24);
            let partials = PartialDownloads::default();
            let source = root.join("source");
            let target = root.join("target");
            let payload = vec![1u8; 600_000];
            std::fs::write(&source, &payload).unwrap();
            let stamp = std::fs::metadata(&source).unwrap().modified().unwrap();
            std::fs::create_dir(&target).unwrap();
            let task = serde_json::json!({"remote": "/source", "local": target});
            let err = run_download(&session, &client, &TaskFlag::new(), &task, &partials).await.unwrap_err();
            assert_eq!(err.code, codes::LOCAL_IO);
            assert_eq!(partials.lock().unwrap().is_empty(), omit_time);
            std::fs::remove_dir(&target).unwrap();
            if !omit_time {
                let mut file = std::fs::OpenOptions::new().write(true).open(&source).unwrap();
                file.seek(SeekFrom::Start(300_000)).unwrap();
                file.write_all(&[2]).unwrap();
                file.set_modified(stamp).unwrap();
            }
            run_download(&session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
            assert_eq!(std::fs::read(&target).unwrap(), std::fs::read(&source).unwrap());
            assert_eq!(std::fs::read(target.with_extension("part")).unwrap(), payload);
            session.close();
            let _ = std::fs::remove_dir_all(root);
        }
    }

    #[tokio::test]
    async fn 下载残片失效与边界() {
        let (client, root) = make_pair().await;
        let session = leak_shell_session();
        let partials = PartialDownloads::default();
        let payload: Vec<u8> = (0..100_000u32).map(|i| (i % 199) as u8).collect();
        std::fs::write(root.join("remote.bin"), &payload).unwrap();
        // 偏移、尺寸和同名文件都不能证明来源。保留短、等长和过长的旧残片。
        for len in [0, 10_000, 100_000, 120_000] {
            let local = root.join(format!("other-{len}"));
            let part = local.with_extension("part");
            let stale = vec![19; len];
            if len != 0 {
                std::fs::write(&part, &stale).unwrap();
            }
            let task = serde_json::json!({"remote":"/remote.bin", "local":local, "offset":len});
            run_download(session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
            assert_eq!(std::fs::read(local).unwrap(), payload);
            if len != 0 {
                assert_eq!(std::fs::read(part).unwrap(), stale);
            } else {
                assert!(!part.exists());
            }
        }
        std::fs::write(root.join("empty.bin"), []).unwrap();
        let empty = root.join("empty-local.bin");
        let task = serde_json::json!({"remote":"/empty.bin", "local":empty});
        run_download(session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
        assert_eq!(std::fs::metadata(empty).unwrap().len(), 0);

        let blocked = root.join("blocked.bin");
        std::fs::create_dir(&blocked).unwrap();
        let task = serde_json::json!({"remote":"/remote.bin", "local":blocked});
        let err = run_download(session, &client, &TaskFlag::new(), &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::LOCAL_IO);
        assert_eq!(partials.lock().unwrap().len(), 1);
        std::fs::remove_dir(&blocked).unwrap();
        // 同会话同路径，版本变化后也不得把上次收尾失败的完整旧文件改名。
        std::fs::write(root.join("remote.bin"), b"updated").unwrap();
        run_download(session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
        assert_eq!(std::fs::read(&blocked).unwrap(), b"updated");
        assert_eq!(std::fs::read(root.join("blocked.bin.part")).unwrap(), payload);
        let _ = std::fs::remove_dir_all(root);
    }

    struct PauseAfter {
        flag: Arc<TaskFlag>,
        remaining: AtomicU64,
    }

    extern "C" fn pause_after_event(user: *mut std::ffi::c_void, _: *const std::ffi::c_char, _: usize) {
        // 安全：回调期间宿主结构体在测试栈上保持存活。
        let pause = unsafe { &*user.cast::<PauseAfter>() };
        let left = pause.remaining.load(Ordering::SeqCst);
        if left > 0 {
            pause.remaining.store(left - 1, Ordering::SeqCst);
            if left == 1 {
                pause.flag.cancel();
            }
        }
    }

    extern "C" fn ignore_event(_: *mut std::ffi::c_void, _: *const std::ffi::c_char, _: usize) {}

    fn part_files(root: &std::path::Path) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(root)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().to_string())
            .filter(|name| name.starts_with("down.bin.") && name.ends_with(".part"))
            .collect();
        names.sort();
        names
    }

    fn root_names(root: &std::path::Path) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(root)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().to_string())
            .collect();
        names.sort();
        names
    }

    #[tokio::test]
    async fn 下载多块前缀核对中再次暂停保留登记并重新核对() {
        let probe = ReadProbe::default();
        let (client, root) = make_pair_with_probe(false, probe.clone()).await;
        let session = Session::new_shell_state(80, 24);
        let partials = PartialDownloads::default();
        let payload: Vec<u8> = (0..1_000_000u32).map(|i| (i % 251) as u8).collect();
        std::fs::write(root.join("source"), &payload).unwrap();
        let local = root.join("down.bin");
        let local_str = local.to_str().unwrap().to_string();
        let part = root.join("down.bin.part");
        let key = (local_str.clone(), "/source".to_string());
        let task = serde_json::json!({"remote":"/source", "local":local, "offset":0});

        // 第一次下载：写到第二块后暂停，残片长度越过核对块 256 KiB
        let flag1 = Arc::new(TaskFlag::new());
        let pause = PauseAfter { flag: Arc::clone(&flag1), remaining: AtomicU64::new(2) };
        session.set_event_cb(pause_after_event, std::ptr::from_ref(&pause).cast_mut().cast());
        let err = run_download(&session, &client, &flag1, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        session.set_event_cb(ignore_event, std::ptr::null_mut());

        let first = {
            let guard = partials.lock().unwrap();
            let record = guard.get(&key).expect("首次暂停应登记残片");
            (record.path.clone(), record.len)
        };
        assert_eq!(first.0, part.to_str().unwrap());
        assert!(first.1 > 256 * 1024 && first.1 < payload.len() as u64, "残片应跨过核对块边界: {}", first.1);
        assert_eq!(std::fs::read(&part).unwrap(), payload[..first.1 as usize], "首次暂停残片字节");
        assert_eq!(part_files(&root), vec!["down.bin.part".to_string()]);

        // 第二次：续传核对多块前缀时再次暂停
        let flag2 = Arc::new(TaskFlag::new());
        probe.arm_cancel(&flag2, 0);
        let err = run_download(&session, &client, &flag2, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        assert!(probe.seen().iter().any(|(offset, _)| *offset == 0), "核对应读取远端前缀");
        let second = {
            let guard = partials.lock().unwrap();
            let record = guard.get(&key).expect("核对中断后应恢复残片登记");
            (record.path.clone(), record.len)
        };
        assert_eq!(second, first, "中断后登记应保持原临时路径与长度");
        assert_eq!(std::fs::read(&part).unwrap(), payload[..first.1 as usize], "中断后残片字节不得变化");
        assert_eq!(part_files(&root), vec!["down.bin.part".to_string()], "中断不得另建残片");

        // 第三次：重新核对完整前缀后复用原残片完成
        probe.clear_seen();
        let flag3 = Arc::new(TaskFlag::new());
        run_download(&session, &client, &flag3, &task, &partials).await.unwrap();
        assert!(probe.seen().iter().any(|(offset, _)| *offset == 0), "恢复后仍应从偏移 0 重新核对前缀");
        assert!(partials.lock().unwrap().is_empty(), "完成后不应保留残片登记");
        assert_eq!(std::fs::read(&local).unwrap(), payload, "复用残片后最终字节");
        assert!(part_files(&root).is_empty(), "完成后残片应已改名");
        assert!(!part.exists());
        assert_eq!(root_names(&root), vec!["down.bin".to_string(), "source".to_string()], "不应留下多余临时文件");
        session.close();
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn 下载核对前缀读错保留登记且不当作不匹配() {
        let probe = ReadProbe::default();
        let (client, root) = make_pair_with_probe(false, probe.clone()).await;
        let session = Session::new_shell_state(80, 24);
        let partials = PartialDownloads::default();
        let payload: Vec<u8> = (0..700_000u32).map(|i| (i % 233) as u8).collect();
        std::fs::write(root.join("source"), &payload).unwrap();
        let local = root.join("down.bin");
        let key = (local.to_str().unwrap().to_string(), "/source".to_string());
        let part = root.join("down.bin.part");
        let task = serde_json::json!({"remote":"/source", "local":local, "offset":0});

        let flag1 = Arc::new(TaskFlag::new());
        let pause = PauseAfter { flag: Arc::clone(&flag1), remaining: AtomicU64::new(1) };
        session.set_event_cb(pause_after_event, std::ptr::from_ref(&pause).cast_mut().cast());
        let err = run_download(&session, &client, &flag1, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        session.set_event_cb(ignore_event, std::ptr::null_mut());
        let first = {
            let guard = partials.lock().unwrap();
            let record = guard.get(&key).expect("首次暂停应登记残片");
            (record.path.clone(), record.len)
        };
        assert_eq!(first.0, part.to_str().unwrap());
        assert!(first.1 > 0 && first.1 < payload.len() as u64);
        assert_eq!(std::fs::read(&part).unwrap(), payload[..first.1 as usize]);

        // 核对前缀时注入远端读错：不得当作内容不匹配另建残片
        let flag2 = Arc::new(TaskFlag::new());
        probe.arm_fail(0);
        let err = run_download(&session, &client, &flag2, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_OP_FAILED, "核对读错应返回传输失败");
        assert!(probe.seen().iter().any(|(offset, _)| *offset == 0), "应尝试核对远端前缀");
        let second = {
            let guard = partials.lock().unwrap();
            let record = guard.get(&key).expect("核对读错后应保留原登记");
            (record.path.clone(), record.len)
        };
        assert_eq!(second, first, "读错后登记应保持原临时路径与长度");
        assert_eq!(std::fs::read(&part).unwrap(), payload[..first.1 as usize]);
        assert_eq!(part_files(&root), vec!["down.bin.part".to_string()], "读错不得另建残片");

        // 同一次读取同时遇到暂停与读错时，队列需要 4004 才能继续暂停的任务。
        let paused = Arc::new(TaskFlag::new());
        probe.arm_cancel(&paused, 0);
        probe.arm_fail(0);
        let err = run_download(&session, &client, &paused, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        assert_eq!(partials.lock().unwrap()[&key].path, first.0);

        // 读错解除后仍复用原残片并完成
        run_download(&session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
        assert_eq!(std::fs::read(&local).unwrap(), payload);
        assert!(partials.lock().unwrap().is_empty());
        assert!(part_files(&root).is_empty());
        assert_eq!(root_names(&root), vec!["down.bin".to_string(), "source".to_string()]);
        session.close();
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn 下载核对中断恢复后仍完整核对前缀() {
        let probe = ReadProbe::default();
        let (client, root) = make_pair_with_probe(false, probe.clone()).await;
        let session = Session::new_shell_state(80, 24);
        let partials = PartialDownloads::default();
        let payload: Vec<u8> = (0..1_000_000u32).map(|i| (i % 251) as u8).collect();
        let source = root.join("source");
        std::fs::write(&source, &payload).unwrap();
        let stamp = std::fs::metadata(&source).unwrap().modified().unwrap();
        let local = root.join("down.bin");
        let part = root.join("down.bin.part");
        let task = serde_json::json!({"remote":"/source", "local":local, "offset":0});

        let flag1 = Arc::new(TaskFlag::new());
        let pause = PauseAfter { flag: Arc::clone(&flag1), remaining: AtomicU64::new(2) };
        session.set_event_cb(pause_after_event, std::ptr::from_ref(&pause).cast_mut().cast());
        let err = run_download(&session, &client, &flag1, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        session.set_event_cb(ignore_event, std::ptr::null_mut());
        let first_len = partials.lock().unwrap().get(&(local.to_str().unwrap().to_string(), "/source".to_string())).unwrap().len;
        assert!(first_len > 256 * 1024);

        // 第二次在核对首块时中断
        let flag2 = Arc::new(TaskFlag::new());
        probe.arm_cancel(&flag2, 0);
        let err = run_download(&session, &client, &flag2, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        assert_eq!(partials.lock().unwrap().len(), 1);

        // 改掉远端首块内一个字节并恢复同秒时间：恢复后必须从 0 重新核对并判为不匹配
        let mut tampered = payload.clone();
        tampered[100] ^= 0xff;
        let mut file = std::fs::OpenOptions::new().write(true).open(&source).unwrap();
        file.seek(SeekFrom::Start(100)).unwrap();
        file.write_all(&tampered[100..101]).unwrap();
        file.set_modified(stamp).unwrap();
        drop(file);

        run_download(&session, &client, &TaskFlag::new(), &task, &partials).await.unwrap();
        assert_eq!(std::fs::read(&local).unwrap(), tampered, "不匹配应重新下载新内容");
        assert_eq!(std::fs::read(&part).unwrap(), payload[..first_len as usize], "旧残片应原样保留");
        assert_eq!(part_files(&root), vec!["down.bin.part".to_string()]);
        assert!(partials.lock().unwrap().is_empty());
        session.close();
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn 下载核对中断不覆盖同键更新记录() {
        let probe = ReadProbe::default();
        let (client, root) = make_pair_with_probe(false, probe.clone()).await;
        let session = Session::new_shell_state(80, 24);
        let partials = PartialDownloads::default();
        let payload: Vec<u8> = (0..1_000_000u32).map(|i| (i % 227) as u8).collect();
        std::fs::write(root.join("source"), &payload).unwrap();
        let local = root.join("down.bin");
        let local_str = local.to_str().unwrap().to_string();
        let key = (local_str.clone(), "/source".to_string());
        let part = root.join("down.bin.part");
        let task = serde_json::json!({"remote":"/source", "local":local, "offset":0});

        let flag1 = Arc::new(TaskFlag::new());
        let pause = PauseAfter { flag: Arc::clone(&flag1), remaining: AtomicU64::new(2) };
        session.set_event_cb(pause_after_event, std::ptr::from_ref(&pause).cast_mut().cast());
        let err = run_download(&session, &client, &flag1, &task, &partials).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        session.set_event_cb(ignore_event, std::ptr::null_mut());
        let first = {
            let guard = partials.lock().unwrap();
            let record = guard.get(&key).expect("首次暂停应登记残片");
            (record.path.clone(), record.len)
        };
        assert_eq!(first.0, part.to_str().unwrap());
        assert!(first.1 > 256 * 1024);

        // 核对首块时阻塞，期间另一流程为同键写入更新的残片登记
        let flag2 = Arc::new(TaskFlag::new());
        probe.arm_cancel(&flag2, 0);
        let (mut started, release) = probe.arm_hold(0);
        let run = run_download(&session, &client, &flag2, &task, &partials);
        tokio::pin!(run);
        tokio::select! {
            result = run.as_mut() => panic!("核对不应在阻塞前结束: {}", result.is_ok()),
            started = &mut started => started.expect("服务端应到达核对读取"),
        }
        assert!(partials.lock().unwrap().get(&key).is_none(), "核对期间已取走登记，不允许并发复用");
        let newer_path = format!("{local_str}.1.part");
        std::fs::write(&newer_path, &payload[..1024]).unwrap();
        let newer_meta = std::fs::metadata(&newer_path).unwrap();
        partials.lock().unwrap().insert(key.clone(), PartialDownload {
            path: newer_path.clone(),
            version: (payload.len() as u64, 0),
            len: 1024,
            modified: newer_meta.modified().unwrap(),
        });
        release.send(()).unwrap();
        let err = run.as_mut().await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        let record = {
            let guard = partials.lock().unwrap();
            let record = guard.get(&key).expect("更新记录应保留");
            (record.path.clone(), record.len)
        };
        assert_eq!(record, (newer_path, 1024), "中断恢复不得覆盖同键更新记录");
        assert_eq!(std::fs::read(&part).unwrap(), payload[..first.1 as usize], "旧残片文件应原样保留");
        assert_eq!(part_files(&root), vec!["down.bin.1.part".to_string(), "down.bin.part".to_string()]);
        session.close();
        let _ = std::fs::remove_dir_all(root);
    }

    /// 首个进度事件同步标记会话断开：回调持有回调锁，改用不取该锁的 mark_closed
    struct CloseOnFirstEvent<'a>(&'a Arc<Session>);

    extern "C" fn close_on_first_event(user: *mut std::ffi::c_void, _: *const std::ffi::c_char, _: usize) {
        // 安全：回调注册期间栈上的宿主与所引用会话有效，清理后不再触发。
        unsafe { &*user.cast::<CloseOnFirstEvent>() }.0.mark_closed();
    }

    /// 超过单块（256 KiB）的确定性上传内容，测试期间不改写源文件
    fn upload_payload() -> Vec<u8> {
        (0..600_000u32).map(|i| (i % 251) as u8).collect()
    }

    #[tokio::test]
    async fn 上传取消等待已派发写入确认并保留续传前缀() {
        let payload = upload_payload();
        let first_chunk = 256 * 1024;
        let (client, root, mut started_rx, release_tx) = make_pair_with_write_barrier(false).await;
        let session = Session::new_shell_state(80, 24);
        let local = root.join("local-cancel.bin");
        std::fs::write(&local, &payload).unwrap();
        let flag = Arc::new(TaskFlag::new());
        // 首个进度事件在客户端同步置取消：此时只派发了首块（9 个写包）
        let pause = PauseAfter { flag: Arc::clone(&flag), remaining: AtomicU64::new(1) };
        session.set_event_cb(pause_after_event, std::ptr::from_ref(&pause).cast_mut().cast());
        let task = serde_json::json!({
            "kind": "upload", "local": local.to_str().unwrap(),
            "remote": "/cancel.bin", "__task_id": 21
        });
        let run = run_upload(&session, &client, &flag, &task);
        tokio::pin!(run);
        tokio::select! {
            biased;
            res = &mut run => panic!("写入屏障释放前取消不得返回: {res:?}"),
            started = &mut started_rx => started.expect("服务端应进入写入屏障"),
            _ = tokio::time::sleep(WAIT_LIMIT) => panic!("等待服务端写入屏障超时"),
        }
        // 屏障未释放：旧实现会在 should_stop 直接返回 4004；新实现须等已派发写入确认
        tokio::select! {
            biased;
            res = &mut run => panic!("写入屏障释放前取消不得返回: {res:?}"),
            _ = tokio::task::yield_now() => {}
        }
        release_tx.send(()).unwrap();
        let err = tokio::time::timeout(WAIT_LIMIT, run.as_mut())
            .await
            .expect("释放写入屏障后上传应返回")
            .expect_err("取消应返回错误");
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        session.set_event_cb(ignore_event, std::ptr::null_mut());
        let remote = root.join("cancel.bin");
        let partial = std::fs::read(&remote).unwrap();
        assert!(!partial.is_empty() && partial.len() < payload.len(), "取消回执应停在部分前缀");
        assert_eq!(partial.len(), first_chunk, "首个进度取消前只应派发首块");
        assert_eq!(partial, payload[..first_chunk], "远端应为源文件的逐字节前缀");
        assert_eq!(std::fs::read(&local).unwrap(), payload, "测试未改写源文件");

        // 同一份未改动源文件按远端实际大小续传，最终逐字节一致
        let resume = serde_json::json!({
            "kind": "upload", "local": local.to_str().unwrap(),
            "remote": "/cancel.bin", "offset": partial.len(), "__task_id": 22
        });
        tokio::time::timeout(
            WAIT_LIMIT,
            run_upload(&session, &client, &TaskFlag::new(), &resume),
        )
        .await
        .expect("续传应在限时内完成")
        .unwrap();
        assert_eq!(std::fs::read(&remote).unwrap(), payload, "续传结果应与完整内容逐字节一致");
        session.close();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 上传取消等待确认时慢写失败保留错误上报() {
        let payload = upload_payload();
        let (client, root, mut started_rx, release_tx) = make_pair_with_write_barrier(true).await;
        let session = Session::new_shell_state(80, 24);
        let local = root.join("local-slowfail.bin");
        std::fs::write(&local, &payload).unwrap();
        let flag = Arc::new(TaskFlag::new());
        let pause = PauseAfter { flag: Arc::clone(&flag), remaining: AtomicU64::new(1) };
        session.set_event_cb(pause_after_event, std::ptr::from_ref(&pause).cast_mut().cast());
        let task = serde_json::json!({
            "kind": "upload", "local": local.to_str().unwrap(),
            "remote": "/slowfail.bin", "__task_id": 51
        });
        let run = run_upload(&session, &client, &flag, &task);
        tokio::pin!(run);
        tokio::select! {
            biased;
            res = &mut run => panic!("取消不得在写入确认前返回: {res:?}"),
            started = &mut started_rx => started.expect("服务端应进入写入屏障"),
            _ = tokio::time::sleep(WAIT_LIMIT) => panic!("等待服务端写入屏障超时"),
        }
        tokio::select! {
            biased;
            res = &mut run => panic!("写入屏障未释放前不得返回: {res:?}"),
            _ = tokio::task::yield_now() => {}
        }
        release_tx.send(()).unwrap();
        let err = tokio::time::timeout(WAIT_LIMIT, run.as_mut())
            .await
            .expect("释放写入屏障后上传应返回")
            .expect_err("慢写失败应返回错误");
        session.set_event_cb(ignore_event, std::ptr::null_mut());
        assert_eq!(err.code, codes::SFTP_OP_FAILED, "等待确认期间写入失败应保留错误上报");
        assert!(err.message.contains("注入写入失败"), "错误信息应包含写入失败原因: {}", err.message);
        assert_ne!(err.code, codes::SFTP_CANCELLED, "写入失败不得被取消或成功掩盖");
        session.close();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 上传取消时会话已断开不等待写入确认() {
        let payload = upload_payload();
        let (client, root, mut started_rx, release_tx) = make_pair_with_write_barrier(false).await;
        let session = Session::new_shell_state(80, 24);
        let local = root.join("local-closed.bin");
        std::fs::write(&local, &payload).unwrap();
        let closed = CloseOnFirstEvent(&session);
        session.set_event_cb(close_on_first_event, std::ptr::from_ref(&closed).cast_mut().cast());
        let task = serde_json::json!({
            "kind": "upload", "local": local.to_str().unwrap(),
            "remote": "/closed.bin", "__task_id": 61
        });
        let err = tokio::time::timeout(
            WAIT_LIMIT,
            run_upload(&session, &client, &TaskFlag::new(), &task),
        )
        .await
        .expect("会话已断开时取消不得等待写入确认")
        .expect_err("会话已断开应返回取消");
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        session.set_event_cb(ignore_event, std::ptr::null_mut());
        // 首块写入已到达服务端屏障；释放后收尾
        tokio::time::timeout(WAIT_LIMIT, &mut started_rx)
            .await
            .expect("等待服务端写入屏障超时")
            .expect("服务端应进入写入屏障");
        release_tx.send(()).unwrap();
        session.close();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 上传末尾刷盘等待中取消不报成功() {
        let payload: Vec<u8> = (0..(256 * 1024) as u32).map(|i| (i % 227) as u8).collect();
        let (client, root, mut started_rx, release_tx) = make_pair_with_write_barrier(false).await;
        let session = Session::new_shell_state(80, 24);
        let local = root.join("local-flush.bin");
        std::fs::write(&local, &payload).unwrap();
        let flag = TaskFlag::new();
        let task = serde_json::json!({
            "kind": "upload", "local": local.to_str().unwrap(),
            "remote": "/flush.bin", "__task_id": 41
        });
        let run = run_upload(&session, &client, &flag, &task);
        tokio::pin!(run);
        tokio::select! {
            biased;
            res = &mut run => panic!("写入屏障释放前上传不得结束: {res:?}"),
            started = &mut started_rx => started.expect("服务端应进入写入屏障"),
            _ = tokio::time::sleep(WAIT_LIMIT) => panic!("等待服务端写入屏障超时"),
        }
        // 唯一一块已派发，末尾 flush 等待确认；此时取消不得跳过确认或报成功
        flag.cancel();
        tokio::select! {
            biased;
            res = &mut run => panic!("末尾 flush 等待确认时取消不得跳过确认: {res:?}"),
            _ = tokio::task::yield_now() => {}
        }
        release_tx.send(()).unwrap();
        let err = tokio::time::timeout(WAIT_LIMIT, run.as_mut())
            .await
            .expect("释放写入屏障后上传应返回")
            .expect_err("末尾刷盘期间取消不应报成功");
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        assert_eq!(
            std::fs::read(root.join("flush.bin")).unwrap(),
            payload,
            "取消前已发完的数据应全部落盘"
        );
        session.close();
        let _ = std::fs::remove_dir_all(&root);
    }
}
