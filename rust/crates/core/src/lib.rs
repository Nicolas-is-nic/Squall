//! Squall 核心 crate。
//!
//! 职责（设计文档 4.1）：SSH/SFTP/隧道/跳板/PTY 会话管理，经 C ABI（前缀 `sc_`）导出给 Swift 侧。
//! 模块划分：error（错误码与结果结构）、panic_guard（FFI panic 防护）、
//! ringbuf（回调注册前的有界缓冲）、session（会话实现）、ffi（C ABI 导出）、
//! zeroize（凭据材料零化）。

pub mod error;
pub mod diagnostic;
pub mod ffi;
pub mod panic_guard;
pub mod platform;
pub mod ringbuf;
pub mod secret;
pub mod session;
pub mod ssh;
pub mod sftp;
pub mod tunnel;
pub mod telemetry;
pub mod xfer;
pub mod zeroize;
pub mod ssh_test;
