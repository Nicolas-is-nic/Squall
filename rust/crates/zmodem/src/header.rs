//! 帧头编解码（ZHEX/ZBIN/ZBIN32；移植自 zmodem2 header.js）。

use crate::crc::crc16_xmodem;
use crate::crc::crc32_iso_hdlc;
use crate::zdle::ZDLE_TABLE;
use crate::ZmodemError;
use crate::ZmResult;

pub const ZPAD: u8 = 42;
pub const ZDLE: u8 = 24;
pub const XON: u8 = 17;
pub const HEADER_PAYLOAD_SIZE: usize = 5;

/// 帧编码
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Encoding {
    Zbin = 65,
    Zhex = 66,
    Zbin32 = 67,
}

impl Encoding {
    pub fn from_byte(value: u8) -> ZmResult<Self> {
        match value {
            65 => Ok(Self::Zbin),
            66 => Ok(Self::Zhex),
            67 => Ok(Self::Zbin32),
            other => Err(ZmodemError::MalformedEncoding(other)),
        }
    }

    /// 头载荷 + CRC 的序列化长度
    pub fn read_size(self) -> usize {
        match self {
            Self::Zbin => HEADER_PAYLOAD_SIZE + 2,
            Self::Zbin32 => HEADER_PAYLOAD_SIZE + 4,
            Self::Zhex => (HEADER_PAYLOAD_SIZE + 2) * 2,
        }
    }
}

/// 帧类型
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Frame {
    Zrqinit = 0,
    Zrinit = 1,
    Zsinit = 2,
    Zack = 3,
    Zfile = 4,
    Zskip = 5,
    Znak = 6,
    Zabort = 7,
    Zfin = 8,
    Zrpos = 9,
    Zdata = 10,
    Zeof = 11,
    Zferr = 12,
    Zcrc = 13,
    Zchallenge = 14,
    Zcompl = 15,
    Zcan = 16,
    Zfreecnt = 17,
    Zcommand = 18,
    Zstderr = 19,
}

impl Frame {
    pub fn from_byte(value: u8) -> ZmResult<Self> {
        use Frame::*;
        Ok(match value {
            0 => Zrqinit,
            1 => Zrinit,
            2 => Zsinit,
            3 => Zack,
            4 => Zfile,
            5 => Zskip,
            6 => Znak,
            7 => Zabort,
            8 => Zfin,
            9 => Zrpos,
            10 => Zdata,
            11 => Zeof,
            12 => Zferr,
            13 => Zcrc,
            14 => Zchallenge,
            15 => Zcompl,
            16 => Zcan,
            17 => Zfreecnt,
            18 => Zcommand,
            19 => Zstderr,
            other => return Err(ZmodemError::MalformedFrame(other)),
        })
    }
}

/// ZRINIT 能力位
pub mod zrinit_flags {
    pub const CANFDX: u8 = 1;
    pub const CANOVIO: u8 = 2;
    pub const CANBRK: u8 = 4;
    pub const CANCRY: u8 = 8;
    pub const CANLZW: u8 = 16;
    pub const CANFC32: u8 = 32;
    pub const ESCCTL: u8 = 64;
    pub const ESC8: u8 = 128;
}

/// 协议帧头
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Header {
    pub encoding: Encoding,
    pub frame: Frame,
    pub flags: [u8; 4],
}

impl Header {
    pub fn new(encoding: Encoding, frame: Frame) -> Self {
        Self { encoding, frame, flags: [0; 4] }
    }

    pub fn with_flags(encoding: Encoding, frame: Frame, flags: [u8; 4]) -> Self {
        Self { encoding, frame, flags }
    }

    /// 计数字段（小端 u32）
    pub fn count(&self) -> u32 {
        u32::from_le_bytes(self.flags)
    }

    /// 派生新头并设置计数
    pub fn with_count(&self, count: u32) -> Self {
        Self {
            encoding: self.encoding,
            frame: self.frame,
            flags: count.to_le_bytes(),
        }
    }

