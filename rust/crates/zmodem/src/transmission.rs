//! 发送/接收状态机（移植自 zmodem2 transmission.js，逐状态对齐）。
//!
//! 用法：外部把线上字节喂 `feed_incoming`，用 `drain_outgoing` 取待发字节；
//! Sender 侧 `start_file`/`feed_file`/`finish_session` 驱动发文件；
//! Receiver 侧 `drain_file` 取收到的文件数据，`poll_event` 取事件。

use crate::crc::Crc16;
use crate::crc::Crc32;
use crate::header::create_zrinit;
use crate::header::decode_header;
use crate::header::write_slice_escaped;
use crate::header::Encoding;
use crate::header::Frame;
use crate::header::Header;
use crate::header::ZDLE;
use crate::header::ZPAD;
use crate::header::zack_header;
use crate::header::zdata_header;
use crate::header::zeof_header;
use crate::header::zfin_header;
use crate::header::zrinit_flags;
use crate::header::zrpos_header;
use crate::header::zrqinit_header;
use crate::zdle::UNZDLE_TABLE;
use crate::ZmodemError;
use crate::ZmResult;

pub const SUBPACKET_MAX_SIZE: usize = 8192;
pub const SUBPACKET_PER_ACK: usize = 200;
const WIRE_BUF_SIZE: usize = 128 + SUBPACKET_MAX_SIZE * 2 + 2 + 8;

/// 子包结尾类型
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SubpacketType {
    Zcrce = 104,
    Zcrcg = 105,
    Zcrcq = 106,
    Zcrcw = 107,
}

impl SubpacketType {
    fn from_byte(value: u8) -> ZmResult<Self> {
        match value {
            104 => Ok(Self::Zcrce),
            105 => Ok(Self::Zcrcg),
            106 => Ok(Self::Zcrcq),
            107 => Ok(Self::Zcrcw),
            other => Err(ZmodemError::MalformedPacket(other)),
        }
    }

    fn as_u8(self) -> u8 {
        self as u8
    }
}

/// Sender 事件
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SenderEvent {
    FileComplete,
    SessionComplete,
}

/// Receiver 事件
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ReceiverEvent {
    FileStart,
    FileComplete,
    SessionComplete,
}

/// 有界缓冲
struct Buf {
    data: Vec<u8>,
    capacity: usize,
}

impl Buf {
    fn new(capacity: usize) -> Self {
        Self { data: Vec::new(), capacity }
    }

    fn len(&self) -> usize {
        self.data.len()
    }

    fn clear(&mut self) {
        self.data.clear();
    }

    fn push(&mut self, byte: u8) -> ZmResult<()> {
        if self.data.len() >= self.capacity {
            return Err(ZmodemError::OutOfMemory);
        }
        self.data.push(byte);
        Ok(())
    }

    fn extend(&mut self, bytes: &[u8]) -> ZmResult<()> {
        for &b in bytes {
            self.push(b)?;
        }
        Ok(())
    }

    fn take(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.data)
    }
}

/// 发送方（sz 角色）
pub struct Sender {
    state: u8,
    file_name: String,
    file_size: u64,
    file_mtime_ms: u64,
    has_file: bool,
    pending_request: Option<(u64, usize)>,
    frame_remaining: usize,
    frame_needs_header: bool,
    max_subpacket_size: usize,
    max_subpackets_per_ack: usize,
    outgoing: Buf,
    header_reader: HeaderReader,
    pending_event: Option<SenderEvent>,
    finish_requested: bool,
}

impl Sender {
    /// initiator=true 时先发 ZRQINIT（本地主动发送场景）
    pub fn new(initiator: bool) -> Self {
        let mut s = Self {
            state: 0,
            file_name: String::new(),
            file_size: 0,
            file_mtime_ms: 0,
            has_file: false,
            pending_request: None,
            frame_remaining: 0,
            frame_needs_header: false,
            max_subpacket_size: SUBPACKET_MAX_SIZE,
            max_subpackets_per_ack: SUBPACKET_PER_ACK,
            outgoing: Buf::new(WIRE_BUF_SIZE),
            header_reader: HeaderReader::new(),
            pending_event: None,
            finish_requested: false,
        };
        if initiator {
            s.queue_zrqinit();
        }
        s
    }

