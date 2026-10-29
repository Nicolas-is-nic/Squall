//! 凭据材料零化工具（设计文档 2/4.2：凭据链路方案一）。
//!
//! Swift 侧从 Keychain 解出的明文经 cfg_json 单次传入后，Rust 侧用后立即零化，
//! 不落盘、不缓存。

/// 将敏感字符串内容零化后丢弃
pub fn zeroize_string(s: &mut String) {
    // 安全：仅覆写内存内容，不改变长度；UTF-8 非法内容随后即被丢弃，不再读取
    let bytes = unsafe { s.as_bytes_mut() };
    for b in bytes.iter_mut() {
        *b = 0;
    }
    s.clear();
}

/// 将敏感字节缓冲零化后丢弃
pub fn zeroize_bytes(b: &mut [u8]) {
    for x in b.iter_mut() {
        *x = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 字符串零化() {
        let mut s = String::from("secret-password");
        zeroize_string(&mut s);
        assert!(s.is_empty());
    }

    #[test]
    fn 字节零化() {
        let mut b = vec![1u8, 2, 3];
        zeroize_bytes(&mut b);
        assert!(b.iter().all(|x| *x == 0));
    }
}
