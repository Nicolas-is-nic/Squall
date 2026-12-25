#if DEBUG
import Foundation
import GRDB
import XCTest
@testable import Squall

/// 2.2.0 SSH 连接测试与错误诊断：隔离的 Swift 专项用例（仅使用合成数据与临时目录）。
final class SshTestConnectionTests: XCTestCase {

    // MARK: - Helpers

    private let baseSettings = SshTestSettingsSnapshot(
        sshReadyTimeoutMs: 50000, keepaliveIntervalMs: 10000, keepaliveCountMax: 3,
        terminalType: "xterm-256color", enableGlobalProxy: false, defaultProxy: "")

    private func record(_ id: UUID, host: String, port: UInt16? = 22,
                        auth: String = "agent", keyPath: String? = nil,
                        hops: String? = nil, proxy: String? = nil) -> SshTestHostRecord {
        SshTestHostRecord(id: id, host: host, port: port, username: "u",
                          authKind: auth, keyPath: keyPath, hops: hops, proxy: proxy)
    }

    private func hopsJSON(_ ids: [UUID]) -> String {
        String(decoding: try! JSONEncoder().encode(ids), as: UTF8.self)
    }

    private func draft(id: UUID = UUID(), existing: Bool = false,
                       host: String = "target.example", port: String = "22",
                       user: String = "alice", kind: String = "password",
                       originalKind: String? = nil, password: String = "",
                       keyPath: String = "", passphrase: String = "",
                       passwordEdited: Bool = false, passphraseEdited: Bool = false,
                       hopSlots: [UUID?] = [], proxy: String? = nil,
                       keepalive: Int? = nil) -> SshTestDraftSnapshot {
        SshTestDraftSnapshot(
            draftID: id, isExistingBookmark: existing,
            originalAuthKind: originalKind ?? kind,
            host: host, portText: port, username: user, authKind: kind,
            password: password, keyPath: keyPath, passphrase: passphrase,
            passwordEdited: passwordEdited, passphraseEdited: passphraseEdited,
            hopSlots: hopSlots, proxy: proxy, keepaliveSeconds: keepalive)
    }

    private func resolveTarget(kind: String = "password", originalKind: String? = nil,
                               existing: Bool = true, password: String = "form-password",
                               passwordEdited: Bool = false, passphrase: String = "",
                               passphraseEdited: Bool = false, keyPath: String = "~/id",
                               targetCredential: TestCredentialRead = .loaded("stored-password"),
                               targetKey: SshTestKeyReadResult? = nil,
                               hopSlots: [UUID?] = [], records: [SshTestHostRecord] = [],
                               hopCredentials: [UUID: TestCredentialRead] = [:],
                               hopKeys: [UUID: SshTestKeyReadResult] = [:],
                               settings: SshTestSettingsSnapshot? = nil) -> SshTestPrepareOutcome? {
        let snapshot = draft(existing: existing, host: "target.example", kind: kind,
                             originalKind: originalKind ?? kind, password: password,
                             keyPath: keyPath, passphrase: passphrase,
                             passwordEdited: passwordEdited, passphraseEdited: passphraseEdited,
                             hopSlots: hopSlots)
        guard case .success(let plan) = SshTestPlanner.makePlan(
            draft: snapshot, records: records, settings: settings ?? baseSettings) else { return nil }
        return SshTestPlanner.resolve(
            plan: plan,
            inputs: SshTestCredentialInputs(
                targetCredential: targetCredential, hopCredentials: hopCredentials,
                targetKey: targetKey, hopKeys: hopKeys))
    }

    // MARK: - R04 跳板展开

    func testR04Mac跳板顺序保留同层重复与跨分支共享() throws {
        let a = UUID(), b = UUID(), c = UUID(), target = UUID()
        let records = [
            record(a, host: "A"),
            record(b, host: "B", hops: hopsJSON([a])),
            record(c, host: "C", hops: hopsJSON([a])),
        ]
        XCTAssertEqual(try SshTestPlanner.expandHops(rawSlots: [a, a], targetID: target, records: records).map(\.host),
                       ["A", "A"], "同层重复保留")
        XCTAssertEqual(try SshTestPlanner.expandHops(rawSlots: [b, c], targetID: target, records: records).map(\.host),
                       ["A", "B", "A", "C"], "不同分支共享跳板保留")
        XCTAssertEqual(try SshTestPlanner.expandHops(rawSlots: [nil, a, nil], targetID: target, records: records).map(\.host),
                       ["A"], "空槽忽略")
    }

