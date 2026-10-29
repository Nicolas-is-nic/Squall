//! squall-trzsz：trzsz 协议客户端状态机（移植自 ANCHOR 内嵌 npm trzsz2）。
//!
//! 线协议：`#TYPE:payload\n` 行；payload 为 base64(deflate(bytes))（字符串/二进制）
//! 或十进制整数（整数行）。握手：ACT/CFG → NUM/SUCC → 每文件 NAME/SUCC → SIZE/SUCC
//! → DATA/SUCC（逐块）→ MD5/SUCC → EXIT；二进制模式带 0xEE 转义与原始块直发。
//! 与 zmodem crate 同型：feed_incoming / drain_outgoing，无 IO 依赖，可自环回放。

use base64::Engine;
use flate2::read::DeflateDecoder;
use flate2::write::DeflateEncoder;
use flate2::Compression;
use md5::Digest;
use md5::Md5;
use std::io::Read;
use std::io::Write;

/// 协议错误
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrzszError {
    /// 远端 FAIL/fail（消息原文）
    RemoteFail(String),
    /// 行格式非法
    MalformedLine(String),
    /// 期望类型不符
    UnexpectedType { expect: String, got: String },
    /// 整数解析失败
    BadInteger(String),
    /// MD5 校验失败
    Md5Mismatch,
    /// 数值核对失败
    CheckMismatch { expect: String, got: String },
    /// 已停止
    Stopped,
    /// 输入不足（内部缓冲语义）
    NeedMore,
}

impl std::fmt::Display for TrzszError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::RemoteFail(m) => write!(f, "TrzszError: 远端失败: {m}"),
            Self::MalformedLine(l) => write!(f, "TrzszError: 行格式非法: {l}"),
            Self::UnexpectedType { expect, got } => {
                write!(f, "TrzszError: 期望 {expect} 实得 {got}")
            }
            Self::BadInteger(s) => write!(f, "TrzszError: 整数解析失败: {s}"),
            Self::Md5Mismatch => write!(f, "TrzszError: MD5 校验失败"),
            Self::CheckMismatch { expect, got } => {
                write!(f, "TrzszError: 核对失败 [{got}] <> [{expect}]")
            }
            Self::Stopped => write!(f, "TrzszError: 已停止"),
            Self::NeedMore => write!(f, "TrzszError: 输入不足"),
        }
    }
}

impl std::error::Error for TrzszError {}

pub type TzResult<T> = Result<T, TrzszError>;

// ---- 编解码（comm.js 对齐）----

pub fn encode_buffer(buf: &[u8]) -> String {
    let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
    let _ = enc.write_all(buf);
    let deflated = enc.finish().unwrap_or_default();
    base64::engine::general_purpose::STANDARD.encode(deflated)
}

pub fn decode_buffer(buf: &str) -> TzResult<Vec<u8>> {
    let deflated = base64::engine::general_purpose::STANDARD
        .decode(buf.trim())
        .map_err(|_| TrzszError::MalformedLine(buf.to_string()))?;
    let mut dec = DeflateDecoder::new(&deflated[..]);
    let mut out = Vec::new();
    dec.read_to_end(&mut out)
        .map_err(|_| TrzszError::MalformedLine(buf.to_string()))?;
    Ok(out)
}

pub fn md5_digest(data: &[u8]) -> [u8; 16] {
    let mut h = Md5::new();
    h.update(data);
    h.finalize().into()
}

// ---- 转义（escape.js 对齐）----

pub const ESCAPE_CHAR: u8 = 0xEE;

/// 默认转义集：0xEE → 0xEE 0xEE；'~'(0x7E) → 0xEE '1'
pub fn default_escape_codes() -> Vec<(u8, u8, u8)> {
    vec![(ESCAPE_CHAR, ESCAPE_CHAR, ESCAPE_CHAR), (b'~', ESCAPE_CHAR, b'1')]
}

