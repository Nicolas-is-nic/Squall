//! FFI 边界 panic 防护（设计文档 4.5）。
//!
//! 所有 C ABI 导出函数必须经 `guard` 包裹：panic 被捕获后转为 9xxx 错误码，
//! 不使进程 abort。配套编译约束：release profile 禁用 `panic = "abort"`。


use crate::error::codes;
use crate::error::ScError;
use crate::error::ScResult;
use std::panic::AssertUnwindSafe;
use std::panic::catch_unwind;
/// 包裹返回 ScResult 的 FFI 实现（闭包体返回 Result<(), ScError>）：panic 转错误码 9001。
pub fn guard_result<F>(f: F) -> ScResult
where
    F: FnOnce() -> Result<(), ScError>,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => ScResult::ok(),
        Ok(Err(e)) => ScResult::from_err(&e),
        Err(payload) => ScResult::from_err(&panic_error(payload)),
    }
}

/// 包裹返回 Option<T> 的 FFI 实现（句柄型）：panic 转 (None, 错误结果)。
pub fn guard_opt<T, F>(f: F) -> (Option<T>, ScResult)
where
    F: FnOnce() -> Result<T, ScError>,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(v)) => (Some(v), ScResult::ok()),
        Ok(Err(e)) => (None, ScResult::from_err(&e)),
        Err(payload) => (None, ScResult::from_err(&panic_error(payload))),
    }
}

/// 将 panic payload 转为领域错误
fn panic_error(payload: Box<dyn std::any::Any + Send>) -> ScError {
    let detail = if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "未知 panic 载荷".to_string()
    };
    ScError::new(codes::PANIC, format!("Rust panic 已捕获: {detail}"))
}
