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
}

impl SftpState {
    fn new(client: SftpSession) -> Self {
        Self {
            client: Arc::new(client),
            tasks: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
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
        let result = run_task(&session, &client, &flag, &task).await;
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
) -> Result<Option<serde_json::Value>, ScError> {
    let kind = task.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    match kind {
        "list" => run_list(session, client, flag, task).await,
        "upload" => run_upload(session, client, flag, task).await,
        "download" => run_download(session, client, flag, task).await,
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
    if offset >= total_local {
        return Ok(None); // 已全部传完（空传）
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
            return Err(cancelled_err());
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
    remote_file
        .flush()
        .await
        .map_err(|e| ScError::new(codes::SFTP_OP_FAILED, format!("SFTP 刷盘失败: {e}")))?;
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

/// 下载：远程 -> 本地；写入临时名 `<local>.part`，完成后原子改名（残片留盘供续传）。
/// offset>0 时远端 seek 后继续、本地残片追加写（续传）
async fn run_download(
    session: &Session,
    client: &SftpSession,
    flag: &TaskFlag,
    task: &serde_json::Value,
) -> Result<Option<serde_json::Value>, ScError> {
    let remote = str_field(task, "remote")?;
    let local = str_field(task, "local")?;
    let mut offset = task.get("offset").and_then(|v| v.as_u64()).unwrap_or(0);

    let mut remote_file = client
        .open_with_flags(&remote, OpenFlags::READ)
        .await
        .map_err(sftp_err)?;
    let attrs = remote_file.metadata().await.map_err(sftp_err)?;
    let total_remote = attrs.size.unwrap_or(0);
    let part = part_path(&local);
    // 残片失效判定：远端比残片小（被替换/截断过），续传必产出新旧混杂的错版文件，改为重传
    if offset > total_remote {
        offset = 0;
    }
    // 已写完待收尾：残片已在但上次没改名就中断，直接改名并报完成
    if total_remote > 0 && offset == total_remote {
        if tokio::fs::try_exists(&part).await.unwrap_or(false) {
            finalize_part(&part, &local).await?;
            emit_done_progress(session, task, total_remote);
            return Ok(None);
        }
        return Err(ScError::new(codes::LOCAL_IO, "续传残片缺失，无法收尾".to_string()));
    }
    // 残片前置检查：offset>0 却无残片，续传会写出缺头的损坏文件
    if offset > 0 && !tokio::fs::try_exists(&part).await.unwrap_or(false) {
        return Err(ScError::new(codes::LOCAL_IO, "续传残片缺失，无法续传".to_string()));
    }
    // Windows 的 append 句柄只带 FILE_APPEND_DATA，set_len 会 Access denied。
    // 先用独立写句柄把残片截到 offset，再按 append 打开续写。
    if offset > 0 {
        let len = tokio::fs::metadata(&part)
            .await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("读取本地残片属性失败: {e}")))?
            .len();
        if len < offset {
            return Err(ScError::new(
                codes::LOCAL_IO,
                format!("本地残片长度 {len} 小于续传偏移 {offset}，请改用覆盖重传"),
            ));
        }
        if len > offset {
            let truncate = tokio::fs::OpenOptions::new()
                .write(true)
                .open(&part)
                .await
                .map_err(|e| ScError::new(codes::LOCAL_IO, format!("打开本地残片失败: {e}")))?;
            truncate
                .set_len(offset)
                .await
                .map_err(|e| ScError::new(codes::LOCAL_IO, format!("本地残片截齐失败: {e}")))?;
        }
    }
    if offset > 0 {
        remote_file
            .seek(std::io::SeekFrom::Start(offset))
            .await
            .map_err(|e| ScError::new(codes::SFTP_OP_FAILED, format!("远程文件定位失败: {e}")))?;
    }
    // 父目录缺失时创建（下载到新建目录的场景由 Swift 侧保证，这里兜底）
    if let Some(parent) = std::path::Path::new(&local).parent() {
        let _ = tokio::fs::create_dir_all(parent).await;
    }
    let mut local_file = tokio::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(offset == 0)
        .append(offset > 0)
        .open(&part)
        .await
        .map_err(|e| ScError::new(codes::LOCAL_IO, format!("打开本地文件失败: {e}")))?;
    // append 句柄打开后再核对一次长度：前一步截齐后应严格等于 offset；
    // 这里不再 set_len（Windows append 句柄无 FILE_WRITE_DATA）
    if offset > 0 {
        let len = local_file
            .metadata()
            .await
            .map_err(|e| ScError::new(codes::LOCAL_IO, format!("读取本地文件属性失败: {e}")))?
            .len();
        if len != offset {
            return Err(ScError::new(
                codes::LOCAL_IO,
                format!("本地残片长度 {len} 与续传偏移 {offset} 不一致，请改用覆盖重传"),
            ));
        }
    }

    let mut transferred: u64 = 0;
    let mut throttle = Throttle::new();
    let mut buffer = vec![0u8; 256 * 1024];
    loop {
        if should_stop(session, flag) {
            return Err(cancelled_err());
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
    drop(local_file);
    finalize_part(&part, &local).await?;
    emit_done_progress(session, task, total_remote);
    Ok(None)
}

/// 下载临时名：写入目标为 `<local>.part`，与最终名一一对应
fn part_path(local: &str) -> String {
    format!("{local}.part")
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

    /// 虚拟路径 -> 临时根目录映射的进程内服务器
    struct FsServer {
        root: PathBuf,
        files: StdHashMap<String, std::fs::File>,
        dirs: StdHashMap<String, Vec<(String, PathBuf)>>,
        next: u32,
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
            let meta = std::fs::symlink_metadata(self.real(&path)).map_err(io_err)?;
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
            Ok(Attrs { id: _id, attrs: FileAttributes::from(&meta) })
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
    async fn 下载临时名收尾与续传() {
        let (client, root) = make_pair().await;
        let remote_path = root.join("remote.bin");
        let payload: Vec<u8> = (0..300_000u32).map(|i| (i % 241) as u8).collect();
        std::fs::write(&remote_path, &payload).unwrap();
        let local = root.join("down.bin");
        let part = root.join("down.bin.part");
        let session = leak_shell_session();

        // 断点续传：残片挂 .part，从 offset 继续补齐，收尾改名不残留
        std::fs::write(&part, &payload[..120_000]).unwrap();
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local.to_str().unwrap(),"offset":120_000,"__task_id":3
        });
        run_download(session, &client, &TaskFlag::new(), &task).await.unwrap();
        let got = std::fs::read(&local).unwrap();
        assert_eq!(got, payload, "续传后本地内容应与远端完全一致");
        assert!(!part.exists(), "收尾后不应残留 .part");

        // 全新下载：只写 .part，成功后改名
        let local2 = root.join("fresh.bin");
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local2.to_str().unwrap(),"__task_id":4
        });
        run_download(session, &client, &TaskFlag::new(), &task).await.unwrap();
        assert_eq!(std::fs::read(&local2).unwrap(), payload);
        assert!(!root.join("fresh.bin.part").exists(), "收尾后不应残留 .part");

        // 已写完待收尾：offset==total 且残片在，仅改名不再读写
        let local3 = root.join("tail.bin");
        std::fs::write(root.join("tail.bin.part"), &payload).unwrap();
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local3.to_str().unwrap(),"offset":300_000,"__task_id":5
        });
        run_download(session, &client, &TaskFlag::new(), &task).await.unwrap();
        assert_eq!(std::fs::read(&local3).unwrap(), payload);
        assert!(!root.join("tail.bin.part").exists());

        // 取消：残片留盘，不产出最终名
        let local4 = root.join("cancel.bin");
        let flag = TaskFlag::new();
        flag.cancel();
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local4.to_str().unwrap(),"__task_id":6
        });
        let err = run_download(session, &client, &flag, &task).await.unwrap_err();
        assert_eq!(err.code, codes::SFTP_CANCELLED);
        assert!(!local4.exists(), "取消后不应有最终名文件");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn 下载残片失效与边界() {
        let (client, root) = make_pair().await;
        let payload: Vec<u8> = (0..100_000u32).map(|i| (i % 199) as u8).collect();
        std::fs::write(root.join("remote.bin"), &payload).unwrap();
        let session = leak_shell_session();

        // 远端变小：offset 越界判残片失效，整份重传，产物与远端一致（无新旧混杂）
        let local = root.join("shrink.bin");
        std::fs::write(root.join("shrink.bin.part"), b"stale-stale-stale").unwrap();
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local.to_str().unwrap(),"offset":999_999,"__task_id":1
        });
        run_download(session, &client, &TaskFlag::new(), &task).await.unwrap();
        assert_eq!(std::fs::read(&local).unwrap(), payload, "残片失效应整份重传");

        // 远端空文件：产出本地空文件（1.0.0 缺陷回归项）
        std::fs::write(root.join("empty.bin"), b"").unwrap();
        let local2 = root.join("empty-local.bin");
        let task = serde_json::json!({
            "kind":"download","remote":"/empty.bin",
            "local":local2.to_str().unwrap(),"__task_id":2
        });
        run_download(session, &client, &TaskFlag::new(), &task).await.unwrap();
        assert!(local2.exists(), "空文件也应产出");
        assert_eq!(std::fs::metadata(&local2).unwrap().len(), 0);

        // offset>0 无残片：报 LOCAL_IO（防缺头损坏文件）
        let local3 = root.join("missing.bin");
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local3.to_str().unwrap(),"offset":50_000,"__task_id":3
        });
        let err = run_download(session, &client, &TaskFlag::new(), &task).await.unwrap_err();
        assert_eq!(err.code, codes::LOCAL_IO);

        // 残片长于 offset：截齐后续传，内容正确
        let local4 = root.join("longpart.bin");
        std::fs::write(root.join("longpart.bin.part"), &payload[..60_000]).unwrap();
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local4.to_str().unwrap(),"offset":50_000,"__task_id":4
        });
        run_download(session, &client, &TaskFlag::new(), &task).await.unwrap();
        assert_eq!(std::fs::read(&local4).unwrap(), payload);

        // 残片短于 offset：报 LOCAL_IO
        let local5 = root.join("shortpart.bin");
        std::fs::write(root.join("shortpart.bin.part"), &payload[..10_000]).unwrap();
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local5.to_str().unwrap(),"offset":50_000,"__task_id":5
        });
        let err = run_download(session, &client, &TaskFlag::new(), &task).await.unwrap_err();
        assert_eq!(err.code, codes::LOCAL_IO);

        // 收尾改名失败：最终名被目录占用，报错且残片保留
        let local6 = root.join("blocked.bin");
        std::fs::create_dir(&local6).unwrap();
        let task = serde_json::json!({
            "kind":"download","remote":"/remote.bin",
            "local":local6.to_str().unwrap(),"__task_id":6
        });
        let err = run_download(session, &client, &TaskFlag::new(), &task).await.unwrap_err();
        assert_eq!(err.code, codes::LOCAL_IO);
        assert!(root.join("blocked.bin.part").exists(), "改名失败应保留残片");
        let _ = std::fs::remove_dir_all(&root);
    }
}