/// 全量转义集（escape_all）：附加 \r \x1B 等控制字符
pub fn full_escape_codes() -> Vec<(u8, u8, u8)> {
    let mut codes = default_escape_codes();
    const CHARS: &[u8] = b"\r\x1b";
    for (i, &c) in CHARS.iter().enumerate() {
        codes.push((c, ESCAPE_CHAR, b'A' + i as u8));
    }
    codes
}

pub fn escape_data(data: &[u8], codes: &[(u8, u8, u8)]) -> Vec<u8> {
    if codes.is_empty() {
        return data.to_vec();
    }
    let mut buf = Vec::with_capacity(data.len() * 2);
    for &byte in data {
        match codes.iter().find(|c| c.0 == byte) {
            Some(c) => {
                buf.push(c.1);
                buf.push(c.2);
            }
            None => buf.push(byte),
        }
    }
    buf
}

pub fn unescape_data(data: &[u8], codes: &[(u8, u8, u8)]) -> Vec<u8> {
    if codes.is_empty() {
        return data.to_vec();
    }
    let mut buf = Vec::with_capacity(data.len());
    let mut i = 0;
    while i < data.len() {
        let mut hit = false;
        if i + 1 < data.len() {
            for c in codes {
                if data[i] == c.1 && data[i + 1] == c.2 {
                    buf.push(c.0);
                    i += 2;
                    hit = true;
                    break;
                }
            }
        }
        if !hit {
            buf.push(data[i]);
            i += 1;
        }
    }
    buf
}

// ---- 行缓冲 ----

/// 行缓冲：喂入原始字节，按 \n 取行（去 \n 与行尾 \r）
#[derive(Default)]
pub struct LineBuffer {
    buf: Vec<u8>,
}

impl LineBuffer {
    pub fn new() -> Self {
        Self { buf: Vec::new() }
    }

    pub fn add(&mut self, data: &[u8]) {
        self.buf.extend_from_slice(data);
    }

    pub fn read_line(&mut self) -> Option<String> {
        let idx = self.buf.iter().position(|&b| b == b'\n')?;
        let mut line: Vec<u8> = self.buf.drain(..=idx).collect();
        line.pop(); // \n
        if line.last() == Some(&b'\r') {
            line.pop();
        }
        Some(String::from_utf8_lossy(&line).to_string())
    }

    /// 取固定长度原始块（二进制 DATA）
    pub fn read_binary(&mut self, size: usize) -> Option<Vec<u8>> {
        if self.buf.len() < size {
            return None;
        }
        Some(self.buf.drain(..size).collect())
    }

    pub fn len(&self) -> usize {
        self.buf.len()
    }

    pub fn is_empty(&self) -> bool {
        self.buf.is_empty()
    }
}

// ---- 会话配置（CFG）----

#[derive(Clone, Debug, Default)]
pub struct TrzszConfig {
    pub binary: bool,
    pub directory: bool,
    pub bufsize: Option<u64>,
    pub timeout: Option<u64>,
    pub overwrite: bool,
    pub quiet: bool,
}

impl TrzszConfig {
    fn to_json(&self) -> String {
        let mut parts = Vec::new();
        parts.push("\"lang\":\"rs\"".to_string());
        if self.quiet {
            parts.push("\"quiet\":true".to_string());
        }
        if self.binary {
            parts.push("\"binary\":true".to_string());
            parts.push("\"escape_chars\":[[238,\"îî\"],[126,\"î1\"]]".to_string());
        }
        if self.directory {
            parts.push("\"directory\":true".to_string());
        }
        if let Some(b) = self.bufsize {
            parts.push(format!("\"bufsize\":{b}"));
        }
        if let Some(t) = self.timeout {
            parts.push(format!("\"timeout\":{t}"));
        }
        if self.overwrite {
            parts.push("\"overwrite\":true".to_string());
        }
        format!("{{{}}}", parts.join(","))
    }
}

