//! FFI 集成测试：经 C ABI 入口驱动本地 PTY 会话（M0-3 验收）。
//!
//! 覆盖：
//! - sc_session_new（local）→ 注册回调 → 收到 session_opened 事件与输出数据
//! - 回调注册前缓冲补投（数据先于注册到达）
//! - sc_session_write 回显
//! - sc_session_close 幂等、close 后回调静默
//! - sc_test_panic 返回 9001（设计文档 9.2 panic 防护）
//!
//! 回调上下文经 user 指针传递（Arc<Capture> 裸指针），各测试互不串扰。

use squall_core::error::codes;
use squall_core::error::ScResult;
use std::ffi::c_char;
use std::ffi::c_void;
use std::ffi::CString;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

/// 回调捕获器：把 C ABI 回调投递的数据与事件收进共享容器
#[derive(Default)]
struct Capture {
    data: Mutex<Vec<u8>>,
    events: Mutex<Vec<String>>,
}

/// 将捕获器转为 user 指针（所有权移交回调域，测试结束时收回）
fn capture_user(cap: &Arc<Capture>) -> *mut c_void {
    Arc::into_raw(Arc::clone(cap)) as *mut c_void
}

/// 收回 user 指针的所有权（测试收尾）
fn release_user(user: *mut c_void) {
    if !user.is_null() {
        // 安全：指针由 capture_user 的 Arc::into_raw 产生，此处收回
        unsafe { drop(Arc::from_raw(user as *const Capture)) };
    }
}

extern "C" fn on_data(user: *mut c_void, data: *const u8, len: usize) {
    // 安全：回调约定传入指针仅回调期间有效，立即拷贝
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    // 安全：user 由注册方保证存活期覆盖会话生命周期
    let cap = unsafe { &*(user as *const Capture) };
    cap.data.lock().unwrap().extend_from_slice(bytes);
}

extern "C" fn on_event(user: *mut c_void, json: *const c_char, len: usize) {
    // 安全：同上，拷贝后立即返回
    let bytes = unsafe { std::slice::from_raw_parts(json as *const u8, len) };
    let cap = unsafe { &*(user as *const Capture) };
    cap.events.lock().unwrap().push(String::from_utf8_lossy(bytes).to_string());
}

/// 等待条件成立或超时
fn wait_for(timeout: Duration, cond: impl Fn() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        if cond() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    false
}

fn make_local_session(command: &str, args: &[&str]) -> (*mut c_void, ScResult) {
    let cfg = serde_json::json!({ "kind": "local", "command": command, "args": args, "cols": 80, "rows": 24 });
    let cfg_c = CString::new(cfg.to_string()).unwrap();
    let mut result = ScResult { code: 0, message: std::ptr::null_mut() };
    let handle = squall_core::ffi::sc_session_new(cfg_c.as_ptr(), &mut result);
    (handle, result)
}

#[cfg(unix)]
#[test]
fn 本地pty会话端到端() {
    let cap = Arc::new(Capture::default());
    let user = capture_user(&cap);

    // 用 zsh 输出一段固定文本后退出
    let (handle, result) = make_local_session("/bin/zsh", &["-c", "printf hello-squall-ffi"]);
    assert_eq!(result.code, 0, "会话创建应成功");
    squall_core::ffi::sc_result_free(&mut { result });

    // 注册回调（进程启动即可能已有输出，验证缓冲补投）
    squall_core::ffi::sc_set_event_cb(handle, on_event, user);
    squall_core::ffi::sc_set_data_cb(handle, on_data, user);

    let got = wait_for(Duration::from_secs(5), || {
        cap.data.lock().unwrap().windows(16).any(|w| w == b"hello-squall-ffi")
    });
    assert!(got, "应收到子进程输出（含缓冲补投），实际: {:?}", String::from_utf8_lossy(&cap.data.lock().unwrap()));

    // session_opened 事件应已送达
    let opened = cap.events.lock().unwrap().iter().any(|e| e.contains("session_opened"));
    assert!(opened, "应收到 session_opened 事件，实际: {:?}", cap.events.lock().unwrap());

    squall_core::ffi::sc_session_close(handle);
    release_user(user);
}

#[cfg(unix)]
#[test]
fn write回显与close幂等() {
    let cap = Arc::new(Capture::default());
    let user = capture_user(&cap);

    // 交互式 shell：回显输入
    let (handle, result) = make_local_session("/bin/zsh", &["-i"]);
    assert_eq!(result.code, 0);
    squall_core::ffi::sc_result_free(&mut { result });
    squall_core::ffi::sc_set_event_cb(handle, on_event, user);
    squall_core::ffi::sc_set_data_cb(handle, on_data, user);

    // 等提示符出现（zsh -i 会输出提示符）
    wait_for(Duration::from_secs(5), || !cap.data.lock().unwrap().is_empty());

    let msg = b"echo marker-1234\n";
    let res = squall_core::ffi::sc_session_write(handle, msg.as_ptr(), msg.len());
    assert_eq!(res.code, 0);
    squall_core::ffi::sc_result_free(&mut { res });

    let got = wait_for(Duration::from_secs(5), || {
        cap.data.lock().unwrap().windows(11).any(|w| w == b"marker-1234")
    });
    assert!(got, "写入命令应有回显输出");

    // close 幂等：连续两次 close 不崩溃；close 后回调静默
    let events_before = cap.events.lock().unwrap().len();
    squall_core::ffi::sc_session_close(handle);
    squall_core::ffi::sc_session_close(handle);

    std::thread::sleep(Duration::from_millis(300));
    let events_after = cap.events.lock().unwrap().len();
    assert!(
        events_after <= events_before + 1,
        "close 后最多补一条 session_closed，实际新增 {}",
        events_after.saturating_sub(events_before)
    );

    // close 后再 write：返回错误而非崩溃
    let res2 = squall_core::ffi::sc_session_write(handle, b"x".as_ptr(), 1);
    assert_eq!(res2.code, codes::PEER_CLOSED);
    squall_core::ffi::sc_result_free(&mut { res2 });

    release_user(user);
}

#[test]
fn 无效配置返回错误() {
    let bad = CString::new("{ not valid json").unwrap();
    let mut result = ScResult { code: 0, message: std::ptr::null_mut() };
    let handle = squall_core::ffi::sc_session_new(bad.as_ptr(), &mut result);
    assert!(handle.is_null(), "非法 cfg_json 应返回 NULL");
    assert_eq!(result.code, codes::INVALID_CONFIG);
    assert!(!result.message.is_null());
    squall_core::ffi::sc_result_free(&mut result);

    // 未支持种类（ssh 未实现）
    let unsupported = CString::new(r#"{"kind":"ssh"}"#).unwrap();
    let mut result2 = ScResult { code: 0, message: std::ptr::null_mut() };
    let handle2 = squall_core::ffi::sc_session_new(unsupported.as_ptr(), &mut result2);
    assert!(handle2.is_null());
    assert_eq!(result2.code, codes::INVALID_CONFIG);
    squall_core::ffi::sc_result_free(&mut result2);
}

#[test]
fn panic防护返回9001() {
    let res = squall_core::ffi::sc_test_panic();
    assert_eq!(res.code, codes::PANIC, "panic 应被捕获并转为 9001");
    squall_core::ffi::sc_result_free(&mut { res });
}

#[test]
fn 空句柄返回null_handle错误() {
    let res = squall_core::ffi::sc_session_write(std::ptr::null_mut(), b"x".as_ptr(), 1);
    assert_eq!(res.code, codes::NULL_HANDLE);
    squall_core::ffi::sc_result_free(&mut { res });
}
