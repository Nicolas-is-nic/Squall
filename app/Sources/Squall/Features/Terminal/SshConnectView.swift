import SwiftUI

/// SSH 连接表单（M1：密码/私钥/ssh-agent 三种认证）
struct SshConnectView: View {
    @Environment(\.dismiss) private var dismiss
    let onConnect: (SessionConfigSwift) -> Void

    @State private var host = ""
    @State private var port = ""
    @State private var username = NSUserName()
    @State private var password = ""
    @State private var keyPath = ""
    @State private var passphrase = ""
    @State private var authMode = 0 // 0 密码 1 私钥 2 ssh-agent

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("ssh.connect.title")).font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text(L10n.t("ssh.host"))
                    TextField("192.168.1.10", text: $host)
                        .textFieldStyle(.roundedBorder)
                    Text(L10n.t("ssh.port"))
                    TextField("22", text: $port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 64)
                }
                GridRow {
                    Text(L10n.t("ssh.user"))
                    TextField("root", text: $username)
                        .textFieldStyle(.roundedBorder)
                    Text("")
                    Text("")
                }
                GridRow {
                    Text(L10n.t("ssh.auth"))
                    Picker("", selection: $authMode) {
                        Text(L10n.t("ssh.auth.password")).tag(0)
                        Text(L10n.t("ssh.auth.key")).tag(1)
                        Text(L10n.t("ssh.auth.agent")).tag(2)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 220)
                    Text("")
                    Text("")
                }
                if authMode == 1 {
                    GridRow {
                        Text(L10n.t("ssh.keyPath"))
                        TextField("~/.ssh/id_ed25519", text: $keyPath)
                            .textFieldStyle(.roundedBorder)
                        Text("")
                        Text("")
                    }
                    GridRow {
                        Text(L10n.t("ssh.passphrase"))
                        SecureField("", text: $passphrase)
                            .textFieldStyle(.roundedBorder)
                        Text("")
                        Text("")
                    }
                } else if authMode == 0 {
                    GridRow {
                        Text(L10n.t("ssh.password"))
                        SecureField("", text: $password)
                            .textFieldStyle(.roundedBorder)
                        Text("")
                        Text("")
                    }
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("ssh.connect"), action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(host.isEmpty || username.isEmpty || (authMode == 1 && keyPath.isEmpty))
            }
        }
        .padding()
        .frame(width: 460)
    }

    private func connect() {
        let cfg: SessionConfigSwift
        if authMode == 2 {
            cfg = SessionConfigSwift.sshAgent(host: host, port: UInt16(port), username: username)
        } else {
            let expandedKey = (keyPath as NSString).expandingTildeInPath
            cfg = SessionConfigSwift.ssh(
                host: host,
                port: UInt16(port),
                username: username,
                password: password,
                keyPath: authMode == 1 ? expandedKey : nil,
                passphrase: authMode == 1 && !passphrase.isEmpty ? passphrase : nil
            )
        }
        onConnect(cfg)
        dismiss()
    }
}
