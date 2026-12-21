import SwiftUI
import Observation

// MARK: - 隧道管理（M3）：持久化配置 + 面板 UI + 会话绑定启停

/// 隧道配置（持久化形态；对齐 cfg_json 契约）
struct TunnelConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    /// L / R / D
    var kind: String
    var name: String
    var bindHost: String
    var bindPort: UInt16
    var destHost: String
    var destPort: UInt16
    /// 绑定的书签 host（可选：仅对该主机会话生效；空 = 当前选中会话手动启停）
    var bookmarkHost: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, name
        case bindHost = "bind_host"
        case bindPort = "bind_port"
        case destHost = "dest_host"
        case destPort = "dest_port"
        case bookmarkHost = "bookmark_host"
    }
}

/// 运行中的隧道实例（会话 + Rust 隧道号 + 最近状态）
struct TunnelRun: Identifiable {
    let id = UUID()
    let configId: UUID
    let session: TerminalSession
    let tunnelId: Int64
    var state: String // active / failed / closed
    var message: String
}

/// 隧道仓库：配置持久化（JSON）+ 按会话启停
@MainActor
final class TunnelStore: ObservableObject {
    @Published private(set) var configs: [TunnelConfig] = []
    @Published private(set) var runs: [TunnelRun] = []

    @Published private(set) var startingSessions: [UUID: UUID] = [:]
    private let fileURL: URL

