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
struct SessionConfigSwift: Codable {
    var kind: String
    var command: String?
    var args: [String] = []
    var cols: UInt16 = 80
    var rows: UInt16 = 24

    static func local(shell: String? = nil) -> SessionConfigSwift {
        let sh = shell ?? UserDefaults.standard.string(forKey: "execMac") ?? "/bin/zsh"
        return SessionConfigSwift(kind: "local", command: sh)
    }
}
