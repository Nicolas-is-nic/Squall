import SwiftUI

// MARK: - 通用控件（5.6 表单体系 / 5.7 按钮体系）

/// 普通按钮（5.7 btn）：边框 line 透明底 文字 snow 12 圆角 5；hover 边框 fog
struct SquallButton: View {
    @Environment(\.palette) private var p
    let title: String
    var action: () -> Void
    /// 置灰禁点（幂等兜底的可见形态）
    var disabled = false

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(disabled ? p.fog.opacity(0.5) : p.snow)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .overlay(
                    RoundedRectangle(cornerRadius: Radii.button)
                        .stroke(hover && !disabled ? p.fog : p.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { if !disabled { hover = $0 } }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}

/// 主按钮（5.7 btn pri）：amber 底，文字暗色（亮色主题白字）；hover 提亮
struct SquallPrimaryButton: View {
    @Environment(\.palette) private var p
    let title: String
    var action: () -> Void
    /// 置灰禁点（幂等兜底的可见形态）
    var disabled = false

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(disabled ? p.fog.opacity(0.7) : p.priText)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: Radii.button)
                        .fill(disabled ? p.dot : (hover && !disabled ? p.priHoverBg : p.amber))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { if !disabled { hover = $0 } }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}

/// 文字按钮（危险操作用：hover 变 alert）
struct SquallTextButton: View {
    @Environment(\.palette) private var p
    let title: String
    var danger = false
    var action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(hover ? (danger ? p.alert : p.amber) : p.fog)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}

/// 表单输入框（5.6 fld 输入框）：ink0 底 line 边框 圆角 5；聚焦 wave（不发光）
struct SquallTextField: View {
    @Environment(\.palette) private var p
    let placeholder: String
    @Binding var text: String
    var secure = false
    /// 等宽字体（命令文本等场景）
    var mono = false
    var focusOnAppear = false

    @State private var focused = false
    @FocusState private var keyFocused: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            // 自绘占位符：系统默认灰色在深浅主题下都过暗（「点了没反应」同类的可见性问题）
            if text.isEmpty {
                Text(placeholder)
                    .font(mono ? FontAssets.plexMono(12.5) : .system(size: 12.5))
                    .foregroundStyle(p.fog)
                    .allowsHitTesting(false)
            }
            Group {
                if secure {
                    SecureField("", text: $text)
                        .textFieldStyle(.plain)
                } else {
                    TextField("", text: $text)
                        .textFieldStyle(.plain)
                }
            }
        }
        .font(mono ? FontAssets.plexMono(12.5) : .system(size: 12.5))
        .foregroundStyle(p.snow)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: Radii.button)
                .fill(p.ink0)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.button)
                .stroke(focused ? p.wave : p.line, lineWidth: 1)
        )
        .focused($keyFocused)
        .onChange(of: keyFocused) { focused = $0 }
        .task {
            guard focusOnAppear else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            keyFocused = true
        }
    }
}

/// 字段行（5.6 fld）：标签 58 右对齐 fog 12 + 输入框弹性宽
struct FormFieldRow<Content: View>: View {
    @Environment(\.palette) private var p
    let label: String
    /// 标签列宽（默认 58；设置抽屉等长标签场景传更宽值）
    var labelWidth: CGFloat = 58
    /// 标签对齐（默认右对齐；设置抽屉左对齐更自然）
    var labelAlignment: HorizontalAlignment = .trailing
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
                .frame(width: labelWidth,
                       alignment: Alignment(horizontal: labelAlignment, vertical: .center))
            content()
        }
    }
}

/// 可折叠分组（5.6 dr-sec）：边框 line 底 ink1 圆角 7；摘要行 ▸ 展开旋转 90°
struct CollapseSection<Content: View>: View {
    @Environment(\.palette) private var p
    let title: String
    @ViewBuilder let content: () -> Content

    @State private var expanded = false
    @State private var headerHover = false
    /// 内容淡入用的透明度（高度不参与动画，见下面展开分支的注释）
    @State private var contentOpacity: Double = 1