/// 发送条目（trz 方向：客户端上传本地文件到远端）
pub struct TrzszSendItem {
    /// 相对路径（目录传输时多段）
    pub rel_path: Vec<String>,
    pub is_dir: bool,
    pub size: u64,
    /// 文件内容（目录项为空）
    pub data: Vec<u8>,
}

/// 传输进度事件
#[derive(Clone, Debug, PartialEq)]
pub enum TrzszEvent {
    /// 开始一个文件（名字，大小）
    FileStart { name: String, size: u64 },
    /// 文件数据步进（已传字节）
    Step { bytes: u64 },
    /// 单文件完成
    FileDone { name: String },
    /// 会话完成
    SessionComplete,
}

fn line(typ: &str, payload: &str) -> Vec<u8> {
    format!("#{typ}:{payload}\n").into_bytes()
}

// ---- 发送方向（客户端 → 远端 trz）----

/// 客户端发送状态机
pub struct TrzszSender {
    items: Vec<TrzszSendItem>,
    config: TrzszConfig,
    outgoing: Vec<u8>,
    input: LineBuffer,
    phase: Phase,
    idx: usize,
    offset: u64,
    md5: Option<[u8; 16]>,
    chunk: usize,
    remote_fail_seen: Option<String>,
    pub events: Vec<TrzszEvent>,
}

#[derive(PartialEq, Eq, Debug, Clone, Copy)]
enum Phase {
    Init,
    WaitActAck,
    WaitCfgAck,
    WaitNumAck,
    WaitNameAck,
    WaitSizeAck,
    WaitDataAck,
    WaitMd5Ack,
    Done,
}

impl TrzszSender {
    pub fn new(items: Vec<TrzszSendItem>, config: TrzszConfig) -> Self {
        Self {
            items,
            config,
            outgoing: Vec::new(),
            input: LineBuffer::new(),
            phase: Phase::Init,
            idx: 0,
            offset: 0,
            md5: None,
            chunk: 0,
            remote_fail_seen: None,
            events: Vec::new(),
        }
    }

    /// 启动：发 ACT + CFG + NUM
    pub fn start(&mut self) {
        let action = "{\"confirm\":true,\"lang\":\"js\",\"support_dir\":true,\"version\":\"2.0.0.rs\"}";
        self.outgoing.extend_from_slice(&line("ACT", &encode_buffer(action.as_bytes())));
        self.outgoing.extend_from_slice(&line("CFG", &encode_buffer(self.config.to_json().as_bytes())));
        self.outgoing.extend_from_slice(&line("NUM", &self.items.len().to_string()));
        self.phase = Phase::WaitActAck;
    }

    /// 喂入远端行数据并推进状态机
    pub fn feed_incoming(&mut self, data: &[u8]) -> TzResult<()> {
        self.input.add(data);
        loop {
            let before = self.input.len();
            self.pump()?;
            if self.input.len() == before {
                break;
            }
        }
        Ok(())
    }

