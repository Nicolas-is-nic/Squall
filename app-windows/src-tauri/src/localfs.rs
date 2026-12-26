//! 本地文件操作（SFTP 本地面板与导入导出文件读写）。
//!
//! Windows 无 POSIX 权限，权限字段返回 0，由前端隐藏权限列。

use serde::Serialize;
use std::fs;
use std::io::Read;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalEntry {
    pub name: String,
    pub is_dir: bool,
    pub is_symlink: bool,
    /// Windows 隐藏属性（Unix 恒为 false）
    pub hidden: bool,
    pub size: u64,
    pub permissions: u32,
    /// Unix 秒
    pub mtime: i64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalStat {
    pub size: u64,
    pub is_dir: bool,
    /// Unix 秒（外部编辑器变更检测用）
    pub mtime: i64,
}

/// 外部编辑器暂存文件版本：摘要用于识别同长度、同 mtime 的内容改写。
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StagingVersion {
    pub size: u64,
    /// Unix 秒（与 LocalStat 一致）
    pub mtime: i64,
    pub digest: String,
}

/// 回传上传使用的稳定快照（位于会话暂存目录内，成功/失败后单独清理）。
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StagingSnapshot {
    pub path: String,
    pub size: u64,
    pub digest: String,
}

/// 当前用户主目录
#[tauri::command]
pub fn local_home() -> String {
    squall_core::platform::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .to_string_lossy()
        .to_string()
}

/// 批量遍历分开读取名称和属性，单项属性失败不影响其他文件。
#[tauri::command]
pub async fn local_batch_names(path: String) -> Result<Vec<String>, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let mut names = Vec::new();
        for entry in fs::read_dir(resolve(&path)).map_err(|e| e.to_string())? {
            let name = entry.map_err(|e| e.to_string())?.file_name();
            names.push(name.into_string().map_err(|_| "文件名编码无效".to_string())?);
        }
        names.sort();
        Ok(names)
    })
    .await
    .map_err(|e| e.to_string())?
}

fn batch_probe(path: PathBuf) -> Result<Option<LocalEntry>, String> {
    let meta = match fs::symlink_metadata(&path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(err.to_string()),
    };
    #[cfg(windows)]
    let link = {
        use std::os::windows::fs::MetadataExt;
        meta.file_attributes() & 0x400 != 0
    };
    #[cfg(not(windows))]
    let link = meta.is_symlink();
    Ok(Some(LocalEntry {
        name: path.file_name().unwrap_or_default().to_string_lossy().into_owned(),
        is_dir: meta.is_dir(),
        is_symlink: link,
        size: meta.len(),
        hidden: false,
        permissions: permissions_of(&meta),
        mtime: 0,
    }))
}

#[tauri::command]
pub async fn local_batch_probe(path: String) -> Result<Option<LocalEntry>, String> {
    tauri::async_runtime::spawn_blocking(move || batch_probe(resolve(&path)))
        .await
        .map_err(|e| e.to_string())?
}

#[cfg(test)]
#[test]
fn 批量属性区分缺失和普通文件() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml");
    assert!(batch_probe(path.with_extension("toml.missing")).unwrap().is_none());
    let entry = serde_json::to_value(batch_probe(path).unwrap().unwrap()).unwrap();
    assert_eq!(entry["isSymlink"], false);
    assert_eq!(entry["isDir"], false);
}

/// 列目录：目录优先、名称不区分大小写排序（与 macOS FileEntrySort 一致）
#[tauri::command]
pub fn local_list(path: String) -> Result<Vec<LocalEntry>, String> {
    let dir = resolve(&path);
    let mut entries: Vec<LocalEntry> = Vec::new();
    let reader = fs::read_dir(&dir).map_err(|err| format!("读取目录失败: {err}"))?;
    for item in reader {
        let Ok(item) = item else { continue };
        let name = item.file_name().to_string_lossy().to_string();
        let Ok(file_type) = item.file_type() else { continue };
        // 跟随符号链接取元数据：目录链接保持「可进入」语义（与 macOS FileManager 一致）
        let metadata = match fs::metadata(item.path()) {
            Ok(meta) => meta,
            Err(_) => continue,
        };
        let is_dir = metadata.is_dir();
        let is_symlink = file_type.is_symlink();
        let size = if is_dir { 0 } else { metadata.len() };
        let mtime = metadata
            .modified()
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|dur| dur.as_secs() as i64)
            .unwrap_or(0);
        entries.push(LocalEntry {
            name,
            is_dir,
            is_symlink,
            hidden: is_hidden(&item.path()),
            size,
            permissions: permissions_of(&metadata),
            mtime,
        });
    }
    entries.sort_by(|a, b| {
        if a.is_dir != b.is_dir {
            return b.is_dir.cmp(&a.is_dir);
        }
        a.name.to_lowercase().cmp(&b.name.to_lowercase())
    });
    Ok(entries)
}