    func testR04失效引用与递归循环阻止拨号并指出跳数() throws {
        let a = UUID(), b = UUID(), c = UUID(), target = UUID()
        let records = [record(a, host: "A"), record(b, host: "B"), record(c, host: "C")]
        let missing = UUID()

        guard case .failure(let dangling) = SshTestPlanner.makePlan(
            draft: draft(id: target, hopSlots: [a, missing]), records: records, settings: baseSettings)
        else { return XCTFail("失效引用应阻止测试") }
        XCTAssertEqual(dangling.kind, "invalid_config")
        XCTAssertEqual(dangling.code, 1002)
        XCTAssertEqual(dangling.local, .invalidHopRef(index: 2))
        XCTAssertEqual(dangling.role, "hop")
        XCTAssertEqual(dangling.hopIndex, 2)

        // B 引用 C、C 引用 B：当前递归路径成环
        let cycleB = UUID(), cycleC = UUID()
        let cycleRecords = [
            record(cycleB, host: "B", hops: hopsJSON([cycleC])),
            record(cycleC, host: "C", hops: hopsJSON([cycleB])),
        ]
        guard case .failure(let cycle) = SshTestPlanner.makePlan(
            draft: draft(id: target, hopSlots: [cycleB]), records: cycleRecords, settings: baseSettings)
        else { return XCTFail("循环引用应阻止测试") }
        XCTAssertEqual(cycle.kind, "invalid_config")
        XCTAssertEqual(cycle.code, 1002)
        if case .hopCycle(let index) = cycle.local {
            XCTAssertEqual(index, 1)
        } else {
            XCTFail("应为 hopCycle")
        }

        // 嵌套跳板引用失效，跳数按展开结果计算
        let nestedMissing = UUID()
        let nested = UUID()
        let nestedRecords = [
            record(a, host: "A"),
            record(nested, host: "Nested", hops: hopsJSON([nestedMissing])),
        ]
        guard case .failure(let nestedFailure) = SshTestPlanner.makePlan(
            draft: draft(id: target, hopSlots: [a, nested]), records: nestedRecords, settings: baseSettings)
        else { return XCTFail("嵌套失效引用应阻止测试") }
        XCTAssertEqual(nestedFailure.local, .invalidHopRef(index: 2))

        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")
        XCTAssertTrue(SshTestDiagnosticFormatter.text(for: cycle).suggestion.contains("循环"))
        XCTAssertTrue(SshTestDiagnosticFormatter.text(for: dangling).suggestion.contains("第 2 个跳板"))
        l10n.set("en")
        XCTAssertTrue(SshTestDiagnosticFormatter.text(for: cycle).suggestion.contains("cycle"))
        XCTAssertTrue(SshTestDiagnosticFormatter.text(for: dangling).suggestion.contains("hop 2"))
    }

    // MARK: - R01 / R02 配置与凭据

    func testR01端口校验与目标当前表单值及代理装配() throws {
        let targetID = UUID()
        let emptyPort = draft(id: targetID, host: " target.example ", port: "  ", user: " alice ",
                              password: " pa ss ")
        guard case .success(let plan) = SshTestPlanner.makePlan(
            draft: emptyPort, records: [], settings: baseSettings) else {
            return XCTFail("空端口按 22")
        }
        XCTAssertEqual(plan.targetPort, 22)
        XCTAssertEqual(plan.targetHost, "target.example")
        XCTAssertEqual(plan.targetUsername, "alice")

        let outcome = SshTestPlanner.resolve(
            plan: plan,
            inputs: SshTestCredentialInputs(targetCredential: .missing, hopCredentials: [:],
                                            targetKey: nil, hopKeys: [:]))
        guard case .ready(let cfg) = outcome else { return XCTFail("应生成配置") }
        guard case .password(let password) = cfg.ssh?.auth else { return XCTFail("密码认证") }
        XCTAssertEqual(password, " pa ss ", "口令保留首尾空白")
        XCTAssertNil(cfg.ssh?.knownHostsPath, "测试配置不设置 known_hosts 路径")
        XCTAssertNil(cfg.ssh?.hops)
        XCTAssertNil(cfg.ssh?.proxy)

        for bad in ["0", "65536", "-1", "abc", "22.5"] {
            guard case .failure(let diag) = SshTestPlanner.makePlan(
                draft: draft(host: "target.example", port: bad), records: [], settings: baseSettings)
            else { XCTFail("非法端口 \(bad) 应本地阻止"); continue }
            XCTAssertEqual(diag.kind, "invalid_config")
            XCTAssertEqual(diag.code, 1001)
            XCTAssertEqual(diag.local, .invalidPort)
            XCTAssertEqual(diag.role, "target")
            XCTAssertEqual(diag.stage, "config")
            XCTAssertEqual(diag.host, "target.example")
            XCTAssertNil(diag.port, "非法端口不伪造端口字段")
        }
        guard case .failure(let missingHost) = SshTestPlanner.makePlan(
            draft: draft(host: "   "), records: [], settings: baseSettings)
        else { return XCTFail("空主机应本地阻止") }
        XCTAssertEqual(missingHost.local, .missingHost)

        let hopID = UUID()
        let hopRecord = record(hopID, host: "jump.example", port: 2222, auth: "password")
        let proxySettings = SshTestSettingsSnapshot(
            sshReadyTimeoutMs: 8000, keepaliveIntervalMs: 9000, keepaliveCountMax: 4,
            terminalType: "vt100", enableGlobalProxy: true, defaultProxy: "socks5://default:1080")
        let proxied = draft(id: targetID, host: "target.example", kind: "password",
                            password: "pw", hopSlots: [hopID], proxy: "http://bookmark-proxy:8080",
                            keepalive: 7)
        guard case .success(let proxyPlan) = SshTestPlanner.makePlan(
            draft: proxied, records: [hopRecord], settings: proxySettings) else {
            return XCTFail("代理计划")
        }
        let proxyOutcome = SshTestPlanner.resolve(
            plan: proxyPlan,
            inputs: SshTestCredentialInputs(targetCredential: .missing,
                                            hopCredentials: [hopID: .loaded("jump-pw")],
                                            targetKey: nil, hopKeys: [:]))
        guard case .ready(let proxyCfg) = proxyOutcome else { return XCTFail("代理配置") }
        XCTAssertEqual(proxyCfg.ssh?.proxy, "http://bookmark-proxy:8080")
        XCTAssertEqual(proxyCfg.sshReadyTimeout, 8000)
        XCTAssertEqual(proxyCfg.keepaliveIntervalMs, 7000, "书签保活覆盖全局")
        XCTAssertEqual(proxyCfg.keepaliveCountMax, 4)
        XCTAssertEqual(proxyCfg.ssh?.term, "vt100")
        XCTAssertEqual(proxyCfg.ssh?.hops?.map(\.host), ["jump.example"])
        guard case .password(let jumpPassword) = proxyCfg.ssh?.hops?.first?.auth else {
            return XCTFail("跳板密码来自书签凭据")
        }
        XCTAssertEqual(jumpPassword, "jump-pw")

        // 无书签代理时回退全局默认代理
        let defaultProxyDraft = draft(id: targetID, host: "target.example", password: "pw")
        guard case .success(let defaultPlan) = SshTestPlanner.makePlan(
            draft: defaultProxyDraft, records: [], settings: proxySettings) else {
            return XCTFail("默认代理计划")
        }
        let defaultOutcome = SshTestPlanner.resolve(
            plan: defaultPlan,
            inputs: SshTestCredentialInputs(targetCredential: .missing, hopCredentials: [:],
                                            targetKey: nil, hopKeys: [:]))
        guard case .ready(let defaultCfg) = defaultOutcome else { return XCTFail("默认代理配置") }
        XCTAssertEqual(defaultCfg.ssh?.proxy, "socks5://default:1080")
    }

