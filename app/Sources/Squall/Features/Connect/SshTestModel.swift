import CoreFoundation
import Foundation

// MARK: - SSH 连接测试（2.2.0）：纯 Swift 模型、解析、装配与诊断展示

/// 测试连接读取已存凭据的结果：保留“仍在加载 / 确认无值 / 读取失败”的区别。
/// 正式连接继续走 `BookmarkStore.password(for:)`，不受该状态影响。
enum TestCredentialRead: Equatable, Sendable {
    case loaded(String)
    case missing
    case loading
    case failed(code: Int32)

    var loadedValue: String? {
        if case .loaded(let value) = self { return value }
        return nil
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

/// 书签的测试装配快照（不含凭据原文，可安全跨隔离域传递）。
struct SshTestHostRecord: Equatable, Sendable {
    let id: UUID
    let host: String
    let port: UInt16?
    let username: String
    let authKind: String
    let keyPath: String?
    let hops: String?
    let proxy: String?
}

/// 点击「测试连接」时固定的表单值。
struct SshTestDraftSnapshot: Equatable, Sendable {
    let draftID: UUID
    /// 当前草稿是否对应已保存书签（新建草稿也有独立 UUID，不能只靠空 ID 排除）
    let isExistingBookmark: Bool
    /// 载入草稿时的原始认证方式（保存比较与已存凭据归属）
    let originalAuthKind: String
    let host: String
    let portText: String
    let username: String
    let authKind: String
    let password: String
    let keyPath: String
    let passphrase: String
    let passwordEdited: Bool
    let passphraseEdited: Bool
    let hopSlots: [UUID?]
    let proxy: String?
    let keepaliveSeconds: Int?

    var normalizedAuthKind: String {
        authKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var normalizedOriginalAuthKind: String {
        originalAuthKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 目标当前认证方式是否仍需读取已存凭据：
    /// 仅“编辑已有书签 + 认证方式未切换 + 该方式的输入未被用户编辑/清空”成立。
    var targetUsesStoredCredential: Bool {
        guard isExistingBookmark, normalizedAuthKind == normalizedOriginalAuthKind else { return false }
        switch normalizedAuthKind {
        case "password": return !passwordEdited
        case "key": return !passphraseEdited
        default: return false
        }
    }
}

/// 点击测试时固定的相关设置（超时、代理开关、终端类型）。
struct SshTestSettingsSnapshot: Equatable, Sendable {
    let sshReadyTimeoutMs: UInt64
    let keepaliveIntervalMs: UInt64
    let keepaliveCountMax: UInt32
    let terminalType: String
    let enableGlobalProxy: Bool
    let defaultProxy: String
}

enum SshTestKeyReadResult: Equatable, Sendable {
    case content(String)
    case failure(reason: String)
}

struct SshTestKeyReadError: Error, Equatable, Sendable {
    /// 与事件 schema 的 key_reason 同值：empty/directory/notFound/permission/unreadable
    let reason: String
}

/// 与正式连接共用的私钥文件读取（~ 仅在读取时展开，保留原路径）。
enum SshTestKeyFileReader {
    static func read(path: String?, homeDirectory: String) throws -> String {
        guard let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SshTestKeyReadError(reason: "empty")
        }
        let file = path == "~" || path.hasPrefix("~/") ? homeDirectory + String(path.dropFirst()) : path
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: file, isDirectory: &isDirectory), isDirectory.boolValue {
            throw SshTestKeyReadError(reason: "directory")
        }
        do {
            return try String(contentsOfFile: file, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            throw SshTestKeyReadError(reason: "notFound")
        } catch CocoaError.fileReadNoPermission {
            throw SshTestKeyReadError(reason: "permission")
        } catch {
            throw SshTestKeyReadError(reason: "unreadable")
        }
    }
}

// MARK: - 安全解析工具

enum SshTestJSON {
    static func int(_ any: Any?) -> Int? {
        guard let number = any as? NSNumber, !isBoolean(number) else { return nil }
        return Int(exactly: number.int64Value)
    }

    static func uint64(_ any: Any?) -> UInt64? {
        guard let number = any as? NSNumber, !isBoolean(number) else { return nil }
        let signed = number.int64Value
        return signed > 0 ? UInt64(signed) : nil
    }

    static func bool(_ any: Any?) -> Bool? {
        guard let number = any as? NSNumber, isBoolean(number) else { return nil }
        return number.boolValue
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// 清除控制字符并压缩空白；空字符串返回 nil。所有来自核心/远端/输入的展示字段都经此清洗。
    /// 去除 ANSI 转义序列（CSI/OSC 等），避免 ESC 被清除后残留控制序列参数。
    private static func stripEscapeSequences(_ raw: String) -> String {
        let scalars = Array(raw.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            if scalar.value == 0x1b || scalar.value == 0x9b {
                i += 1
                let isCSI = scalar.value == 0x9b || (i < scalars.count && scalars[i].value == 0x5b)
                if isCSI {
                    if scalar.value == 0x1b { i += 1 }
                    while i < scalars.count {
                        let value = scalars[i].value
                        i += 1
                        if (0x40...0x7e).contains(value) { break }
                    }
                } else if i < scalars.count, scalars[i].value == 0x5d {
                    i += 1
                    while i < scalars.count {
                        let value = scalars[i].value
                        if value == 0x07 {
                            i += 1
                            break
                        }
                        if value == 0x1b, i + 1 < scalars.count, scalars[i + 1].value == 0x5c {
                            i += 2
                            break
                        }
                        i += 1
                    }
                } else if i < scalars.count {
                    i += 1
                }
                continue
            }
            out.append(scalar)
            i += 1
        }
        return String(out)
    }

    /// 清除控制字符并压缩空白；空字符串返回 nil。所有来自核心/远端/输入的展示字段都经此清洗。
    static func sanitizeInline(_ raw: String, maxLength: Int = 256) -> String? {
        guard !raw.isEmpty else { return nil }
        let cleaned = stripEscapeSequences(raw)
        guard !cleaned.isEmpty else { return nil }
        let separators = CharacterSet.controlCharacters
            .union(.newlines)
            .union(.whitespaces)
        let parts = cleaned.components(separatedBy: separators).filter { !$0.isEmpty }
        let joined = parts.joined(separator: " ")
        guard !joined.isEmpty, maxLength > 0 else { return nil }
        return joined.count > maxLength ? String(joined.prefix(maxLength)) : joined
    }

    static func token(_ raw: String?, maxLength: Int = 64) -> String? {
        guard let raw else { return nil }
        return sanitizeInline(raw, maxLength: maxLength)?.lowercased()
    }

    static func validPort(_ port: UInt16?) -> UInt16? {
        guard let port, port >= 1 else { return nil }
        return port
    }

    static func validPort(_ value: Int?) -> UInt16? {
        guard let value, (1...65535).contains(value) else { return nil }
        return UInt16(value)
    }

    static func parseNode(_ dict: [String: Any]) -> SshTestNode {
        let role = (dict["role"] as? String).flatMap { token($0, maxLength: 32) }
        let hopIndex = int(dict["hop_index"]).flatMap { $0 >= 1 ? $0 : nil }
        let host = (dict["host"] as? String).flatMap { sanitizeInline($0, maxLength: 255) }
        let port = validPort(int(dict["port"]))
        let stage = (dict["stage"] as? String).flatMap { token($0, maxLength: 32) }
        return SshTestNode(role: role, hopIndex: hopIndex, host: host, port: port, stage: stage)
    }
}

// MARK: - 节点 / 进度 / 提示 / 诊断模型

struct SshTestNode: Equatable, Sendable {
    var role: String?
    var hopIndex: Int?
    var host: String?
    var port: UInt16?
    var stage: String?
}

struct SshTestProgress: Equatable, Sendable {
    let requestId: String
    let node: SshTestNode

    static func parse(_ payload: [String: Any]) -> SshTestProgress? {
        guard let requestId = payload["request_id"] as? String, !requestId.isEmpty else { return nil }
        let node = SshTestJSON.parseNode(payload)
        guard let stage = node.stage, !stage.isEmpty else { return nil }
        return SshTestProgress(requestId: requestId, node: node)
    }
}

struct SshTestHostKeyPrompt: Equatable, Sendable {
    let requestId: String
    let promptId: UInt64
    let role: String?
    let hopIndex: Int?
    let host: String
    let port: UInt16?
    let keyType: String
    let fingerprint: String
    let knownKind: String

    static func parse(_ payload: [String: Any]) -> SshTestHostKeyPrompt? {
        guard let requestId = payload["request_id"] as? String, !requestId.isEmpty,
              let promptId = SshTestJSON.uint64(payload["prompt_id"]),
              let hostRaw = payload["host"] as? String,
              let host = SshTestJSON.sanitizeInline(hostRaw, maxLength: 255),
              let fingerprintRaw = payload["fingerprint"] as? String,
              let fingerprint = SshTestJSON.sanitizeInline(fingerprintRaw, maxLength: 512)
        else { return nil }
        let node = SshTestJSON.parseNode(payload)
        let port = node.port ?? SshTestJSON.validPort(SshTestJSON.int(payload["port"]))
        let keyType = (payload["key_type"] as? String)
            .flatMap { SshTestJSON.sanitizeInline($0, maxLength: 64) } ?? ""
        let knownRaw = (payload["known_kind"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "unknown"
        let knownKind = ["unknown", "changed", "conflict"].contains(knownRaw) ? knownRaw : "unknown"
        return SshTestHostKeyPrompt(
            requestId: requestId, promptId: promptId,
            role: node.role, hopIndex: node.hopIndex,
            host: node.host ?? host, port: port,
            keyType: keyType, fingerprint: fingerprint, knownKind: knownKind)
    }
}

struct SshTestAuthPromptItem: Equatable, Sendable {
    let prompt: String
    let echo: Bool
}

struct SshTestAuthPrompt: Equatable, Sendable {
    let requestId: String
    let promptId: UInt64
    let role: String?
    let hopIndex: Int?
    let host: String?
    let port: UInt16?
    let name: String
    let instruction: String
    let items: [SshTestAuthPromptItem]

    static func parse(_ payload: [String: Any]) -> SshTestAuthPrompt? {
        guard let requestId = payload["request_id"] as? String, !requestId.isEmpty,
              let promptId = SshTestJSON.uint64(payload["prompt_id"]),
              let rawPrompts = payload["prompts"] as? [[String: Any]]
        else { return nil }
        let items = rawPrompts.map { item -> SshTestAuthPromptItem in
            let prompt = (item["prompt"] as? String)
                .flatMap { SshTestJSON.sanitizeInline($0, maxLength: 300) } ?? ""
            let echo = SshTestJSON.bool(item["echo"]) ?? false
            return SshTestAuthPromptItem(prompt: prompt, echo: echo)
        }
        let node = SshTestJSON.parseNode(payload)
        let name = (payload["name"] as? String)
            .flatMap { SshTestJSON.sanitizeInline($0, maxLength: 200) } ?? ""
        let instruction = (payload["instruction"] as? String)
            .flatMap { SshTestJSON.sanitizeInline($0, maxLength: 500) } ?? ""
        return SshTestAuthPrompt(
            requestId: requestId, promptId: promptId,
            role: node.role, hopIndex: node.hopIndex, host: node.host, port: node.port,
            name: name, instruction: instruction, items: items)
    }
}

/// 本地装配/校验可细分的失败原因（核心诊断的 `local` 为 nil）。
enum SshTestLocalFailure: Equatable, Sendable, Error {
    case missingHost
    case invalidPort
    case invalidHopRef(index: Int)
    case hopCycle(index: Int)
    case credentialRead(role: String, hopIndex: Int?, code: Int32)
    case keyRead(role: String, hopIndex: Int?, reason: String)
}

/// 与 common/events.schema.json `ssh_diagnostic` 对齐的共享诊断模型。
struct SshTestDiagnostic: Equatable, Sendable, Error {
    var code: Int32
    var kind: String
    var role: String?
    var hopIndex: Int?
    var host: String?
    var port: UInt16?
    var stage: String?
    var authMethod: String?
    var agentReason: String?
    var keyReason: String?
    var knownKind: String?
    var rejected: Bool?
    var detail: String?
    var local: SshTestLocalFailure?

    init(code: Int32, kind: String, role: String? = nil, hopIndex: Int? = nil,
         host: String? = nil, port: UInt16? = nil, stage: String? = nil,
         authMethod: String? = nil, agentReason: String? = nil, keyReason: String? = nil,
         knownKind: String? = nil, rejected: Bool? = nil, detail: String? = nil,
         local: SshTestLocalFailure? = nil) {
        self.code = code
        self.kind = kind
        self.role = role
        self.hopIndex = hopIndex
        self.host = host
        self.port = port
        self.stage = stage
        self.authMethod = authMethod
        self.agentReason = agentReason
        self.keyReason = keyReason
        self.knownKind = knownKind
        self.rejected = rejected
        self.detail = detail
        self.local = local
    }

    /// 解析 `diagnostic` 对象；旧事件无该字段 / 结构不可识别时返回 nil，调用方保留原提示。
    static func parse(_ raw: Any?) -> SshTestDiagnostic? {
        guard let dict = raw as? [String: Any] else { return nil }
        guard dict["code"] != nil || dict["kind"] != nil || dict["stage"] != nil else { return nil }
        let node = SshTestJSON.parseNode(dict)
        let code = SshTestJSON.int(dict["code"]).map { Int32(clamping: $0) } ?? 0
        let kind = SshTestJSON.token(dict["kind"] as? String, maxLength: 64) ?? "other"
        let authMethod = (dict["auth_method"] as? String).flatMap {
            SshTestJSON.sanitizeInline($0, maxLength: 32)
        }
        let agentReason = SshTestJSON.token(dict["agent_reason"] as? String, maxLength: 32)
        let keyReasonRaw = SshTestJSON.token(dict["key_reason"] as? String, maxLength: 32)
        let keyReason = keyReasonRaw == "notfound" ? "notFound" : keyReasonRaw
        let knownKind = SshTestJSON.token(dict["known_kind"] as? String, maxLength: 32)
        let rejected = SshTestJSON.bool(dict["rejected"])
        let detail = (dict["detail"] as? String).flatMap {
            SshTestJSON.sanitizeInline($0, maxLength: 500)
        }
        return SshTestDiagnostic(
            code: code, kind: kind,
            role: node.role, hopIndex: node.hopIndex, host: node.host, port: node.port,
            stage: node.stage, authMethod: authMethod, agentReason: agentReason,
            keyReason: keyReason, knownKind: knownKind, rejected: rejected,
            detail: detail, local: nil)
    }

    static func localMissingHost() -> SshTestDiagnostic {
        SshTestDiagnostic(code: 1001, kind: "invalid_config", role: "target", hopIndex: nil,
                          host: nil, port: nil, stage: "config", local: .missingHost)
    }

    static func localInvalidPort(host: String?) -> SshTestDiagnostic {
        let cleanHost = host.flatMap { SshTestJSON.sanitizeInline($0, maxLength: 255) }
        return SshTestDiagnostic(code: 1001, kind: "invalid_config", role: "target", hopIndex: nil,
                                 host: cleanHost, port: nil, stage: "config", local: .invalidPort)
    }

    static func local(failure: SshTestLocalFailure) -> SshTestDiagnostic {
        switch failure {
        case .missingHost:
            return .localMissingHost()
        case .invalidPort:
            return .localInvalidPort(host: nil)
        case .invalidHopRef(let index):
            let safeIndex = max(1, index)
            return SshTestDiagnostic(code: 1002, kind: "invalid_config", role: "hop", hopIndex: safeIndex,
                                     stage: "config", local: .invalidHopRef(index: safeIndex))
        case .hopCycle(let index):
            let safeIndex = max(1, index)
            return SshTestDiagnostic(code: 1002, kind: "invalid_config", role: "hop", hopIndex: safeIndex,
                                     stage: "config", local: .hopCycle(index: safeIndex))
        case .credentialRead(let role, let hopIndex, let code):
            return SshTestDiagnostic(code: code, kind: "credential_read", role: role, hopIndex: hopIndex,
                                     stage: "config",
                                     local: .credentialRead(role: role, hopIndex: hopIndex, code: code))
        case .keyRead(let role, let hopIndex, let reason):
            return SshTestDiagnostic(code: 6002, kind: "key_read", role: role, hopIndex: hopIndex,
                                     stage: "config", keyReason: reason,
                                     local: .keyRead(role: role, hopIndex: hopIndex, reason: reason))
        }
    }

    static func localCredential(role: String, hopIndex: Int?, code: Int32,
                                host: String?, port: UInt16?) -> SshTestDiagnostic {
        SshTestDiagnostic(
            code: code, kind: "credential_read", role: role, hopIndex: hopIndex,
            host: host.flatMap { SshTestJSON.sanitizeInline($0, maxLength: 255) },
            port: SshTestJSON.validPort(port), stage: "config",
            local: .credentialRead(role: role, hopIndex: hopIndex, code: code))
    }

    static func localKeyRead(role: String, hopIndex: Int?, reason: String,
                             host: String?, port: UInt16?) -> SshTestDiagnostic {
        SshTestDiagnostic(
            code: 6002, kind: "key_read", role: role, hopIndex: hopIndex,
            host: host.flatMap { SshTestJSON.sanitizeInline($0, maxLength: 255) },
            port: SshTestJSON.validPort(port), stage: "config", keyReason: reason,
            local: .keyRead(role: role, hopIndex: hopIndex, reason: reason))
    }

    /// 测试接口同步返回失败（如 1001/1002）时构造安全失败模型。
    static func localStartFailure(code: Int32, host: String?, port: UInt16?) -> SshTestDiagnostic {
        let kind = (code == 1001 || code == 1002) ? "invalid_config" : "other"
        return SshTestDiagnostic(
            code: code, kind: kind, role: "target", hopIndex: nil,
            host: host.flatMap { SshTestJSON.sanitizeInline($0, maxLength: 255) },
            port: SshTestJSON.validPort(port), stage: "config")
    }

    /// 结果缺少可识别诊断时的保守兜底，不伪造节点与阶段。
    static func genericResultFailure() -> SshTestDiagnostic {
        SshTestDiagnostic(code: 0, kind: "other")
    }
}

// MARK: - 测试配置装配

enum SshTestPlanner {
    static func normalizedAuthKind(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func parsePort(_ text: String) -> UInt16? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 22 }
        guard trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(trimmed), (1...65535).contains(value) else { return nil }
        return UInt16(value)
    }

    /// 与 Mac 正式连接一致的跳板展开顺序：子引用先展开，再是引用书签本身；
    /// 空槽忽略；全局不去重（保留同层重复与跨分支共享）；失效引用与当前递归路径成环阻止拨号。
    static func expandHops(rawSlots: [UUID?], targetID: UUID,
                           records: [SshTestHostRecord]) throws -> [SshTestHostRecord] {
        var map: [UUID: SshTestHostRecord] = [:]
        for record in records where map[record.id] == nil {
            map[record.id] = record
        }
        var expanded: [SshTestHostRecord] = []

        func decodeSlots(_ json: String?) -> [UUID?] {
            guard let json, let data = json.data(using: .utf8),
                  let ids = try? JSONDecoder().decode([UUID].self, from: data) else { return [] }
            return ids
        }

        func visit(_ slots: [UUID?], path: Set<UUID>) throws {
            for slot in slots {
                guard let id = slot else { continue }
                let nextIndex = expanded.count + 1
                guard let ref = map[id] else {
                    throw SshTestLocalFailure.invalidHopRef(index: nextIndex)
                }
                guard !path.contains(id) else {
                    throw SshTestLocalFailure.hopCycle(index: nextIndex)
                }
                let nested = decodeSlots(ref.hops)
                if !nested.isEmpty {
                    try visit(nested, path: path.union([id]))
                }
                expanded.append(ref)
            }
        }

        try visit(rawSlots, path: [targetID])
        return expanded
    }

    static func makePlan(draft: SshTestDraftSnapshot,
                         records: [SshTestHostRecord],
                         settings: SshTestSettingsSnapshot) -> Result<SshTestPlan, SshTestDiagnostic> {
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return .failure(.localMissingHost()) }
        guard let port = parsePort(draft.portText) else {
            return .failure(.localInvalidPort(host: host))
        }
        let hops: [SshTestHostRecord]
        do {
            hops = try expandHops(rawSlots: draft.hopSlots, targetID: draft.draftID, records: records)
        } catch let failure as SshTestLocalFailure {
            return .failure(.local(failure: failure))
        } catch {
            return .failure(.local(failure: .invalidHopRef(index: 1)))
        }
        let proxy: String?
        if let value = draft.proxy, !value.isEmpty, settings.enableGlobalProxy {
            proxy = value
        } else if settings.enableGlobalProxy, !settings.defaultProxy.isEmpty {
            proxy = settings.defaultProxy
        } else {
            proxy = nil
        }
        return .success(SshTestPlan(
            draft: draft, settings: settings,
            targetHost: host, targetPort: port,
            targetUsername: draft.username.trimmingCharacters(in: .whitespacesAndNewlines),
            hops: hops, targetProxy: proxy, keepaliveSeconds: draft.keepaliveSeconds))
    }

    static func resolve(plan: SshTestPlan,
                        inputs: SshTestCredentialInputs) -> SshTestPrepareOutcome {
        var hopConfigs: [SessionConfigSwift.SshHopSwift] = []
        for (offset, hop) in plan.hops.enumerated() {
            let hopIndex = offset + 1
            let kind = normalizedAuthKind(hop.authKind)
            let auth: SessionConfigSwift.SshAuthSwift
            switch kind {
            case "agent":
                auth = .agent
            case "key":
                let state = inputs.hopCredentials[hop.id] ?? .missing
                switch state {
                case .loading:
                    return .waitingCredential
                case .failed(let code):
                    return .failure(.localCredential(
                        role: "hop", hopIndex: hopIndex, code: code,
                        host: hop.host, port: hop.port ?? 22))
                case .loaded, .missing:
                    break
                }
                let keyContent: String
                switch inputs.hopKeys[hop.id] ?? .failure(reason: "notFound") {
                case .content(let content):
                    keyContent = content
                case .failure(let reason):
                    return .failure(.localKeyRead(
                        role: "hop", hopIndex: hopIndex, reason: reason,
                        host: hop.host, port: hop.port ?? 22))
                }
                let phrase: String? = {
                    if case .loaded(let value) = state, !value.isEmpty { return value }
                    return nil
                }()
                auth = .key(privateKey: keyContent, passphrase: phrase)
            default:
                let state = inputs.hopCredentials[hop.id] ?? .missing
                switch state {
                case .loading:
                    return .waitingCredential
                case .failed(let code):
                    return .failure(.localCredential(
                        role: "hop", hopIndex: hopIndex, code: code,
                        host: hop.host, port: hop.port ?? 22))
                case .loaded(let value):
                    auth = .password(value)
                case .missing:
                    auth = .password("")
                }
            }
            hopConfigs.append(SessionConfigSwift.SshHopSwift(
                host: hop.host, port: hop.port, username: hop.username,
                auth: auth, knownHostsPath: nil))
        }

        let targetKind = normalizedAuthKind(plan.draft.authKind)
        let targetAuth: SessionConfigSwift.SshAuthSwift
        switch targetKind {
        case "agent":
            targetAuth = .agent
        case "key":
            var phrase = plan.draft.passphrase
            if plan.draft.targetUsesStoredCredential {
                switch inputs.targetCredential {
                case .loading:
                    return .waitingCredential
                case .failed(let code):
                    return .failure(.localCredential(
                        role: "target", hopIndex: nil, code: code,
                        host: plan.targetHost, port: plan.targetPort))
                case .loaded(let value):
                    phrase = value
                case .missing:
                    phrase = ""
                }
            }
            let keyContent: String
            switch inputs.targetKey ?? .failure(reason: "notFound") {
            case .content(let content):
                keyContent = content
            case .failure(let reason):
                return .failure(.localKeyRead(
                    role: "target", hopIndex: nil, reason: reason,
                    host: plan.targetHost, port: plan.targetPort))
            }
            targetAuth = .key(privateKey: keyContent, passphrase: phrase.isEmpty ? nil : phrase)
        default:
            var password = plan.draft.password
            if plan.draft.targetUsesStoredCredential {
                switch inputs.targetCredential {
                case .loading:
                    return .waitingCredential
                case .failed(let code):
                    return .failure(.localCredential(
                        role: "target", hopIndex: nil, code: code,
                        host: plan.targetHost, port: plan.targetPort))
                case .loaded(let value):
                    password = value
                case .missing:
                    password = ""
                }
            }
            targetAuth = .password(password)
        }

        var ssh = SessionConfigSwift.SshParamsSwift(
            host: plan.targetHost, port: plan.targetPort, username: plan.targetUsername,
            auth: targetAuth, knownHostsPath: nil)
        ssh.hops = hopConfigs.isEmpty ? nil : hopConfigs
        ssh.proxy = plan.targetProxy
        ssh.term = plan.settings.terminalType
        var config = SessionConfigSwift(kind: "ssh", command: nil, ssh: ssh)
        config.sshReadyTimeout = plan.settings.sshReadyTimeoutMs
        config.keepaliveIntervalMs = plan.settings.keepaliveIntervalMs
        config.keepaliveCountMax = plan.settings.keepaliveCountMax
        if let seconds = plan.keepaliveSeconds, seconds > 0 {
            config.keepaliveIntervalMs = UInt64(seconds) * 1000
        }
        return .ready(config)
    }
}

struct SshTestPlan: Equatable, Sendable {
    let draft: SshTestDraftSnapshot
    let settings: SshTestSettingsSnapshot
    let targetHost: String
    let targetPort: UInt16
    let targetUsername: String
    let hops: [SshTestHostRecord]
    let targetProxy: String?
    let keepaliveSeconds: Int?
}

struct SshTestCredentialInputs: Equatable, Sendable {
    let targetCredential: TestCredentialRead
    let hopCredentials: [UUID: TestCredentialRead]
    let targetKey: SshTestKeyReadResult?
    let hopKeys: [UUID: SshTestKeyReadResult]
}

enum SshTestPrepareOutcome: Equatable {
    case waitingCredential
    case failure(SshTestDiagnostic)
    case ready(SessionConfigSwift)
}

// MARK: - 诊断与提示文案（中英双语，统一安全展示）

struct SshTestDiagnosticText: Equatable, Sendable {
    let title: String
    let node: String?
    let stage: String?
    let nodeStage: String?
    let reason: String
    let suggestion: String
    let detail: String?
    let copyText: String
}

enum SshTestDiagnosticFormatter {
    private static let knownStages: [(key: String, locKey: String)] = [
        ("config", "ssh.test.stage.config"),
        ("resolve", "ssh.test.stage.resolve"),
        ("connect", "ssh.test.stage.connect"),
        ("proxy", "ssh.test.stage.proxy"),
        ("forward", "ssh.test.stage.forward"),
        ("handshake", "ssh.test.stage.handshake"),
        ("host_key", "ssh.test.stage.host_key"),
        ("auth", "ssh.test.stage.auth"),
        ("channel", "ssh.test.stage.channel"),
        ("pty", "ssh.test.stage.pty"),
        ("shell", "ssh.test.stage.shell"),
    ]

    static func stageLabel(_ stage: String?) -> String? {
        guard let normalized = SshTestJSON.token(stage, maxLength: 32),
              let found = knownStages.first(where: { $0.key == normalized }) else { return nil }
        return L10n.t(found.locKey)
    }

    static func hostPortText(host: String?, port: UInt16?) -> String? {
        let cleanHost = host.flatMap { SshTestJSON.sanitizeInline($0, maxLength: 255) }
        let cleanPort = SshTestJSON.validPort(port)
        switch (cleanHost, cleanPort) {
        case let (h?, p?):
            return "\(h):\(p)"
        case let (h?, nil):
            return h
        case let (nil, p?):
            return "\(p)"
        default:
            return nil
        }
    }

    static func nodeLabel(role: String?, hopIndex: Int?, host: String?, port: UInt16?) -> String? {
        let address = hostPortText(host: host, port: port)
        switch SshTestJSON.token(role, maxLength: 32) {
        case "target":
            let base = L10n.t("ssh.test.node.target")
            return address.map { "\(base) \($0)" } ?? base
        case "hop":
            let base: String
            if let index = hopIndex, index >= 1 {
                base = L10n.t("ssh.test.node.hopN", "\(index)")
            } else {
                base = L10n.t("ssh.test.node.hop")
            }
            return address.map { "\(base) \($0)" } ?? base
        case "proxy":
            let base = L10n.t("ssh.test.node.proxy")
            return address.map { "\(base) \($0)" } ?? base
        default:
            return address
        }
    }

    private static func combinedNodeStage(node: String?, stage: String?) -> String? {
        switch (node, stage) {
        case let (n?, s?):
            return L10n.t("ssh.test.nodeStage", n, s)
        case let (n?, nil):
            return n
        case let (nil, s?):
            return s
        default:
            return nil
        }
    }

    static func progressText(_ progress: SshTestProgress) -> String {
        let node = nodeLabel(role: progress.node.role, hopIndex: progress.node.hopIndex,
                             host: progress.node.host, port: progress.node.port)
        let stage = stageLabel(progress.node.stage)
        return combinedNodeStage(node: node, stage: stage) ?? L10n.t("ssh.test.connecting")
    }

    static func hostKeyHostLabel(_ prompt: SshTestHostKeyPrompt) -> String {
        if let label = nodeLabel(role: prompt.role, hopIndex: prompt.hopIndex,
                                 host: prompt.host, port: prompt.port) {
            return label
        }
        if let address = hostPortText(host: prompt.host, port: prompt.port) { return address }
        return SshTestJSON.sanitizeInline(prompt.host, maxLength: 255) ?? ""
    }

    static func hostKeyWarning(_ prompt: SshTestHostKeyPrompt) -> String {
        let host = hostPortText(host: prompt.host, port: prompt.port)
            ?? SshTestJSON.sanitizeInline(prompt.host, maxLength: 255) ?? ""
        switch prompt.knownKind.lowercased() {
        case "changed":
            return L10n.t("ssh.test.hostkey.changed", host)
        case "conflict":
            return L10n.t("ssh.test.hostkey.conflict", host)
        default:
            return L10n.t("ssh.test.hostkey.unknown", host)
        }
    }

    static func promptHostText(role: String?, hopIndex: Int?, host: String?, port: UInt16?) -> String? {
        nodeLabel(role: role, hopIndex: hopIndex, host: host, port: port)
    }

    private static func credentialReasonSuggestion(role: String?, hopIndex: Int?) -> (reason: String, suggestion: String) {
        if SshTestJSON.token(role, maxLength: 32) == "hop" {
            if let index = hopIndex, index >= 1 {
                let value = "\(index)"
                return (L10n.t("ssh.test.reason.credentialRead.hop", value),
                        L10n.t("ssh.test.suggestion.credentialRead.hop", value))
            }
            return (L10n.t("ssh.test.reason.credentialRead.hopGeneric"),
                    L10n.t("ssh.test.suggestion.credentialRead.hopGeneric"))
        }
        return (L10n.t("ssh.test.reason.credentialRead.target"),
                L10n.t("ssh.test.suggestion.credentialRead.target"))
    }

    private static func keyReadSuggestion(reason: String?, role: String?, hopIndex: Int?) -> String {
        let noun: String
        if SshTestJSON.token(role, maxLength: 32) == "hop" {
            if let index = hopIndex, index >= 1 {
                noun = L10n.t("ssh.test.hopN", "\(index)")
            } else {
                noun = L10n.t("ssh.keyError.jump")
            }
        } else {
            noun = L10n.t("ssh.keyError.target")
        }
        switch (reason ?? "").lowercased() {
        case "empty":
            return L10n.t("ssh.keyError.empty", noun)
        case "directory":
            return L10n.t("ssh.keyError.directory", noun)
        case "notfound", "missing":
            return L10n.t("ssh.keyError.missing", noun)
        case "permission":
            return L10n.t("ssh.keyError.permission", noun)
        case "unreadable":
            return L10n.t("ssh.keyError.unreadable", noun)
        default:
            return L10n.t("ssh.test.suggestion.keyRead")
        }
    }

    private static func reasonAndSuggestion(_ diagnostic: SshTestDiagnostic) -> (reason: String, suggestion: String) {
        if let local = diagnostic.local {
            switch local {
            case .missingHost:
                return (L10n.t("ssh.test.reason.invalidConfig"),
                        L10n.t("ssh.test.suggestion.missingHost"))
            case .invalidPort:
                return (L10n.t("ssh.test.reason.invalidConfig"),
                        L10n.t("ssh.test.suggestion.invalidPort"))
            case .invalidHopRef(let index):
                return (L10n.t("ssh.test.reason.invalidConfig"),
                        L10n.t("ssh.test.suggestion.invalidHop", "\(max(1, index))"))
            case .hopCycle(let index):
                return (L10n.t("ssh.test.reason.invalidConfig"),
                        L10n.t("ssh.test.suggestion.hopCycle", "\(max(1, index))"))
            case .credentialRead(let role, let hopIndex, _):
                return credentialReasonSuggestion(role: role, hopIndex: hopIndex)
            case .keyRead(let role, let hopIndex, let reason):
                return (L10n.t("ssh.test.reason.keyRead"),
                        keyReadSuggestion(reason: reason, role: role, hopIndex: hopIndex))
            }
        }

        switch diagnostic.kind.lowercased() {
        case "invalid_config":
            return (L10n.t("ssh.test.reason.invalidConfig"),
                    L10n.t("ssh.test.suggestion.invalidConfig"))
        case "key_read":
            return (L10n.t("ssh.test.reason.keyRead"),
                    keyReadSuggestion(reason: diagnostic.keyReason, role: diagnostic.role,
                                      hopIndex: diagnostic.hopIndex))
        case "credential_read":
            return credentialReasonSuggestion(role: diagnostic.role, hopIndex: diagnostic.hopIndex)
        case "dns":
            return (L10n.t("ssh.test.reason.dns"), L10n.t("ssh.test.suggestion.dns"))
        case "refused":
            return (L10n.t("ssh.test.reason.refused"), L10n.t("ssh.test.suggestion.refused"))
        case "unreachable":
            return (L10n.t("ssh.test.reason.unreachable"), L10n.t("ssh.test.suggestion.unreachable"))
        case "timeout":
            let reason: String
            if let stage = stageLabel(diagnostic.stage) {
                reason = L10n.t("ssh.test.reason.timeout", stage)
            } else {
                reason = L10n.t("ssh.test.reason.timeout.generic")
            }
            return (reason, L10n.t("ssh.test.suggestion.timeout"))
        case "proxy":
            return (L10n.t("ssh.test.reason.proxy"), L10n.t("ssh.test.suggestion.proxy"))
        case "forward":
            return (L10n.t("ssh.test.reason.forward"), L10n.t("ssh.test.suggestion.forward"))
        case "key_exchange":
            return (L10n.t("ssh.test.reason.keyExchange"), L10n.t("ssh.test.suggestion.keyExchange"))
        case "handshake":
            return (L10n.t("ssh.test.reason.handshake"), L10n.t("ssh.test.suggestion.handshake"))
        case "host_key":
            var reason = L10n.t("ssh.test.reason.hostKey")
            switch (diagnostic.knownKind ?? "").lowercased() {
            case "changed":
                reason = L10n.t("ssh.test.reason.hostKey.changed")
            case "conflict":
                reason = L10n.t("ssh.test.reason.hostKey.conflict")
            default:
                break
            }
            if diagnostic.rejected == true {
                reason = L10n.t("ssh.test.reason.hostKey.rejectedWith", reason)
            }
            return (reason, L10n.t("ssh.test.suggestion.hostKey"))
        case "auth_rejected":
            return (L10n.t("ssh.test.reason.authRejected"), L10n.t("ssh.test.suggestion.authRejected"))
        case "agent":
            let key: String
            switch (diagnostic.agentReason ?? "").lowercased() {
            case "unavailable": key = "unavailable"
            case "enumeration": key = "enumeration"
            case "no_identity": key = "noIdentity"
            case "sign_failed": key = "signFailed"
            default: key = ""
            }
            if key.isEmpty {
                return (L10n.t("ssh.test.reason.agent"), L10n.t("ssh.test.suggestion.agent"))
            }
            return (L10n.t("ssh.test.reason.agent.\(key)"),
                    L10n.t("ssh.test.suggestion.agent.\(key)"))
        case "rsa_sha2":
            return (L10n.t("ssh.test.reason.rsaSha2"), L10n.t("ssh.test.suggestion.rsaSha2"))
        case "auth_failed":
            return (L10n.t("ssh.test.reason.authFailed"), L10n.t("ssh.test.suggestion.authFailed"))
        case "key_format":
            return (L10n.t("ssh.error.keyUnsupported"), L10n.t("ssh.test.suggestion.keyFormat"))
        case "key_passphrase_required":
            return (L10n.t("ssh.error.keyPassphraseRequired"),
                    L10n.t("ssh.test.suggestion.keyPassphraseRequired"))
        case "key_decrypt":
            return (L10n.t("ssh.error.keyDecryptFailed"), L10n.t("ssh.test.suggestion.keyDecrypt"))
        default:
            return (L10n.t("ssh.test.reason.other"), L10n.t("ssh.test.suggestion.other"))
        }
    }

    static func text(for diagnostic: SshTestDiagnostic) -> SshTestDiagnosticText {
        let pair = reasonAndSuggestion(diagnostic)
        let reason = diagnostic.code != 0
            ? pair.reason + L10n.t("ssh.test.codeSuffix", "\(diagnostic.code)")
            : pair.reason
        let node = nodeLabel(role: diagnostic.role, hopIndex: diagnostic.hopIndex,
                             host: diagnostic.host, port: diagnostic.port)
        let stage = stageLabel(diagnostic.stage)
        let nodeStage = combinedNodeStage(node: node, stage: stage)
        let detail = diagnostic.detail.flatMap { SshTestJSON.sanitizeInline($0, maxLength: 500) }
        let title = L10n.t("ssh.test.failed.title")
        var lines: [String] = [title]
        if let node { lines.append(L10n.t("ssh.test.detail.node", node)) }
        if let stage { lines.append(L10n.t("ssh.test.detail.stage", stage)) }
        lines.append(L10n.t("ssh.test.detail.reason", reason))
        if !pair.suggestion.isEmpty {
            lines.append(L10n.t("ssh.test.detail.suggestion", pair.suggestion))
        }
        if let detail { lines.append(L10n.t("ssh.test.detail.detail", detail)) }
        return SshTestDiagnosticText(
            title: title, node: node, stage: stage, nodeStage: nodeStage,
            reason: reason, suggestion: pair.suggestion, detail: detail,
            copyText: lines.joined(separator: "\n"))
    }

    /// 正式连接（首连/重连）共用分类摘要；已知私钥/RSA 文案沿用原中文/英文提示。
    static func formalToast(for diagnostic: SshTestDiagnostic) -> String {
        let pair = reasonAndSuggestion(diagnostic)
        let kind = diagnostic.kind.lowercased()
        var reason = pair.reason
        let isKeyLike = ["key_format", "key_passphrase_required", "key_decrypt", "rsa_sha2"].contains(kind)
        if diagnostic.local == nil {
            switch kind {
            case "rsa_sha2":
                reason = L10n.t("ssh.error.rsaSha2")
            case "key_format":
                reason = L10n.t("ssh.error.keyUnsupported")
            case "key_passphrase_required":
                reason = L10n.t("ssh.error.keyPassphraseRequired")
            case "key_decrypt":
                reason = L10n.t("ssh.error.keyDecryptFailed")
            case "key_read":
                if !pair.suggestion.isEmpty { reason = pair.suggestion }
            default:
                break
            }
        }
        let keepPlainTarget = isKeyLike && diagnostic.role != "hop" && diagnostic.role != "proxy"
        if keepPlainTarget { return reason }
        let codeSuffix = diagnostic.code != 0
            ? L10n.t("ssh.test.codeSuffix", "\(diagnostic.code)") : ""
        let displayReason = reason + codeSuffix
        if let node = nodeLabel(role: diagnostic.role, hopIndex: diagnostic.hopIndex,
                                host: diagnostic.host, port: diagnostic.port) {
            return L10n.t("ssh.test.formalPrefix", node, displayReason)
        }
        return displayReason
    }
}