    /// 登记待发文件
    pub fn start_file(&mut self, name: &str, size: u64, mtime_ms: u64) -> ZmResult<()> {
        if self.state == 7 || self.state == 6 || (self.state != 0 && self.state != 1) {
            return Err(ZmodemError::Unsupported);
        }
        self.file_name = name.to_string();
        self.file_size = size;
        self.file_mtime_ms = mtime_ms;
        self.has_file = true;
        self.pending_request = None;
        self.frame_remaining = 0;
        self.frame_needs_header = false;
        if self.state == 1 {
            if self.has_outgoing() {
                return Err(ZmodemError::Unsupported);
            }
            self.queue_zfile()?;
            self.state = 2;
        }
        Ok(())
    }

    /// 请求在当前文件后结束会话
    pub fn finish_session(&mut self) -> ZmResult<()> {
        self.finish_requested = true;
        if self.state == 1 {
            if self.has_outgoing() {
                return Err(ZmodemError::Unsupported);
            }
            self.queue_header(&zfin_header());
            self.state = 6;
        }
        Ok(())
    }

    /// 当前文件数据请求（offset, len）
    pub fn poll_file(&self) -> Option<(u64, usize)> {
        self.pending_request
    }

    /// 喂入当前请求对应的文件数据
    pub fn feed_file(&mut self, data: &[u8]) -> ZmResult<()> {
        if self.state != 3 {
            return Err(ZmodemError::Unsupported);
        }
        let Some((offset, req_len)) = self.pending_request else {
            return Err(ZmodemError::Unsupported);
        };
        if data.is_empty() {
            return Err(ZmodemError::UnexpectedEof);
        }
        if data.len() > req_len {
            return Err(ZmodemError::UnexpectedEof);
        }
        let remaining = self.file_size.saturating_sub(offset);
        if data.len() as u64 > remaining {
            return Err(ZmodemError::UnexpectedEof);
        }
        if self.has_outgoing() {
            return Err(ZmodemError::Unsupported);
        }
        let next_offset = offset + data.len() as u64;
        let remaining_after = self.file_size.saturating_sub(next_offset);
        let max_len = self.max_subpacket_size.min(remaining_after as usize);
        let is_last_in_frame =
            self.frame_remaining <= 1 || data.len() < req_len || remaining_after == 0;
        let kind = if is_last_in_frame { SubpacketType::Zcrcw } else { SubpacketType::Zcrcg };
        self.queue_zdata(offset, data, kind, self.frame_needs_header)?;
        self.frame_needs_header = false;
        if self.frame_remaining > 0 {
            self.frame_remaining -= 1;
        }
        if is_last_in_frame {
            self.pending_request = None;
            self.state = 4;
            self.frame_remaining = 0;
        } else {
            self.pending_request = Some((next_offset, max_len));
        }
        Ok(())
    }

    /// 喂入线上数据，返回已消费字节数。已进入内部缓冲的部分帧头字节也计入消费量，
    /// 调用方不得再次喂入这些字节。
    pub fn feed_incoming(&mut self, input: &[u8]) -> ZmResult<usize> {
        let mut consumed = 0usize;
        loop {
            if self.has_outgoing() || self.state == 7 || self.pending_request.is_some() {
                break;
            }
            let before = consumed;
            let (header, at) = self.header_reader.read(input, consumed)?;
            consumed = at;
            let Some(header) = header else {
                break;
            };
            self.handle_header(&header)?;
            if consumed == before || consumed == input.len() {
                break;
            }
        }
        Ok(consumed)
    }

    /// 取待发字节
    pub fn drain_outgoing(&mut self) -> Vec<u8> {
        self.outgoing.take()
    }

    /// 取事件
    pub fn poll_event(&mut self) -> Option<SenderEvent> {
        self.pending_event.take()
    }

    pub fn has_outgoing(&self) -> bool {
        !self.outgoing.data.is_empty()
    }

