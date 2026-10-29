//! 吞吐基准（设计文档 9.3）：100 MB 文件经 PTY 回收的速率。
//! 仅手工/脚本调用（cargo test --release --test bench -- --nocapture），不进常规回归。

use squall_core::error::ScResult;
use std::ffi::c_void;
use std::ffi::CString;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Instant;

static RECEIVED: AtomicU64 = AtomicU64::new(0);

extern "C" fn on_data(_user: *mut c_void, data: *const u8, len: usize) {
    // 安全：仅累加计数，拷贝免掉（基准测的是回调路径吞吐）
    let _ = unsafe { std::slice::from_raw_parts(data, len) };
    RECEIVED.fetch_add(len as u64, Ordering::Relaxed);
}

extern "C" fn on_event(_user: *mut c_void, _json: *const std::ffi::c_char, _len: usize) {}

#[test]
#[ignore] // 仅显式调用：cargo test --release --test bench -- --ignored --nocapture
#[allow(non_snake_case)] // 中文测试名保留可读性
fn cat吞吐100MB() {
    // 准备 100MB 文本文件（字符 a，避免 NUL 与特殊处理）
    let dir = std::env::temp_dir().join("squall-bench");
    let _ = std::fs::create_dir_all(&dir);
    let file = dir.join("bench-100mb.txt");
    if !file.exists() {
        let chunk = vec![b'a'; 1024 * 1024];
        let mut f = std::fs::File::create(&file).unwrap();
        for _ in 0..100 {
            use std::io::Write;
            f.write_all(&chunk).unwrap();
        }
    }

    let cfg = serde_json::json!({
        "kind": "local",
        "command": "/bin/zsh",
        "args": ["-c", format!("cat {}", file.display())],
        "cols": 200, "rows": 50
    });
    let cfg_c = CString::new(cfg.to_string()).unwrap();
    let mut result = ScResult { code: 0, message: std::ptr::null_mut() };
    let handle = squall_core::ffi::sc_session_new(cfg_c.as_ptr(), &mut result);
    assert_eq!(result.code, 0, "会话创建失败");
    squall_core::ffi::sc_set_data_cb(handle, on_data, std::ptr::null_mut());
    squall_core::ffi::sc_set_event_cb(handle, on_event, std::ptr::null_mut());

    let start = Instant::now();
    let target: u64 = 100 * 1024 * 1024;
    while RECEIVED.load(Ordering::Relaxed) < target {
        assert!(start.elapsed().as_secs() < 120, "吞吐基准超时（120 秒）");
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    let secs = start.elapsed().as_secs_f64();
    let mbps = target as f64 / 1024.0 / 1024.0 / secs;
    println!("吞吐: {mbps:.1} MB/s（收到 {} 字节，耗时 {secs:.2}s）", RECEIVED.load(Ordering::Relaxed));

    squall_core::ffi::sc_session_close(handle);
    squall_core::ffi::sc_result_free(&mut { result });
}