    func testR02目标凭据加载等待读取失败与主动输入清空优先() {
        // 已读取：未编辑使用已存值
        guard case .ready(let stored)? = resolveTarget(targetCredential: .loaded(" stored-pw ")),
              case .password(let storedPW) = stored.ssh?.auth else {
            return XCTFail("应使用已读取凭据")
        }
        XCTAssertEqual(storedPW, " stored-pw ", "保留已存凭据空白")

        // 确认未保存按无凭据处理（仍允许无口令认证）
        guard case .ready(let missing)? = resolveTarget(targetCredential: .missing),
              case .password(let missingPW) = missing.ssh?.auth else {
            return XCTFail("未保存按空值")
        }
        XCTAssertEqual(missingPW, "")

        // 仍在加载：等待，不拨号/不先用空值
        guard let loading = resolveTarget(targetCredential: .loading) else { return XCTFail("计划失败") }
        XCTAssertEqual(loading, .waitingCredential)

        // 读取失败：本地失败，不拨号
        guard case .failure(let failed)? = resolveTarget(targetCredential: .failed(code: 7002)) else {
            return XCTFail("读取失败应阻止")
        }
        XCTAssertEqual(failed.kind, "credential_read")
        XCTAssertEqual(failed.code, 7002)
        XCTAssertEqual(failed.stage, "config")
        XCTAssertEqual(failed.role, "target")
        XCTAssertEqual(failed.local, .credentialRead(role: "target", hopIndex: nil, code: 7002))

        // 用户已输入/主动清空：表单值优先，丢弃迟到旧值/旧失败
        guard case .ready(let edited)? = resolveTarget(password: "typed-new", passwordEdited: true,
                                                       targetCredential: .failed(code: 7002)),
              case .password(let editedPW) = edited.ssh?.auth else {
            return XCTFail("主动输入应优先于旧失败")
        }
        XCTAssertEqual(editedPW, "typed-new")
        guard case .ready(let cleared)? = resolveTarget(password: "", passwordEdited: true,
                                                        targetCredential: .loaded("old-password")),
              case .password(let clearedPW) = cleared.ssh?.auth else {
            return XCTFail("主动清空不得回退旧凭据")
        }
        XCTAssertEqual(clearedPW, "")

        // 新建草稿不依赖已存读取结果
        guard case .ready(let fresh)? = resolveTarget(existing: false, password: "fresh",
                                                      targetCredential: .failed(code: 7001)),
              case .password(let freshPW) = fresh.ssh?.auth else {
            return XCTFail("新建草稿使用当前输入")
        }
        XCTAssertEqual(freshPW, "fresh")

        // 切换认证方式后只取当前方式草稿，不跨方式继承
        guard case .ready(let switched)? = resolveTarget(kind: "password", originalKind: "key",
                                                         password: "form-pw",
                                                         targetCredential: .failed(code: 7002)),
              case .password(let switchedPW) = switched.ssh?.auth else {
            return XCTFail("切回密码方式使用当前草稿值")
        }
        XCTAssertEqual(switchedPW, "form-pw")
    }

