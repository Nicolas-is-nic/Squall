//! SSH 连接管道测试：不需真实服务器。
//!
//! 异步模型（M1 修复后）：sc_session_new 立即返回句柄，连接结果经
//! session_closed(error) 事件送达；验证 cfg_json 解析形状与拒绝路径。

use squall_core::error::codes;
use squall_core::error::ScResult;
use std::ffi::c_char;
use std::ffi::CString;
use std::ffi::c_void;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

#[derive(Default)]
struct EventCapture {
    events: Mutex<Vec<String>>,
}

extern "C" fn on_event(user: *mut c_void, json: *const c_char, len: usize) {
    // 安全：回调指针仅期间有效，立即拷贝
    let bytes = unsafe { std::slice::from_raw_parts(json as *const u8, len) };
    let cap = unsafe { &*(user as *const EventCapture) };
    cap.events.lock().unwrap().push(String::from_utf8_lossy(bytes).to_string());
}

extern "C" fn on_data(_user: *mut c_void, _data: *const u8, _len: usize) {}

fn wait_closed(cap: &Arc<EventCapture>, timeout: Duration) -> Option<String> {
    let start = Instant::now();
    while start.elapsed() < timeout {
        let events = cap.events.lock().unwrap().clone();
        for e in events {
            if e.contains("session_closed") {
                return Some(e);
            }
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    None
}

#[test]
fn ssh配置解析与连接拒绝经事件送达() {
    // 与 Swift SshAuthSwift.encode 产出一致的外部标签形态
    let cfg = serde_json::json!({
        "kind": "ssh",
        "cols": 80,
        "rows": 24,
        "ssh": {
            "host": "127.0.0.1",
            "port": 1, // 本机必然拒绝的端口
            "username": "u",
            "auth": { "Password": { "password": "x" } }
        },
        "ssh_ready_timeout": 3000
    });
    let cfg_c = CString::new(cfg.to_string()).unwrap();
    let mut result = ScResult { code: 0, message: std::ptr::null_mut() };
    let handle = squall_core::ffi::sc_session_new(cfg_c.as_ptr(), &mut result);
    assert_eq!(result.code, 0, "异步模型下创建应立即成功");
    squall_core::ffi::sc_result_free(&mut { result });

    let cap = Arc::new(EventCapture::default());
    let user = Arc::into_raw(Arc::clone(&cap)) as *mut c_void;
    squall_core::ffi::sc_set_event_cb(handle, on_event, user);
    squall_core::ffi::sc_set_data_cb(handle, on_data, user);

    let closed = wait_closed(&cap, Duration::from_secs(10));
    let closed = closed.expect("连接失败应经 session_closed 事件送达");
    assert!(closed.contains("error"), "应为 error 原因: {closed}");

    squall_core::ffi::sc_session_close(handle);
    // 安全：收回事件捕获器所有权
    unsafe { drop(Arc::from_raw(user as *const EventCapture)) };
}

#[test]
fn ssh缺少配置字段仍同步报契约错误() {
    // 缺 ssh 字段属于配置解析错误：仍走同步错误通道（NULL + INVALID_CONFIG）
    let cfg = serde_json::json!({ "kind": "ssh", "cols": 80, "rows": 24 });
    let cfg_c = CString::new(cfg.to_string()).unwrap();
    let mut result = ScResult { code: 0, message: std::ptr::null_mut() };
    let handle = squall_core::ffi::sc_session_new(cfg_c.as_ptr(), &mut result);
    assert!(handle.is_null());
    assert_eq!(result.code, codes::INVALID_CONFIG);
    squall_core::ffi::sc_result_free(&mut result);
}
