import SwiftUI

// MARK: - SFTP 对话框：冲突四选（M2b）与权限编辑（M2a）

/// 冲突四选：合并（续传）/覆盖/重命名/跳过 + 全部应用
struct ConflictDialog: View {
    @Environment(\.palette) private var p
    let request: ConflictRequest
    let respond: (ConflictDecision, Bool) -> Void

    @State private var applyAll = false

    var body: some View {
        SquallModal(title: L10n.t("sftp.conflict.title"), width: 440, onDismiss: {
            respond(.skip, false)
        }) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("sftp.conflict.desc", request.name))
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.fog)

                HStack(spacing: 16) {
                    LabelBlock(label: request.isUpload
                               ? L10n.t("sftp.conflict.source")
                               : L10n.t("sftp.conflict.remote"),
                               value: FileFormat.size(request.sourceSize))
                    LabelBlock(label: request.isUpload
                               ? L10n.t("sftp.conflict.dest")
                               : L10n.t("sftp.conflict.local"),
                               value: FileFormat.size(request.destSize))
                }

                if request.protectedTarget {
                    Text(L10n.t("sftp.batch.busy")).foregroundStyle(p.amber)
                } else {
                    HStack(spacing: 8) {
                        SquallToggle(isOn: $applyAll)
                        Text(L10n.t("sftp.conflict.applyAll"))
                            .font(.system(size: 12))
                            .foregroundStyle(p.fog)
                        Spacer()
                    }
                }

                let renamed = renameCandidate(request.name)

                HStack(spacing: 10) {
                    SquallButton(title: L10n.t("sftp.conflict.skip")) {
                        respond(.skip, applyAll)
                    }
                    if !request.batch && !request.protectedTarget {
                        SquallButton(title: L10n.t("sftp.conflict.merge")) { respond(.merge, false) }
                    }
                    // 按钮只留短标题（候选名过长会把按钮撑成两行）；
                    // 重命名提示紧邻动作，只说明会自动追加序号，不承诺最终名称
                    VStack(alignment: .leading, spacing: 4) {
                        SquallButton(title: L10n.t("sftp.conflict.rename")) {
                            respond(.renameTo(renamedBase(request.name)), false)
                        }
                        Text(L10n.t("sftp.conflict.renameHint", renamed))
                            .font(.system(size: 11))
                            .foregroundStyle(p.fog)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if !request.protectedTarget {
                        SquallPrimaryButton(title: L10n.t("sftp.conflict.overwrite")) { respond(.overwrite, applyAll) }
                    }
                }
            }
        }
    }

    private func renamedBase(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let suffix = ext.isEmpty ? "-1" : "-1." + ext
        return base + suffix
    }

    private func renameCandidate(_ name: String) -> String { renamedBase(name) }

    private struct LabelBlock: View {
        @Environment(\.palette) private var p
        let label: String
        let value: String

        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog)
                Text(value)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(p.snow)
            }
        }
    }
}

/// 权限编辑器：rwx 九格 + 八进制输入（M2a 增删改之权限）
struct PermissionEditor: View {
    @Environment(\.palette) private var p
    let entryName: String
    let initial: UInt32
    let onApply: (UInt32) -> Void
    let onCancel: () -> Void

    @State private var perm: UInt32 = 0

    var body: some View {
        SquallModal(title: L10n.t("sftp.perm") + " · " + entryName, width: 380,
                    adaptsToAvailable: false, onDismiss: onCancel) {
            VStack(alignment: .leading, spacing: 12) {
                permGrid
                HStack(spacing: 8) {
                    Text(L10n.t("sftp.perm.octal"))
                        .font(.system(size: 12))
                        .foregroundStyle(p.fog)
                    Text(FileFormat.permission(perm))
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(p.amber)
                }
                ModalButtonRow(
                    cancelTitle: L10n.t("common.cancel"),
                    onCancel: onCancel,
                    confirmTitle: L10n.t("common.ok"),
                    onConfirm: { onApply(perm) }
                )
            }
        }
        .onAppear { perm = initial & 0o777 }
    }

    private var permGrid: some View {
        let titles = [L10n.t("sftp.perm.owner"), L10n.t("sftp.perm.group"), L10n.t("sftp.perm.other")]
        return VStack(spacing: 6) {
            HStack(spacing: 0) {
                Text("")
                    .frame(width: 58)
                ForEach(["r", "w", "x"], id: \.self) { b in
                    Text(b)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(p.fog)
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 0) {
                    Text(titles[row])
                        .font(.system(size: 12))
                        .foregroundStyle(p.fog)
                        .frame(width: 58, alignment: .trailing)
                    ForEach(0..<3, id: \.self) { col in
                        let mask: UInt32 = 1 << (8 - UInt32(row * 3 + col))
                        Toggle("", isOn: Binding(
                            get: { (perm & mask) != 0 },
                            set: { on in
                                if on { perm |= mask } else { perm &= ~mask }
                            }
                        ))
                        .toggleStyle(.switch)
                        .tint(p.amber)
                        .frame(maxWidth: .infinity)
                        .labelsHidden()
                    }
                }
            }
        }
    }
}