    fn queue_zrqinit(&mut self) {
        self.queue_header(&zrqinit_header());
    }

    fn queue_header(&mut self, header: &Header) {
        let encoded = header.encode();
        self.outgoing.clear();
        let _ = self.outgoing.extend(&encoded);
    }

    fn queue_zfile(&mut self) -> ZmResult<()> {
        let mut result = Header::new(Encoding::Zbin32, Frame::Zfile).encode();

        let mut file_info: Vec<u8> = self.file_name.as_bytes().to_vec();
        file_info.push(0);
        file_info.extend_from_slice(self.file_size.to_string().as_bytes());
        if self.file_mtime_ms > 0 {
            file_info.push(b' ');
            file_info
                .extend_from_slice(format!("{:o}", self.file_mtime_ms / 1000).as_bytes());
        }
        file_info.push(0);

        result.extend_from_slice(&write_slice_escaped(&file_info));
        result.push(ZDLE);
        result.push(SubpacketType::Zcrcw.as_u8());
        let mut crc = Crc32::new();
        crc.update(&file_info);
        crc.update_byte(SubpacketType::Zcrcw.as_u8());
        let value = crc.finalize();
        let crc_bytes = value.to_le_bytes();
        result.extend_from_slice(&write_slice_escaped(&crc_bytes));

        self.outgoing.clear();
        self.outgoing.extend(&result)?;
        Ok(())
    }

    fn queue_zdata(
        &mut self,
        offset: u64,
        data: &[u8],
        kind: SubpacketType,
        include_header: bool,
    ) -> ZmResult<()> {
        let mut result = Vec::new();
        if include_header {
            result.extend_from_slice(&zdata_header().with_count(offset as u32).encode());
        }
        result.extend_from_slice(&write_slice_escaped(data));
        result.push(ZDLE);
        result.push(kind.as_u8());
        let mut crc = Crc32::new();
        crc.update(data);
        crc.update_byte(kind.as_u8());
        let value = crc.finalize();
        result.extend_from_slice(&write_slice_escaped(&value.to_le_bytes()));

        self.outgoing.clear();
        self.outgoing.extend(&result)?;
        Ok(())
    }

    fn queue_zeof(&mut self, offset: u64) {
        self.queue_header(&zeof_header().with_count(offset as u32));
    }

    fn queue_oo(&mut self) {
        self.outgoing.clear();
        let _ = self.outgoing.extend(&[79, 79]); // "OO"
    }

    fn handle_header(&mut self, header: &Header) -> ZmResult<()> {
        match header.frame {
            Frame::Zrinit => self.on_zrinit(header),
            Frame::Zrpos | Frame::Zack => self.on_zrpos(header.count() as u64),
            Frame::Zfin => {
                self.on_zfin();
                Ok(())
            }
            _ => {
                if self.state == 0 {
                    self.queue_zrqinit();
                }
                Ok(())
            }
        }
    }

    fn on_zrinit(&mut self, header: &Header) -> ZmResult<()> {
        let caps = header.flags[3];
        let can_ovio = caps & zrinit_flags::CANOVIO != 0;
        self.max_subpacket_size = SUBPACKET_MAX_SIZE;
        self.max_subpackets_per_ack = if can_ovio { SUBPACKET_PER_ACK } else { 1 };
        match self.state {
            0 => {
                if self.has_file {
                    self.queue_zfile()?;
                    self.state = 2;
                } else {
                    self.state = 1;
                    if self.finish_requested {
                        self.queue_header(&zfin_header());
                        self.state = 6;
                    }
                }
            }
            5 => {
                self.pending_event = Some(SenderEvent::FileComplete);
                self.has_file = false;
                if self.finish_requested {
                    self.queue_header(&zfin_header());
                    self.state = 6;
                } else {
                    self.state = 1;
                }
            }
            6 => {
                self.queue_oo();
                self.state = 7;
                self.pending_event = Some(SenderEvent::SessionComplete);
            }
            _ => {}
        }
        Ok(())
    }

