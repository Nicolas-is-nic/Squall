//! 回放与自环测试（M4 验收标准：回放测试全过）

use crate::crc::crc16_xmodem;
use crate::crc::crc32_iso_hdlc;
use crate::crc::Crc32;
use crate::header::create_zrinit;
use crate::header::decode_header;
use crate::header::write_slice_escaped;
use crate::header::zdata_header;
use crate::header::zeof_header;
use crate::header::zfin_header;
use crate::header::Encoding;
use crate::header::Frame;
use crate::header::Header;
use crate::header::ZDLE;
use crate::transmission::Receiver;
use crate::transmission::ReceiverEvent;
use crate::transmission::Sender;
use crate::transmission::SenderEvent;
use crate::zdle::UNZDLE_TABLE;
use crate::zdle::ZDLE_TABLE;

#[test]
fn crc基准值() {
    // CRC16-CCITT(XMODEM) 标准测试向量
    assert_eq!(crc16_xmodem(b"123456789"), 0x31C3);
    // CRC32-ISO-HDLC 标准测试向量
    assert_eq!(crc32_iso_hdlc(b"123456789"), 0xCBF4_3926);
}

#[test]
fn 转义表自洽() {
    // 仅「需要转义」的原始字节才经 UNZDLE 还原（恒等映射不经还原表）
    for raw in 0u16..256 {
        let raw = raw as u8;
        let escaped = ZDLE_TABLE[raw as usize];
        if escaped != raw {
            assert_eq!(UNZDLE_TABLE[escaped as usize], raw, "往返失败: {raw}");
        }
    }
}

#[test]
fn 帧头三种编码往返() {
    for encoding in [Encoding::Zbin, Encoding::Zhex, Encoding::Zbin32] {
        let header = Header::with_flags(
            encoding,
            Frame::Zrpos,
            0x01020304u32.to_le_bytes(),
        );
        let wire = header.encode();
        // 帧头读取走 transmission::HeaderReader 的同构路径：
        // 这里直接按 encoding 展开后解码（ZHEX 需剥离前导与 CRLF/XON）
        let payload = strip_to_payload(encoding, &wire);
        let decoded = decode_header(encoding, &payload).expect("解码失败");
        assert_eq!(decoded.frame, Frame::Zrpos);
        assert_eq!(decoded.count(), 0x01020304);
        assert_eq!(decoded.encoding, encoding);
    }
}

/// 从线上字节剥出「载荷+CRC」段（供 decode_header）
fn strip_to_payload(encoding: Encoding, wire: &[u8]) -> Vec<u8> {
    match encoding {
        Encoding::Zhex => {
            // ** ZDLE 'B' + 14 个 hex 字符
            let start = 4;
            let end = start + 14;
            wire[start..end].to_vec()
        }
        _ => {
            // * ZDLE 'B' + 转义载荷（还原转义后交解码器前的原始段）
            // 解码器期望「未转义」数据：此处还原
            let mut out = Vec::new();
            let mut i = 3; // ZPAD ZDLE 'B'
            let mut escape = false;
            while i < wire.len() {
                let b = wire[i];
                if escape {
                    escape = false;
                    out.push(UNZDLE_TABLE[b as usize]);
                } else if b == 24 {
                    escape = true;
                } else {
                    out.push(b);
                }
                i += 1;
            }
            out
        }
    }
}

#[test]
fn 自环小文件传输() {
    let payload: Vec<u8> = b"hello zmodem".to_vec();
    let received = run_transfer(&[("a.txt", &payload)]);
    assert_eq!(received, vec![("a.txt".to_string(), payload)]);
}

#[test]
fn 自环多子包大文件传输() {
    // 大于单个子包上限的多段子包 + 多文件
    let big: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
    let second: Vec<u8> = (0..1000u32).map(|i| (i % 17) as u8).collect();
    let received = run_transfer(&[
        ("big.bin", &big),
        ("second.bin", &second),
    ]);
    assert_eq!(received.len(), 2);
    assert_eq!(received[0].1, big, "大文件应逐字节一致");
    assert_eq!(received[1].1, second);
}

/// 全转义密集数据（覆盖 ZDLE 转义路径）
#[test]
fn 自环转义密集文件() {
    let nasty: Vec<u8> = [0x18u8, 0x11, 0x13, 0x10, 0x0d, 0x7f, 0x8d, 0xff, 0x4d, 0x58, 0x53]
        .iter()
        .cycle()
        .take(50_000)
        .copied()
        .collect();
    let received = run_transfer(&[("nasty.bin", &nasty)]);
    assert_eq!(received[0].1, nasty);
}