    pub fn drain_outgoing(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.outgoing)
    }

    pub fn is_done(&self) -> bool {
        self.phase == Phase::Done
    }

    /// 测试探针：当前阶段名（仅诊断用途）
    #[allow(dead_code)]
    pub fn debug_phase(&self) -> &'static str {
        match self.phase {
            Phase::Init => "Init",
            Phase::WaitActAck => "WaitActAck",
            Phase::WaitCfgAck => "WaitCfgAck",
            Phase::WaitNumAck => "WaitNumAck",
            Phase::WaitNameAck => "WaitNameAck",
            Phase::WaitSizeAck => "WaitSizeAck",
            Phase::WaitDataAck => "WaitDataAck",
            Phase::WaitMd5Ack => "WaitMd5Ack",
            Phase::Done => "Done",
        }
    }

    pub fn remote_fail(&self) -> Option<&str> {
        self.remote_fail_seen.as_deref()
    }

    /// 读一行并按阶段处理
    fn pump(&mut self) -> TzResult<()> {
        let Some(l) = self.input.read_line() else {
            return Ok(());
        };
        if l.is_empty() {
            return Ok(());
        }
        let (typ, payload) = parse_line(&l)?;
        // FAIL / fail 任意阶段出现即中止
        if typ == "FAIL" || typ == "fail" {
            let msg = decode_buffer(&payload)
                .map(|b| String::from_utf8_lossy(&b).to_string())
                .unwrap_or_else(|_| payload.clone());
            self.remote_fail_seen = Some(msg.clone());
            self.outgoing.extend_from_slice(&line("EXIT", &encode_buffer(&[])));
            self.phase = Phase::Done;
            return Err(TrzszError::RemoteFail(msg));
        }
        if typ == "EXIT" {
            self.phase = Phase::Done;
            self.events.push(TrzszEvent::SessionComplete);
            return Ok(());
        }
        match self.phase {
            Phase::Init => Ok(()),
            Phase::WaitActAck => {
                if typ != "SUCC" {
                    return Err(mismatch("SUCC", &typ, payload));
                }
                self.phase = Phase::WaitCfgAck;
                Ok(())
            }
            Phase::WaitCfgAck => {
                if typ != "SUCC" {
                    return Err(mismatch("SUCC", &typ, payload));
                }
                self.phase = Phase::WaitNumAck;
                Ok(())
            }
            Phase::WaitNumAck => {
                if typ != "SUCC" {
                    return Err(mismatch("SUCC", &typ, payload));
                }
                self.send_current_name();
                Ok(())
            }
            Phase::WaitNameAck => {
                if typ != "SUCC" {
                    return Err(mismatch("SUCC", &typ, payload));
                }
                let item = &self.items[self.idx];
                if item.is_dir {
                    self.next_item();
                } else {
                    self.outgoing.extend_from_slice(&line("SIZE", &item.size.to_string()));
                    self.phase = Phase::WaitSizeAck;
                }
                Ok(())
            }
            Phase::WaitSizeAck => {
                if typ != "SUCC" {
                    return Err(mismatch("SUCC", &typ, payload));
                }
                let size = self.items[self.idx].size;
                self.events.push(TrzszEvent::FileStart {
                    name: self.items[self.idx].rel_path.last().cloned().unwrap_or_default(),
                    size,
                });
                self.offset = 0;
                self.send_next_chunk();
                Ok(())
            }
            Phase::WaitDataAck => {
                if typ != "SUCC" {
                    return Err(mismatch("SUCC", &typ, payload));
                }
                self.send_next_chunk();
                Ok(())
            }
            Phase::WaitMd5Ack => {
                if typ != "SUCC" {
                    return Err(mismatch("SUCC", &typ, payload));
                }
                let name = self.items[self.idx].rel_path.last().cloned().unwrap_or_default();
                self.events.push(TrzszEvent::FileDone { name });
                self.next_item();
                Ok(())
            }
            Phase::Done => Ok(()),
        }
    }

    fn send_current_name(&mut self) {
        let item = &self.items[self.idx];
        let name_payload = if self.config.directory {
            let path_json: Vec<String> = item.rel_path.iter().map(|p| format!("\"{p}\"")).collect();
            format!(
                "{{\"path_id\":0,\"path_name\":[{}],\"is_dir\":{}}}",
                path_json.join(","),
                item.is_dir
            )
        } else {
            item.rel_path.last().cloned().unwrap_or_default()
        };
        self.outgoing
            .extend_from_slice(&line("NAME", &encode_buffer(name_payload.as_bytes())));
        self.phase = Phase::WaitNameAck;
    }

    fn send_next_chunk(&mut self) {
        let data = &self.items[self.idx].data;
        let start = self.offset as usize;
        if start >= data.len() {
            // 全部块已确认：发 MD5
            let digest = md5_digest(data);
            self.md5 = Some(digest);
            self.outgoing
                .extend_from_slice(&line("MD5", &encode_buffer(&digest)));
            self.phase = Phase::WaitMd5Ack;
            return;
        }
        let end = (start + 4096).min(data.len());
        let chunk = &data[start..end];
        if self.config.binary {
            let codes = default_escape_codes();
            let escaped = escape_data(chunk, &codes);
            self.outgoing
                .extend_from_slice(format!("#DATA:{}\n", escaped.len()).as_bytes());
            self.outgoing.extend_from_slice(&escaped);
        } else {
            self.outgoing
                .extend_from_slice(&line("DATA", &encode_buffer(chunk)));
        }
        self.chunk = chunk.len();
        self.offset = end as u64;
        self.phase = Phase::WaitDataAck;
    }

    fn next_item(&mut self) {
        self.idx += 1;
        if self.idx >= self.items.len() {
            self.outgoing
                .extend_from_slice(&line("EXIT", &encode_buffer(b"ok")));
            self.phase = Phase::Done;
        } else {
            self.send_current_name();
        }
    }
}

