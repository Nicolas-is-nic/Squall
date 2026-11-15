//! 简易文件日志：GUI 子系统下 stderr 不可见，关键错误与事件落盘到数据目录 logs/ 下
//! （按天滚动：文件名带 Unix 天数，跨天写入时自动切换新文件；追加写；
//! 失败时静默禁用/降级，绝不影响主流程。天数按 UTC 切，本地零依赖不引入时区库）

use std::fs::File;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;
struct LogState {
    /// logs 目录（跨天切换文件时重开用）
    dir: PathBuf,
    /// 当前文件对应的 Unix 天数（UTC 口径）
    day: u64,
    file: File,
}

static LOG: OnceLock<Option<Mutex<LogState>>> = OnceLock::new();

/// 初始化日志文件；失败（无权限/磁盘满）则静默禁用
pub fn init(data_dir: &Path) {
    let _ = LOG.set(open_log(data_dir));
}

fn unix_day(secs: u64) -> u64 {
    secs / 86_400
}

fn open_day_file(dir: &Path, day: u64) -> Option<File> {
    let path = dir.join(format!("squall-day-{day}.log"));
    OpenOptions::new().create(true).append(true).open(path).ok()
}

fn open_log(data_dir: &Path) -> Option<Mutex<LogState>> {
    let dir = data_dir.join("logs");
    std::fs::create_dir_all(&dir).ok()?;
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs();
    let day = unix_day(secs);
    let file = open_day_file(&dir, day)?;
    Some(Mutex::new(LogState { dir, day, file }))
}
/// 写一行日志（UTC epoch 秒时间戳）；未初始化或写失败时静默丢弃。
/// 跨天滚动：写入时比对天数，变化即切换新文件（重开失败则继续写旧文件，下一条再试）
pub fn log(msg: &str) {
    let Some(holder) = LOG.get() else { return };
    let Some(state) = holder.as_ref() else { return };
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let day = unix_day(secs);
    let Ok(mut state) = state.lock() else { return };
    if state.day != day {
        if let Some(file) = open_day_file(&state.dir, day) {
            state.file = file;
            state.day = day;
        }
    }
    let _ = writeln!(state.file, "[{secs}] {msg}");
}
