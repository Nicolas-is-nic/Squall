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

    /// 拖动中的分隔条路径与累计位移：拖动期间只移动指示线，松手才提交比例。
    /// 旧实现每帧写布局树 → 终端 NSView 连续 resize/重排，肉眼可见抖动（2026-11-10）
    @State private var dragPath: String?
    @State private var dragDelta: CGFloat = 0

    private struct PaneItem: Identifiable {
        let index: Int
        let key: String
        let rect: CGRect
        var id: String { key }
    }

    private struct DividerItem: Identifiable {
        let path: String
        let axis: SplitAxis
        let ratio: Double
        let container: CGRect
        let rect: CGRect
        var id: String { path }
    }

    private struct LayoutModel {
        var panes: [PaneItem] = []
        var dividers: [DividerItem] = []
    }

    var body: some View {
        GeometryReader { geo in
            let model = layout(in: CGRect(origin: .zero, size: geo.size))
            ZStack(alignment: .topLeading) {
                ForEach(model.panes) { item in
                    pane(item.index)
                        .frame(width: item.rect.width, height: item.rect.height)
                        .offset(x: item.rect.minX, y: item.rect.minY)
                }
                ForEach(model.dividers) { divider in
                    let active = dragPath == divider.path
                    let extent = divider.axis == .horizontal
                        ? divider.container.width : divider.container.height
                    DividerHandle(axis: divider.axis, active: active, onDrag: { delta in
                        if dragPath != divider.path {
                            dragPath = divider.path
                            dragDelta = 0
                        }
                        // 预览位移限制在 10%~90% 比例区间内
                        let minDelta = (0.1 - divider.ratio) * extent
                        let maxDelta = (0.9 - divider.ratio) * extent
                        dragDelta = min(maxDelta, max(minDelta, dragDelta + delta))
                    }, onEnd: {
                        guard dragPath == divider.path, extent > 0 else { return }
                        let ratio = min(0.9, max(0.1, divider.ratio + dragDelta / extent))
                        onRatio?(divider.path, ratio)
                        dragPath = nil
                        dragDelta = 0
                    })
                    .frame(width: divider.axis == .horizontal ? 6 : divider.container.width,
                           height: divider.axis == .vertical ? 6 : divider.container.height)
                    .offset(x: divider.rect.minX + (divider.axis == .horizontal && active ? dragDelta : 0),
                            y: divider.rect.minY + (divider.axis == .vertical && active ? dragDelta : 0))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }

    private func layout(in rect: CGRect) -> LayoutModel {
        var model = LayoutModel()
        collect(node, rect: rect, path: "", into: &model)
        return model
    }

    private func collect(_ node: Box, rect: CGRect, path: String, into model: inout LayoutModel) {
        switch node {
        case .pane(let idx):
            model.panes.append(PaneItem(index: idx, key: paneKey(idx), rect: rect))
        case .split(let axis, let ratio, let top, let bottom):
            let thickness: CGFloat = 6
            if axis == .horizontal {
                let avail = max(0, rect.width - thickness)
                let topW = avail * ratio
                let topRect = CGRect(x: rect.minX, y: rect.minY, width: topW, height: rect.height)
                let divRect = CGRect(x: rect.minX + topW, y: rect.minY,
                                     width: thickness, height: rect.height)
                let botRect = CGRect(x: divRect.maxX, y: rect.minY,
                                     width: max(0, rect.width - topW - thickness), height: rect.height)
                model.dividers.append(DividerItem(path: path, axis: .horizontal, ratio: ratio,
                                                  container: rect, rect: divRect))
                collect(top, rect: topRect, path: path + "l", into: &model)
                collect(bottom, rect: botRect, path: path + "r", into: &model)
            } else {
                let avail = max(0, rect.height - thickness)
                let topH = avail * ratio
                let topRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: topH)
                let divRect = CGRect(x: rect.minX, y: rect.minY + topH,
                                     width: rect.width, height: thickness)
                let botRect = CGRect(x: rect.minX, y: divRect.maxY, width: rect.width,
                                     height: max(0, rect.height - topH - thickness))
                model.dividers.append(DividerItem(path: path, axis: .vertical, ratio: ratio,
                                                  container: rect, rect: divRect))
                collect(top, rect: topRect, path: path + "l", into: &model)
                collect(bottom, rect: botRect, path: path + "r", into: &model)
            }
        }
    }
}

/// 分隔条（line 色 2px 热区 6px；拖动回调增量）
struct DividerHandle: View {
    @Environment(\.palette) private var p
    let axis: SplitAxis
    /// 拖动中：指示线高亮（比例由父视图在松手时提交）
    let active: Bool
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void

    @State private var dragging = false
    /// 上一事件累计位移：只取增量叠加（累计值直接叠加会让比例一帧打到上下限）
    @State private var lastTranslation: CGFloat = 0

    var body: some View {
        ZStack {
            // 可见线 1px（拖动中 2px amber）；6px 热区由外层容器 frame 决定
            Rectangle()
                .fill(active ? p.amber : p.line)
                .frame(width: axis == .horizontal ? (active ? 2 : 1) : nil,
                       height: axis == .vertical ? (active ? 2 : 1) : nil)
            Rectangle()
                .fill(dragging ? p.amber.opacity(0.25) : Color.clear)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            dragging = true
                            let current = axis == .horizontal
                                ? value.translation.width : value.translation.height
                            let delta = current - lastTranslation
                            lastTranslation = current
                            onDrag(delta)
                        }
                        .onEnded { _ in
                            dragging = false
                            lastTranslation = 0
                            onEnd()
                        }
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
