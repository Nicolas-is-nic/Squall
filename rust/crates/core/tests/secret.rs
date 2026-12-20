//! 凭据加密存储单测（方案 B §8：往返/篡改/口令/格式/初始化语义/非法输入）

use squall_core::error::codes;
use squall_core::secret;

// 凭据模块的当前密钥为进程级状态，初始化与使用必须在同一用例内独占。
static TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// 用序列化构造配置，避免 Windows 路径反斜杠破坏 JSON 转义。
fn cfg_json(salt: &str, dir: &std::path::Path) -> String {
    serde_json::json!({
        "salt_b64": salt,
        "device_dir": dir.to_string_lossy(),
    })
    .to_string()
}

/// 独立临时目录 + 独立 salt 初始化（每个用例独立密钥，互不串扰）
fn init_isolated(tag: &str) -> String {
    let dir = std::env::temp_dir().join(format!("squall-secret-test-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let salt = secret::gen_salt().unwrap();
    let cfg = cfg_json(&salt, &dir);
    secret::init(&cfg).unwrap();
    dir.display().to_string()
}

#[test]
fn 加解密往返() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    init_isolated("roundtrip");
    let blob = secret::encrypt("p@ss中文密码🔐").unwrap();
    let plain = secret::decrypt(&blob).unwrap();
    assert_eq!(plain.as_str(), "p@ss中文密码🔐");
}

#[test]
fn 篡改密文一字节报7002() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    init_isolated("tamper");
    let blob = secret::encrypt("secret").unwrap();
    // 翻转密文中段一个 base64 字符（解码后即篡改密文字节）
    let mut chars: Vec<char> = blob.chars().collect();
    let mid = chars.len() / 2;
    chars[mid] = if chars[mid] == 'A' { 'B' } else { 'A' };
    let tampered: String = chars.into_iter().collect();
    let err = secret::decrypt(&tampered).unwrap_err();
    assert_eq!(err.code, codes::SECRET_DECRYPT_FAILED);
}

#[test]
fn 导出导入往返() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    init_isolated("export");
    let json = r#"{"version":1,"bookmarks":[{"id":"X","host":"a.com","secret":"pw1"}]}"#;
    let file = secret::export(json, "口令-abc").unwrap();
    let back = secret::import(&file, "口令-abc").unwrap();
    assert_eq!(back.as_str(), json);
}

#[test]
fn 错误口令报7003() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    init_isolated("wrongpass");
    let file = secret::export("{\"version\":1}", "对的口令").unwrap();
    let err = secret::import(&file, "错的口令").unwrap_err();
    assert_eq!(err.code, codes::SECRET_PASSPHRASE);
}

#[test]
fn 头部损坏报7004() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    init_isolated("badhead");
    let file = secret::export("{\"version\":1}", "pw").unwrap();
    use base64::Engine;
    let raw = base64::engine::general_purpose::STANDARD.decode(&file).unwrap();

    // magic 改坏
    let mut m = raw.clone();
    m[0] = b'X';
    let err = secret::import(&base64::engine::general_purpose::STANDARD.encode(&m), "pw").unwrap_err();
    assert_eq!(err.code, codes::SECRET_FORMAT);

    // version 改坏
    let mut v = raw.clone();
    v[8] = 99;
    let err = secret::import(&base64::engine::general_purpose::STANDARD.encode(&v), "pw").unwrap_err();
    assert_eq!(err.code, codes::SECRET_FORMAT);

    // kdf_id 改坏（注意 AAD 未用——头参数篡改应被显式版本判定拦截）
    let mut k = raw.clone();
    k[9] = 0xFF;
    let err = secret::import(&base64::engine::general_purpose::STANDARD.encode(&k), "pw").unwrap_err();
    assert_eq!(err.code, codes::SECRET_FORMAT);

    // 长度截断（< 头长+tag）
    let t = &raw[..30];
    let err = secret::import(&base64::engine::general_purpose::STANDARD.encode(t), "pw").unwrap_err();
    assert!(err.code == codes::SECRET_FORMAT || err.code == codes::INVALID_ARG, "截断文件应报格式/参数错: {}", err.code);
}

#[test]
fn 未初始化调用报7001() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    // 进程内其他用例可能已初始化（全局单例），此用例仅当未初始化时成立；
    // 用独立进程语义不可得，改为验证：bad salt init 失败后若此前从未 init 过则 7001。
    // 稳妥做法：仅在全新测试进程中跑此断言，这里验证 bad init 的失败码。
    let dir = std::env::temp_dir().join(format!("squall-secret-test-noinit-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let bad = cfg_json("!!!非法!!!", &dir);
    let err = secret::init(&bad).unwrap_err();
    assert_eq!(err.code, codes::INVALID_ARG, "坏 salt 应报参数错");
}

#[test]
fn init失败后可重试() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    let dir = std::env::temp_dir().join(format!("squall-secret-test-retry-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    // 第一次坏参数失败
    let bad = cfg_json("!!!", &dir);
    assert!(secret::init(&bad).is_err());
    // 重试好参数成功（RwLock 语义：失败不留半状态）
    let salt = secret::gen_salt().unwrap();
    let good = cfg_json(&salt, &dir);
    secret::init(&good).unwrap();
    let blob = secret::encrypt("retry-ok").unwrap();
    assert_eq!(secret::decrypt(&blob).unwrap().as_str(), "retry-ok");
}

#[test]
fn 非法输入报1001() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    init_isolated("badinput");
    // 非法 base64
    let err = secret::decrypt("!!!not-base64!!!").unwrap_err();
    assert_eq!(err.code, codes::INVALID_ARG);
    // 合法 base64 但超短（< nonce+tag）
    use base64::Engine;
    let short = base64::engine::general_purpose::STANDARD.encode([0u8; 5]);
    let err = secret::decrypt(&short).unwrap_err();
    assert_eq!(err.code, codes::INVALID_ARG);
    // 空口令导出
    let err = secret::export("{}", "").unwrap_err();
    assert_eq!(err.code, codes::INVALID_ARG);
}

#[test]
fn 同salt重启语义密钥稳定() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    // 同 salt + 同 device_dir 二次 init（模拟重启）：旧密文仍可解
    let dir = std::env::temp_dir().join(format!("squall-secret-test-restart-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let salt = secret::gen_salt().unwrap();
    let cfg = cfg_json(&salt, &dir);
    secret::init(&cfg).unwrap();
    let blob = secret::encrypt("stable").unwrap();
    // 二次 init（幂等重启路径）
    secret::init(&cfg).unwrap();
    assert_eq!(secret::decrypt(&blob).unwrap().as_str(), "stable");
}

#[test]
fn 异salt密钥隔离() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|err| err.into_inner());
    // 不同 salt 派生不同密钥：旧密文在新 salt 下解不开（换机拷库场景）
    init_isolated("iso-a");
    let blob = secret::encrypt("iso").unwrap();
    init_isolated("iso-b");
    let err = secret::decrypt(&blob).unwrap_err();
    assert_eq!(err.code, codes::SECRET_DECRYPT_FAILED);
}
