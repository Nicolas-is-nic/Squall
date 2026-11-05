//! 真实主机跳板链验证（#[ignore]：凭据经环境变量注入，默认不跑、不入库）
//!
//! 用法（在仓库根目录）：
//! SQUALL_HOP_HOST=跳板IP SQUALL_HOP_USER=跳板用户 \
//! SQUALL_TARGET_HOST=目标IP SQUALL_TARGET_USER=目标用户 \
//! SQUALL_KEY_PATH=私钥路径 SQUALL_KNOWN_HOSTS=预抓的known_hosts \
//! cargo test -p squall-core --test chain_proxy_real -- --ignored --nocapture
//!
//! 断言：经跳板链会话就绪；shell 落点为目标机用户（whoami 输出比对）。

use squall_core::ffi;
use std::ffi::{c_char, c_void, CString};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Default)]
struct Capture {
    events: Mutex<Vec<String>>,
    data: Mutex<Vec<u8>>,
}

extern "C" fn on_event(user: *mut c_void, json: *const c_char, _len: usize) {
    // 安全：回调指针仅期间有效，立即拷贝
    let s = unsafe { std::ffi::CStr::from_ptr(json).to_string_lossy().to_string() };
    let cap = unsafe { &*(user as *const Capture) };
    cap.events.lock().unwrap().push(s);
}

extern "C" fn on_data(user: *mut c_void, data: *const u8, len: usize) {
    // 安全：同上
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    let cap = unsafe { &*(user as *const Capture) };
    cap.data.lock().unwrap().extend_from_slice(bytes);
}

fn env(k: &str) -> String {
    std::env::var(k).unwrap_or_else(|_| panic!("缺少环境变量 {k}"))
}

#[test]
#[ignore]
fn 真实跳板链经macmini到ali() {
    let hop_host = env("SQUALL_HOP_HOST");
    let hop_user = env("SQUALL_HOP_USER");
    let tgt_host = env("SQUALL_TARGET_HOST");
    let tgt_user = env("SQUALL_TARGET_USER");
    let key_path = env("SQUALL_KEY_PATH");
    let kh = env("SQUALL_KNOWN_HOSTS");
    let key = std::fs::read_to_string(&key_path).expect("私钥文件可读");

    let hop = serde_json::json!({
        "host": hop_host,
        "port": 22,
        "username": hop_user,
        "auth": {"Key": {"private_key": key, "passphrase": null}},
    });
    let cfg = serde_json::json!({
        "kind": "ssh",
        "cols": 80,
        "rows": 24,
        "ssh": {
            "host": tgt_host,
            "port": 22,
            "username": tgt_user,
            "auth": {"Key": {"private_key": key, "passphrase": null}},
            "known_hosts_path": kh,
            "hops": [hop],
        },
        "ssh_ready_timeout": 30000,
    });
    let cfg_c = CString::new(cfg.to_string()).unwrap();
    let mut result = squall_core::error::ScResult { code: 0, message: std::ptr::null_mut() };
    let handle = ffi::sc_session_new(cfg_c.as_ptr(), &mut result);
    assert_eq!(result.code, 0, "异步模型下创建应立即成功");
    ffi::sc_result_free(&mut { result });

    let cap = Arc::new(Capture::default());
    let user = Arc::into_raw(Arc::clone(&cap)) as *mut c_void;
    ffi::sc_set_event_cb(handle, on_event, user);
    ffi::sc_set_data_cb(handle, on_data, user);

    // 等会话就绪（session_opened 事件；公网+跳板链给足 60 秒）
    let start = Instant::now();
    loop {
        let opened = cap
            .events
            .lock()
            .unwrap()
            .iter()
            .any(|e| e.contains("session_opened"));
        if opened {
            break;
        }
        assert!(
            start.elapsed() < Duration::from_secs(60),
            "60 秒内未就绪，已捕获事件: {:?}",
            cap.events.lock().unwrap()
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    println!("跳板链会话就绪，耗时 {:?}", start.elapsed());

    // 落点验证：whoami 应为目标机用户（若只连上跳板未穿透，输出会是跳板用户）
    let probe = "echo SQUALL_$(whoami)_OK; hostname\r\n".to_string();
    let st = ffi::sc_session_write(handle, probe.as_bytes().as_ptr(), probe.len());
    assert_eq!(st.code, 0, "写入命令应成功");
    ffi::sc_result_free(&mut { st });

    let want = format!("SQUALL_{tgt_user}_OK");
    let start = Instant::now();
    loop {
        let got = String::from_utf8_lossy(&cap.data.lock().unwrap()).to_string();
        if got.contains(&want) {
            println!("落点确认: 输出包含 {want}");
            println!("--- 终端输出尾部 ---\n{}", &got[got.len().saturating_sub(400)..]);
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(15), "15 秒内未见落点标记: {got}");
        std::thread::sleep(Duration::from_millis(100));
    }

    ffi::sc_session_close(handle);
    // 安全：收回事件捕获器所有权
    unsafe { drop(Arc::from_raw(user as *mut Capture)) };
}