#[tauri::command]
pub fn local_mkdir(dir: String, name: String) -> Result<(), String> {
    let target = resolve(&dir).join(name.trim());
    fs::create_dir(&target).map_err(|err| format!("新建文件夹失败: {err}"))
}

/// 递归建目录（下载目录树时用，已存在不报错）
#[tauri::command]
pub fn local_mkdir_all(path: String) -> Result<(), String> {
    fs::create_dir_all(resolve(&path)).map_err(|err| format!("新建文件夹失败: {err}"))
}

#[tauri::command]
pub fn local_rename(old: String, new: String) -> Result<(), String> {
    let target = resolve(&new);
    // Windows 的 fs::rename 会覆盖同名目标；与 macOS 一致，目标存在即拒绝
    if fs::symlink_metadata(&target).is_ok() {
        return Err("目标已存在同名文件".into());
    }
    fs::rename(resolve(&old), target).map_err(|err| format!("重命名失败: {err}"))
}

#[tauri::command]
pub fn local_remove(path: String, is_dir: bool) -> Result<(), String> {
    let target = resolve(&path);
    let result = if is_dir {
        fs::remove_dir_all(&target)
    } else {
        fs::remove_file(&target)
    };
    result.map_err(|err| format!("删除失败: {err}"))
}

#[tauri::command]
pub fn local_exists(path: String) -> bool {
    resolve(&path).exists()
}

#[tauri::command]
pub fn local_size(path: String) -> u64 {
    fs::metadata(resolve(&path))
        .map(|meta| meta.len())
        .unwrap_or(0)
}

#[tauri::command]
pub fn local_stat(path: String) -> Option<LocalStat> {
    let meta = fs::metadata(resolve(&path)).ok()?;
    Some(LocalStat {
        size: meta.len(),
        is_dir: meta.is_dir(),
        mtime: meta
            .modified()
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|dur| dur.as_secs() as i64)
            .unwrap_or(0),
    })
}

/// 读文本（私钥内容）；按 UTF-8 读取失败时转错误
#[tauri::command]
pub fn local_read_text(path: String) -> Result<String, String> {
    fs::read_to_string(resolve(&path)).map_err(|err| format!("读取文件失败: {err}"))
}

#[tauri::command]
pub fn local_read_bytes(path: String) -> Result<Vec<u8>, String> {
    fs::read(resolve(&path)).map_err(|err| format!("读取文件失败: {err}"))
}

#[tauri::command]
pub fn local_write_bytes(path: String, data: Vec<u8>) -> Result<(), String> {
    let target = resolve(&path);
    if let Some(parent) = target.parent() {
        let _ = fs::create_dir_all(parent);
    }
    fs::write(&target, data).map_err(|err| format!("写入文件失败: {err}"))
}

/// 外部编辑器暂存根目录：返回并确保存在（启动时由 lib.rs 清空）
#[tauri::command]
pub fn editor_staging_root() -> Result<String, String> {
    let root = crate::store::data_dir().join("editor-staging");
    fs::create_dir_all(&root).map_err(|err| format!("创建暂存目录失败: {err}"))?;
    Ok(root.to_string_lossy().to_string())
}

fn mtime_secs(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|dur| dur.as_secs() as i64)
        .unwrap_or(0)
}

