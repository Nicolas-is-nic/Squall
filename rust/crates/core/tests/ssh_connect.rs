//! SSH 连接管道测试：不需真实服务器。
//!
//! 验证 cfg_json（Swift 侧编码形状）解析、连接失败路径的错误码 surfaced。

use squall_core::error::codes;
use squall_core::error::ScResult;
use std::ffi::CString;

#[test]
fn ssh配置解析与连接拒绝错误() {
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
    assert!(handle.is_null(), "连接被拒应返回 NULL");
    assert_eq!(result.code, codes::CONNECT_FAILED, "应为 3xxx 连接错误");
    squall_core::ffi::sc_result_free(&mut result);
}

#[test]
fn ssh缺少配置字段报契约错误() {
    let cfg = serde_json::json!({ "kind": "ssh", "cols": 80, "rows": 24 });
    let cfg_c = CString::new(cfg.to_string()).unwrap();
    let mut result = ScResult { code: 0, message: std::ptr::null_mut() };
    let handle = squall_core::ffi::sc_session_new(cfg_c.as_ptr(), &mut result);
    assert!(handle.is_null());
    assert_eq!(result.code, codes::INVALID_CONFIG);
    squall_core::ffi::sc_result_free(&mut result);
}
