import Foundation
import SquallCoreLib

/// C ABI 结果的 Swift 侧镜像与错误映射（契约：common/error-codes.md）
struct ScErrorFfi: Error, CustomStringConvertible {
    let code: Int32
    let message: String

    var description: String { "SquallCore[\(code)] \(message)" }
}

/// 读取并释放 sc_result；非 0 时抛错（单一错误通道）
func scCheck(_ result: inout sc_result) throws {
    if result.code == 0 {
        sc_result_free(&result)
        return
    }
    let message = result.message == nil ? "" : String(cString: result.message)
    sc_result_free(&result)
    throw ScErrorFfi(code: result.code, message: message)
}

/// 事件信封（契约：common/events.schema.json ver 1）
struct ScEvent: Sendable {
    let ver: Int
    let type: String
    let payload: [String: Any]

    /// 解析 JSON 事件；解析失败返回 nil（未知事件忽略并记日志的契约在调用侧）
    static func parse(_ json: String) -> ScEvent? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ver = obj["ver"] as? Int,
              let type = obj["type"] as? String,
              let payload = obj["payload"] as? [String: Any]
        else { return nil }
        return ScEvent(ver: ver, type: type, payload: payload)
    }
}

/// 会话配置（cfg_json 的 Swift 侧形态；契约见 Rust SessionConfig）
/// 会话配置（cfg_json 的 Swift 侧形态；契约见 Rust SessionConfig）
struct SessionConfigSwift: Codable {
    var kind: String
    var command: String?
    var args: [String] = []
    var cols: UInt16 = 80
    var rows: UInt16 = 24
    var ssh: SshParamsSwift?
    var sshReadyTimeout: UInt64 = 50000

    struct SshParamsSwift: Codable {
        var host: String
        var port: UInt16?
        var username: String
        var auth: SshAuthSwift
        var knownHostsPath: String?

        enum CodingKeys: String, CodingKey {
            case host, port, username, auth
            case knownHostsPath = "known_hosts_path"
        }
    }

    enum SshAuthSwift: Codable {
        case password(String)
        case key(privateKey: String, passphrase: String?)

        enum CodingKeys: String, CodingKey { case password, privateKey = "private_key", passphrase }

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .password(let pw):
                try c.encode(["Password": ["password": pw]])
            case .key(let pk, let pp):
                var dict: [String: String] = ["private_key": pk]
                if let pp { dict["passphrase"] = pp }
                try c.encode(["Key": dict])
            }
        }

        static func decode(from decoder: Decoder) throws -> SshAuthSwift {
            let c = try decoder.singleValueContainer()
            let dict = try c.decode([String: [String: String]].self)
            if let p = dict["Password"], let pw = p["password"] {
                return .password(pw)
            }
            if let k = dict["Key"], let pk = k["private_key"] {
                return .key(privateKey: pk, passphrase: k["passphrase"])
            }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "auth 需为 Password 或 Key 形态")
        }

        init(from decoder: Decoder) throws {
            self = try SshAuthSwift.decode(from: decoder)
        }
    }

    enum CodingKeys: String, CodingKey {
        case kind, command, args, cols, rows, ssh
        case sshReadyTimeout = "ssh_ready_timeout"
    }

    static func local(shell: String? = nil) -> SessionConfigSwift {
        let sh = shell ?? UserDefaults.standard.string(forKey: "execMac") ?? "/bin/zsh"
        return SessionConfigSwift(kind: "local", command: sh, ssh: nil)
    }

    static func ssh(host: String, port: UInt16?, username: String, password: String,
                    keyPath: String? = nil, passphrase: String? = nil) -> SessionConfigSwift {
        let auth: SshAuthSwift
        if let keyPath, let key = try? String(contentsOfFile: keyPath, encoding: .utf8) {
            auth = .key(privateKey: key, passphrase: passphrase)
        } else {
            auth = .password(password)
        }
        return SessionConfigSwift(
            kind: "ssh", command: nil,
            ssh: SshParamsSwift(host: host, port: port, username: username, auth: auth, knownHostsPath: nil)
        )
    }
}
