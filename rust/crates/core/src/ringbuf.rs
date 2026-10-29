//! 回调注册前的有界字节缓冲（设计文档 4.3）。
//!
//! 上界 1 MB；达到上界视为对端异常，由调用方以 3xxx 断开会话，
//! 不静默丢弃、不无界增长。

/// 有界字节环：超界即置溢出标记，拒绝继续写入
pub struct BoundedBuffer {
    data: Vec<u8>,
    cap: usize,
    overflowed: bool,
}

impl BoundedBuffer {
    /// 默认容量 1 MB
    pub const DEFAULT_CAP: usize = 1024 * 1024;

    pub fn new(cap: usize) -> Self {
        Self { data: Vec::new(), cap, overflowed: false }
    }

    /// 追加数据；超界返回 false 并置溢出标记（后续写入一律拒绝）
    pub fn push(&mut self, bytes: &[u8]) -> bool {
        if self.overflowed {
            return false;
        }
        if self.data.len() + bytes.len() > self.cap {
            self.overflowed = true;
            self.data.clear();
            return false;
        }
        self.data.extend_from_slice(bytes);
        true
    }

    pub fn is_overflowed(&self) -> bool {
        self.overflowed
    }

    /// 取出全部缓冲数据
    pub fn drain(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.data)
    }

    pub fn len(&self) -> usize {
        self.data.len()
    }

    pub fn is_empty(&self) -> bool {
        self.data.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 上界内正常缓冲() {
        let mut buf = BoundedBuffer::new(8);
        assert!(buf.push(b"abcd"));
        assert_eq!(buf.drain(), b"abcd".to_vec());
        assert!(buf.is_empty());
    }

    #[test]
    fn 溢出后置标记并拒绝写入() {
        let mut buf = BoundedBuffer::new(4);
        assert!(buf.push(b"ab"));
        assert!(!buf.push(b"cde")); // 2+3 > 4 溢出
        assert!(buf.is_overflowed());
        assert!(!buf.push(b"x")); // 后续写入一律拒绝
        assert!(buf.drain().is_empty()); // 溢出时数据已清空
    }
}
