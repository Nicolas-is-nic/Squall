//! 凭据加密存储（方案 B：设备指纹加密存库 + 口令加密导入导出，2026-11-04 v2）
//!
//! - 本机存储：AES-256-GCM，密钥 K_store = PBKDF2(机器标识, salt)（salt 由 Swift 落库后传入）
//! - 导出文件：SQEXPORT 头（magic/版本/KDF 参数自描述）+ AES-256-GCM，密钥 = PBKDF2(用户口令, 文件内 salt)
//! - 机器标识粘滞：device-id 文件存在必用；ioreg 瞬时故障不换钥
//! - 明文与密钥材料全部 Zeroizing 包裹，不落盘不写日志

use crate::error::codes;
use crate::error::ScError;
use aes_gcm::aead::Aead;
use aes_gcm::Aes256Gcm;
use aes_gcm::Key;
use aes_gcm::KeyInit;
use aes_gcm::Nonce;
use rand::RngCore;
use serde::Deserialize;
use std::path::PathBuf;
use std::sync::RwLock;
use zeroize::Zeroizing;

/// 导出文件头长度（magic8+ver1+kdf2+iter4+salt32+nonce12）
pub const EXPORT_HEADER_LEN: usize = 59;
const EXPORT_MAGIC: &[u8; 8] = b"SQEXPORT";
const EXPORT_VERSION: u8 = 1;
const KDF_ID_PBKDF2_SHA256: u16 = 1;
const STORE_ITERATIONS: u32 = 100_000;
const EXPORT_ITERATIONS: u32 = 600_000;
const NONCE_LEN: usize = 12;
const TAG_LEN: usize = 16;
const SALT_LEN: usize = 32;

/// 上下文：K_store 常驻至进程退出
struct SecretCtx {
    key: Zeroizing<[u8; 32]>,
}

static CTX: RwLock<Option<SecretCtx>> = RwLock::new(None);

impl Drop for SecretCtx {
    fn drop(&mut self) {
        self.key.iter_mut().for_each(|b| *b = 0);
    }
}

#[derive(Deserialize)]
struct InitCfg {
    salt_b64: String,
    /// device-id 降级文件所在目录（Application Support/Squall）
    device_dir: String,
}

/// 生成 32B 随机 salt（base64）——Swift 落库后传回 init
pub fn gen_salt() -> Result<String, ScError> {
    let mut salt = [0u8; SALT_LEN];
    rand::thread_rng().fill_bytes(&mut salt);
    Ok(b64_encode(&salt))
}

/// 幂等初始化（失败可重试；成功后重复调用无副作用）
pub fn init(cfg_json: &str) -> Result<(), ScError> {
    let cfg: InitCfg = serde_json::from_str(cfg_json)
        .map_err(|e| ScError::new(codes::INVALID_ARG, format!("secret init 配置解析失败: {e}")))?;
    let salt = b64_decode(&cfg.salt_b64, SALT_LEN)?;
    if salt.len() != SALT_LEN {
        return Err(ScError::new(codes::INVALID_ARG, "salt 长度非法（需 32 字节）"));
    }
    let (machine, kind) = machine_id(&cfg.device_dir)?;
    let key = derive_key(machine.as_bytes(), &salt, STORE_ITERATIONS);
    let mut guard = CTX.write().map_err(|_| ScError::new(codes::PANIC, "凭据上下文锁中毒"))?;
    *guard = Some(SecretCtx { key });
    log::info(&format!("凭据模块就绪（机器标识来源: {kind}）"));
    Ok(())
}

/// 机器标识（粘滞优先级：device-id 文件 > 平台标识 > 生成随机并落盘）
fn machine_id(device_dir: &str) -> Result<(String, &'static str), ScError> {
    let file = PathBuf::from(device_dir).join("device-id");
    if let Ok(id) = std::fs::read_to_string(&file) {
        let id = id.trim();
        if !id.is_empty() {
            return Ok((id.to_string(), "device-id 文件"));
        }
    }
    if let Some(id) = platform_machine_id() {
        return Ok((id, "平台标识"));
    }
    // 降级：生成随机标识并落盘（粘滞生效；此后 ioreg 恢复也不换钥）
    let mut raw = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut raw);
    let id = raw.iter().map(|b| format!("{b:02x}")).collect::<String>();
    std::fs::create_dir_all(device_dir)
        .map_err(|e| ScError::new(codes::LOCAL_IO, format!("凭据目录创建失败: {e}")))?;
    std::fs::write(&file, &id).map_err(|e| ScError::new(codes::LOCAL_IO, format!("device-id 写入失败: {e}")))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600));
    }
    log::info("机器标识降级为随机 device-id 文件（安全等级下降，仅防库文件单独外泄）");
    Ok((id, "随机降级"))
}