/// 版本仅在本次会话内比较，逐块读取，避免多份草稿同时占用大块内存。
fn digest_reader<R: Read>(reader: &mut R) -> std::io::Result<(u64, String)> {
    use std::hash::{DefaultHasher, Hasher};
    let mut digest = DefaultHasher::new();
    let mut size = 0;
    let mut buf = [0u8; 64 * 1024];
    loop {
        let read = reader.read(&mut buf)?;
        if read == 0 {
            break;
        }
        digest.write(&buf[..read]);
        size += read as u64;
    }
    Ok((size, format!("{:016x}", digest.finish())))
}

fn file_version_of(path: &std::path::Path) -> Result<StagingVersion, String> {
    let meta = fs::metadata(path).map_err(|err| format!("读取暂存文件信息失败: {err}"))?;
    if !meta.is_file() {
        return Err("暂存路径不是文件".into());
    }
    let mut file = fs::File::open(path).map_err(|err| format!("读取暂存文件失败: {err}"))?;
    let (size, digest) =
        digest_reader(&mut file).map_err(|err| format!("读取暂存文件失败: {err}"))?;
    Ok(StagingVersion {
        size,
        mtime: mtime_secs(&meta),
        digest,
    })
}

/// 读取暂存文件当前版本（大小、mtime、内容摘要）；不存在或不可读时返回 null。
#[tauri::command]
pub async fn editor_file_version(path: String) -> Option<StagingVersion> {
    tauri::async_runtime::spawn_blocking(move || file_version_of(&resolve(&path)).ok())
        .await
        .ok()
        .flatten()
}

static SNAPSHOT_SEQ: AtomicU64 = AtomicU64::new(1);

fn next_snapshot_path(source: &std::path::Path) -> PathBuf {
    let parent = source.parent().unwrap_or_else(|| std::path::Path::new("."));
    let seq = SNAPSHOT_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|dur| dur.as_nanos())
        .unwrap_or(0);
    parent.join(format!(
        ".squall-snapshot-{}-{}-{}.tmp",
        std::process::id(),
        seq,
        nanos
    ))
}

fn snapshot_create_inner(source: &std::path::Path) -> Result<StagingSnapshot, String> {
    let meta = fs::metadata(source).map_err(|err| format!("读取暂存文件失败: {err}"))?;
    if !meta.is_file() {
        return Err("暂存路径不是文件".into());
    }
    if let Some(parent) = source.parent() {
        fs::create_dir_all(parent).map_err(|err| format!("创建快照目录失败: {err}"))?;
    }
    let mut last_error = String::from("暂存文件在复制期间持续变化");
    for _ in 0..3 {
        let snapshot = next_snapshot_path(source);
        if snapshot.exists() {
            continue;
        }
        if let Err(err) = fs::copy(source, &snapshot) {
            last_error = format!("创建暂存快照失败: {err}");
            break;
        }
        let snap_version = match file_version_of(&snapshot) {
            Ok(version) => version,
            Err(err) => {
                let _ = fs::remove_file(&snapshot);
                last_error = err;
                continue;
            }
        };
        // 复制后核对草稿仍与快照一致：编辑器正在写入时重试，避免上传半截内容。
        match file_version_of(source) {
            Ok(current) if current.size == snap_version.size && current.digest == snap_version.digest => {
                return Ok(StagingSnapshot {
                    path: snapshot.to_string_lossy().to_string(),
                    size: snap_version.size,
                    digest: snap_version.digest,
                });
            }
            Ok(_) => {
                let _ = fs::remove_file(&snapshot);
                last_error = "暂存文件在复制期间发生变化".into();
            }
            Err(err) => {
                let _ = fs::remove_file(&snapshot);
                return Err(err);
            }
        }
    }
    Err(last_error)
}

/// 为回传创建稳定快照：复制草稿到同目录独立文件，验证复制后草稿未变。
#[tauri::command]
pub async fn editor_snapshot_create(source: String) -> Result<StagingSnapshot, String> {
    tauri::async_runtime::spawn_blocking(move || snapshot_create_inner(&resolve(&source)))
        .await
        .map_err(|e| format!("创建快照线程失败: {e}"))?
}

