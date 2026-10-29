import Foundation

/// ~/.ssh/config 解析（M1 范围：Host/HostName/User/Port/IdentityFile）
struct SshConfigEntry: Identifiable, Equatable {
    var id: String { alias }
    let alias: String
    var hostName: String?
    var user: String?
    var port: UInt16?
    var identityFile: String?
    /// ProxyJump 目标（user@host:port 语法；M3）
    var proxyJump: String?

    /// 解析后的实际连接目标
    var effectiveHost: String { hostName ?? alias }
}

enum SshConfigParser {
    /// 解析 ~/.ssh/config（文件不存在返回空表）
    static func loadDefault() -> [SshConfigEntry] {
        let path = NSHomeDirectory() + "/.ssh/config"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return parse(text)
    }

    /// 解析文本（大小写不敏感的关键字；Host 展开为多个别名各自成条）
    static func parse(_ text: String) -> [SshConfigEntry] {
        var result: [SshConfigEntry] = []
        var current: [SshConfigEntry] = []

        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let key = parts.first?.lowercased() else { continue }
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""

            switch key {
            case "host":
                result.append(contentsOf: current)
                current = []
                let aliases = value.split(separator: " ").map(String.init)
                for alias in aliases where !alias.contains("*") {
                    current.append(SshConfigEntry(alias: alias, hostName: nil, user: nil, port: nil, identityFile: nil, proxyJump: nil))
                }
            case "hostname":
                applyToBlock(&current) { $0.hostName = value }
            case "user":
                applyToBlock(&current) { $0.user = value }
            case "port":
                applyToBlock(&current) { $0.port = UInt16(value) }
            case "identityfile":
                applyToBlock(&current) { $0.identityFile = value.replacingOccurrences(of: "~", with: NSHomeDirectory()) }
            case "proxyjump":
                applyToBlock(&current) { $0.proxyJump = value }
            default:
                break // M1 范围外的关键字忽略
            }
        }
        result.append(contentsOf: current)
        return result
    }

    /// 指令应用到当前 Host 块的全部别名条目（OpenSSH 语义）
    private static func applyToBlock(_ entries: inout [SshConfigEntry], _ mutate: (inout SshConfigEntry) -> Void) {
        for i in entries.indices {
            mutate(&entries[i])
        }
    }
}

// MARK: - ProxyJump 解析（M3：user@host:port -> 跳板目标）

enum ProxyJumpParser {
    struct Target: Equatable {
        var host: String
        var port: UInt16?
        var username: String?
    }

    static func parse(_ input: String) -> Target? {
        let text = input.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.hasPrefix("#") else { return nil }
        var rest = text
        var username: String?
        if let at = rest.range(of: "@") {
            username = String(rest[..<at.lowerBound])
            rest = String(rest[at.upperBound...])
        }
        var port: UInt16?
        if let colon = rest.lastIndex(of: ":") {
            let portStr = String(rest[colon...].dropFirst())
            if let p = UInt16(portStr), !portStr.contains("/") {
                port = p
                rest = String(rest[..<colon])
            }
        }
        guard !rest.isEmpty else { return nil }
        return Target(host: rest, port: port, username: username)
    }
}

/// 快速连接解析（对齐 ANCHOR parse-quick-connect 行为：host / user@host / host:port / user@host:port / ssh://…）
enum QuickConnectParser {
    struct Target: Equatable {
        var host: String
        var port: UInt16?
        var username: String?
    }

    static func parse(_ input: String) -> Target? {
        var text = input.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }

        // ssh:// 前缀剥离
        if text.lowercased().hasPrefix("ssh://") {
            text = String(text.dropFirst(6))
        }
        // 尾部路径剥离（ssh://host/path）
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }

        var username: String?
        var hostPort = text
        if let at = text.lastIndex(of: "@") {
            username = String(text[..<at])
            hostPort = String(text[text.index(after: at)...])
        }

        // IPv6 字面量（含冒号且括号包裹）M1 不展开，按原样处理
        // 端口段存在但非有效端口：拒绝（避免把 "host:xxx" 当主机名）
        var host = hostPort
        var port: UInt16?
        if !hostPort.hasPrefix("["),
           let colon = hostPort.lastIndex(of: ":") {
            let maybePort = String(hostPort[hostPort.index(after: colon)...])
            if let p = UInt16(maybePort) {
                port = p
                host = String(hostPort[..<colon])
            } else {
                return nil
            }
        }

        guard !host.isEmpty else { return nil }
        return Target(host: host, port: port, username: username)
    }
}