/// 自环驱动器：sender 与 receiver 互喂直至会话完成，返回收到的文件
fn run_transfer(files: &[(&str, &[u8])]) -> Vec<(String, Vec<u8>)> {
    let mut sender = Sender::new(true);
    let mut receiver = Receiver::new();

    let mut pending: Vec<(String, Vec<u8>)> = files
        .iter()
        .map(|(n, d)| (n.to_string(), d.to_vec()))
        .collect();
    pending.reverse(); // pop 从尾部取

    // 首文件先登记（发送侧需文件信息构造 ZFILE）
    let mut sending: Option<(String, Vec<u8>)> = pending.pop();
    if let Some((name, data)) = &sending {
        sender.start_file(name, data.len() as u64, 0).expect("首文件登记失败");
    }

    let mut received: Vec<(String, Vec<u8>)> = Vec::new();
    let mut current_file: Option<(String, Vec<u8>)> = None;
    let mut session_done = false;
    let mut rounds = 0;

    while !session_done {
        rounds += 1;
        assert!(rounds < 10_000, "自环应收敛");

        // 1) sender -> receiver
        let outgoing = sender.drain_outgoing();
        if !outgoing.is_empty() {
            receiver.feed_incoming(&outgoing).expect("接收端喂入失败");
        }

        // 2) receiver 文件数据与事件
        let file_data = receiver.drain_file();
        if !file_data.is_empty()
            && let Some((name, buf)) = current_file.as_mut() {
                buf.extend_from_slice(&file_data);
                _ = name;
            }
        while let Some(event) = receiver.poll_event() {
            match event {
                ReceiverEvent::FileStart => {
                    current_file = Some((receiver.file_name().to_string(), Vec::new()));
                }
                ReceiverEvent::FileComplete => {
                    if let Some((name, buf)) = current_file.take() {
                        assert_eq!(
                            buf.len() as u64,
                            receiver.file_size(),
                            "收到的文件长度应与声明一致"
                        );
                        received.push((name, buf));
                    }
                }
                ReceiverEvent::SessionComplete => {
                    session_done = true;
                }
            }
        }

        // 3) sender 文件数据请求（数据源为当前发送文件）
        if let Some((offset, len)) = sender.poll_file()
            && let Some((_, data)) = &sending {
                let start = offset as usize;
                let end = (start + len).min(data.len());
                let chunk = data[start..end].to_vec();
                sender.feed_file(&chunk).expect("喂入文件数据失败");
            }
        while let Some(event) = sender.poll_event() {
            match event {
                SenderEvent::FileComplete => {
                    // 发送侧此时 state=1：登记下一文件或请求收尾
                    if let Some((name, data)) = pending.pop() {
                        sender
                            .start_file(&name, data.len() as u64, 0)
                            .expect("登记下一文件失败");
                        sending = Some((name, data));
                    } else {
                        sender.finish_session().expect("请求结束会话失败");
                        sending = None;
                    }
                }
                SenderEvent::SessionComplete => {
                    session_done = true;
                }
            }
        }

        // 4) receiver -> sender
        let reply = receiver.drain_outgoing();
        if !reply.is_empty() {
            sender.feed_incoming(&reply).expect("发送端喂入应答失败");
        }
    }

    // 第一个文件在自环开始前登记
    assert_eq!(received.len(), files.len(), "全部文件应收到");
    // 首文件登记断言（run_transfer 契约）
    assert!(
        !files.is_empty() || received.is_empty(),
        "空清单约定不进入本驱动器"
    );
    received
}

/// 首个文件需在创建 sender 后立即登记（驱动的入口契约）
#[test]
fn 首文件登记时序() {
    let mut sender = Sender::new(true);
    let mut receiver = Receiver::new();
    sender.start_file("only.txt", 4, 0).unwrap();

    let mut done = false;
    let mut got: Vec<u8> = Vec::new();
    let mut file_started = false;
    let mut rounds = 0;
    while !done {
        rounds += 1;
        assert!(rounds < 2000);
        let out = sender.drain_outgoing();
        if !out.is_empty() {
            receiver.feed_incoming(&out).unwrap();
        }
        let data = receiver.drain_file();
        got.extend_from_slice(&data);
        while let Some(ev) = receiver.poll_event() {
            match ev {
                ReceiverEvent::FileStart => file_started = true,
                ReceiverEvent::FileComplete => {
                    sender.finish_session().unwrap();
                }
                ReceiverEvent::SessionComplete => done = true,
            }
        }
        if let Some((offset, len)) = sender.poll_file() {
            let data = b"abcd";
            let chunk = data[offset as usize..(offset as usize + len).min(4)].to_vec();
            if chunk.is_empty() {
                // 空文件场景：跳过
            } else {
                sender.feed_file(&chunk).unwrap();
            }
        }
        if let Some(SenderEvent::SessionComplete) = sender.poll_event() {
            done = true;
        }
        let reply = receiver.drain_outgoing();
        if !reply.is_empty() {
            sender.feed_incoming(&reply).unwrap();
        }
    }
    assert!(file_started);
    assert_eq!(got, b"abcd");
}

/// ZRINIT 帧构造核对（缓冲 8192 + CANFDX|CANOVIO|CANFC32）
#[test]
fn zrinit构造() {
    let h = create_zrinit(8192, 1 | 2 | 32);
    assert_eq!(h.frame, Frame::Zrinit);
    assert_eq!(h.flags[0], 0x00);
    assert_eq!(h.flags[1], 0x20);
    assert_eq!(h.flags[3], 35);
    let wire = h.encode();
    // ZHEX 帧以 "**\x18B" 起头
    assert_eq!(&wire[..4], &[42, 42, 24, 66]);
}