    fn on_zrpos(&mut self, offset: u64) -> ZmResult<()> {
        match self.state {
            0 => {
                self.queue_zrqinit();
            }
            2..=4 => {
                if offset >= self.file_size {
                    self.queue_zeof(offset);
                    self.state = 5;
                    self.pending_request = None;
                } else {
                    let remaining = self.file_size - offset;
                    let max_subpackets =
                        (remaining as usize).div_ceil(self.max_subpacket_size).max(1);
                    self.frame_remaining = self.max_subpackets_per_ack.min(max_subpackets);
                    self.frame_needs_header = true;
                    let len = self.max_subpacket_size.min(remaining as usize);
                    self.pending_request = Some((offset, len));
                    self.state = 3;
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn on_zfin(&mut self) {
        if self.state == 6 {
            self.queue_oo();
            self.state = 7;
            self.pending_event = Some(SenderEvent::SessionComplete);
        }
    }
}

/// 接收方（rz 角色）
pub struct Receiver {
    state: u8,
    count: u64,
    file_name: String,
    file_size: u64,
    file_mtime_ms: u64,
    buf: Buf,
    buf_write_offset: usize,
    data_encoding: Encoding,
    header_reader: HeaderReader,
    subpacket_state: u8,
    subpacket_type: SubpacketType,
    subpacket_escape_pending: bool,
    crc_escape_pending: bool,
    crc_bytes_read: usize,
    crc_buf: Vec<u8>,
    crc16: Crc16,
    crc32: Crc32,
    outgoing: Buf,
    pending_events: Vec<ReceiverEvent>,
}

impl Receiver {
    pub fn new() -> Self {
        let mut r = Self {
            state: 0,
            count: 0,
            file_name: String::new(),
            file_size: 0,
            file_mtime_ms: 0,
            buf: Buf::new(SUBPACKET_MAX_SIZE),
            buf_write_offset: 0,
            data_encoding: Encoding::Zbin,
            header_reader: HeaderReader::new(),
            subpacket_state: 0,
            subpacket_type: SubpacketType::Zcrcg,
            subpacket_escape_pending: false,
            crc_escape_pending: false,
            crc_bytes_read: 0,
            crc_buf: Vec::new(),
            crc16: Crc16::new(),
            crc32: Crc32::new(),
            outgoing: Buf::new(WIRE_BUF_SIZE),
            pending_events: Vec::new(),
        };
        r.queue_zrinit();
        r
    }

    /// 喂入线上数据，返回已消费字节数。已进入内部缓冲的部分帧头字节也计入消费量，
    /// 调用方不得再次喂入这些字节。
    pub fn feed_incoming(&mut self, input: &[u8]) -> ZmResult<usize> {
        let mut consumed = 0usize;
        loop {
            if self.has_file_data() || self.pending_events.len() >= 4 {
                break;
            }
            let before = consumed;
            if self.state == 3 || self.state == 2 {
                let (at, done) = self.process_subpacket(input, consumed)?;
                consumed = at;
                if done {
                    if self.has_outgoing() || self.has_file_data() || self.pending_events.len() >= 4 {
                        break;
                    }
                    if consumed == before {
                        break;
                    }
                    continue;
                } else {
                    break;
                }
            }
            let (header, at) = self.header_reader.read(input, consumed)?;
            consumed = at;
            let Some(header) = header else {
                break;
            };
            self.handle_header(&header);
            if self.pending_events.len() >= 4 || self.has_outgoing() {
                break;
            }
            if consumed == before || consumed == input.len() {
                break;
            }
        }
        Ok(consumed)
    }

    pub fn drain_outgoing(&mut self) -> Vec<u8> {
        self.outgoing.take()
    }

    /// 取已收文件数据（子包完成态）
    pub fn drain_file(&mut self) -> Vec<u8> {
        if self.subpacket_state == 2 {
            let data = self.buf.data[self.buf_write_offset..].to_vec();
            self.finish_subpacket(self.subpacket_type);
            return data;
        }
        Vec::new()
    }

    /// 取事件
    pub fn poll_event(&mut self) -> Option<ReceiverEvent> {
        if self.pending_events.is_empty() {
            None
        } else {
            Some(self.pending_events.remove(0))
        }
    }

    pub fn file_name(&self) -> &str {
        &self.file_name
    }

    pub fn file_size(&self) -> u64 {
        self.file_size
    }

    pub fn file_mtime_ms(&self) -> u64 {
        self.file_mtime_ms
    }

    fn has_outgoing(&self) -> bool {
        !self.outgoing.data.is_empty()
    }

    fn has_file_data(&self) -> bool {
        self.subpacket_state == 2
    }

    fn push_event(&mut self, event: ReceiverEvent) {
        self.pending_events.push(event);
    }

    fn queue_zrinit(&mut self) {
        let header = create_zrinit(
            SUBPACKET_MAX_SIZE as u32,
            zrinit_flags::CANFDX | zrinit_flags::CANOVIO | zrinit_flags::CANFC32,
        );
        let encoded = header.encode();
        self.outgoing.clear();
        let _ = self.outgoing.extend(&encoded);
    }

    fn queue_header(&mut self, header: &Header) {
        let encoded = header.encode();
        self.outgoing.clear();
        let _ = self.outgoing.extend(&encoded);
    }

    fn queue_zrpos(&mut self, count: u64) {
        self.queue_header(&zrpos_header().with_count(count as u32));
    }

    fn queue_zack(&mut self) {
        self.queue_header(&zack_header().with_count(self.count as u32));
    }

    fn handle_header(&mut self, header: &Header) {
        match header.frame {
            Frame::Zrqinit => {
                if self.state == 0 {
                    self.queue_zrinit();
                }
            }
            Frame::Zfile => {
                if self.state == 0 || self.state == 1 {
                    self.data_encoding = header.encoding;
                    self.state = 2;
                    self.subpacket_state = 1;
                    self.subpacket_escape_pending = false;
                    self.reset_crc();
                    self.buf.clear();
                    self.buf_write_offset = 0;
                }
            }
            Frame::Zdata => {
                if self.state == 0 {
                    self.queue_zrinit();
                } else if self.state == 1 || self.state == 4 {
                    if header.count() as u64 != self.count {
                        self.queue_zrpos(self.count);
                        return;
                    }
                    self.data_encoding = header.encoding;
                    self.state = 3;
                    self.subpacket_state = 1;
                    self.subpacket_escape_pending = false;
                    self.reset_crc();
                    self.buf.clear();
                    self.buf_write_offset = 0;
                }
            }
            Frame::Zeof => {
                if self.state == 4 && header.count() as u64 == self.count {
                    self.queue_zrinit();
                    self.state = 1;
                    self.push_event(ReceiverEvent::FileComplete);
                }
            }
            Frame::Zfin
                if (self.state == 4 || self.state == 1) => {
                    self.queue_header(&zfin_header());
                    self.state = 5;
                    self.push_event(ReceiverEvent::SessionComplete);
                }
            _ => {}
        }
    }

    fn reset_crc(&mut self) {
        self.crc16 = Crc16::new();
        self.crc32 = Crc32::new();
        self.crc_escape_pending = false;
        self.crc_bytes_read = 0;
        self.crc_buf.clear();
    }

    fn update_crc(&mut self, byte: u8) {
        if self.data_encoding == Encoding::Zbin32 {
            self.crc32.update_byte(byte);
        } else {
            self.crc16.update_byte(byte);
        }
    }

    fn process_subpacket(&mut self, input: &[u8], start: usize) -> ZmResult<(usize, bool)> {
        let mut consumed = start;
        while consumed < input.len() {
            let byte = input[consumed];
            match self.subpacket_state {
                1 => {
                    if self.subpacket_escape_pending {
                        self.subpacket_escape_pending = false;
                        match SubpacketType::from_byte(byte) {
                            Ok(packet_type) => {
                                self.update_crc(packet_type.as_u8());
                                self.subpacket_type = packet_type;
                                self.subpacket_state = 3;
                            }
                            Err(_) => {
                                let unescaped = UNZDLE_TABLE[byte as usize];
                                self.buf.push(unescaped)?;
                                self.update_crc(unescaped);
                            }
                        }
                        consumed += 1;
                    } else if byte == ZDLE {
                        self.subpacket_escape_pending = true;
                        consumed += 1;
                    } else {
                        self.buf.push(byte)?;
                        self.update_crc(byte);
                        consumed += 1;
                    }
                }
                3 => {
                    let crc_len = if self.data_encoding == Encoding::Zbin32 { 4 } else { 2 };
                    while consumed < input.len() && self.crc_bytes_read < crc_len {
                        let current = input[consumed];
                        if self.crc_escape_pending {
                            self.crc_escape_pending = false;
                            self.crc_buf.push(UNZDLE_TABLE[current as usize]);
                            self.crc_bytes_read += 1;
                            consumed += 1;
                        } else if current == ZDLE {
                            self.crc_escape_pending = true;
                            consumed += 1;
                        } else {
                            self.crc_buf.push(current);
                            self.crc_bytes_read += 1;
                            consumed += 1;
                        }
                    }
                    if self.crc_bytes_read < crc_len {
                        return Ok((consumed, false));
                    }
                    if self.data_encoding == Encoding::Zbin32 {
                        let expected = self.crc32.finalize();
                        let received = u32::from_le_bytes([
                            self.crc_buf[0],
                            self.crc_buf[1],
                            self.crc_buf[2],
                            self.crc_buf[3],
                        ]);
                        if expected != received {
                            return Err(ZmodemError::UnexpectedCrc32);
                        }
                    } else {
                        let expected = self.crc16.finalize();
                        let received =
                            ((self.crc_buf[0] as u16) << 8) | self.crc_buf[1] as u16;
                        if expected != received {
                            return Err(ZmodemError::UnexpectedCrc16);
                        }
                    }
                    if self.state == 2 {
                        self.parse_zfile_buf()?;
                        self.buf.clear();
                        self.buf_write_offset = 0;
                        self.reset_crc();
                        self.subpacket_escape_pending = false;
                        self.queue_zrpos(0);
                        self.state = 1;
                        self.subpacket_state = 0;
                        self.push_event(ReceiverEvent::FileStart);
                    } else {
                        self.subpacket_state = 2;
                        self.buf_write_offset = 0;
                        if self.buf.len() == 0 {
                            self.finish_subpacket(self.subpacket_type);
                        }
                    }
                    return Ok((consumed, true));
                }
                2 => return Ok((consumed, true)),
                _ => return Err(ZmodemError::Unsupported),
            }
        }
        Ok((consumed, false))
    }

    fn parse_zfile_buf(&mut self) -> ZmResult<()> {
        let payload = self.buf.data.clone();
        let mut fields: Vec<Vec<u8>> = Vec::new();
        let mut current: Vec<u8> = Vec::new();
        for byte in payload {
            if byte == 0 {
                fields.push(current.clone());
                current.clear();
            } else {
                current.push(byte);
            }
        }
        if !current.is_empty() {
            fields.push(current);
        }
        if fields.is_empty() || fields[0].is_empty() {
            return Err(ZmodemError::MalformedFileName);
        }
        self.file_name = String::from_utf8_lossy(&fields[0]).to_string();
        if fields.len() > 1 {
            let size_field = &fields[1];
            let space_index = size_field.iter().position(|&b| b == b' ');
            let size_bytes = match space_index {
                Some(i) => &size_field[..i],
                None => size_field.as_slice(),
            };
            let size_str = String::from_utf8_lossy(size_bytes).to_string();
            self.file_size = size_str
                .parse::<u64>()
                .map_err(|_| ZmodemError::MalformedFileSize)?;
            if let Some(i) = space_index {
                let rest = &size_field[i + 1..];
                let next_space = rest.iter().position(|&b| b == b' ');
                let mtime_bytes = match next_space {
                    Some(j) => &rest[..j],
                    None => rest,
                };
                if !mtime_bytes.is_empty() {
                    let mtime_str = String::from_utf8_lossy(mtime_bytes).to_string();
                    self.file_mtime_ms = u64::from_str_radix(&mtime_str, 8)
                        .map(|s| s * 1000)
                        .unwrap_or(0);
                } else {
                    self.file_mtime_ms = 0;
                }
            } else {
                self.file_mtime_ms = 0;
            }
        } else {
            self.file_size = 0;
            self.file_mtime_ms = 0;
        }
        self.count = 0;
        Ok(())
    }

    fn finish_subpacket(&mut self, packet: SubpacketType) {
        self.count += self.buf.len() as u64;
        self.buf.clear();
        self.buf_write_offset = 0;
        self.reset_crc();
        match packet {
            SubpacketType::Zcrcw => {
                self.queue_zack();
                self.state = 4;
                self.subpacket_state = 0;
                self.subpacket_escape_pending = false;
            }
            SubpacketType::Zcrcq => {
                self.queue_zack();
                self.subpacket_state = 1;
                self.subpacket_escape_pending = false;
            }
            SubpacketType::Zcrcg => {
                self.subpacket_state = 1;
                self.subpacket_escape_pending = false;
            }
            SubpacketType::Zcrce => {
                self.state = 4;
                self.subpacket_state = 0;
                self.subpacket_escape_pending = false;
            }
        }
    }
}

impl Default for Receiver {
    fn default() -> Self {
        Self::new()
    }
}

/// 流式帧头读取器
struct HeaderReader {
    state: u8,
    zpad_state: u8,
    buf: Vec<u8>,
    encoding: Option<Encoding>,
    expected_len: usize,
    escape_pending: bool,
}

impl HeaderReader {
    fn new() -> Self {
        Self {
            state: 0,
            zpad_state: 0,
            buf: Vec::new(),
            encoding: None,
            expected_len: 0,
            escape_pending: false,
        }
    }

    /// 读取一个帧头；返回 (帧头, 消费位置)。
    /// 数据不足时帧头为 None，但消费位置仍包含已缓存的部分帧头字节，
    /// 调用方不得把这些字节再次喂入。
    fn read(&mut self, input: &[u8], start: usize) -> ZmResult<(Option<Header>, usize)> {
        let mut consumed = start;
        while consumed < input.len() {
            match self.state {
                0 => {
                    let byte = input[consumed];
                    consumed += 1;
                    if self.advance_zpad_state(byte) {
                        self.state = 1;
                    }
                }
                1 => {
                    let byte = input[consumed];
                    consumed += 1;
                    let Some(encoding) = Encoding::from_byte(byte).ok() else {
                        self.reset();
                        return Err(ZmodemError::MalformedPacket(byte));
                    };
                    self.encoding = Some(encoding);
                    self.expected_len = encoding.read_size();
                    self.escape_pending = false;
                    self.buf.clear();
                    self.state = 2;
                }
                2 => {
                    while self.buf.len() < self.expected_len && consumed < input.len() {
                        let byte = input[consumed];
                        consumed += 1;
                        if self.escape_pending {
                            self.escape_pending = false;
                            self.buf.push(UNZDLE_TABLE[byte as usize]);
                        } else if byte == ZDLE {
                            self.escape_pending = true;
                        } else {
                            self.buf.push(byte);
                        }
                    }
                    if self.buf.len() >= self.expected_len {
                        let Some(encoding) = self.encoding else {
                            self.reset();
                            return Err(ZmodemError::MalformedHeader);
                        };
                        let header = decode_header(encoding, &self.buf)?;
                        self.reset();
                        return Ok((Some(header), consumed));
                    }
                }
                _ => unreachable!(),
            }
        }
        Ok((None, consumed))
    }

    fn reset(&mut self) {
        self.state = 0;
        self.zpad_state = 0;
        self.encoding = None;
        self.expected_len = 0;
        self.escape_pending = false;
        self.buf.clear();
    }

    fn advance_zpad_state(&mut self, byte: u8) -> bool {
        match self.zpad_state {
            0 => {
                if byte == ZPAD {
                    self.zpad_state = 1;
                }
            }
            1 | 2 => {
                if byte == ZDLE {
                    self.zpad_state = 0;
                    return true;
                }
                if byte == ZPAD {
                    self.zpad_state = 2;
                } else {
                    self.zpad_state = 0;
                }
            }
            _ => {}
        }
        false
    }
}