    /// 编码为线上字节
    pub fn encode(&self) -> Vec<u8> {
        let mut result = vec![ZPAD];
        if self.encoding == Encoding::Zhex {
            result.push(ZPAD);
        }
        result.push(ZDLE);
        result.push(self.encoding as u8);

        let mut payload = vec![self.frame as u8];
        payload.extend_from_slice(&self.flags);
        let crc_bytes: Vec<u8> = match self.encoding {
            Encoding::Zbin32 => crc32_iso_hdlc(&payload).to_le_bytes().to_vec(),
            _ => {
                let crc = crc16_xmodem(&payload);
                vec![(crc >> 8) as u8, (crc & 0xFF) as u8]
            }
        };
        payload.extend_from_slice(&crc_bytes);

        match self.encoding {
            Encoding::Zhex => {
                for byte in &payload {
                    result.extend_from_slice(format!("{byte:02x}").as_bytes());
                }
                result.push(0x0D);
                result.push(0x0A);
                if self.frame != Frame::Zack && self.frame != Frame::Zfin {
                    result.push(XON);
                }
            }
            _ => {
                for &byte in &payload {
                    let escaped = ZDLE_TABLE[byte as usize];
                    if escaped != byte {
                        result.push(ZDLE);
                    }
                    result.push(escaped);
                }
            }
        }
        result
    }
}

/// 常用帧头
pub fn zrqinit_header() -> Header {
    Header::new(Encoding::Zhex, Frame::Zrqinit)
}

pub fn zfin_header() -> Header {
    Header::new(Encoding::Zhex, Frame::Zfin)
}

pub fn znak_header() -> Header {
    Header::new(Encoding::Zhex, Frame::Znak)
}

pub fn zrpos_header() -> Header {
    Header::new(Encoding::Zhex, Frame::Zrpos)
}

pub fn zack_header() -> Header {
    Header::new(Encoding::Zhex, Frame::Zack)
}

pub fn zdata_header() -> Header {
    Header::new(Encoding::Zbin32, Frame::Zdata)
}

pub fn zeof_header() -> Header {
    Header::new(Encoding::Zbin32, Frame::Zeof)
}

/// 构造 ZRINIT（缓冲大小 + 能力位）
pub fn create_zrinit(buffer_size: u32, flags: u8) -> Header {
    let mut flag_bytes = [0u8; 4];
    flag_bytes[0] = (buffer_size & 0xFF) as u8;
    flag_bytes[1] = ((buffer_size >> 8) & 0xFF) as u8;
    flag_bytes[2] = 0;
    flag_bytes[3] = flags;
    Header::with_flags(Encoding::Zhex, Frame::Zrinit, flag_bytes)
}

/// 整片转义（不含 ZDLE 前缀语义之外的原文）
pub fn write_slice_escaped(data: &[u8]) -> Vec<u8> {
    let mut result = Vec::with_capacity(data.len() * 2);
    for &byte in data {
        let escaped = ZDLE_TABLE[byte as usize];
        if escaped != byte {
            result.push(ZDLE);
        }
        result.push(escaped);
    }
    result
}

/// 解码帧头（encoding 决定 ZHEX 展开；CRC 校验）
pub fn decode_header(encoding: Encoding, data: &[u8]) -> ZmResult<Header> {
    let payload: Vec<u8> = match encoding {
        Encoding::Zhex => {
            if !data.len().is_multiple_of(2) {
                return Err(ZmodemError::MalformedHeader);
            }
            let mut bytes = Vec::with_capacity(data.len() / 2);
            for pair in data.chunks(2) {
                let hex = std::str::from_utf8(pair)
                    .map_err(|_| ZmodemError::MalformedHeader)?;
                let byte = u8::from_str_radix(hex, 16)
                    .map_err(|_| ZmodemError::MalformedHeader)?;
                bytes.push(byte);
            }
            bytes
        }
        _ => data.to_vec(),
    };
    let crc_len = if encoding == Encoding::Zbin32 { 4 } else { 2 };
    if payload.len() < HEADER_PAYLOAD_SIZE + crc_len {
        return Err(ZmodemError::MalformedHeader);
    }
    let header_payload = &payload[..HEADER_PAYLOAD_SIZE];
    let crc_bytes = &payload[HEADER_PAYLOAD_SIZE..];
    if encoding == Encoding::Zbin32 {
        let expected = crc32_iso_hdlc(header_payload).to_le_bytes();
        if crc_bytes.len() < 4 || crc_bytes[..4] != expected {
            return Err(ZmodemError::UnexpectedCrc32);
        }
    } else {
        let expected = crc16_xmodem(header_payload);
        let expected_bytes = [(expected >> 8) as u8, (expected & 0xFF) as u8];
        if crc_bytes.len() < 2 || crc_bytes[..2] != expected_bytes {
            return Err(ZmodemError::UnexpectedCrc16);
        }
    }
    let frame = Frame::from_byte(header_payload[0])?;
    let mut flags = [0u8; 4];
    flags.copy_from_slice(&header_payload[1..5]);
    Ok(Header::with_flags(encoding, frame, flags))
}
