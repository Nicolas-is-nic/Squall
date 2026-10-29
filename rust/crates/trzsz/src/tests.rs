//! trzsz 回放与自环测试（M4）

use crate::*;

fn item(name: &str, data: &[u8]) -> TrzszSendItem {
    TrzszSendItem {
        rel_path: vec![name.to_string()],
        is_dir: false,
        size: data.len() as u64,
        data: data.to_vec(),
    }
}

#[test]
fn 编解码往返() {
    let data = b"hello trzsz \xe4\xb8\xad\xe6\x96\x87 ~!".as_slice();
    let encoded = encode_buffer(data);
    let decoded = decode_buffer(&encoded).expect("解码失败");
    assert_eq!(decoded, data);
}

#[test]
fn md5基准值() {
    // RFC 1321 测试向量：MD5("abc") = 900150983cd24fb0d6963f7d28e17f72
    let d = md5_digest(b"abc");
    assert_eq!(
        hex(&d),
        "900150983cd24fb0d6963f7d28e17f72"
    );
}

fn hex(d: &[u8]) -> String {
    d.iter().map(|b| format!("{b:02x}")).collect()
}

#[test]
fn 转义往返() {
    let codes = default_escape_codes();
    let raw = [0xEE, 0x7E, b'x', 0xEE, 0x00].as_slice();
    let escaped = escape_data(raw, &codes);
    assert_eq!(escaped.len(), raw.len() + 3, "每个命中字节多一个前缀");
    assert_eq!(unescape_data(&escaped, &codes), raw.to_vec());
}

#[test]
fn 行缓冲取行() {
    let mut buf = LineBuffer::new();
    buf.add(b"#NUM:2\r\n#ACT:eHg");
    assert_eq!(buf.read_line().unwrap(), "#NUM:2");
    assert!(buf.read_line().is_none(), "半行应等待");
    buf.add(b"=\n");
    assert_eq!(buf.read_line().unwrap(), "#ACT:eHg=");
}

/// 自环：Sender(客户端上传) ↔ 模拟远端(Receiver 反向复用)
/// 注：TrzszReceiver 是「客户端接收远端 tsz」方向；trz 上传方向的对端是远端 trz 程序。
/// 自环用最小 echo 服务模拟远端 trz：解析行并按协议应答 SUCC / EXIT。
#[test]
fn 自环上传多文件() {
    let files = vec![
        item("a.txt", b"first file content".as_slice()),
        item("b.bin", &(0..9000u32).map(|i| (i % 241) as u8).collect::<Vec<u8>>()),
    ];
    let mut sender = TrzszSender::new(files, TrzszConfig::default());
    sender.start();

    let mut remote = FakeTrzServer::default();
    let mut rounds = 0;
    while !sender.is_done() {
        rounds += 1;
        assert!(rounds < 500, "自环应收敛");
        let out = sender.drain_outgoing();
        if !out.is_empty() {
            remote.feed(&out);
            let reply = remote.take_reply();
            sender.feed_incoming(&reply).expect("发送端喂入失败");
        } else {
            break;
        }
    }
    assert!(sender.is_done(), "会话应完成");
    assert_eq!(remote.saved.len(), 2, "模拟远端应收到 2 个文件");
    assert_eq!(remote.saved[0].0, "a.txt");
    assert_eq!(remote.saved[0].1, b"first file content".to_vec());
    assert_eq!(remote.saved[1].0, "b.bin");
}

/// 自环：模拟远端 tsz 发文件 ↔ TrzszReceiver(客户端接收)
#[test]
fn 自环下载多文件() {
    let mut remote = FakeTszServer::default();
    remote.files.push(("x.txt".to_string(), b"saved content".to_vec()));
    remote.files.push((
        "y.bin".to_string(),
        (0..12_345u32).map(|i| (i % 199) as u8).collect::<Vec<u8>>(),
    ));
    remote.start();

    let mut client = TrzszReceiver::new(TrzszConfig::default());
    let mut rounds = 0;
    while !client.is_done() {
        rounds += 1;
        assert!(rounds < 1000, "自环应收敛");
        let out = remote.drain();
        if !out.is_empty() {
            client.feed_incoming(&out).expect("接收端喂入失败");
        }
        let reply = client.drain_outgoing();
        if !reply.is_empty() {
            remote.feed(&reply);
        }
    }
    let files = client.take_files();
    assert_eq!(files.len(), 2);
    assert_eq!(files[0].name, "x.txt");
    assert_eq!(files[0].data, b"saved content".to_vec());
    assert_eq!(files[1].data.len(), 12_345);
    assert_eq!(files[1].data, remote.files[1].1);
}

// ---- 模拟远端 trz（接收上传）：按行解析并应答 ----

#[derive(Default)]
struct FakeTrzServer {
    buf: Vec<u8>,
    reply: Vec<u8>,
    saved: Vec<(String, Vec<u8>)>,
    current: Option<(String, Vec<u8>)>,
}

