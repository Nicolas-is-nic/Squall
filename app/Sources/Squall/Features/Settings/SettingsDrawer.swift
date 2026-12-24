import SwiftUI

// MARK: - 设置抽屉（方案 6 章：右侧滑入 380px，ink2 底，左边框 line）
//
// 内容沿用 M1 设置项（附录 A P0 键全集），容器与字段换皮：
// 区块用 dr-sec 折叠组（5.6），字段用 fld 体系（标签 58 右对齐 + 自绘输入/下拉/开关）。

struct SettingsDrawer: View {
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.palette) private var p
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            // 透明捕获层：点击抽屉外关闭
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)

            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 10) {
                        CollapseSection(title: L10n.t("settings.terminal")) {
                            terminalFields
                        }
                        CollapseSection(title: L10n.t("settings.connection")) {
                            connectionFields
                        }
                        CollapseSection(title: L10n.t("settings.general")) {
                            generalFields
                        }
                        CollapseSection(title: L10n.t("settings.sftpSection")) {
                            sftpFields
                        }
                        CollapseSection(title: L10n.t("settings.proxySection")) {
                            proxyFields
                        }
                    }
                    .padding(12)
                }
            }
            .frame(width: 380)
            .frame(maxHeight: .infinity)
            .background(p.ink2)
            .overlay(alignment: .leading) {
                Rectangle().fill(p.line).frame(width: 1)
            }
        }
    }

    // MARK: SFTP 与传输字段（M2b：附录 A P1 键收口）


    /// 抽屉字段行：标签列 120（58 装不下「Keepalive 间隔」「本地面板起始目录」等中英长标签，会折行 2~3 行）
    private func drawerField(_ label: String, @ViewBuilder content: @escaping () -> some View) -> some View {
        FormFieldRow(label: label, labelWidth: 120, labelAlignment: .leading, content: content)
    }
    @State private var editorText = ""
    @State private var startDirText = ""

    private var sftpFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            drawerField(L10n.t("settings.showHidden")) {
                SquallToggle(isOn: $settings.sftpShowHidden)
            }
            drawerField(L10n.t("settings.dragDrop")) {
                SquallDropdown(
                    options: [L10n.t("settings.dragDrop.ask"), L10n.t("settings.dragDrop.overwrite"), L10n.t("settings.dragDrop.skip")],
                    selection: Binding(
                        get: {
                            switch settings.dragDropBehavior {
                            case "overwrite": return L10n.t("settings.dragDrop.overwrite")
                            case "skip": return L10n.t("settings.dragDrop.skip")
                            default: return L10n.t("settings.dragDrop.ask")
                            }
                        },
                        set: { label in
                            if label == L10n.t("settings.dragDrop.overwrite") { settings.dragDropBehavior = "overwrite" }
                            else if label == L10n.t("settings.dragDrop.skip") { settings.dragDropBehavior = "skip" }
                            else { settings.dragDropBehavior = "ask" }
                        }
                    )
                )
            }
            drawerField(L10n.t("settings.externalEditor")) {
                // 静止展示从头部省略，聚焦/复制/保存始终使用完整原值
                PathInputField(placeholder: "/usr/local/bin/vim", text: $editorText)
            }
            drawerField(L10n.t("settings.startDir")) {
                PathInputField(placeholder: L10n.t("settings.startDirHint"), text: $startDirText)
            }
            drawerField(L10n.t("settings.autoRefresh")) {
                SquallToggle(isOn: $settings.autoRefreshSftp)
            }
            drawerField(L10n.t("settings.dblClickTransfer")) {
                SquallToggle(isOn: $settings.dblClickTransfer)
            }
            drawerField(L10n.t("settings.colSize")) {
                SquallToggle(isOn: Binding(
                    get: { settings.fileProps.contains("size") },
                    set: { on in
                        settings.fileProps = on
                            ? (settings.fileProps + ["size"])
                            : settings.fileProps.filter { $0 != "size" }
                    }
                ))
            }
            drawerField(L10n.t("settings.colDate")) {
                SquallToggle(isOn: Binding(
                    get: { settings.fileProps.contains("modifyTime") },
                    set: { on in
                        settings.fileProps = on
                            ? (settings.fileProps + ["modifyTime"])
                            : settings.fileProps.filter { $0 != "modifyTime" }
                    }
                ))
            }
        }
        .onAppear {
            editorText = settings.externalEditor
            startDirText = settings.startDirectoryLocal
        }
        .onChange(of: editorText) { settings.externalEditor = $0 }
        .onChange(of: startDirText) { settings.startDirectoryLocal = $0 }
    }

    // MARK: 连接与重连字段（M5b）

    @State private var proxyText = ""

    private var proxyFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            drawerField(L10n.t("settings.globalProxy")) {
                SquallToggle(isOn: $settings.enableGlobalProxy)
            }
            drawerField(L10n.t("settings.defaultProxy")) {
                SquallTextField(placeholder: "socks5://127.0.0.1:1080", text: $proxyText)
            }
            drawerField(L10n.t("settings.autoReconnect")) {
                SquallToggle(isOn: $settings.autoReconnect)
            }
        }
        .onAppear { proxyText = settings.defaultProxy }
        .onChange(of: proxyText) { settings.defaultProxy = $0 }
    }

    // MARK: 头部：标题 + 关闭

    @State private var closeHover = false

    private var header: some View {
        HStack {
            Text(L10n.t("settings.title"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(p.snow)
            Spacer()
            Button(action: onClose) {
                Text("×")
                    .font(.system(size: 15))
                    .foregroundStyle(closeHover ? p.amber : p.fog)
                    // 命中区 32×32（原 24），保留紧凑视觉
                    .frame(width: 32, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: Radii.small)
                            .fill(closeHover ? p.ink1 : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { closeHover = $0 }
            .animation(p.hoverAnimation, value: closeHover)
            .accessibilityLabel(Text(L10n.t("common.close")))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }

    // MARK: 终端区字段

    @State private var fontSizeText = ""
    @State private var scrollbackText = ""
    @State private var readyTimeoutText = ""
    @State private var keepaliveIntervalText = ""

    @ViewBuilder
    private var terminalFields: some View {
        drawerField(L10n.t("theme.mode")) {
            SquallDropdown(
                options: ColorMode.allCases.map { theme.description(for: $0) },
                selection: Binding(
                    get: { theme.description(for: theme.mode) },
                    set: { label in
                        if let mode = ColorMode.allCases.first(where: { theme.description(for: $0) == label }),
                           mode != theme.mode {
                            theme.mode = mode
                        }
                    }
                ))
        }
        terminalThemeField("theme.lightTerminalTheme", $theme.lightTerminalTheme)
        terminalThemeField("theme.darkTerminalTheme", $theme.darkTerminalTheme)
        // 字号：fld 行 + 数值输入（12~24 约束，应用即改终端字体）
        drawerField(L10n.t("settings.fontSize")) {
            NumberFieldRow(value: Int(settings.fontSize), range: 12...24) {
                settings.fontSize = Double($0)
            }
        }
        drawerField(L10n.t("settings.scrollback")) {
            NumberFieldRow(value: settings.scrollback, range: 100...100_000, step: 100) {
                settings.scrollback = $0
            }
        }
        drawerField(L10n.t("settings.cursorStyle")) {
            SquallDropdown(
                options: [L10n.t("settings.cursor.block"), L10n.t("settings.cursor.bar"), L10n.t("settings.cursor.underline")],
                selection: Binding(
                    get: { cursorStyleLabel(settings.cursorStyle) },
                    set: { settings.cursorStyle = cursorStyleKey($0) }
                ))
        }
        drawerField(L10n.t("settings.cursorBlink")) {
            HStack {
                SquallToggle(isOn: $settings.cursorBlink)
                Spacer()
            }
        }
        drawerField(L10n.t("settings.terminalType")) {
            SquallTextField(placeholder: "xterm-256color", text: $settings.terminalType)
        }
    }

    private func terminalThemeField(_ key: String, _ value: Binding<TerminalThemeID>) -> some View {
        drawerField(L10n.t(key)) {
            SquallDropdown(
                options: TerminalThemeID.allCases.map(\.title),
                selection: Binding(
                    get: { value.wrappedValue.title },
                    set: { label in
                        if let id = TerminalThemeID.allCases.first(where: { $0.title == label }) {
                            value.wrappedValue = id
                        }
                    }
                ))
        }
    }

    // MARK: 连接区字段

    @ViewBuilder
    private var connectionFields: some View {
        drawerField(L10n.t("settings.readyTimeout")) {
            NumberFieldRow(value: Int(settings.sshReadyTimeout), range: 1000...600_000, step: 1000, suffix: "ms") {
                settings.sshReadyTimeout = Double($0)
            }
        }
        drawerField(L10n.t("settings.keepaliveInterval")) {
            NumberFieldRow(value: Int(settings.keepaliveInterval), range: 0...600_000, step: 1000, suffix: "ms") {
                settings.keepaliveInterval = Double($0)
            }
        }
        drawerField(L10n.t("settings.keepaliveCount")) {
            NumberFieldRow(value: settings.keepaliveCountMax, range: 1...60) {
                settings.keepaliveCountMax = $0
            }
        }
    }

    // MARK: 通用区字段

    @ViewBuilder
    private var generalFields: some View {
        drawerField(L10n.t("settings.execMac")) {
            // 本地 Shell 路径静止展示从头部省略，聚焦/复制/保存始终使用完整原值
            PathInputField(placeholder: "/bin/zsh", text: $settings.execMac)
        }
        drawerField(L10n.t("settings.language")) {
            VStack(alignment: .leading, spacing: 4) {
                SquallDropdown(
                    options: [L10n.t("settings.language.system"), "简体中文", "English"],
                    selection: Binding(
                        get: { languageLabel(settings.language) },
                        set: { settings.language = languageKey($0) }
                    ))
                Text(L10n.t("settings.language.restartHint"))
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog.opacity(0.8))
            }
        }
    }

    // MARK: 光标风格 ↔ key 映射

    private func cursorStyleLabel(_ key: String) -> String {
        switch key {
        case "bar": return L10n.t("settings.cursor.bar")
        case "underline": return L10n.t("settings.cursor.underline")
        default: return L10n.t("settings.cursor.block")
        }
    }

    private func cursorStyleKey(_ label: String) -> String {
        if label == L10n.t("settings.cursor.bar") { return "bar" }
        if label == L10n.t("settings.cursor.underline") { return "underline" }
        return "block"
    }

    // MARK: 语言 ↔ key 映射

    private func languageLabel(_ key: String) -> String {
        switch key {
        case "zh": return "简体中文"
        case "en": return "English"
        default: return L10n.t("settings.language.system")
        }
    }

    private func languageKey(_ label: String) -> String {
        if label == "简体中文" { return "zh" }
        if label == "English" { return "en" }
        return "system"
    }
}

// MARK: - 数值字段行（fld 体系）：-/+ 按钮 + 数值文本 + 单位

struct NumberFieldRow: View {
    @Environment(\.palette) private var p
    let value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    var suffix: String = ""
    let onChange: (Int) -> Void

    var body: some View {
        HStack(spacing: 6) {
            NumberStepButton(symbol: "−", enabled: value > range.lowerBound) { apply(value - step) }
            Text("\(value)")
                .font(FontAssets.plexMono(12))
                .foregroundStyle(p.snow)
                .frame(minWidth: 52)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: Radii.button).fill(p.ink0))
            NumberStepButton(symbol: "+", enabled: value < range.upperBound) { apply(value + step) }
            if !suffix.isEmpty {
                Text(suffix)
                    .font(.system(size: 11))
                    .foregroundStyle(p.fog)
            }
            Spacer()
        }
    }

    private func apply(_ newValue: Int) {
        onChange(min(range.upperBound, max(range.lowerBound, newValue)))
    }
}


/// 数值步进按钮：26×26 命中区，边界时置灰不可点
private struct NumberStepButton: View {
    @Environment(\.palette) private var p
    let symbol: String
    let enabled: Bool
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(symbol)
                .font(.system(size: 13))
                .foregroundStyle(!enabled ? p.dot : (hover ? p.amber : p.fog))
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: Radii.small).fill(p.ink0))
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .stroke(hover && enabled ? p.amber : p.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
    }
}

/// 路径/文本展示输入框：静止时从头部省略显示，聚焦后显示完整原值并可编辑；
/// 显示层不写回绑定值，避免把截断文本写进设置。
private struct PathInputField: View {
    @Environment(\.palette) private var p
    let placeholder: String
    @Binding var text: String

    @FocusState private var focused: Bool
    @State private var hover = false

    var body: some View {
        ZStack(alignment: .leading) {
            if !focused {
                Text(text.isEmpty ? placeholder : text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(text.isEmpty ? p.fog : p.snow)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(false)
            }
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(p.snow)
                .focused($focused)
                .opacity(focused ? 1 : 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: Radii.button)
                .fill(p.ink0)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.button)
                .stroke(focused ? p.wave : (hover ? p.fog : p.line), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}
