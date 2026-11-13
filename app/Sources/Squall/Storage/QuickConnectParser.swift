import Foundation

/// 快速连接解析（对齐参考实现 parse-quick-connect 行为：host / user@host / host:port / user@host:port / ssh://…）
/// 原与 SSH Config 解析同处一个文件，随 config 分组移除而独立成文件（2026-11-13）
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
