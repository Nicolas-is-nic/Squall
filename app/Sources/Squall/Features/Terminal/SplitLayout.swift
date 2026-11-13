import SwiftUI

// MARK: - 分屏布局树（M5a：递归 split + 七种参考布局预设）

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

/// 七种布局预设（对齐参考实现 分屏预设）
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
    /// 结构比较：忽略比例，只比轴向与窗格索引形状。
    /// 拖动过分隔条后 layout 的 ratio 与 build() 不同，直接判等会误判「不是当前预设」
    func matches(_ node: SplitNode) -> Bool {
        Self.structurallyEqual(build(), node)
    }

    private static func structurallyEqual(_ a: SplitNode, _ b: SplitNode) -> Bool {
        switch (a, b) {
        case let (.pane(x), .pane(y)):
            return x == y
        case let (.split(ax1, _, t1, b1), .split(ax2, _, t2, b2)):
            return ax1 == ax2 && structurallyEqual(t1, t2) && structurallyEqual(b1, b2)
        default:
            return false
        }
    }
}

/// 布局树渲染：按布局树计算各窗格矩形，窗格以稳定键常驻（关闭窗格/拖动分隔条不重建终端）。
/// 旧实现用递归 HSplit/VSplit 承载窗格：布局树形状一变（如关掉一个窗格）整棵子树重建，
/// SwiftTerm 视图被销毁 → 另一端终端内容被清空（2026-11-10 真机定位）。
struct SplitLayoutView<Pane: View>: View {
    let node: Box
    /// 窗格稳定键（传会话 id）：增删窗格时其余窗格视图身份不变
    var paneKey: (Int) -> String
    var onRatio: ((String, Double) -> Void)?
    @ViewBuilder let pane: (Int) -> Pane

    /// 拖动中的分隔条路径与预览比例：拖动期间只移动指示线，松手才提交。
    /// 旧实现用「累计位移 + DragGesture 默认局部坐标空间」，而命中区自身又被 offset 平移，
    /// 手势坐标跟着反馈成抖动（2026-11-13 定位：不跟手/左右乱跳的两个根因）
    @State private var dragPath: String?
    @State private var dragRatio: Double?
    /// 本次手势的按下点：系统打断后 onEnded 不执行，靠它识别「这是一次新手势」
    @State private var dragStart: CGPoint?
    /// 按下点与指示线中心的距离：避免首帧线条跳到指针正下方
    @State private var grabOffset: CGFloat = 0

    /// 拖拽热区宽度（视觉缝隙 6pt，热区 10pt，两侧各吃进窗格 2pt）
    private let hotspot: CGFloat = 10

    private struct PaneItem: Identifiable {
        let index: Int
        let key: String
        let rect: CGRect
        var id: String { key }
    }