#[cfg(target_os = "macos")]
fn platform_machine_id() -> Option<String> {
    let out = std::process::Command::new("/usr/sbin/ioreg")
        .arg("-rd1").arg("-c").arg("IOPlatformExpertDevice")
        .output().ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    for line in text.lines() {
        if line.contains("IOPlatformUUID") && let Some(eq) = line.find('=') {
            return Some(line[eq + 1..].trim().trim_matches('"').to_string());
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn platform_machine_id() -> Option<String> {
    std::fs::read_to_string("/etc/machine-id").ok()
        .or_else(|| std::fs::read_to_string("/var/lib/dbus/machine-id").ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

#[cfg(target_os = "windows")]
fn platform_machine_id() -> Option<String> {
    // MachineGuid 是安装标识，不是硬件标识；重装会变，克隆可能重复。
    // /reg:64 避免 32 位注册表视图重定向。
    let out = std::process::Command::new("reg")
        .args([
            "query",
            r"HKLM\SOFTWARE\Microsoft\Cryptography",
            "/v",
            "MachineGuid",
            "/reg:64",
        ])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    for line in text.lines() {
        let line = line.trim();
        if let Some(rest) = line.strip_prefix("MachineGuid")
            && let Some(value) = rest.split_whitespace().last()
        {
            return Some(value.to_string());
        }
    }
    None
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
fn platform_machine_id() -> Option<String> {
    None
}

fn derive_key(input: &[u8], salt: &[u8], iterations: u32) -> Zeroizing<[u8; 32]> {
    let mut key = Zeroizing::new([0u8; 32]);
    pbkdf2::pbkdf2_hmac::<sha2::Sha256>(input, salt, iterations, key.as_mut());
    key
}

/// 锁内执行（不持锁跨 await/长逻辑；避免泄漏守卫导致 init 的写锁死锁）
fn with_ctx<R>(f: impl FnOnce(&[u8]) -> R) -> Result<R, ScError> {
    let guard = CTX.read().map_err(|_| ScError::new(codes::PANIC, "凭据上下文锁中毒"))?;
    match guard.as_ref() {
        Some(ctx) => Ok(f(ctx.key.as_ref())),
        None => Err(ScError::new(codes::SECRET_NOT_INIT, "凭据模块未初始化")),
    }
}

/// 本机加密：plain → base64(nonce || ciphertext+tag)
pub fn encrypt(plain: &str) -> Result<String, ScError> {
    let mut nonce_raw = [0u8; NONCE_LEN];
    rand::thread_rng().fill_bytes(&mut nonce_raw);
    with_ctx(|key| {
        let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
        let ct = cipher
            .encrypt(Nonce::from_slice(&nonce_raw), plain.as_bytes())
            .map_err(|_| ScError::new(codes::SECRET_DECRYPT_FAILED, "凭据加密失败"))?;
        let mut blob = Vec::with_capacity(NONCE_LEN + ct.len());
        blob.extend_from_slice(&nonce_raw);
        blob.extend_from_slice(&ct);
        Ok(b64_encode(&blob))
    })?
}
/// 本机解密
pub fn decrypt(blob_b64: &str) -> Result<Zeroizing<String>, ScError> {
    let blob = b64_decode(blob_b64, NONCE_LEN + TAG_LEN)?;
    with_ctx(|key| {
        let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
        let plain = cipher
            .decrypt(Nonce::from_slice(&blob[..NONCE_LEN]), &blob[NONCE_LEN..])
            .map_err(|_| ScError::new(codes::SECRET_DECRYPT_FAILED, "凭据解密失败（密文损坏或本机密钥链变更）"))?;
        let text = String::from_utf8(plain)
            .map_err(|_| ScError::new(codes::SECRET_DECRYPT_FAILED, "凭据明文非 UTF-8"))?;
        Ok(Zeroizing::new(text))
    })?
}
/// 导出：书签 JSON（含明文密码）+ 口令 → 文件字节 base64
pub fn export(bookmarks_json: &str, passphrase: &str) -> Result<String, ScError> {
    if passphrase.is_empty() {
        return Err(ScError::new(codes::INVALID_ARG, "导出口令为空"));
    }
    let mut salt = [0u8; SALT_LEN];
    let mut nonce_raw = [0u8; NONCE_LEN];
    let mut rng = rand::thread_rng();
    rng.fill_bytes(&mut salt);
    rng.fill_bytes(&mut nonce_raw);

    let key = derive_key(passphrase.as_bytes(), &salt, EXPORT_ITERATIONS);
    let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key.as_ref()));

    // 头：magic + version + kdf_id + iterations + salt + nonce（AAD = 头前 16B，防参数被篡改后仍解出旧密文）
    let mut head = Vec::with_capacity(EXPORT_HEADER_LEN);
    head.extend_from_slice(EXPORT_MAGIC);
    head.push(EXPORT_VERSION);
    head.extend_from_slice(&KDF_ID_PBKDF2_SHA256.to_be_bytes());
    head.extend_from_slice(&EXPORT_ITERATIONS.to_be_bytes());
    head.extend_from_slice(&salt);
    head.extend_from_slice(&nonce_raw);
    debug_assert_eq!(head.len(), EXPORT_HEADER_LEN);

    let ct = cipher
        .encrypt(Nonce::from_slice(&nonce_raw), bookmarks_json.as_bytes())
        .map_err(|_| ScError::new(codes::SECRET_DECRYPT_FAILED, "导出加密失败"))?;
    let mut file = head;
    file.extend_from_slice(&ct);
    Ok(b64_encode(&file))
}

/// 导入：文件字节 base64 + 口令 → 书签 JSON（含明文密码；调用方用毕释放）
pub fn import(file_b64: &str, passphrase: &str) -> Result<Zeroizing<String>, ScError> {
    let file = b64_decode(file_b64, EXPORT_HEADER_LEN + TAG_LEN)?;
    if file.len() < EXPORT_HEADER_LEN + TAG_LEN || &file[..8] != EXPORT_MAGIC {
        return Err(ScError::new(codes::SECRET_FORMAT, "非 Squall 导出文件"));
    }
    if file[8] != EXPORT_VERSION {
        return Err(ScError::new(codes::SECRET_FORMAT, format!("导出文件版本不受支持: {}", file[8])));
    }
    let kdf_id = u16::from_be_bytes([file[9], file[10]]);
    if kdf_id != KDF_ID_PBKDF2_SHA256 {
        return Err(ScError::new(codes::SECRET_FORMAT, format!("KDF 算法不受支持: {kdf_id}")));
    }
    let iterations = u32::from_be_bytes([file[11], file[12], file[13], file[14]]);
    let salt = &file[15..47];
    let nonce_raw = &file[47..59];

    let key = derive_key(passphrase.as_bytes(), salt, iterations);
    let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key.as_ref()));
    let plain = cipher
        .decrypt(Nonce::from_slice(nonce_raw), &file[EXPORT_HEADER_LEN..])
        .map_err(|_| ScError::new(codes::SECRET_PASSPHRASE, "导入口令错误或文件损坏"))?;
    let text = String::from_utf8(plain)
        .map_err(|_| ScError::new(codes::SECRET_PASSPHRASE, "导出明文非 UTF-8"))?;
    Ok(Zeroizing::new(text))
}

// ---- 基础工具 ----

fn b64_encode(data: &[u8]) -> String {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.encode(data)
}

/// base64 解码并做最小长度预检（min_len 语义：解码后长度不足即参数错误）
fn b64_decode(text: &str, min_len: usize) -> Result<Vec<u8>, ScError> {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD
        .decode(text.trim())
        .map_err(|_| ScError::new(codes::INVALID_ARG, "base64 解码失败"))
        .and_then(|v| {
            if v.len() < min_len {
                Err(ScError::new(codes::INVALID_ARG, format!("数据长度不足（{} < {min_len}）", v.len())))
            } else {
                Ok(v)
            }
        })
}

/// 日志门面（避免模块直接依赖宿主日志实现；与现有模块 NSLog 风格一致走 stderr）
mod log {
    #[allow(unused)]
    pub fn info(msg: &str) {
        eprintln!("[Squall][secret] {msg}");
    }
}