fn snapshot_remove_inner(path: &std::path::Path) -> Result<(), String> {
    let name = path.file_name().and_then(|s| s.to_str()).unwrap_or_default();
    if !name.starts_with(".squall-snapshot-") || !name.ends_with(".tmp") {
        return Err("不是回传快照".into());
    }
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if !meta.is_file() {
                return Err("快照路径不是文件".into());
            }
            fs::remove_file(path).map_err(|err| format!("删除暂存快照失败: {err}"))
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(format!("读取暂存快照失败: {err}")),
    }
}

/// 只清理回传快照文件；与草稿清理/整目录清理分开，不允许删除目录。
#[tauri::command]
pub async fn editor_snapshot_remove(path: String) -> Result<(), String> {
    tauri::async_runtime::spawn_blocking(move || {
        let path = resolve(&path);
        let root = crate::store::data_dir().join("editor-staging");
        if !path.starts_with(root) || path.components().any(|c| c == std::path::Component::ParentDir) {
            return Err("快照不在编辑暂存目录内".into());
        }
        snapshot_remove_inner(&path)
    })
    .await
    .map_err(|e| format!("清理快照线程失败: {e}"))?
}

/// 用外部程序打开文件；app 为空时走系统默认关联
#[tauri::command]
pub fn open_with_app(path: String, app: String) -> Result<(), String> {
    let target = resolve(&path);
    let app = app.trim();
    #[cfg(windows)]
    {
        if app.is_empty() {
            // start 的第一个参数是窗口标题，必须显式给空串，否则带空格的路径会被当成标题
            std::process::Command::new("cmd")
                .args(["/C", "start", "", &target.to_string_lossy()])
                .spawn()
                .map_err(|err| format!("打开文件失败: {err}"))?;
        } else {
            std::process::Command::new(app)
                .arg(&target)
                .spawn()
                .map_err(|err| format!("启动外部程序失败: {err}"))?;
        }
    }
    #[cfg(not(windows))]
    {
        let mut cmd = std::process::Command::new("open");
        if !app.is_empty() {
            cmd.arg("-a").arg(app);
        }
        cmd.arg(&target)
            .spawn()
            .map_err(|err| format!("打开文件失败: {err}"))?;
    }
    Ok(())
}

/// 移入系统回收站（暂存副本放弃修改时用）；非 Windows 开发环境退化为直接删除
#[tauri::command]
pub async fn recycle_path(path: String, is_dir: bool) -> Result<(), String> {
    // PowerShell + Add-Type 一次约 0.5-2s：同步命令在主线程执行会冻结全部 invoke，
    // 放到阻塞线程池（与 sftp_call 同模式）
    tauri::async_runtime::spawn_blocking(move || recycle_path_blocking(path, is_dir))
        .await
        .map_err(|e| format!("回收站线程失败: {e}"))?
}

fn recycle_path_blocking(path: String, is_dir: bool) -> Result<(), String> {
    let target = resolve(&path);
    if !target.exists() {
        return Ok(());
    }
    #[cfg(windows)]
    {
        // 路径按 PowerShell 单引号规则转义，避免注入与引号截断
        let text = target.to_string_lossy().replace('\'', "''");
        let method = if is_dir { "DeleteDirectory" } else { "DeleteFile" };
        let script = format!(
            "Add-Type -AssemblyName Microsoft.VisualBasic; [Microsoft.VisualBasic.FileIO.FileSystem]::{method}('{text}','OnlyErrorDialogs','SendToRecycleBin')"
        );
        let status = std::process::Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-Command", &script])
            .status()
            .map_err(|err| format!("调用回收站失败: {err}"))?;
        if !status.success() {
            return Err("移入回收站失败".into());
        }
    }
    #[cfg(not(windows))]
    {
        let result = if is_dir {
            fs::remove_dir_all(&target)
        } else {
            fs::remove_file(&target)
        };
        result.map_err(|err| format!("删除失败: {err}"))?;
    }
    Ok(())
}

/// 展开 `~` 与空路径（空 = 主目录）
fn resolve(path: &str) -> PathBuf {
    let raw = path.trim();
    if raw.is_empty() {
        return squall_core::platform::home_dir().unwrap_or_else(|| PathBuf::from("."));
    }
    if let Some(rest) = raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
        if let Some(home) = squall_core::platform::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(raw)
}

#[cfg(unix)]
fn permissions_of(metadata: &fs::Metadata) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    metadata.permissions().mode() & 0o7777
}

