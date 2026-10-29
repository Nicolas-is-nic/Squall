//! squall-zmodem：ZMODEM 协议状态机（移植自 ANCHOR 内嵌 npm zmodem2，逐逻辑对齐）。
//!
//! 提供 Sender（sz 角色：向远端 rz 发文件）与 Receiver（rz 角色：接收远端 sz 文件），
//! 帧编解码（ZHEX/ZBIN/ZBIN32）、CRC16/CRC32、ZDLE 转义与子包状态机。
//! 契约：外部字节流双向喂入（feed_incoming / drain_outgoing），无 IO 依赖，便于回放测试。

pub mod crc;
pub mod header;
pub mod transmission;
pub mod zdle;

pub use header::Encoding;
pub use header::Frame;
pub use transmission::Receiver;
pub use transmission::Sender;

/// 协议错误
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ZmodemError {
    MalformedHeader,
    MalformedPacket(u8),
    MalformedEncoding(u8),
    MalformedFrame(u8),
    MalformedFileName,
    MalformedFileSize,
    UnexpectedCrc16,
    UnexpectedCrc32,
    UnexpectedEof,
    Unsupported,
    OutOfMemory,
}

impl std::fmt::Display for ZmodemError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let msg: String = match self {
            Self::MalformedHeader => "帧头格式错误".to_string(),
            Self::MalformedPacket(b) => format!("子包类型非法: {b}"),
            Self::MalformedEncoding(b) => format!("帧编码非法: {b}"),
            Self::MalformedFrame(b) => format!("帧类型非法: {b}"),
            Self::MalformedFileName => "文件名非法".to_string(),
            Self::MalformedFileSize => "文件尺寸非法".to_string(),
            Self::UnexpectedCrc16 => "CRC16 校验失败".to_string(),
            Self::UnexpectedCrc32 => "CRC32 校验失败".to_string(),
            Self::UnexpectedEof => "文件数据意外结束".to_string(),
            Self::Unsupported => "当前状态不支持该操作".to_string(),
            Self::OutOfMemory => "内部缓冲超限".to_string(),
        };
        write!(f, "ZmodemError: {msg}")
    }
}

impl std::error::Error for ZmodemError {}

pub type ZmResult<T> = Result<T, ZmodemError>;

#[cfg(test)]
mod tests;