    func testR02嵌套跳板凭据失败定位展开跳数节点与本地错误码() throws {
        let inner = UUID(), outer = UUID(), target = UUID()
        let records = [
            record(inner, host: "inner.example", port: 2201, auth: "password"),
            record(outer, host: "outer.example", auth: "agent", hops: hopsJSON([inner])),
        ]
        guard case .success(let plan) = SshTestPlanner.makePlan(
            draft: draft(id: target, host: "target.example", kind: "agent", hopSlots: [outer]),
            records: records, settings: baseSettings) else { return XCTFail("计划失败") }
        XCTAssertEqual(plan.hops.map(\.host), ["inner.example", "outer.example"])

        let outcome = SshTestPlanner.resolve(
            plan: plan,
            inputs: SshTestCredentialInputs(
                targetCredential: .missing,
                hopCredentials: [inner: .failed(code: 7002)],
                targetKey: nil, hopKeys: [:]))
        guard case .failure(let diag) = outcome else { return XCTFail("跳板凭据失败应阻止") }
        XCTAssertEqual(diag.kind, "credential_read")
        XCTAssertEqual(diag.code, 7002)
        XCTAssertEqual(diag.role, "hop")
        XCTAssertEqual(diag.hopIndex, 1)
        XCTAssertEqual(diag.host, "inner.example")
        XCTAssertEqual(diag.port, 2201)
        XCTAssertEqual(diag.stage, "config")
        XCTAssertEqual(diag.local, .credentialRead(role: "hop", hopIndex: 1, code: 7002))

        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")
        let zh = SshTestDiagnosticFormatter.text(for: diag)
        XCTAssertEqual(zh.node, "第 1 跳板 inner.example:2201")
        XCTAssertTrue(zh.reason.contains("第 1 跳板凭据读取失败"))
        XCTAssertTrue(zh.reason.contains("7002"))
        XCTAssertTrue(zh.suggestion.contains("第 1 跳板书签"))
        l10n.set("en")
        let en = SshTestDiagnosticFormatter.text(for: diag)
        XCTAssertEqual(en.node, "Hop 1 inner.example:2201")
        XCTAssertTrue(en.reason.contains("hop 1"))
        XCTAssertTrue(en.reason.contains("7002"))
        XCTAssertTrue(en.suggestion.contains("hop 1"))
    }

    func testR02私钥读取失败保留节点原因与既有提示() throws {
        let keyHop = UUID(), target = UUID()
        let records = [record(keyHop, host: "jump.example", port: 2222, auth: "key", keyPath: "~/missing")]
        guard case .success(let plan) = SshTestPlanner.makePlan(
            draft: draft(id: target, host: "target.example", kind: "agent", hopSlots: [keyHop]),
            records: records, settings: baseSettings) else { return XCTFail("计划失败") }
        let outcome = SshTestPlanner.resolve(
            plan: plan,
            inputs: SshTestCredentialInputs(
                targetCredential: .missing, hopCredentials: [keyHop: .missing],
                targetKey: nil, hopKeys: [keyHop: .failure(reason: "notFound")]))
        guard case .failure(let diag) = outcome else { return XCTFail("私钥读取失败应阻止") }
        XCTAssertEqual(diag.kind, "key_read")
        XCTAssertEqual(diag.code, 6002)
        XCTAssertEqual(diag.role, "hop")
        XCTAssertEqual(diag.hopIndex, 1)
        XCTAssertEqual(diag.keyReason, "notFound")
        XCTAssertEqual(diag.host, "jump.example")
        XCTAssertEqual(diag.port, 2222)
        XCTAssertEqual(diag.stage, "config")

        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")
        let zh = SshTestDiagnosticFormatter.text(for: diag)
        XCTAssertEqual(zh.node, "第 1 跳板 jump.example:2222")
        XCTAssertTrue(zh.reason.contains("无法读取私钥文件"))
        XCTAssertTrue(zh.suggestion.contains("第 1 跳板") && zh.suggestion.contains("私钥文件"))
        l10n.set("en")
        let en = SshTestDiagnosticFormatter.text(for: diag)
        XCTAssertTrue(en.node?.contains("Hop 1") == true)
        XCTAssertTrue(en.suggestion.contains("hop 1") && en.suggestion.contains("private key"))

        // 目标私钥：无口令可继续（passphrase nil），保留非空空白
        guard case .ready(let keyCfg)? = resolveTarget(kind: "key", passphrase: " ",
                                                       passphraseEdited: true,
                                                       targetKey: .content("KEY")) else {
            return XCTFail("目标私钥配置")
        }
        guard case .key(let content, let phrase) = keyCfg.ssh?.auth else { return XCTFail("key auth") }
        XCTAssertEqual(content, "KEY")
        XCTAssertEqual(phrase, " ", "非空口令保留空白")
        guard case .ready(let noPhrase)? = resolveTarget(kind: "key", passphrase: "",
                                                         passphraseEdited: true,
                                                         targetKey: .content("KEY")) else {
            return XCTFail("无口令私钥配置")
        }
        guard case .key(_, let nilPhrase) = noPhrase.ssh?.auth else { return XCTFail("key auth") }
        XCTAssertNil(nilPhrase, "空口令传 nil，允许无口令私钥")
    }

    func testR02私钥文件读取原因与主目录展开() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("squall-key-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("id_ed25519")
        try Data("fixture-key".utf8).write(to: file)
        XCTAssertEqual(try SshTestKeyFileReader.read(path: "~/id_ed25519", homeDirectory: dir.path), "fixture-key")
        XCTAssertThrowsError(try SshTestKeyFileReader.read(path: nil, homeDirectory: dir.path)) {
            XCTAssertEqual(($0 as? SshTestKeyReadError)?.reason, "empty")
        }
        XCTAssertThrowsError(try SshTestKeyFileReader.read(path: "", homeDirectory: dir.path)) {
            XCTAssertEqual(($0 as? SshTestKeyReadError)?.reason, "empty")
        }
        XCTAssertThrowsError(try SshTestKeyFileReader.read(path: dir.path, homeDirectory: dir.path)) {
            XCTAssertEqual(($0 as? SshTestKeyReadError)?.reason, "directory")
        }
        XCTAssertThrowsError(try SshTestKeyFileReader.read(path: "~/missing", homeDirectory: dir.path)) {
            XCTAssertEqual(($0 as? SshTestKeyReadError)?.reason, "notFound")
        }
        let invalid = dir.appendingPathComponent("invalid")
        try Data([0xff, 0xfe, 0xff]).write(to: invalid)
        XCTAssertThrowsError(try SshTestKeyFileReader.read(path: invalid.path, homeDirectory: dir.path)) {
            XCTAssertEqual(($0 as? SshTestKeyReadError)?.reason, "unreadable")
        }
    }