#[cfg(not(unix))]
fn permissions_of(_metadata: &fs::Metadata) -> u32 {
    0
}

/// Windows 隐藏属性判断（FILE_ATTRIBUTE_HIDDEN = 0x2）；Unix 返回 false
#[cfg(windows)]
fn is_hidden(path: &std::path::Path) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_HIDDEN: u32 = 0x2;
    fs::symlink_metadata(path)
        .map(|meta| meta.file_attributes() & FILE_ATTRIBUTE_HIDDEN != 0)
        .unwrap_or(false)
}

#[cfg(not(windows))]
fn is_hidden(_path: &std::path::Path) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(name: &str) -> Self {
            let seq = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "squall-localfs-{name}-{}-{seq}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).expect("创建临时目录");
            Self { path }
        }

        fn file(&self, name: &str) -> PathBuf {
            self.path.join(name)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    #[test]
    fn 暂存版本摘要区分同长度不同内容() {
        let dir = TempDir::new("version");
        let draft = dir.file("draft.txt");
        fs::write(&draft, b"aaaa").unwrap();
        let first = file_version_of(&draft).unwrap();
        assert_eq!(first.size, 4);
        assert_eq!(serde_json::to_value(&first).unwrap(), serde_json::json!({
            "size": 4, "mtime": first.mtime, "digest": first.digest
        }));

        fs::write(&draft, b"bbbb").unwrap();
        let second = file_version_of(&draft).unwrap();
        assert_eq!(second.size, first.size);
        assert_ne!(second.digest, first.digest);

        fs::write(&draft, b"aaaa").unwrap();
        let restored = file_version_of(&draft).unwrap();
        assert_eq!(restored.digest, first.digest);
    }

    #[test]
    fn 快照复制独立于草稿再次保存且清理只删快照() {
        let dir = TempDir::new("snapshot");
        let draft = dir.file("draft.txt");
        fs::write(&draft, b"version-2").unwrap();

        let snapshot = snapshot_create_inner(&draft).unwrap();
        let snapshot_path = Path::new(&snapshot.path);
        assert_ne!(snapshot_path, draft.as_path());
        assert_eq!(snapshot_path.parent(), draft.parent());
        assert_eq!(snapshot.size, 9);
        assert_eq!(serde_json::to_value(&snapshot).unwrap(), serde_json::json!({
            "size": 9, "path": snapshot.path, "digest": snapshot.digest
        }));
        assert_eq!(fs::read(snapshot_path).unwrap(), b"version-2");

        // 成功回执前编辑器再次保存（同长度不同内容）：快照保持旧版，草稿为新版
        fs::write(&draft, b"version-3").unwrap();
        assert_eq!(fs::read(snapshot_path).unwrap(), b"version-2");
        let current = file_version_of(&draft).unwrap();
        assert_eq!(current.size, snapshot.size);
        assert_ne!(current.digest, snapshot.digest);

        snapshot_remove_inner(snapshot_path).unwrap();
        assert!(!snapshot_path.exists());
        assert!(draft.exists());
        assert_eq!(fs::read(&draft).unwrap(), b"version-3");
        // 重复清理幂等，且不会删除目录/草稿
        snapshot_remove_inner(snapshot_path).unwrap();
        assert!(snapshot_remove_inner(&dir.path).is_err());
        assert!(snapshot_remove_inner(&draft).is_err());
        assert!(draft.exists());
    }

    #[test]
    fn 连续快照分配独立路径且缺失源返回错误() {
        let dir = TempDir::new("unique");
        let draft = dir.file("draft.txt");
        fs::write(&draft, b"same").unwrap();
        let a = snapshot_create_inner(&draft).unwrap();
        let b = snapshot_create_inner(&draft).unwrap();
        assert_ne!(a.path, b.path);
        assert!(Path::new(&a.path).exists());
        assert!(Path::new(&b.path).exists());
        assert!(snapshot_create_inner(&dir.file("missing.txt")).is_err());
        assert!(snapshot_create_inner(&dir.path).is_err());
        snapshot_remove_inner(Path::new(&a.path)).unwrap();
        snapshot_remove_inner(Path::new(&b.path)).unwrap();
    }
}