    var body: some View {
        GeometryReader { geo in
            let area = CGRect(origin: .zero, size: geo.size)
            // 全局原点：手势用 .global 坐标空间，容器矩形是本视图局部坐标，两者相减换算
            let origin = geo.frame(in: .global).origin
            let panes = SplitLayoutMath.panes(node, in: area).map {
                PaneItem(index: $0.index, key: paneKey($0.index), rect: $0.rect)
            }
            let divisions = SplitLayoutMath.divisions(node, in: area)
            ZStack(alignment: .topLeading) {
                ForEach(panes) { item in
                    pane(item.index)
                        .frame(width: item.rect.width, height: item.rect.height)
                        .offset(x: item.rect.minX, y: item.rect.minY)
                }
                ForEach(divisions, id: \.path) { division in
                    dividerView(division, origin: origin)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            // 应用失去激活（切窗口 / Mission Control）时手势不会回调 onEnded，清掉拖动残留，
            // 否则琥珀指示线停在预览位置、下一次拖动沿用旧抓取偏移
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                resetDrag()
            }
        }
    }

    private func resetDrag() {
        dragPath = nil
        dragRatio = nil
        dragStart = nil
        grabOffset = 0
    }
    /// 分隔条：命中区固定不动（只有内部指示线随拖动位移），手势在当前拖动比例上做绝对换算
    @ViewBuilder
    private func dividerView(_ division: SplitLayoutMath.DivisionRect, origin: CGPoint) -> some View {
        let horizontal = division.axis == .horizontal
        let extent = horizontal ? division.container.width : division.container.height
        let avail = max(1, extent - SplitLayoutMath.thickness)
        let active = dragPath == division.path
        let preview = active ? CGFloat((dragRatio ?? division.ratio) - division.ratio) * avail : 0
        DividerHandle(axis: division.axis, active: active, lineOffset: preview)
            .frame(width: horizontal ? hotspot : division.container.width,
                   height: horizontal ? division.container.height : hotspot)
            .offset(x: horizontal ? division.rect.midX - hotspot / 2 : division.container.minX,
                    y: horizontal ? division.container.minY : division.rect.midY - hotspot / 2)
            .gesture(dragGesture(division, origin: origin, avail: avail))
    }

    private func dragGesture(_ division: SplitLayoutMath.DivisionRect,
                             origin: CGPoint, avail: CGFloat) -> some Gesture {
        let horizontal = division.axis == .horizontal
        let lineGlobal = horizontal ? origin.x + division.rect.midX : origin.y + division.rect.midY
        let containerStart = horizontal ? origin.x + division.container.minX : origin.y + division.container.minY
        return DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                // 新手势判定：路径不同，或按下点与记录不同（系统打断后 onEnded 不执行，
                // dragPath 会残留；靠 startLocation 变化自愈，避免沿用上次的 grabOffset）
                if dragPath != division.path || dragStart != value.startLocation {
                    dragPath = division.path
                    dragStart = value.startLocation
                    dragRatio = nil
                    let pointer = horizontal ? value.startLocation.x : value.startLocation.y
                    grabOffset = pointer - lineGlobal
                }
                let pointer = (horizontal ? value.location.x : value.location.y) - grabOffset
                dragRatio = min(0.9, max(0.1, (pointer - containerStart) / avail))
            }
            .onEnded { _ in
                if dragPath == division.path, let ratio = dragRatio {
                    onRatio?(division.path, ratio)
                }
                resetDrag()
            }
    }
}

/// 分隔条：视觉线 1pt（拖动中 2pt amber），拖拽热区由父视图 frame 决定（10pt），
/// 命中区自身不随拖动位移，只有内部指示线按 lineOffset 移动
struct DividerHandle: View {
    @Environment(\.palette) private var p
    let axis: SplitAxis
    /// 拖动中：指示线高亮
    let active: Bool
    /// 指示线相对槽位中心的位移（拖动预览）
    let lineOffset: CGFloat

    /// 悬停：热区淡底色提示可抓取（拖动中常显）
    @State private var hovered = false

    var body: some View {
        ZStack {
            // 可见线 1pt（拖动中 2pt amber）
            Rectangle()
                .fill(active ? p.amber : p.line)
                .frame(width: axis == .horizontal ? (active ? 2 : 1) : nil,
                       height: axis == .vertical ? (active ? 2 : 1) : nil)
                .offset(x: axis == .horizontal ? lineOffset : 0,
                        y: axis == .vertical ? lineOffset : 0)
            // 热区：撑满父视图给的 10pt；拖动中淡琥珀底、悬停淡 line 底，强化「抓得住」的反馈
            Rectangle()
                .fill(active ? p.amber.opacity(0.25)
                      : (hovered ? p.line.opacity(0.45) : Color.clear))
                .contentShape(Rectangle())
        }
        .onHover { hover in
            hovered = hover
            if hover {
                if axis == .horizontal {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.resizeUpDown.push()
                }
            } else if !active {
                NSCursor.pop()
            }
        }
    }
}