impl FakeTrzServer {
    fn take_reply(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.reply)
    }

    fn feed(&mut self, data: &[u8]) {
        self.buf.extend_from_slice(data);
        while let Some(idx) = self.buf.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = self.buf.drain(..=idx).collect();
            let mut text = String::from_utf8_lossy(&line).to_string();
            if text.ends_with('\n') {
                text.pop();
                if text.ends_with('\r') {
                    text.pop();
                }
            }
            self.on_line(&text);
        }
    }

    fn on_line(&mut self, text: &str) {
        let Some(colon) = text.find(':') else { return };
        let typ = &text[1..colon];
        let payload = &text[colon + 1..];
        match typ {
            "ACT" | "CFG" => {
                let _ = payload;
                self.reply
                    .extend_from_slice("#SUCC:1\n".to_string().as_bytes());
            }
            "NUM" => {
                let n = payload.trim().parse::<usize>().unwrap_or(0);
                self.reply
                    .extend_from_slice(format!("#SUCC:{n}\n").as_bytes());
            }
            "NAME" => {
                let name = decode_buffer(payload)
                    .ok()
                    .map(|b| {
                        let text = String::from_utf8_lossy(&b).to_string();
                        if text.starts_with('{') {
                            text.split('"').nth(3).unwrap_or("f").to_string()
                        } else {
                            text
                        }
                    })
                    .unwrap_or_default();
                self.current = Some((name.clone(), Vec::new()));
                self.reply
                    .extend_from_slice(format!("#SUCC:{}\n", encode_buffer(name.as_bytes())).as_bytes());
            }
            "SIZE" => {
                let size = payload.trim().to_string();
                self.reply.extend_from_slice(format!("#SUCC:{size}\n").as_bytes());
            }
            "DATA" => {
                // 文本模式数据块
                if let Ok(data) = decode_buffer(payload) {
                    if let Some((_, buf)) = self.current.as_mut() {
                        buf.extend_from_slice(&data);
                    }
                    self.reply
                        .extend_from_slice(format!("#SUCC:{}\n", data.len()).as_bytes());
                }
            }
            "MD5" => {
                if let Some((name, data)) = self.current.take() {
                    self.saved.push((name, data));
                }
                self.reply
                    .extend_from_slice(format!("#SUCC:{payload}\n").as_bytes());
            }
            "EXIT" => {
                // 会话收尾
            }
            _ => {}
        }
    }
}

// ---- 模拟远端 tsz（发送文件）：手写行驱动小状态机 ----

#[derive(Default)]
struct FakeTszServer {
    buf: Vec<u8>,
    out: Vec<u8>,
    files: Vec<(String, Vec<u8>)>,
    stage: u8, // 0=ACT 1=CFG 2=NUM 3=文件循环
    idx: usize,
    offset: usize,
    md5_sent: bool,
    phase_done: bool,
}


impl FakeTszServer {
    fn start(&mut self) {
        // tsz 开场：ACT + CFG + NUM（管线）
        let act = "{\"lang\":\"py\",\"version\":\"0.1.12\"}";
        self.out
            .extend_from_slice(format!("#ACT:{}\n", encode_buffer(act.as_bytes())).as_bytes());
        let cfg = "{\"lang\":\"py\"}";
        self.out
            .extend_from_slice(format!("#CFG:{}\n", encode_buffer(cfg.as_bytes())).as_bytes());
        self.out
            .extend_from_slice(format!("#NUM:{}\n", self.files.len()).as_bytes());
    }

    fn drain(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.out)
    }

    fn feed(&mut self, data: &[u8]) {
        self.buf.extend_from_slice(data);
        while let Some(idx) = self.buf.iter().position(|&b| b == b'\n') {
            let raw: Vec<u8> = self.buf.drain(..=idx).collect();
            let text = String::from_utf8_lossy(&raw).trim().to_string();
            self.on_line(&text);
            if self.phase_done {
                break;
            }
        }
    }

    fn on_line(&mut self, text: &str) {
        let Some(colon) = text.find(':') else { return };
        let typ = &text[1..colon];
        let _payload = &text[colon + 1..];
        match typ {
            "ACT" if self.stage == 0 => self.stage = 1,
            "CFG" if self.stage == 1 => self.stage = 2,
            "SUCC" if self.stage == 2 => {
                // NUM 应答：开始发第一个名字
                self.stage = 3;
                self.send_current();
            }
            "SUCC" if self.stage == 3 => {
                // 当前等待的应答已到：推进
                self.advance();
            }
            "EXIT" => self.phase_done = true,
            _ => {}
        }
    }

    fn send_current(&mut self) {
        let Some((name, data)) = self.files.get(self.idx) else {
            self.out
                .extend_from_slice(format!("#EXIT:{}\n", encode_buffer(b"ok")).as_bytes());
            self.phase_done = true;
            return;
        };
        self.out
            .extend_from_slice(format!("#NAME:{}\n", encode_buffer(name.as_bytes())).as_bytes());
        self.out
            .extend_from_slice(format!("#SIZE:{}\n", data.len()).as_bytes());
        self.offset = 0;
        self.md5_sent = false;
        self.send_chunk();
    }

    fn send_chunk(&mut self) {
        let data = &self.files[self.idx].1;
        if self.offset >= data.len() {
            let digest = md5_digest(data);
            self.out
                .extend_from_slice(format!("#MD5:{}\n", encode_buffer(&digest)).as_bytes());
            self.md5_sent = true;
            return;
        }
        let end = (self.offset + 4096).min(data.len());
        let chunk = &data[self.offset..end];
        self.out
            .extend_from_slice(format!("#DATA:{}\n", encode_buffer(chunk)).as_bytes());
        self.offset = end;
    }

    fn advance(&mut self) {
        if !self.md5_sent {
            self.send_chunk();
        } else {
            self.idx += 1;
            self.send_current();
        }
    }
}
