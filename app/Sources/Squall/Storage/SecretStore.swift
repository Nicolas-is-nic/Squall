import Foundation
import Foundation
import GRDB
import Security
import SquallCoreLib

// MARK: - 凭据加密存储（方案 B 2026-11-04 v2）
//
// 密文存 GRDB secret 表（库文件单客户端）；加密/解密/导出导入全部走 Rust sc_secret_* FFI；
// K_store 由机器标识派生（Rust 侧粘滞获取）；Keychain 仅存迁移期回退读。

/// FFI 包装（同步调用；GCM 微秒级，PBKDF2 仅 init 一次）
enum SecretFfi {
    /// 生成 32B 随机 salt（base64）
    static func genSalt() throws -> String {
        var result = sc_result()
        var value = sc_secret_gen_salt(&result)
        defer { sc_value_free(&value) }
        try scCheck(&result)
        return try jsonString(value, key: "salt")
    }

    /// 幂等初始化（失败可重试）；deviceDir 供 device-id 降级文件
    static func initialize(saltB64: String, deviceDir: String) throws {
        let cfg = "{\"salt_b64\":\(JSONString(saltB64)),\"device_dir\":\(JSONString(deviceDir))}"
        var res = cfg.withCString { ptr in sc_secret_init(ptr) }
        try scCheck(&res)
    }

    /// 加密明文 → base64(nonce||ct+tag)
    static func encrypt(_ plain: String) throws -> String {
        let out = try valueCall(plain) { ptr, result in sc_secret_encrypt(ptr, result) }
        guard let blob = out["blob"] as? String else {
            throw ScErrorFfi(code: 9001, message: "sc_secret_encrypt 返回缺字段")
        }
        return blob
    }

    /// 解密密文 → 明文
    static func decrypt(_ blob: String) throws -> String {
        let out = try valueCall(blob) { ptr, result in sc_secret_decrypt(ptr, result) }
        guard let plain = out["plain"] as? String else {
            throw ScErrorFfi(code: 9001, message: "sc_secret_decrypt 返回缺字段")
        }
        return plain
    }

    /// 导出：书签 JSON + 口令 → 文件字节 base64
    static func exportFile(bookmarksJson: String, passphrase: String) throws -> String {
        try bookmarksJson.withCString { j in
            try passphrase.withCString { p in
                var result = sc_result()
                var value = sc_secret_export(j, p, &result)
                defer { sc_value_free(&value) }
                try scCheck(&result)
                return try jsonString(value, key: "file")
            }
        }
    }

    /// 导入：文件字节 base64 + 口令 → 书签 JSON（含明文密码）
    static func importFile(fileB64: String, passphrase: String) throws -> String {
        try fileB64.withCString { f in
            try passphrase.withCString { p in
                var result = sc_result()
                var value = sc_secret_import(f, p, &result)
                defer { sc_value_free(&value) }
                try scCheck(&result)
                return try jsonString(value, key: "json")
            }
        }
    }

    // ---- 工具 ----

    private static func valueCall(_ input: String, _ call: (UnsafePointer<CChar>, UnsafeMutablePointer<sc_result>) -> sc_value) throws -> [String: Any] {
        try input.withCString { ptr in
            var result = sc_result()
            var value = call(ptr, &result)
            defer { sc_value_free(&value) }
            try scCheck(&result)
            guard let json = value.json,
                  let data = String(cString: json).data(using: .utf8),
                  let out = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ScErrorFfi(code: 9001, message: "sc_secret_* 返回不可解析")
            }
            return out
        }
    }

    private static func jsonString(_ value: sc_value, key: String) throws -> String {
        guard let json = value.json,
              let data = String(cString: json).data(using: .utf8),
              let out = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let str = out[key] as? String else {
            throw ScErrorFfi(code: 9001, message: "sc_secret_* 返回缺字段 \(key)")
        }
        return str
    }

    /// JSON 字符串字面量（简易转义足够：salt/路径/口令不含控制字符也安全处理）
    private static func JSONString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

/// secret 表行（密文与书签 id 同键；BLOB 编码与 Bookmark 一致）
struct SecretRow: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "secret"
    var id: UUID
    var blob: String

    enum CodingKeys: String, CodingKey {
        case id, blob
    }
}

/// secret_meta 表行（salt / check / kmig）
struct SecretMetaRow: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "secret_meta"
    var key: String
    var value: Data
}