fn mismatch(expect: &str, got: &str, payload: String) -> TrzszError {
    if got == "FAIL" || got == "fail" {
        let msg = decode_buffer(&payload)
            .map(|b| String::from_utf8_lossy(&b).to_string())
            .unwrap_or(payload);
        TrzszError::RemoteFail(msg)
    } else {
        TrzszError::UnexpectedType { expect: expect.to_string(), got: got.to_string() }
    }
}

fn parse_line(l: &str) -> TzResult<(String, String)> {
    let idx = l.find(':').ok_or_else(|| TrzszError::MalformedLine(l.to_string()))?;
    if idx < 1 {
        return Err(TrzszError::MalformedLine(l.to_string()));
    }
    Ok((l[1..idx].to_string(), l[idx + 1..].to_string()))
}

// ---- 接收方向（远端 tsz → 客户端保存）----

/// 收到的文件（含目录条目）
#[derive(Clone, Debug, PartialEq)]
pub struct ReceivedFile {
    pub name: String,
    pub is_dir: bool,
    pub data: Vec<u8>,
}

/// 客户端接收状态机
pub struct TrzszReceiver {
    pub config: TrzszConfig,
    outgoing: Vec<u8>,
    input: LineBuffer,
    files: Vec<ReceivedFile>,
    phase: RPhase,
    current: Option<ReceivedFile>,
    expect_size: u64,
    got: Vec<u8>,
    binary: bool,
    escape_codes: Vec<(u8, u8, u8)>,
    pending_binary: usize,
    pub events: Vec<TrzszEvent>,
    done: bool,
}

#[derive(PartialEq, Eq, Debug, Clone, Copy)]
enum RPhase {
    WaitAct,
    WaitCfg,
    WaitNum,
    WaitName,
    WaitSize,
    WaitData,
    WaitMd5,
    Done,
}

impl TrzszReceiver {
    pub fn new(config: TrzszConfig) -> Self {
        Self {
            config,
            outgoing: Vec::new(),
            input: LineBuffer::new(),
            files: Vec::new(),
            phase: RPhase::WaitAct,
            current: None,
            expect_size: 0,
            got: Vec::new(),
            binary: false,
            escape_codes: Vec::new(),
            pending_binary: 0,
            events: Vec::new(),
            done: false,
        }
    }

    pub fn feed_incoming(&mut self, data: &[u8]) -> TzResult<()> {
        self.input.add(data);
        loop {
            let before = self.input.len();
            if !self.pump()? {
                break;
            }
            if self.input.len() == before {
                break;
            }
        }
        Ok(())
    }

