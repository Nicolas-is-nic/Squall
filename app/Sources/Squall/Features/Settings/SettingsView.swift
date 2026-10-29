import SwiftUI

/// 设置面板（M1 首版：附录 A 全部 P0 键）
struct SettingsView: View {
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TabView {
            terminalTab.tabItem { Label(L10n.t("settings.terminal"), systemImage: "textformat") }
            connectionTab.tabItem { Label(L10n.t("settings.connection"), systemImage: "network") }
            generalTab.tabItem { Label(L10n.t("settings.general"), systemImage: "gearshape") }
        }
        .frame(width: 420, height: 320)
    }

    private var terminalTab: some View {
        Form {
            Stepper(value: $settings.fontSize, in: 8...32, step: 1) {
                HStack {
                    Text(L10n.t("settings.fontSize"))
                    Spacer()
                    Text("\(Int(settings.fontSize))")
                        .foregroundStyle(.secondary)
                }
            }
            Stepper(value: $settings.scrollback, in: 100...100000, step: 100) {
                HStack {
                    Text(L10n.t("settings.scrollback"))
                    Spacer()
                    Text("\(settings.scrollback)")
                        .foregroundStyle(.secondary)
                }
            }
            Picker(L10n.t("settings.cursorStyle"), selection: $settings.cursorStyle) {
                Text(L10n.t("settings.cursor.block")).tag("block")
                Text(L10n.t("settings.cursor.bar")).tag("bar")
                Text(L10n.t("settings.cursor.underline")).tag("underline")
            }
            Toggle(L10n.t("settings.cursorBlink"), isOn: $settings.cursorBlink)
            TextField(L10n.t("settings.terminalType"), text: $settings.terminalType)
        }
        .padding()
    }

    private var connectionTab: some View {
        Form {
            HStack {
                Text(L10n.t("settings.readyTimeout"))
                Spacer()
                TextField("50000", value: $settings.sshReadyTimeout, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                Text("ms").foregroundStyle(.secondary)
            }
            HStack {
                Text(L10n.t("settings.keepaliveInterval"))
                Spacer()
                TextField("10000", value: $settings.keepaliveInterval, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                Text("ms").foregroundStyle(.secondary)
            }
            Stepper(value: $settings.keepaliveCountMax, in: 1...60) {
                HStack {
                    Text(L10n.t("settings.keepaliveCount"))
                    Spacer()
                    Text("\(settings.keepaliveCountMax)")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
    }

    private var generalTab: some View {
        Form {
            TextField(L10n.t("settings.execMac"), text: $settings.execMac)
            Picker(L10n.t("settings.language"), selection: $settings.language) {
                Text(L10n.t("settings.language.system")).tag("system")
                Text("简体中文").tag("zh")
                Text("English").tag("en")
            }
            if settings.language != "system" || L10n.language != "system" {
                Text(L10n.t("settings.language.restartHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}
