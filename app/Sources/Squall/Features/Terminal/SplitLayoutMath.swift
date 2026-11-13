import SwiftUI

// MARK: - 布局几何推导（单一路径来源）

/// 布局树的几何计算：真实布局、收缩标记、预设缩略图三处共用同一份算法，
/// 避免各算一遍导致「图示与真实布局不一致」。纯函数，无状态，可单测。
enum SplitLayoutMath {
    /// 分隔条几何厚度（视觉缝隙宽度；拖拽热区另由视图放大）
    static let thickness: CGFloat = 6

    struct PaneRect {
        let index: Int
        let rect: CGRect
    }

    struct DivisionRect {
        /// 路径标识（""=根，"l"=上/左子树，"r"=下/右子树），与比例写回时的 path 一致
        let path: String
        let axis: SplitAxis
        let ratio: Double
        /// 本分隔条所属的容器矩形
        let container: CGRect
        /// 分隔条自身矩形（厚度 = thickness）
        let rect: CGRect
    }

    /// 各窗格矩形
    /// 各窗格矩形
    static func panes(_ node: Box, in rect: CGRect) -> [PaneRect] {
        var out: [PaneRect] = []
        var skipped: [DivisionRect]? = nil
        walk(node, rect: rect, path: "", panes: &out, divisions: &skipped)
        return out
    }

    /// 各分隔条矩形
    static func divisions(_ node: Box, in rect: CGRect) -> [DivisionRect] {
        var out: [DivisionRect]? = []
        var skipped: [PaneRect] = []
        walk(node, rect: rect, path: "", panes: &skipped, divisions: &out)
        return out ?? []
    }

    private static func walk(_ node: Box, rect: CGRect, path: String,
                             panes: inout [PaneRect],
                             divisions: inout [DivisionRect]?) {
        switch node {
        case .pane(let index):
            panes.append(PaneRect(index: index, rect: rect))
        case .split(let axis, let ratio, let top, let bottom):
            if axis == .horizontal {
                let avail = max(0, rect.width - thickness)
                let headW = avail * ratio
                let headRect = CGRect(x: rect.minX, y: rect.minY, width: headW, height: rect.height)
                let divRect = CGRect(x: rect.minX + headW, y: rect.minY,
                                     width: thickness, height: rect.height)
                let tailRect = CGRect(x: divRect.maxX, y: rect.minY,
                                      width: max(0, rect.width - headW - thickness), height: rect.height)
                divisions?.append(DivisionRect(path: path, axis: .horizontal, ratio: ratio,
                                               container: rect, rect: divRect))
                walk(top, rect: headRect, path: path + "l", panes: &panes, divisions: &divisions)
                walk(bottom, rect: tailRect, path: path + "r", panes: &panes, divisions: &divisions)
            } else {
                let avail = max(0, rect.height - thickness)
                let headH = avail * ratio
                let headRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: headH)
                let divRect = CGRect(x: rect.minX, y: rect.minY + headH,
                                     width: rect.width, height: thickness)
                let tailRect = CGRect(x: rect.minX, y: divRect.maxY, width: rect.width,
                                      height: max(0, rect.height - headH - thickness))
                divisions?.append(DivisionRect(path: path, axis: .vertical, ratio: ratio,
                                               container: rect, rect: divRect))
                walk(top, rect: headRect, path: path + "l", panes: &panes, divisions: &divisions)
                walk(bottom, rect: tailRect, path: path + "r", panes: &panes, divisions: &divisions)
            }
        }
    }
}