    // MARK: - R04 / R06 诊断分类与安全展示

    func testR06诊断分类双语与Agent原因及指纹事实() {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }

        let cases: [(kind: String, zh: String, en: String)] = [
            ("dns", "解析", "resolve"),
            ("refused", "拒绝", "refused"),
            ("unreachable", "不可达", "unreachable"),
            ("proxy", "代理", "Proxy"),
            ("forward", "转发", "forwarding"),
            ("key_exchange", "密钥交换", "Key exchange"),
            ("handshake", "握手失败", "handshake failed"),
            ("auth_rejected", "认证被拒绝", "Authentication rejected"),
            ("auth_failed", "认证未通过", "Authentication failed"),
            ("rsa_sha2", "RSA SHA-2", "RSA SHA-2"),
            ("key_format", "私钥格式", "private key format"),
            ("key_passphrase_required", "请输入私钥口令", "Enter the private key passphrase"),
            ("key_decrypt", "私钥解密失败", "Could not decrypt the private key"),
        ]
        for language in ["zh", "en"] {
            l10n.set(language)
            for item in cases {
                let diag = SshTestDiagnostic(
                    code: 2001, kind: item.kind, role: "hop", hopIndex: 2,
                    host: "jump.example", port: 2222, stage: "auth")
                let text = SshTestDiagnosticFormatter.text(for: diag)
                let expected = language == "zh" ? item.zh : item.en
                XCTAssertTrue(text.reason.contains(expected),
                              "\(language) \(item.kind) 缺少“\(expected)”：\(text.reason)")
                XCTAssertFalse(text.suggestion.isEmpty, "\(language) \(item.kind) 缺少建议")
                XCTAssertTrue(text.reason.contains("2001"), "保留错误码")
                XCTAssertEqual(text.node, language == "zh" ? "第 2 跳板 jump.example:2222"
                                                           : "Hop 2 jump.example:2222")
                XCTAssertEqual(text.stage, language == "zh" ? "身份认证" : "Authentication")
                XCTAssertFalse(text.reason.contains("ssh."), "不得泄漏未翻译键名")
            }

            // 证据不足不得推断密码错误/密钥不匹配
            for kind in ["auth_rejected", "auth_failed"] {
                let text = SshTestDiagnosticFormatter.text(
                    for: SshTestDiagnostic(code: 2001, kind: kind, role: "target",
                                           host: "h", port: 22, stage: "auth"))
                for forbidden in ["密码错误", "密码不正确", "wrong password", "密码不匹配", "公钥不匹配"] {
                    XCTAssertFalse(text.reason.contains(forbidden) || text.suggestion.contains(forbidden),
                                   "\(language) \(kind) 不得推断：\(forbidden)")
                }
            }

            // 超时按阶段，无阶段时回退通用
            let timeout = SshTestDiagnosticFormatter.text(
                for: SshTestDiagnostic(code: 3002, kind: "timeout", role: "target",
                                       host: "h", port: 22, stage: "handshake"))
            XCTAssertTrue(timeout.reason.contains(language == "zh" ? "SSH 握手超时" : "SSH handshake timed out"))
            let genericTimeout = SshTestDiagnosticFormatter.text(
                for: SshTestDiagnostic(code: 3002, kind: "timeout", role: "target", stage: "unknown_stage"))
            XCTAssertTrue(genericTimeout.reason.contains(language == "zh" ? "连接超时" : "Connection timed out"))

            // Agent 细分原因
            let agentCases: [(String, zh: String, en: String)] = [
                ("unavailable", "无法连接 SSH Agent", "Could not connect to the SSH Agent"),
                ("enumeration", "无法读取 SSH Agent 身份列表", "Could not list SSH Agent identities"),
                ("no_identity", "SSH Agent 中没有可用身份", "No identities available in the SSH Agent"),
                ("sign_failed", "SSH Agent 本地签名失败", "SSH Agent failed to sign locally"),
            ]
            for item in agentCases {
                let text = SshTestDiagnosticFormatter.text(
                    for: SshTestDiagnostic(code: 2001, kind: "agent", role: "target",
                                           host: "h", port: 22, stage: "auth",
                                           agentReason: item.0))
                let expected = language == "zh" ? item.zh : item.en
                XCTAssertTrue(text.reason.contains(expected), "\(language) agent \(item.0)：\(text.reason)")
            }

            // 主机密钥未知/变化/冲突/拒绝事实
            for known in ["unknown", "changed", "conflict"] {
                let text = SshTestDiagnosticFormatter.text(
                    for: SshTestDiagnostic(code: 2001, kind: "host_key", role: "target",
                                           host: "h", port: 22, stage: "host_key",
                                           knownKind: known, rejected: true))
                XCTAssertTrue(text.reason.contains(language == "zh" ? "已拒绝" : "rejected"))
                if known == "changed" {
                    XCTAssertTrue(text.reason.contains(language == "zh" ? "变化" : "changed"))
                }
                if known == "conflict" {
                    XCTAssertTrue(text.reason.contains(language == "zh" ? "冲突" : "conflict"))
                }
                XCTAssertTrue(text.suggestion.contains(language == "zh" ? "指纹" : "fingerprint"))
            }

            // 未知类型回退，不伪造阶段与节点
            let unknown = SshTestDiagnosticFormatter.text(
                for: SshTestDiagnostic(code: 0, kind: "future_kind"))
            XCTAssertTrue(unknown.reason.contains(language == "zh" ? "连接测试失败" : "Connection test failed"))
            XCTAssertNil(unknown.node)
            XCTAssertNil(unknown.stage)
            XCTAssertFalse(unknown.copyText.contains(language == "zh" ? "节点：" : "Node:"))
        }
    }

    func testR06诊断解析安全复制文本与正式摘要兼容() {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")

        let raw: [String: Any] = [
            "code": 3002, "kind": "timeout", "role": "target",
            "host": "bad\nHost\u{1b}[31m", "port": 22, "stage": "handshake",
            "detail": "line1\nline2\u{0007}\u{001b}[2Jsafe",
            "rejected": true,
        ]
        let parsed = SshTestDiagnostic.parse(raw)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.host, "bad Host", "控制序列被清除且空白压缩")
        XCTAssertEqual(parsed?.detail, "line1 line2 safe")
        XCTAssertEqual(parsed?.rejected, true)

        let text = SshTestDiagnosticFormatter.text(for: parsed!)
        XCTAssertEqual(text.node, "目标主机 bad Host:22")
        XCTAssertTrue(text.reason.contains("SSH 握手超时") && text.reason.contains("3002"))
        XCTAssertTrue(text.copyText.contains(text.title))
        XCTAssertTrue(text.copyText.contains(text.node!))
        XCTAssertTrue(text.copyText.contains(text.stage!))
        XCTAssertTrue(text.copyText.contains(text.reason))
        XCTAssertTrue(text.copyText.contains(text.suggestion))
        XCTAssertTrue(text.copyText.contains("line1 line2 safe"))
        XCTAssertFalse(text.copyText.contains("\u{1b}"), "复制文本不含控制序列")

        XCTAssertNil(SshTestDiagnostic.parse(nil))
        XCTAssertNil(SshTestDiagnostic.parse([:] as [String: Any]))
        let badPort = SshTestDiagnostic.parse(["code": 3001, "kind": "refused", "port": 70000,
                                               "hop_index": 0] as [String: Any])
        XCTAssertNil(badPort?.port, "越界端口不展示")
        XCTAssertNil(badPort?.hopIndex, "0 跳数不展示")
        XCTAssertNil(SshTestDiagnosticFormatter.text(for: badPort!).node, "缺失字段不伪造节点")

        // 已知私钥/RSA 正式摘要保持原提示；跳板补充定位
        let keyTarget = SshTestDiagnostic(code: 2002, kind: "key_format", role: "target",
                                          host: "h", port: 22, stage: "auth")
        XCTAssertEqual(SshTestDiagnosticFormatter.formalToast(for: keyTarget),
                       L10n.t("ssh.error.keyUnsupported"))
        XCTAssertEqual(L10n.sessionErrorText(code: 2002, message: "忽略"), L10n.t("ssh.error.keyUnsupported"))
        let keyHop = SshTestDiagnostic(code: 2003, kind: "key_passphrase_required", role: "hop",
                                       hopIndex: 1, host: "jump", port: 2222, stage: "auth")
        let hopToast = SshTestDiagnosticFormatter.formalToast(for: keyHop)
        XCTAssertTrue(hopToast.contains("第 1 跳板 jump:2222"))
        XCTAssertTrue(hopToast.contains(L10n.t("ssh.error.keyPassphraseRequired")))
        let rsa = SshTestDiagnostic(code: 2001, kind: "rsa_sha2", role: "target",
                                    host: "h", port: 22, stage: "auth")
        XCTAssertEqual(SshTestDiagnosticFormatter.formalToast(for: rsa), L10n.t("ssh.error.rsaSha2"))
        let hostRejected = SshTestDiagnostic(code: 2001, kind: "host_key", role: "target",
                                             host: "h", port: 22, stage: "host_key",
                                             knownKind: "changed", rejected: true)
        let hostToast = SshTestDiagnosticFormatter.formalToast(for: hostRejected)
        XCTAssertTrue(hostToast.contains("目标主机 h:22"))
        XCTAssertTrue(hostToast.contains("变化") && hostToast.contains("拒绝"))
    }

    // MARK: - R05 提示解析

    func testR05主机与交互提示解析字段和安全清洗() {
        let hostKeyPayload: [String: Any] = [
            "request_id": "req-1", "prompt_id": 3, "role": "hop", "hop_index": 2,
            "host": "jump\n.example\u{001b}[31m", "port": 2222,
            "key_type": "ssh-ed25519", "fingerprint": "SHA256:abc",
            "known_kind": "conflict", "stage": "host_key",
        ]
        let hostKey = SshTestHostKeyPrompt.parse(hostKeyPayload)
        XCTAssertEqual(hostKey?.requestId, "req-1")
        XCTAssertEqual(hostKey?.promptId, 3)
        XCTAssertEqual(hostKey?.role, "hop")
        XCTAssertEqual(hostKey?.hopIndex, 2)
        XCTAssertEqual(hostKey?.host, "jump .example")
        XCTAssertEqual(hostKey?.port, 2222)
        XCTAssertEqual(hostKey?.knownKind, "conflict")
        XCTAssertNil(SshTestHostKeyPrompt.parse(["request_id": "r", "host": "h", "fingerprint": "f"]),
                     "缺失 prompt_id 不猜")
        XCTAssertNil(SshTestHostKeyPrompt.parse(["prompt_id": 1, "host": "h", "fingerprint": "f"]),
                     "缺失 request_id 不猜")
        XCTAssertNil(SshTestHostKeyPrompt.parse(["request_id": "r", "prompt_id": true,
                                                 "host": "h", "fingerprint": "f"]),
                     "布尔值不作整数")
        let weirdKnown = SshTestHostKeyPrompt.parse(["request_id": "r", "prompt_id": 1,
                                                     "host": "h", "fingerprint": "f",
                                                     "known_kind": "unexpected"])
        XCTAssertEqual(weirdKnown?.knownKind, "unknown")

        let authPayload: [String: Any] = [
            "request_id": "req-1", "prompt_id": 4, "role": "target",
            "host": "target.example", "port": 22, "stage": "auth",
            "name": "OTP\nName", "instruction": "Enter\u{001b}[2J code",
            "prompts": [
                ["prompt": "Code", "echo": false],
                ["prompt": "Backup", "echo": true],
            ],
        ]
        let auth = SshTestAuthPrompt.parse(authPayload)
        XCTAssertEqual(auth?.promptId, 4)
        XCTAssertEqual(auth?.name, "OTP Name")
        XCTAssertEqual(auth?.instruction, "Enter code")
        XCTAssertEqual(auth?.items, [
            SshTestAuthPromptItem(prompt: "Code", echo: false),
            SshTestAuthPromptItem(prompt: "Backup", echo: true),
        ])
        let zero = SshTestAuthPrompt.parse([
            "request_id": "req-1", "prompt_id": 5, "name": "Empty", "instruction": "",
            "prompts": [],
        ])
        XCTAssertEqual(zero?.items, [], "零问题提示合法")
        XCTAssertNil(SshTestAuthPrompt.parse(["request_id": "req-1", "prompt_id": 5, "name": "x"]))

        let progress = SshTestProgress.parse(["request_id": "req-1", "role": "hop",
                                              "hop_index": 2, "host": "j", "port": 22,
                                              "stage": "handshake"])
        XCTAssertEqual(progress?.requestId, "req-1")
        XCTAssertEqual(progress?.node.stage, "handshake")
        XCTAssertNil(SshTestProgress.parse(["request_id": "req-1", "role": "hop"]),
                     "无阶段不可作为进度展示")

        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")
        XCTAssertTrue(SshTestDiagnosticFormatter.hostKeyWarning(hostKey!).contains("冲突"))
        XCTAssertTrue(SshTestDiagnosticFormatter.progressText(progress!).contains("第 2 跳板 j:22"))
        XCTAssertTrue(SshTestDiagnosticFormatter.progressText(progress!).contains("SSH 握手"))
        l10n.set("en")
        XCTAssertTrue(SshTestDiagnosticFormatter.hostKeyWarning(hostKey!).contains("conflicts"))
        XCTAssertTrue(SshTestDiagnosticFormatter.progressText(progress!).contains("Hop 2 j:22"))
    }

    // MARK: - R07 版本与 L10n

    func testR07页脚版本与新增双语文案完整() {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        for language in ["zh", "en"] {
            l10n.set(language)
            XCTAssertEqual(L10n.t("rail.foot"), "Squall v2.2.0", "\(language) 页脚版本同步")
            let keys = Set(L10n.allKeys(language: language))
            for key in ["ssh.test.button", "ssh.test.stop", "ssh.test.success.title",
                        "ssh.test.failed.title", "ssh.test.hostkey.onlyOnce",
                        "ssh.test.copy", "ssh.test.reason.other"] {
                XCTAssertTrue(keys.contains(key), "\(language) 缺少键 \(key)")
                XCTAssertNotEqual(L10n.t(key), key, "\(language) 键 \(key) 有译文")
            }
        }
        let zh = Set(L10n.allKeys(language: "zh"))
        let en = Set(L10n.allKeys(language: "en"))
        XCTAssertEqual(zh.symmetricDifference(en), [], "中英键集合一致")
    }

    // MARK: - 存储凭据读取状态（隔离目录）

    @MainActor
    func testBookmarkStore测试凭据区分已读缺失加载失败且正式读取不变() async throws {
        let name = "squall-ssh-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = BookmarkStore(directory: dir.path, defaults: defaults, useLegacyKeychain: false,
                                  homeDirectory: dir.path)
        // 等待凭据模块就绪（启动任务异步执行）
        for _ in 0..<300 {
            if store.secretReady { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(store.secretReady, "凭据模块应初始化完成")

        var saved = Bookmark(title: "测试", host: "target.example", username: "u", authKind: "password")
        try store.save(saved, password: "fixture-password")
        saved = try XCTUnwrap(store.bookmarks.first { $0.id == saved.id })
        XCTAssertEqual(store.testCredential(for: saved), .loaded("fixture-password"))
        XCTAssertEqual(store.password(for: saved), "fixture-password", "正式连接读取路径保持")

        let other = Bookmark(title: "无凭据", host: "other.example", username: "u", authKind: "password")
        XCTAssertEqual(store.testCredential(for: other), .missing)

        // 注入延迟/失败覆盖钩子（仅 DEBUG，仅测试连接读取）
        store.testCredentialOverride = { _ in .loading }
        XCTAssertEqual(store.testCredential(for: saved), .loading)
        store.testCredentialOverride = { _ in .failed(code: 7001) }
        XCTAssertEqual(store.testCredential(for: saved), .failed(code: 7001))
        XCTAssertEqual(store.password(for: saved), "fixture-password", "覆盖钩子不影响正式连接")
        store.testCredentialOverride = nil

        // 密文损坏：合法 base64 但 GCM 校验失败 → 7002
        let savedID = saved.id
        let db = try XCTUnwrap(store.database)
        let corrupted = Data(repeating: 0, count: 28).base64EncodedString()
        try await db.write { db in
            try db.execute(sql: "UPDATE secret SET blob = ? WHERE id = ?",
                           arguments: [corrupted, savedID])
        }
        let state = store.testCredential(for: saved)
        XCTAssertEqual(state, .failed(code: 7002), "解密失败保留 7002，不折叠为空值")
        XCTAssertEqual(store.password(for: saved), "", "正式连接回退规则不变")

        // 书签快照映射字段
        let record = saved.testRecord
        XCTAssertEqual(record.id, saved.id)
        XCTAssertEqual(record.host, saved.host)
        XCTAssertEqual(record.authKind, saved.authKind)
        XCTAssertEqual(store.testHomeDirectory, dir.path)
    }

    // MARK: - 正式连接关闭事件共用分类

    @MainActor
    private func toastBaseline() -> Set<UUID> {
        Set(ToastManager.shared.toasts.map(\.id))
    }

    @MainActor
    private func addedToasts(since baseline: Set<UUID>) -> [ToastMessage] {
        ToastManager.shared.toasts.filter { !baseline.contains($0.id) }
    }

    @MainActor
    private func clearAddedToasts(since baseline: Set<UUID>) {
        for toast in ToastManager.shared.toasts where !baseline.contains(toast.id) {
            ToastManager.shared.dismiss(toast.id)
        }
    }

    @MainActor
    func testR07正式关闭事件诊断走共享分类且旧载荷保留原提示() async throws {
        let l10n = L10nTestLanguage()
        defer { l10n.restore() }
        l10n.set("zh")

        let localConfig = SessionConfigSwift(kind: "local", command: "/bin/cat",
                                             env: [["TERM", "xterm-256color"]], ssh: nil)
        let session = try TerminalSession(config: localConfig)
        let baseline = toastBaseline()
        defer { clearAddedToasts(since: baseline) }
        var closeCalls = 0

        // 新诊断：按共享分类输出，不展示旧 message 原文
        let diagnosticPayload: [String: Any] = [
            "reason": "error", "code": 3002, "message": "原始内部描述",
            "diagnostic": [
                "code": 3002, "kind": "timeout", "role": "hop", "hop_index": 2,
                "host": "jump.example", "port": 2222, "stage": "handshake",
            ] as [String: Any],
        ]
        TerminalTabView.handleSessionClosedEvent(
            session: session, payload: diagnosticPayload, store: nil, slotID: nil,
            reconnectCardVisiblyPresented: { _ in false },
            toasts: ToastManager.shared, onClose: { closeCalls += 1 })
        let diagToasts = addedToasts(since: baseline)
        XCTAssertEqual(diagToasts.map(\.text),
                       [SshTestDiagnosticFormatter.formalToast(for: SshTestDiagnostic.parse(diagnosticPayload["diagnostic"])!)])
        XCTAssertTrue(diagToasts.first?.text.contains("第 2 跳板 jump.example:2222") == true)
        XCTAssertFalse(diagToasts.first?.text.contains("原始内部描述") == true)
        XCTAssertEqual(closeCalls, 1)
        clearAddedToasts(since: baseline)

        // 旧事件（无诊断）：保留私钥错误旧提示
        let legacyPayload: [String: Any] = [
            "reason": "error", "code": 2002, "message": "核心旧版文案",
        ]
        TerminalTabView.handleSessionClosedEvent(
            session: session, payload: legacyPayload, store: nil, slotID: nil,
            reconnectCardVisiblyPresented: { _ in false },
            toasts: ToastManager.shared, onClose: { closeCalls += 1 })
        XCTAssertEqual(addedToasts(since: baseline).map(\.text), [L10n.t("ssh.error.keyUnsupported")])
        clearAddedToasts(since: baseline)

        // normal 退出码即使等于认证码也不触发错误提示
        let normalPayload: [String: Any] = [
            "reason": "normal", "code": 2002, "message": "",
            "diagnostic": ["code": 2002, "kind": "key_format", "role": "target", "stage": "auth"],
        ]
        TerminalTabView.handleSessionClosedEvent(
            session: session, payload: normalPayload, store: nil, slotID: nil,
            reconnectCardVisiblyPresented: { _ in false },
            toasts: ToastManager.shared, onClose: { closeCalls += 1 })
        XCTAssertTrue(addedToasts(since: baseline).isEmpty, "normal 退出码不按错误提示")
        XCTAssertFalse(SessionStore.isAuthFailureEvent(reason: "normal", code: 2002))
        XCTAssertTrue(SessionStore.isAuthFailureEvent(reason: "error", code: 2001))
        clearAddedToasts(since: baseline)

        // 重试判定仍只看 reason/code，不因是否带 diagnostic 改变
        let flaggedRetryable = SshTestDiagnostic.parse(diagnosticPayload["diagnostic"]) != nil
        XCTAssertTrue(flaggedRetryable)
        XCTAssertFalse(SessionStore.isAuthFailureEvent(reason: "error", code: 3002))
        await session.close()
    }
}
#endif
