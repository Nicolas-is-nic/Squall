//! 平台差异小工具：家目录、默认 shell、下载目录。
//!
//! Windows 分支统一走 USERPROFILE / COMSPEC，避免在业务代码里散落 cfg。

use std::path::PathBuf;

/// 当前用户家目录（macOS/Linux 用 HOME，Windows 用 USERPROFILE）。
pub fn home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        std::env::var_os("USERPROFILE").map(PathBuf::from)
    }
    #[cfg(not(windows))]
    {
        std::env::var_os("HOME").map(PathBuf::from)
    }
}

/// 本地会话默认 shell（Windows 用 COMSPEC，其余用 SHELL）。
pub fn default_shell() -> String {
    #[cfg(windows)]
    {
        std::env::var("COMSPEC").unwrap_or_else(|_| "cmd.exe".to_string())
    }
    #[cfg(not(windows))]
    {
        std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".to_string())
    }
}

/// 下载目录（zmodem/trzsz 接收落盘用）。
pub fn downloads_dir() -> PathBuf {
    home_dir().unwrap_or_else(|| PathBuf::from(".")).join("Downloads")
}