    var body: some View {
        VStack(spacing: 0) {
            // 高度变化不进动画：折叠区在 ScrollView 里，全部收起时内容高度小于可视区，
            // ScrollView 没有可滚动余量就不会重新测量——最后一个区块会停在 0 高
            // （表现为「点了没反应，先展开别的区块才出现」）。这里改成立刻布局 + 内容淡入
            Button(action: { expanded.toggle() }) {
                HStack(spacing: 6) {
                    // 箭头旋转与分组内容淡入使用相同的动画策略
                    Text("▸")
                        .font(.system(size: 10))
                        .foregroundStyle(p.fog)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(p.menuAnimation, value: expanded)
                    Text(title)
                        .font(.system(size: 12.5))
                        .foregroundStyle(headerHover ? p.amber : p.snow)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { headerHover = $0 }

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                .padding(.leading, 12)
                .padding(.trailing, 12)
                .padding(.bottom, 12)
                // 先量出真实高度（不参与动画），再单独做透明度淡入
                .fixedSize(horizontal: false, vertical: true)
                .opacity(contentOpacity)
                .onAppear {
                    // 减少动态效果时直接显示，不先置零，避免闪一下
                    if p.reduceMotion {
                        contentOpacity = 1
                    } else {
                        contentOpacity = 0
                        withAnimation(p.menuAnimation) { contentOpacity = 1 }
                    }
                }
                .onDisappear { contentOpacity = 1 }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: Radii.menu)
                .fill(p.ink1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.menu)
                .stroke(p.line, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }
}

/// 下拉选择（5.6）：ink2 底 line 边框 圆角 5；选中项暗 #2a2216 文字 amber。
/// `overlayMode = true` 时选项列表改为浮层覆盖：不参与布局流、不推挤下方内容，
/// 再点触发器收起（1.3.1 快速命令弹窗用；默认 false 保持既有 inline 行为）。
struct SquallDropdown: View {
    @Environment(\.palette) private var p
    let options: [String]
    @Binding var selection: String
    var overlayMode = false

    @State private var open = false

    @ViewBuilder
    var body: some View {
        if overlayMode {
            // 浮层模式：列表自触发器底部向下覆盖，父布局高度不变
            trigger
                .overlay(alignment: .topLeading) {
                    if open {
                        optionList.padding(.top, 28)
                    }
                }
                .zIndex(open ? 20 : 0)
                .accessibilityLabel(Text(selection))
        } else {
            VStack(spacing: 2) {
                trigger
                if open {
                    optionList
                }
            }
            .accessibilityLabel(Text(selection))
        }
    }

    private var trigger: some View {
        Button(action: { open.toggle() }) {
            HStack {
                Text(selection)
                    .font(.system(size: 12))
                    .foregroundStyle(p.snow)
                Spacer()
                Text("▾")
                    .font(.system(size: 9))
                    .foregroundStyle(p.fog)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: Radii.button)
                    .fill(p.ink2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radii.button)
                    .stroke(p.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var optionList: some View {
        VStack(spacing: 0) {
            ForEach(options, id: \.self) { opt in
                Button(action: {
                    selection = opt
                    open = false
                }) {
                    HStack {
                        Text(opt)
                            .font(.system(size: 12, weight: opt == selection ? .semibold : .regular))
                            .foregroundStyle(opt == selection ? p.dropdownSelectedText : p.snow)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(opt == selection ? p.dropdownSelectedBg : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: Radii.button)
                .fill(p.ink2)
                .shadow(color: Color.black.opacity(p.modalShadow.opacity),
                        radius: 8, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.button)
                .stroke(p.line, lineWidth: 1)
        )
        .zIndex(10)
    }
}

/// 开关（5.6 Switch）：轨道选中 amber / 未选 dot，把手白，约 28×16
struct SquallToggle: View {
    @Environment(\.palette) private var p
    @Binding var isOn: Bool

    var body: some View {
        Button(action: { isOn.toggle() }) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(isOn ? p.amber : p.dot)
                    .frame(width: 28, height: 16)
                Circle()
                    .fill(Color.white)
                    .frame(width: 12, height: 12)
                    .offset(x: isOn ? 14 : 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(p.hoverAnimation, value: isOn)
    }
}