fn remote_zfile_frame(name: &str, size: usize) -> Vec<u8> {
    let mut wire = Header::new(Encoding::Zbin32, Frame::Zfile).encode();
    let info = format!("{name}\0{size}\0");
    wire.extend(remote_subpacket(info.as_bytes(), 107)); // ZCRCW
    wire
}

/// 远端 sz 侧构造的 ZBIN32 数据子包：转义数据 + ZDLE + 结束类型 + CRC32。
fn remote_subpacket(data: &[u8], kind: u8) -> Vec<u8> {
    let mut wire = write_slice_escaped(data);
    wire.push(ZDLE);
    wire.push(kind);
    let mut crc = Crc32::new();
    crc.update(data);
    crc.update_byte(kind);
    wire.extend_from_slice(&write_slice_escaped(&crc.finalize().to_le_bytes()));
    wire
}

/// 合法远端字节流：ZFILE 握手，ZDATA 帧含一个 ZCRCG 子包和一个 ZCRCE 子包
/// （`tail` 为空即空 ZCRCE 结束子包），随后 ZEOF 与 ZFIN。
fn remote_stream(name: &str, head: &[u8], tail: &[u8]) -> Vec<u8> {
    let total = (head.len() + tail.len()) as u32;
    let mut wire = remote_zfile_frame(name, total as usize);
    wire.extend(zdata_header().with_count(0).encode());
    wire.extend(remote_subpacket(head, 105)); // ZCRCG
    wire.extend(remote_subpacket(tail, 104)); // ZCRCE
    wire.extend(zeof_header().with_count(total).encode());
    wire.extend(zfin_header().encode());
    wire
}

#[derive(Debug, Default, PartialEq, Eq)]
struct XferOutcome {
    file: Vec<u8>,
    replies: Vec<u8>,
    consumed: usize,
    starts: usize,
    completes: usize,
    sessions: usize,
}

/// 复刻 Core/xfer.rs `feed_zmodem_receiver` 的消费循环：按返回的消费量推进同块剩余字节，
/// 每次取走文件数据、事件与应答；返回会话完成、消费量为零或吃完整块时退出。
/// 返回是否已收到会话完成（此后 xfer 退出协议模式，后续块不再交给接收器）。
fn feed_chunk_like_xfer(
    zm: &mut Receiver,
    chunk: &[u8],
    out: &mut XferOutcome,
) -> Result<bool, crate::ZmodemError> {
    let mut bytes = chunk;
    loop {
        let consumed = zm.feed_incoming(bytes)?;
        assert!(consumed <= bytes.len(), "消费位置越界: {consumed} > {}", bytes.len());
        out.consumed += consumed;
        let data = zm.drain_file();
        out.file.extend_from_slice(&data);
        let mut complete = false;
        while let Some(event) = zm.poll_event() {
            match event {
                ReceiverEvent::FileStart => out.starts += 1,
                ReceiverEvent::FileComplete => out.completes += 1,
                ReceiverEvent::SessionComplete => {
                    out.sessions += 1;
                    complete = true;
                }
            }
        }
        let reply = zm.drain_outgoing();
        out.replies.extend_from_slice(&reply);
        if complete || consumed == 0 || consumed == bytes.len() {
            return Ok(complete);
        }
        bytes = &bytes[consumed..];
    }
}

fn receive_chunks<'a>(chunks: impl IntoIterator<Item = &'a [u8]>) -> Result<XferOutcome, crate::ZmodemError> {
    let mut zm = Receiver::new();
    let mut out = XferOutcome { replies: zm.drain_outgoing(), ..Default::default() };
    for chunk in chunks {
        if feed_chunk_like_xfer(&mut zm, chunk, &mut out)? {
            break;
        }
    }
    Ok(out)
}

fn check_splits(name: &str, tail: &[u8]) {
    let head = b"hello";
    let stream = remote_stream(name, head, tail);
    let baseline = receive_chunks([stream.as_slice()]).expect("完整帧应成功");
    assert_eq!(baseline.file, [head.as_slice(), tail].concat());
    assert_eq!((baseline.starts, baseline.completes, baseline.sessions), (1, 1, 1));
    assert!(!baseline.replies.is_empty());
    // 会话终态在 ZFIN 帧体结束处，余下两个换行字节不再交给协议解析器。
    assert_eq!(baseline.consumed, stream.len() - 2);
    for cut in 0..=stream.len() {
        let actual = receive_chunks([&stream[..cut], &stream[cut..]])
            .unwrap_or_else(|error| panic!("切分位置 {cut} 解码失败，{error}"));
        assert_eq!(actual, baseline, "切分位置 {cut}");
    }
    assert_eq!(receive_chunks(stream.chunks(1)).unwrap(), baseline);
}

#[test]
fn 接收空zcrce紧接zeof逐位置切分() {
    check_splits("empty-zcrce.bin", b"");
}

#[test]
fn 接收非空zcrce逐位置切分对照() {
    check_splits("nonempty-zcrce.bin", b"-world");
}
