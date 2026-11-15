//! 本地文件操作（SFTP 本地面板与导入导出文件读写）。
//!
//! Windows 无 POSIX 权限，权限字段返回 0，由前端隐藏权限列。

use serde::Serialize;
use std::fs;

use std::path::PathBuf;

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

/// 当前用户主目录
#[tauri::command]
pub fn local_home() -> String {
    squall_core::platform::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .to_string_lossy()
        .to_string()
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

