//! CRC16-XMODEM 与 CRC32-ISO-HDLC（移植自 zmodem2 crc.js，逐位对齐）。

/// CRC16-XMODEM（多项式 0x1021，初值 0）
pub fn crc16_xmodem(data: &[u8]) -> u16 {
    let mut crc: u16 = 0;
    for &byte in data {
        crc = crc16_update(crc, byte);
    }
    crc
}

/// CRC32-ISO-HDLC（反射 0xEDB88320，初值/终值反转）
pub fn crc32_iso_hdlc(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &byte in data {
        crc = crc32_update(crc, byte);
    }
    crc ^ 0xFFFF_FFFF
}

pub fn crc16_update(mut crc: u16, byte: u8) -> u16 {
    crc ^= (byte as u16) << 8;
    for _ in 0..8 {
        if crc & 0x8000 != 0 {
            crc = (crc << 1) ^ 0x1021;
        } else {
            crc &= 0xFFFF;
            crc = crc.wrapping_shl(1);
        }
    }
    crc
}

pub fn crc32_update(mut crc: u32, byte: u8) -> u32 {
    crc ^= byte as u32;
    for _ in 0..8 {
        if crc & 1 != 0 {
            crc = (crc >> 1) ^ 0xEDB8_8320;
        } else {
            crc >>= 1;
        }
    }
    crc
}

/// 增量 CRC16
#[derive(Default, Clone)]
pub struct Crc16 {
    crc: u16,
}

impl Crc16 {
    pub fn new() -> Self {
        Self { crc: 0 }
    }

    pub fn reset(&mut self) {
        self.crc = 0;
    }

    pub fn update(&mut self, data: &[u8]) {
        for &b in data {
            self.crc = crc16_update(self.crc, b);
        }
    }

    pub fn update_byte(&mut self, byte: u8) {
        self.crc = crc16_update(self.crc, byte);
    }

    pub fn finalize(&self) -> u16 {
        self.crc
    }
}

/// 增量 CRC32
#[derive(Default, Clone)]
pub struct Crc32 {
    crc: u32,
}

impl Crc32 {
    pub fn new() -> Self {
        Self { crc: 0xFFFF_FFFF }
    }

    pub fn reset(&mut self) {
        self.crc = 0xFFFF_FFFF;
    }

    pub fn update(&mut self, data: &[u8]) {
        for &b in data {
            self.crc = crc32_update(self.crc, b);
        }
    }

    pub fn update_byte(&mut self, byte: u8) {
        self.crc = crc32_update(self.crc, byte);
    }

    pub fn finalize(&self) -> u32 {
        self.crc ^ 0xFFFF_FFFF
    }
}