    private static let defaultFileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Squall", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tunnels.json")
    }()

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL
        load()
    }

    // MARK: - 配置 CRUD

    func add(_ config: TunnelConfig) {
        configs.append(config)
        save()
    }

    func update(_ config: TunnelConfig) {
        if let idx = configs.firstIndex(where: { $0.id == config.id }) {
            configs[idx] = config
            save()
        }
    }

    func remove(_ config: TunnelConfig) {
        configs.removeAll { $0.id == config.id }
        if let run = runs.first(where: { $0.configId == config.id }) {
            Task { await stop(run) }
        }
        save()
    }

    // MARK: - 启停（绑定 SSH 会话）

    /// 启动一条隧道（需要已连接的 SSH 会话）
    func start(_ config: TunnelConfig, session: TerminalSession) async {
        guard startingSessions[config.id] == nil,
              !runs.contains(where: { $0.configId == config.id }) else { return }
        startingSessions[config.id] = session.id
        defer {
            if startingSessions[config.id] == session.id { startingSessions[config.id] = nil }
        }
        let task: [String: Any] = [
            "kind": config.kind,
            "bind_host": config.bindHost,
            "bind_port": Int(config.bindPort),
            "dest_host": config.destHost,
            "dest_port": Int(config.destPort),
        ]
        do {
            let id = try await Task.detached {
                try session.tunnelNewBridge(task)
            }.value
            guard startingSessions[config.id] == session.id else { return }
            runs.append(TunnelRun(configId: config.id, session: session, tunnelId: id,
                                  state: "starting", message: ""))
        } catch {
            guard startingSessions[config.id] == session.id else { return }
            ToastManager.shared.show(.error, "\(L10n.t("tunnel.state.failed"))  \(error)")
        }
    }

    /// 停止（幂等）
    func stop(_ run: TunnelRun) async {
        guard run.tunnelId > 0 else { return }
        let session = run.session
        let tid = run.tunnelId
        await Task.detached {
            session.tunnelCancelBridge(tid)
        }.value
        runs.removeAll { $0.id == run.id }
    }

    /// 会话关闭时清运行表
    func clearRuns(of session: TerminalSession) {
        startingSessions = startingSessions.filter { $0.value != session.id }
        runs.removeAll { $0.session.id == session.id }
    }

    /// tunnel_state 事件回流
    func handleEvent(_ payload: [String: Any], session: TerminalSession) {
        guard let tid = (payload["tunnel_id"] as? NSNumber)?.int64Value else { return }
        let state = payload["state"] as? String ?? ""
        let message = payload["message"] as? String ?? ""
        guard let idx = runs.firstIndex(where: { $0.tunnelId == tid && $0.session.id == session.id }) else { return }
        if state == "closed" || state == "failed" {
            runs.remove(at: idx)
        } else {
            runs[idx].state = state
            runs[idx].message = message
        }
    }

    // MARK: - 持久化

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([TunnelConfig].self, from: data) else { return }
        configs = list
    }

    private func save() {
        if let data = try? JSONEncoder().encode(configs) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - 隧道面板（增删启停 + 状态展示；视觉走 DesignTokens）

struct TunnelPanelView: View {
    @Environment(\.palette) private var p
    @ObservedObject var store: TunnelStore
    let session: TerminalSession
    /// 运行实例归属会话展示文案（按 run.session 查询，不依赖当前面板会话）
    var sessionLabel: (TerminalSession) -> String = { _ in "" }
    let onClose: () -> Void

    @State private var editing: TunnelConfig?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(p.scrim)
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(L10n.t("tunnel.title"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.snow)
                    Spacer()
                    SquallPrimaryButton(title: L10n.t("tunnel.add")) {
                        editing = TunnelConfig(kind: "L", name: "", bindHost: "127.0.0.1",
                                               bindPort: 0, destHost: "", destPort: 22, bookmarkHost: nil)
                    }
                    PaneIconButton(title: "×", disabled: false, action: onClose)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                Divider().overlay(p.line)

                if store.configs.isEmpty {
                    VStack(spacing: 8) {
                        Text(L10n.t("tunnel.empty"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.fog)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(store.configs) { config in
                                tunnelRow(config)
                            }
                        }
                        .padding(12)
                    }
                }
            }
            .frame(width: 480, height: 380)
            .background(RoundedRectangle(cornerRadius: Radii.panel).fill(p.ink2))
            .overlay(RoundedRectangle(cornerRadius: Radii.panel).stroke(p.line, lineWidth: 1))
            .shadow(color: Color.black.opacity(p.modalShadow.opacity),
                    radius: p.modalShadow.radius, y: p.modalShadow.y)
        }
        .background {
            Button("") { onClose() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .sheet(item: $editing) { config in
            TunnelEditSheet(config: config) { saved in
                if store.configs.contains(where: { $0.id == saved.id }) {
                    store.update(saved)
                } else {
                    store.add(saved)
                }
                editing = nil
            } onCancel: { editing = nil }
        }
    }

    @ViewBuilder
    private func tunnelRow(_ config: TunnelConfig) -> some View {
        let run = store.runs.first { $0.configId == config.id }
        let creating = store.startingSessions[config.id] != nil
        VStack(alignment: .leading, spacing: 6) {
            // 首行：类型 + 名称 + 启停（停止只作用于该配置对应的运行实例）
            HStack(spacing: 8) {
                Text(config.kind)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(p.amber)
                    .frame(width: 20)
                Text(config.name.isEmpty ? defaultName(config) : config.name)
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.snow)
                    .lineLimit(1)
                Spacer(minLength: 4)
                PaneIconButton(title: run == nil ? L10n.t("tunnel.start") : L10n.t("tunnel.stop"),
                               disabled: creating) {
                    Task {
                        if let run {
                            await store.stop(run)
                        } else {
                            await store.start(config, session: session)
                        }
                    }
                }
            }
            // 下方分列：保存的配置路径 / 运行实例归属会话 / 实际监听地址
            VStack(alignment: .leading, spacing: 4) {
                tunnelInfoRow(label: L10n.t("tunnel.configPath"),
                              value: configuredPath(config),
                              color: p.fog,
                              mono: true)
                tunnelInfoRow(label: L10n.t("tunnel.runningSession"),
                              value: run.map { sessionLabel($0.session) } ?? L10n.t("tunnel.notRunning"),
                              color: run != nil ? p.snow : p.fog,
                              mono: false)
                tunnelInfoRow(label: L10n.t("tunnel.listenAddress"),
                              value: listenText(run),
                              color: listenColor(run),
                              mono: true)
            }
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                PaneIconButton(title: L10n.t("common.edit"), disabled: creating) {
                    editing = config
                }
                PaneIconButton(title: L10n.t("sftp.delete"), disabled: creating) {
                    store.remove(config)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: Radii.small).fill(p.ink1))
    }

    /// 配置路径：保存的配置值（端口 0 仅表示自动，不当作实际监听端口）
    private func configuredPath(_ c: TunnelConfig) -> String {
        let bind = c.bindPort == 0 ? L10n.t("tunnel.autoPort") : String(c.bindPort)
        return "\(c.kind) \(c.bindHost):\(bind) → \(c.destHost):\(c.destPort)"
    }

    /// 实际监听：取活动实例的 run.message；无运行实例或未就绪时不推断地址
    private func listenText(_ run: TunnelRun?) -> String {
        guard let run else { return L10n.t("tunnel.notRunning") }
        if run.state == "active" {
            return run.message.isEmpty ? L10n.t("tunnel.state.active") : run.message
        }
        return L10n.t("tunnel.state." + run.state)
    }

    private func listenColor(_ run: TunnelRun?) -> Color {
        guard let run else { return p.fog }
        if run.state == "active" { return p.signal }
        if run.state == "failed" { return p.alert }
        return p.fog
    }

    private func tunnelInfoRow(label: String, value: String, color: Color, mono: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(p.fog)
                .frame(width: 64, alignment: .leading)
            Text(value.isEmpty ? "-" : value)
                .font(mono ? FontAssets.plexMono(11) : .system(size: 11.5))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func defaultName(_ c: TunnelConfig) -> String {
        "\(c.kind) \(c.destHost):\(c.destPort)"
    }

}

/// 隧道编辑表单
struct TunnelEditSheet: View {
    @Environment(\.palette) private var p
    let config: TunnelConfig
    let onCommit: (TunnelConfig) -> Void
    let onCancel: () -> Void

    @State private var kind = "L"
    @State private var name = ""
    @State private var bindHost = "127.0.0.1"
    @State private var bindPort = ""
    @State private var destHost = ""
    @State private var destPort = "22"

    var body: some View {
        SquallModal(title: L10n.t("tunnel.edit"), width: 420,
                    adaptsToAvailable: false, onDismiss: onCancel) {
            VStack(spacing: 10) {
                FormFieldRow(label: L10n.t("tunnel.kind")) {
                    SquallDropdown(
                        options: ["L", "R", "D"],
                        selection: $kind
                    )
                }
                FormFieldRow(label: L10n.t("tunnel.name")) {
                    SquallTextField(placeholder: L10n.t("tunnel.nameHint"), text: $name)
                }
                FormFieldRow(label: L10n.t("tunnel.bind")) {
                    HStack(spacing: 6) {
                        SquallTextField(placeholder: "127.0.0.1", text: $bindHost)
                        SquallTextField(placeholder: "0", text: $bindPort)
                            .frame(width: 64)
                    }
                }
                FormFieldRow(label: L10n.t("tunnel.dest")) {
                    HStack(spacing: 6) {
                        SquallTextField(placeholder: kind == "D" ? "-" : "host", text: $destHost)
                        SquallTextField(placeholder: "22", text: $destPort)
                            .frame(width: 64)
                    }
                }
                ModalButtonRow(
                    cancelTitle: L10n.t("common.cancel"),
                    onCancel: onCancel,
                    confirmTitle: L10n.t("common.ok"),
                    onConfirm: {
                        var c = config
                        c.kind = kind
                        c.name = name
                        c.bindHost = bindHost
                        c.bindPort = UInt16(bindPort) ?? 0
                        c.destHost = destHost
                        c.destPort = UInt16(destPort) ?? 0
                        onCommit(c)
                    }
                )
            }
        }
        .onAppear {
            kind = config.kind
            name = config.name
            bindHost = config.bindHost
            bindPort = config.bindPort == 0 ? "" : String(config.bindPort)
            destHost = config.destHost
            destPort = config.destPort == 0 ? "" : String(config.destPort)
        }
    }
}
