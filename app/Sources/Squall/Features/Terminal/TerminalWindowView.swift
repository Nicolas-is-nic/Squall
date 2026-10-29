import SwiftUI

/// 主窗口：多标签终端容器（M0 为单会话形态，标签栏 M1 接入）
struct TerminalWindowView: View {
    @StateObject private var store = SessionStore()

    var body: some View {
        Group {
            if store.sessions.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "terminal")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text(L10n.t("terminal.empty"))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 当前显示最后一个会话；M1 替换为 TabView + TabStore
                if let current = store.sessions.last {
                    TerminalViewRepresentable(session: current)
                        .id(current.id)
                        .ignoresSafeArea(.container, edges: .bottom)
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: {
                    store.newLocalSession()
                }, label: {
                    Label(L10n.t("terminal.newLocal"), systemImage: "plus.square")
                })
                .keyboardShortcut("t", modifiers: .command)
                .help(L10n.t("terminal.newLocal"))
            }
        }
    }
}
