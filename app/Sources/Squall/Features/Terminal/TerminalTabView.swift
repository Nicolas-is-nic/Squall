import SwiftUI
import SwiftTerm

/// 单个终端标签：终端视图 + host key / 2FA 交互弹层
struct TerminalTabView: View {
    let session: TerminalSession
    let title: String
    let onClose: () -> Void

    @State private var hostKeyPrompt: HostKeyPrompt?
    @State private var authPrompt: AuthPromptData?
    @State private var answers: [String] = []
    @State private var connectionError: String?

    struct HostKeyPrompt: Identifiable {
        let id = UUID()
        let fingerprint: String
        let keyType: String
        let host: String
        let knownKind: String
    }

    struct AuthPromptData: Identifiable {
        let id = UUID()
        let name: String
        let instruction: String
        let prompts: [(prompt: String, echo: Bool)]
        let prefillPassword: Bool
    }

    var body: some View {
        TerminalViewRepresentable(session: session)
            .id(session.id)
            .ignoresSafeArea(.container, edges: .bottom)
            .task { await listenEvents() }
            .sheet(item: $hostKeyPrompt) { prompt in
                hostKeySheet(prompt)
            }
            .sheet(item: $authPrompt) { prompt in
                authSheet(prompt)
            }
            .alert(L10n.t("ssh.error.title"), isPresented: Binding(get: { connectionError != nil }, set: { _ in connectionError = nil })) {
                Button(L10n.t("common.ok"), role: .cancel) {}
            } message: {
                Text(connectionError ?? "")
            }
    }

    // ---- 事件监听：host key 确认、2FA、断开 ----

    private func listenEvents() async {
        let stream = await session.subscribeEvents()
        for await event in stream {
            switch event.type {
            case "host_key_prompt":
                hostKeyPrompt = HostKeyPrompt(
                    fingerprint: str(event.payload, "fingerprint"),
                    keyType: str(event.payload, "key_type"),
                    host: str(event.payload, "host"),
                    knownKind: str(event.payload, "known_kind")
                )
            case "auth_prompt":
                let prompts = (event.payload["prompts"] as? [[String: Any]] ?? []).map {
                    (prompt: $0["prompt"] as? String ?? "", echo: $0["echo"] as? Bool ?? false)
                }
                authPrompt = AuthPromptData(
                    name: str(event.payload, "name"),
                    instruction: str(event.payload, "instruction"),
                    prompts: prompts,
                    prefillPassword: event.payload["prefill_password"] as? Bool ?? false
                )
                answers = Array(repeating: "", count: prompts.count)
            case "session_closed":
                let reason = str(event.payload, "reason")
                if reason == "error" {
                    let detail = str(event.payload, "message")
                    connectionError = detail.isEmpty ? L10n.t("ssh.error.closed") : detail
                }
            default:
                break // 未知事件忽略（契约）
            }
        }
    }

    private func str(_ dict: [String: Any], _ key: String) -> String {
        dict[key] as? String ?? ""
    }

    // ---- host key 确认弹层 ----

    private func hostKeySheet(_ prompt: HostKeyPrompt) -> some View {
        VStack(spacing: 12) {
            Text(L10n.t("ssh.hostkey.title")).font(.headline)
            Text(prompt.knownKind == "changed"
                 ? L10n.t("ssh.hostkey.changed", prompt.host)
                 : L10n.t("ssh.hostkey.unknown", prompt.host))
            Text("\(prompt.keyType) SHA256:\(prompt.fingerprint)")
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
            HStack {
                Button(L10n.t("common.reject"), role: .destructive) {
                    Task { try? await session.confirmHostKey(accept: false, writeKnownHosts: false) }
                    hostKeyPrompt = nil
                }
                Spacer()
                Button(L10n.t("ssh.hostkey.acceptOnce")) {
                    Task { try? await session.confirmHostKey(accept: true, writeKnownHosts: false) }
                    hostKeyPrompt = nil
                }
                Button(L10n.t("ssh.hostkey.acceptSave")) {
                    Task { try? await session.confirmHostKey(accept: true, writeKnownHosts: true) }
                    hostKeyPrompt = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 440)
    }

    // ---- 2FA 应答弹层 ----

    private func authSheet(_ prompt: AuthPromptData) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("ssh.authprompt.title")).font(.headline)
            if !prompt.instruction.isEmpty {
                Text(prompt.instruction).font(.caption)
            }
            ForEach(Array(prompt.prompts.enumerated()), id: \.offset) { idx, item in
                if item.echo {
                    TextField(item.prompt, text: binding(idx))
                        .textFieldStyle(.roundedBorder)
                } else {
                    SecureField(item.prompt, text: binding(idx))
                        .textFieldStyle(.roundedBorder)
                }
            }
            HStack {
                Spacer()
                Button(L10n.t("ssh.connect")) {
                    let final = prompt.prefillPassword && prompt.prompts.count == 1 && answers[0].isEmpty
                        ? nil // 留空由 Rust 端预填逻辑处理（当前实现为直接发送空串，用户应填写）
                        : answers
                    Task { try? await session.answer(final ?? answers) }
                    authPrompt = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 400)
    }

    private func binding(_ idx: Int) -> Binding<String> {
        Binding(
            get: { idx < answers.count ? answers[idx] : "" },
            set: { if idx < answers.count { answers[idx] = $0 } }
        )
    }
}
