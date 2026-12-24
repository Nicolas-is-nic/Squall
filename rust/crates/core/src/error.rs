//! 错误码与跨 FFI 的结果结构。
//!
//! 分段表见 `common/error-codes.md`（契约文件，两侧共享）。

use std::ffi::c_char;
use std::ffi::CString;

/// 跨 FFI 返回的结果结构：code 为 0 表示成功，非 0 时 message 为错误描述。
/// Swift 侧用毕必须调用 `sc_result_free` 释放。
#[repr(C)]
pub struct ScResult {
    pub code: i32,
    pub message: *mut c_char,
}

impl ScResult {
    /// 成功结果
    pub fn ok() -> Self {
        Self { code: 0, message: std::ptr::null_mut() }
    }

    /// 由领域错误构造
    pub fn from_err(err: &ScError) -> Self {
        let msg = CString::new(err.message.clone()).unwrap_or_else(|_| CString::new("错误消息含非法字节").unwrap());
        Self { code: err.code, message: msg.into_raw() }
    }

    /// 释放 message 指针（对应 `sc_result_free`）。传入空指针安全。
    pub fn free(&mut self) {
        if !self.message.is_null() {
            // 安全：message 由 CString::into_raw 产生，此处收回所有权并立即丢弃
            unsafe { drop(CString::from_raw(self.message)) };
            self.message = std::ptr::null_mut();
        }
    }
}

/// 跨 FFI 的 JSON 值结构（sc_sftp_call 等的返回载体）。
/// Swift 侧用毕必须调用 sc_value_free 释放。
#[repr(C)]
pub struct ScValue {
    pub json: *mut c_char,
}

impl ScValue {
    /// 由 JSON 文本构造
    pub fn from_json(text: String) -> Self {
        let cstr = CString::new(text)
            .unwrap_or_else(|_| CString::new("{}").expect("空对象常量合法"));
        Self { json: cstr.into_raw() }
    }

    /// 空值（错误路径）
    pub fn null() -> Self {
        Self { json: std::ptr::null_mut() }
    }

    /// 释放 json 指针（对应 sc_value_free）
    pub fn free(&mut self) {
        if !self.json.is_null() {
            // 安全：json 由 CString::into_raw 产生，此处收回所有权；释放前覆写
            // 字节收窄明文驻留窗口（凭据域 decrypt 返回值是全链路最大明文驻留物）
            unsafe {
                let ptr = self.json;
                let len = std::ffi::CStr::from_ptr(ptr).to_bytes().len();
                std::ptr::write_volatile(ptr, 0);
                let mut i = 1usize;
                while i <= len {
                    std::ptr::write_volatile(ptr.add(i), 0);
                    i += 1;
                }
                drop(CString::from_raw(ptr));
            }
            self.json = std::ptr::null_mut();
        }
    }
}

/// 领域错误：错误码 + 消息
#[derive(Debug, Clone)]
pub struct ScError {
    pub code: i32,
    pub message: String,
}

impl ScError {
    pub fn new(code: i32, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }
}

/// russh 错误统一映射到 3xxx（网络与传输层）
impl From<russh::Error> for ScError {
    fn from(e: russh::Error) -> Self {
        ScError::new(codes::CONNECT_FAILED, format!("SSH 传输错误: {e}"))
    }
}

// ---- 错误码常量（分段见 common/error-codes.md）----

pub mod codes {
    pub const OK: i32 = 0;

    // 1xxx 参数与契约错误
    pub const INVALID_ARG: i32 = 1001;
    pub const INVALID_CONFIG: i32 = 1002;
    pub const NULL_HANDLE: i32 = 1003;
    pub const ANSWER_WITHOUT_PROMPT: i32 = 1004;


    // 2xxx 认证失败（2026-11-14 落地：此前该段只写在文档里，实际全部落到 3001）
    /// 认证被拒：密码/公钥被拒、无可用认证方式、agent 无可用身份
    pub const AUTH_FAILED: i32 = 2001;
    /// 私钥格式不受支持或文件已损坏
    pub const KEY_FORMAT_INVALID: i32 = 2002;
    /// 请输入私钥口令
    pub const KEY_PASSPHRASE_REQUIRED: i32 = 2003;
    /// 私钥解密失败，请检查口令和文件
    pub const KEY_DECRYPT_FAILED: i32 = 2004;
    // 3xxx 网络与传输层
    pub const CONNECT_FAILED: i32 = 3001;
    pub const TIMEOUT: i32 = 3002;
    pub const PEER_CLOSED: i32 = 3003;
    pub const BUFFER_OVERFLOW: i32 = 3004;

    // 4xxx SFTP 操作
    pub const SFTP_NO_SESSION: i32 = 4001;
    pub const SFTP_INIT_FAILED: i32 = 4002;
    pub const SFTP_OP_FAILED: i32 = 4003;
    pub const SFTP_CANCELLED: i32 = 4004;
    // 6xxx 本地资源
    pub const PTY_SPAWN_FAILED: i32 = 6001;
    pub const LOCAL_IO: i32 = 6002;

    // 7xxx 凭据库（方案 B 2026-11-04）
    pub const SECRET_NOT_INIT: i32 = 7001;
    pub const SECRET_DECRYPT_FAILED: i32 = 7002;
    pub const SECRET_PASSPHRASE: i32 = 7003;
    pub const SECRET_FORMAT: i32 = 7004;

    // 9xxx 内部错误
    pub const PANIC: i32 = 9001;
}
