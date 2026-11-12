//! 简易文件日志：GUI 子系统下 stderr 不可见，关键错误与事件落盘到数据目录 logs/ 下
//! （按天滚动：文件名带 Unix 天数；追加写；失败时静默禁用，绝不影响主流程）

use std::fs::File;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::Path;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

static LOG: OnceLock<Option<Mutex<File>>> = OnceLock::new();

/// 初始化日志文件；失败（无权限/磁盘满）则静默禁用
pub fn init(data_dir: &Path) {
    let _ = LOG.set(open_log(data_dir));
}

fn open_log(data_dir: &Path) -> Option<Mutex<File>> {
    let dir = data_dir.join("logs");
    std::fs::create_dir_all(&dir).ok()?;
    let day = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_secs()
        / 86_400;
    let path = dir.join(format!("squall-day-{day}.log"));
    let file = OpenOptions::new().create(true).append(true).open(path).ok()?;
    Some(Mutex::new(file))
}

/// 写一行日志（带本地时间戳）；未初始化或写失败时静默丢弃
pub fn log(msg: &str) {
    let Some(holder) = LOG.get() else { return };
    let Some(file) = holder.as_ref() else { return };
    let Ok(mut file) = file.lock() else { return };
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    // 本地时区换算：UTC 秒 + 时区偏移未知，直接记 UTC（文件名按 UTC 天滚动）
    let _ = writeln!(file, "[{secs}] {msg}");
}