    pub fn drain_outgoing(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.outgoing)
    }

    pub fn is_done(&self) -> bool {
        self.done
    }

    pub fn take_files(&mut self) -> Vec<ReceivedFile> {
        std::mem::take(&mut self.files)
    }

    /// 兼容别名：取走已接收文件（M4c 集成用）
    pub fn files_drain(&mut self) -> Vec<ReceivedFile> {
        self.take_files()
    }

    /// 单步推进；返回 false 表示需要更多数据
    fn pump(&mut self) -> TzResult<bool> {
        if self.done {
            return Ok(false);
        }
        // 二进制原始块读取
        if self.pending_binary > 0 {
            let Some(raw) = self.input.read_binary(self.pending_binary) else {
                return Ok(false);
            };
            let data = unescape_data(&raw, &self.escape_codes);
            self.on_chunk(data)?;
            return Ok(true);
        }
        let Some(l) = self.input.read_line() else {
            return Ok(false);
        };
        if l.is_empty() {
            return Ok(true);
        }
        let (typ, payload) = parse_line(&l)?;
        if typ == "FAIL" || typ == "fail" {
            let msg = decode_buffer(&payload)
                .map(|b| String::from_utf8_lossy(&b).to_string())
                .unwrap_or_else(|_| payload.clone());
            return Err(TrzszError::RemoteFail(msg));
        }
        match self.phase {
            RPhase::WaitAct => {
                if typ == "ACT" {
                    let body = decode_buffer(&payload)
                        .map_err(|_| TrzszError::MalformedLine(l.clone()))?;
                    let text = String::from_utf8_lossy(&body).to_string();
                    self.binary = text.contains("\"binary\":true");
                    self.outgoing
                        .extend_from_slice(&line("ACT", &encode_buffer(
                            "{\"lang\":\"rs\",\"confirm\":true,\"support_dir\":true,\"version\":\"2.0.0.rs\"}".as_bytes(),
                        )));
                    self.phase = RPhase::WaitCfg;
                }
                Ok(true)
            }
            RPhase::WaitCfg => {
                if typ == "CFG" {
                    let body = decode_buffer(&payload)
                        .map_err(|_| TrzszError::MalformedLine(l.clone()))?;
                    let text = String::from_utf8_lossy(&body).to_string();
                    if let Some(b) = parse_json_bool(&text, "binary") {
                        self.binary = b;
                    }
                    if self.binary {
                        self.escape_codes = default_escape_codes();
                    }
                    self.outgoing
                        .extend_from_slice(&line("CFG", &encode_buffer(
                            self.config.to_json().as_bytes(),
                        )));
                    self.phase = RPhase::WaitNum;
                }
                Ok(true)
            }
            RPhase::WaitNum => {
                if typ == "NUM" {
                    let n: usize = payload
                        .trim()
                        .parse()
                        .map_err(|_| TrzszError::BadInteger(payload.clone()))?;
                    self.outgoing.extend_from_slice(&line("SUCC", &n.to_string()));
                    self.phase = RPhase::WaitName;
                    if n == 0 {
                        self.phase = RPhase::Done;
                        self.done = true;
                    }
                }
                Ok(true)
            }
            RPhase::WaitName => {
                if typ == "EXIT" {
                    self.done = true;
                    self.phase = RPhase::Done;
                    self.events.push(TrzszEvent::SessionComplete);
                    return Ok(true);
                }
                if typ == "NAME" {
                    let body = decode_buffer(&payload)
                        .map_err(|_| TrzszError::MalformedLine(l.clone()))?;
                    let text = String::from_utf8_lossy(&body).to_string();
                    // 目录模式：JSON {"path_name":[..],"is_dir":..}；普通模式：纯名字
                    let (name, is_dir) = if text.starts_with('{') {
                        let path = json_string_array(&text, "path_name");
                        (path.last().cloned().unwrap_or_default(),
                         text.contains("\"is_dir\":true"))
                    } else {
                        (text.trim_matches('"').to_string(), false)
                    };
                    self.current = Some(ReceivedFile { name, is_dir, data: Vec::new() });
                    let local = self.current.as_ref().map(|c| c.name.clone()).unwrap_or_default();
                    self.outgoing
                        .extend_from_slice(&line("SUCC", &encode_buffer(local.as_bytes())));
                    self.phase = if is_dir { RPhase::WaitName } else { RPhase::WaitSize };
                }
                Ok(true)
            }
            RPhase::WaitSize => {
                if typ == "SIZE" {
                    let size: u64 = payload
                        .trim()
                        .parse()
                        .map_err(|_| TrzszError::BadInteger(payload.clone()))?;
                    self.expect_size = size;
                    self.got.clear();
                    self.outgoing.extend_from_slice(&line("SUCC", &size.to_string()));
                    self.phase = RPhase::WaitData;
                    if let Some(c) = &self.current {
                        self.events.push(TrzszEvent::FileStart { name: c.name.clone(), size });
                    }
                }
                Ok(true)
            }
            RPhase::WaitData => {
                if typ == "DATA" {
                    if self.binary {
                        let size: usize = payload
                            .trim()
                            .parse()
                            .map_err(|_| TrzszError::BadInteger(payload.clone()))?;
                        self.pending_binary = size;
                    } else {
                        let data = decode_buffer(&payload)
                            .map_err(|_| TrzszError::MalformedLine(l.clone()))?;
                        self.on_chunk(data)?;
                    }
                } else if typ == "MD5" {
                    // 空文件：直接 MD5
                    self.finish_file(&payload)?;
                }
                Ok(true)
            }
            RPhase::WaitMd5 => {
                if typ == "MD5" {
                    self.finish_file(&payload)?;
                } else if typ == "EXIT" {
                    self.done = true;
                    self.phase = RPhase::Done;
                    self.events.push(TrzszEvent::SessionComplete);
                }
                Ok(true)
            }
            RPhase::Done => Ok(false),
        }
    }

    fn on_chunk(&mut self, data: Vec<u8>) -> TzResult<()> {
        let len = data.len();
        if let Some(c) = self.current.as_mut() {
            c.data.extend_from_slice(&data);
        }
        self.events.push(TrzszEvent::Step { bytes: len as u64 });
        self.outgoing.extend_from_slice(&line("SUCC", &len.to_string()));
        let done = self.current.as_ref().map(|c| c.data.len() as u64) >= Some(self.expect_size)
            && self.expect_size > 0;
        if done {
            self.phase = RPhase::WaitMd5;
        }
        Ok(())
    }

    fn finish_file(&mut self, payload: &str) -> TzResult<()> {
        let expect = decode_buffer(payload)
            .map_err(|_| TrzszError::MalformedLine(payload.to_string()))?;
        let Some(c) = self.current.take() else {
            return Ok(());
        };
        let digest = md5_digest(&c.data);
        if digest[..] != expect[..] {
            return Err(TrzszError::Md5Mismatch);
        }
        self.outgoing
            .extend_from_slice(&line("SUCC", &encode_buffer(&digest)));
        self.events.push(TrzszEvent::FileDone { name: c.name.clone() });
        self.files.push(c);
        self.phase = RPhase::WaitName;
        Ok(())
    }
}

fn parse_json_bool(text: &str, key: &str) -> Option<bool> {
    let pat = format!("\"{key}\":");
    let idx = text.find(&pat)?;
    let rest = &text[idx + pat.len()..];
    if rest.trim_start().starts_with("true") {
        Some(true)
    } else if rest.trim_start().starts_with("false") {
        Some(false)
    } else {
        None
    }
}

fn json_string_array(text: &str, key: &str) -> Vec<String> {
    let pat = format!("\"{key}\":[");
    let Some(start) = text.find(&pat) else { return Vec::new() };
    let rest = &text[start + pat.len()..];
    let Some(end) = rest.find(']') else { return Vec::new() };
    rest[..end]
        .split(',')
        .map(|s| s.trim().trim_matches('"').to_string())
        .filter(|s| !s.is_empty())
        .collect()
}

#[cfg(test)]
mod tests;
