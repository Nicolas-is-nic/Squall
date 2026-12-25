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
    let code = result.code
    sc_result_free(&result)
    throw ScErrorFfi(code: code, message: message)
}

/// 事件信封（契约：common/events.schema.json ver 5；信封 ver 与 schema、Rust emit_event 三层同步）
struct ScEvent: Sendable {
    /// 当前契约版本（D6 第三层：不匹配记日志不硬拒，保持前向兼容）
    static let contractVer = 5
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
        if ver != contractVer {
            NSLog("[Squall] 事件信封版本不匹配: ver=%d 期望=%d type=%@", ver, contractVer, type)
        }
        return ScEvent(ver: ver, type: type, payload: payload)
    }
}

/// 会话配置（cfg_json 的 Swift 侧形态；契约见 Rust SessionConfig）
struct SessionConfigSwift: Codable, Equatable {
    var kind: String
    var command: String?
    var args: [String] = []
    /// 本地会话环境变量（Rust SessionConfig.env: Vec<(String, String)> 的 JSON 形态即二维数组）。
    /// 下发 TERM（终端类型设置项），以及三项字符环境均缺失或为空时补的 LC_CTYPE；
    /// Rust 侧「缺 TERM 才补默认」逻辑不动
    var env: [[String]] = []
    var cols: UInt16 = 80
    var rows: UInt16 = 24
    var ssh: SshParamsSwift?
    var sshReadyTimeout: UInt64 = 50000
    var keepaliveIntervalMs: UInt64 = 10000
    var keepaliveCountMax: UInt32 = 10

    struct SshParamsSwift: Codable, Equatable {
        var host: String
        var port: UInt16?
        var username: String
        var auth: SshAuthSwift
        var knownHostsPath: String?
        /// 跳板链（M3；逐级 ProxyJump）
        var hops: [SshHopSwift]?
        /// 连接代理（M5b；socks5:// http://）
        var proxy: String?
        /// 终端类型（request_pty 的 TERM；Rust 侧已有默认值，nil 时省略该键）
        var term: String?

        enum CodingKeys: String, CodingKey {
            case host, port, username, auth, hops, proxy, term
            case knownHostsPath = "known_hosts_path"
        }
    }

    /// 单跳板（Rust SshHop 对齐）
    struct SshHopSwift: Codable, Equatable {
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

    /// 认证形态：与 Rust SshAuth 的 serde 外部标签一致
    /// （{"Password":{"password":...}} / {"Key":{...}} / "Agent"）
    enum SshAuthSwift: Codable, Equatable {
        case password(String)
        case key(privateKey: String, passphrase: String?)
        case agent

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .agent:
                try c.encode("Agent")
            case .password(let pw):
                try c.encode(["Password": ["password": pw]])
            case .key(let pk, let pp):
                var dict: [String: String] = ["private_key": pk]
                if let pp { dict["passphrase"] = pp }
                try c.encode(["Key": dict])
            }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self), s == "Agent" {
                self = .agent
                return
            }
            guard let dict = try? c.decode([String: [String: String]].self) else {
                throw DecodingError.dataCorruptedError(
                    in: c, debugDescription: "auth 需为 Password/Key/Agent 形态")
            }
            if let p = dict["Password"], let pw = p["password"] {
                self = .password(pw)
            } else if let k = dict["Key"], let pk = k["private_key"] {
                self = .key(privateKey: pk, passphrase: k["passphrase"])
            } else {
                throw DecodingError.dataCorruptedError(
                    in: c, debugDescription: "auth 缺少 Password/Key 字段")
            }
        }
    }

    enum CodingKeys: String, CodingKey {
        case kind, command, args, env, cols, rows, ssh
        case sshReadyTimeout = "ssh_ready_timeout"
        case keepaliveIntervalMs = "keepalive_interval_ms"
        case keepaliveCountMax = "keepalive_count_max"
    }

    /// 生成本地会话的 `env`：始终保留 `TERM`；仅当 `LC_ALL`、`LC_CTYPE`、`LANG`
    /// 全部缺失或为空字符串时追加 `LC_CTYPE=en_US.UTF-8`。任一非空即保留显式配置（含 `C`/`POSIX`），
    /// 其他环境键不参与判断也不复制进配置。
    static func localEnvironment(processEnvironment: [String: String], term: String) -> [[String]] {
        var env = [["TERM", term]]
        let hasLocale = ["LC_ALL", "LC_CTYPE", "LANG"].contains { key in
            !(processEnvironment[key] ?? "").isEmpty
        }
        if !hasLocale {
            env.append(["LC_CTYPE", "en_US.UTF-8"])
        }
        return env
    }

    static func local(shell: String? = nil) -> SessionConfigSwift {
        let sh = shell ?? UserDefaults.standard.string(forKey: "execMac") ?? "/bin/zsh"
        // 终端类型下发：GUI 启动的 app 环境无 TERM，Rust 侧缺省时才补 xterm-256color
        let term = UserDefaults.standard.string(forKey: "terminalType") ?? "xterm-256color"
        // 只读取进程环境进行判断，不修改进程环境；仅把 TERM 与按需补的 LC_CTYPE 下发
        let env = localEnvironment(processEnvironment: ProcessInfo.processInfo.environment, term: term)
        return SessionConfigSwift(kind: "local", command: sh, env: env, ssh: nil)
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

    static func sshAgent(host: String, port: UInt16?, username: String) -> SessionConfigSwift {
        SessionConfigSwift(
            kind: "ssh", command: nil,
            ssh: SshParamsSwift(host: host, port: port, username: username, auth: .agent, knownHostsPath: nil)
        )
    }
}
