import SwiftUI

// MARK: - 分屏布局树（M5a：递归 split + 七种 ANCHOR 布局预设）

/// 布局树节点：叶子 = 窗格索引；分支 = 轴向 + 比例
indirect enum SplitNode: Codable, Equatable {
    case pane(Int)
    case split(axis: SplitAxis, ratio: Double, top: Box, bottom: Box)

    enum CodingKeys: String, CodingKey {
        case pane
        case split
        case axis
        case ratio
        case top
        case bottom
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let idx = try c.decodeIfPresent(Int.self, forKey: .pane) {
            self = .pane(idx)
        } else {
            self = .split(
                axis: try c.decode(SplitAxis.self, forKey: .axis),
                ratio: try c.decode(Double.self, forKey: .ratio),
                top: try c.decode(SplitNode.self, forKey: .top),
                bottom: try c.decode(SplitNode.self, forKey: .bottom))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pane(let idx):
            try c.encode(idx, forKey: .pane)
        case .split(let axis, let ratio, let top, let bottom):
            try c.encode(axis, forKey: .axis)
            try c.encode(ratio, forKey: .ratio)
            try c.encode(top, forKey: .top)
            try c.encode(bottom, forKey: .bottom)
        }
    }
}

enum SplitAxis: String, Codable {
    case horizontal // 左右分
    case vertical   // 上下分
}

typealias Box = SplitNode

/// 七种布局预设（对齐 ANCHOR 分屏预设）
enum SplitPreset: String, CaseIterable, Identifiable {
    case single       // 单窗格
    case twoColumns   // 左右
    case twoRows      // 上下
    case threeColumns // 三列
    case threeRows    // 三行
    case twoTopOneBottom // 上二下一
    case oneTopTwoBottom // 上一下二

    var id: String { rawValue }

    /// 预设窗格数
    var paneCount: Int {
        switch self {
        case .single: 1
        case .twoColumns, .twoRows: 2
        case .threeColumns, .threeRows, .twoTopOneBottom, .oneTopTwoBottom: 3
        }
    }

    var label: String {
        L10n.t("split.preset.\(rawValue)")
    }

    /// 生成布局树
    func build() -> Box {
        switch self {
        case .single:
            .pane(0)
        case .twoColumns:
            .split(axis: .horizontal, ratio: 0.5,
                   top: .pane(0), bottom: .pane(1))
        case .twoRows:
            .split(axis: .vertical, ratio: 0.5,
                   top: .pane(0), bottom: .pane(1))
        case .threeColumns:
            .split(axis: .horizontal, ratio: 0.666,
                   top: .pane(0),
                   bottom: .split(axis: .horizontal, ratio: 0.5, top: .pane(1), bottom: .pane(2)))
        case .threeRows:
            .split(axis: .vertical, ratio: 0.666,
                   top: .pane(0),
                   bottom: .split(axis: .vertical, ratio: 0.5, top: .pane(1), bottom: .pane(2)))
        case .twoTopOneBottom:
            .split(axis: .vertical, ratio: 0.5,
                   top: .split(axis: .horizontal, ratio: 0.5, top: .pane(0), bottom: .pane(1)),
                   bottom: .pane(2))
        case .oneTopTwoBottom:
            .split(axis: .vertical, ratio: 0.5,
                   top: .pane(0),
                   bottom: .split(axis: .horizontal, ratio: 0.5, top: .pane(1), bottom: .pane(2)))
        }
    }
}

/// 布局树渲染：递归 HSplit/VSplit + 可拖分隔条（拖动改比例）
struct SplitLayoutView<Pane: View>: View {
    @Environment(\.palette) private var p
    let node: Box
    /// 比例回调（路径索引用 "l/r" 序列定位）
    var onRatio: ((String, Double) -> Void)?
    @ViewBuilder let pane: (Int) -> Pane

    var body: some View {
        render(node, path: "")
    }

    /// 递归渲染（AnyView 断开不透明类型自引用）
    private func render(_ node: Box, path: String) -> AnyView {
        switch node {
        case .pane(let idx):
            AnyView(pane(idx))
        case .split(let axis, let ratio, let top, let bottom):
            if axis == .horizontal {
                AnyView(HSplit(path: path, ratio: ratio, onRatio: onRatio) {
                    render(top, path: path + "l")
                } bottom: {
                    render(bottom, path: path + "r")
                })
            } else {
                AnyView(VSplit(path: path, ratio: ratio, onRatio: onRatio) {
                    render(top, path: path + "l")
                } bottom: {
                    render(bottom, path: path + "r")
                })
            }
        }
    }
}

/// 左右分隔容器（拖动分隔条调比例）
struct HSplit<Top: View, Bottom: View>: View {
    @Environment(\.palette) private var p
    let path: String
    @State var ratio: Double
    var onRatio: ((String, Double) -> Void)?
    @ViewBuilder let top: () -> Top
    @ViewBuilder let bottom: () -> Bottom

    init(path: String, ratio: Double, onRatio: ((String, Double) -> Void)?,
         @ViewBuilder top: @escaping () -> Top,
         @ViewBuilder bottom: @escaping () -> Bottom) {
        self.path = path
        _ratio = State(initialValue: ratio)
        self.onRatio = onRatio
        self.top = top
        self.bottom = bottom
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                top()
                    .frame(width: max(80, geo.size.width * ratio - 2))
                DividerHandle(axis: .horizontal) { delta in
                    let newRatio = min(0.9, max(0.1, ratio + delta / geo.size.width))
                    ratio = newRatio
                    onRatio?(path, newRatio)
                }
                .frame(width: 4)
                bottom()
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

/// 上下分隔容器
struct VSplit<Top: View, Bottom: View>: View {
    @Environment(\.palette) private var p
    let path: String
    @State var ratio: Double
    var onRatio: ((String, Double) -> Void)?
    @ViewBuilder let top: () -> Top
    @ViewBuilder let bottom: () -> Bottom

    init(path: String, ratio: Double, onRatio: ((String, Double) -> Void)?,
         @ViewBuilder top: @escaping () -> Top,
         @ViewBuilder bottom: @escaping () -> Bottom) {
        self.path = path
        _ratio = State(initialValue: ratio)
        self.onRatio = onRatio
        self.top = top
        self.bottom = bottom
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                top()
                    .frame(height: max(60, geo.size.height * ratio - 2))
                DividerHandle(axis: .vertical) { delta in
                    let newRatio = min(0.9, max(0.1, ratio + delta / geo.size.height))
                    ratio = newRatio
                    onRatio?(path, newRatio)
                }
                .frame(height: 4)
                bottom()
                    .frame(maxHeight: .infinity)
            }
        }
    }
}

/// 分隔条（line 色 2px 热区 6px；拖动回调增量）
struct DividerHandle: View {
    @Environment(\.palette) private var p
    let axis: SplitAxis
    let onDrag: (CGFloat) -> Void

    @State private var dragging = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(p.line)
            Rectangle()
                .fill(dragging ? p.amber.opacity(0.6) : .clear)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            dragging = true
                            onDrag(axis == .horizontal ? value.translation.width : value.translation.height)
                        }
                        .onEnded { _ in dragging = false }
                )
        }
        .onHover { hover in
            if hover {
                if axis == .horizontal {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.resizeUpDown.push()
                }
            } else if dragging {
                // 拖动中保持
            } else {
                NSCursor.pop()
            }
        }
    }
}
