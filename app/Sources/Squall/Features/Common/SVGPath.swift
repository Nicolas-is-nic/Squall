import SwiftUI

// MARK: - SVG path 解析器（antd 图标 path 数据 -> SwiftUI Path）

/// 解析 SVG path 字符串（M/L/H/V/C/S/Q/T/A/Z 及小写相对形式）
/// 覆盖 antd 图标用到的全部命令；弧线按 SVG 规范转三次贝塞尔
enum SVGPath {
    /// 解析 path 数据；坐标按 SVG 语义构建（y 向下为正）
    static func parse(_ source: String) -> Path {
        var parser = Parser(source: source)
        return parser.parse()
    }

    // MARK: - 解析器内部实现

    private struct Parser {
        let scalars: [Character]
        var index = 0

        init(source: String) {
            scalars = Array(source)
        }

        mutating func parse() -> Path {
            var path = Path()
            var current = CGPoint.zero       // 当前点
            var subpathStart = CGPoint.zero  // 子路径起点（Z 回跳用）
            var lastControl: CGPoint?        // 上一贝塞尔控制点（S/T 反射用）

            while let cmd = nextCommand() {
                switch cmd {
                case "M", "m":
                    if let pt = readPoint(relative: cmd.isLowercase, from: current) {
                        current = pt
                        subpathStart = pt
                        path.move(to: pt)
                    }
                    // M 后续坐标组隐式按 L 处理
                    while let pt = readPoint(relative: cmd.isLowercase, from: current) {
                        current = pt
                        path.addLine(to: pt)
                    }
                    lastControl = nil
                case "L", "l":
                    while let pt = readPoint(relative: cmd.isLowercase, from: current) {
                        current = pt
                        path.addLine(to: pt)
                    }
                    lastControl = nil
                case "H", "h":
                    while let x = nextNumber() {
                        if cmd.isLowercase { current.x += x } else { current.x = x }
                        path.addLine(to: current)
                    }
                    lastControl = nil
                case "V", "v":
                    while let y = nextNumber() {
                        if cmd.isLowercase { current.y += y } else { current.y = y }
                        path.addLine(to: current)
                    }
                    lastControl = nil
                case "C", "c":
                    while let (c1, c2, pt) = readCurve(relative: cmd.isLowercase, from: current) {
                        path.addCurve(to: pt, control1: c1, control2: c2)
                        lastControl = c2
                        current = pt
                    }
                case "S", "s":
                    while let (c2, pt) = readPairToPoint(relative: cmd.isLowercase, from: current) {
                        let c1 = lastControl.map { reflect($0, around: current) } ?? current
                        path.addCurve(to: pt, control1: c1, control2: c2)
                        lastControl = c2
                        current = pt
                    }
                case "Q", "q":
                    while let (control, pt) = readPairToPoint(relative: cmd.isLowercase, from: current) {
                        addQuad(&path, from: current, control: control, to: pt)
                        lastControl = control
                        current = pt
                    }
                case "T", "t":
                    while let pt = readPoint(relative: cmd.isLowercase, from: current) {
                        // 平滑二次延续：控制点取上次控制点反射，无则以当前点为控制点
                        let control = lastControl.map { reflect($0, around: current) } ?? current
                        addQuad(&path, from: current, control: control, to: pt)
                        lastControl = control
                        current = pt
                    }
                case "A", "a":
                    while let arc = readArc(relative: cmd.isLowercase, from: current) {
                        addArcSegments(&path, from: current, arc: arc)
                        current = arc.to
                    }
                    lastControl = nil
                case "Z", "z":
                    path.closeSubpath()
                    current = subpathStart
                    lastControl = nil
                default:
                    break
                }
            }
            return path
        }

        // MARK: 词法

        /// 跳过空白与逗号分隔符
        mutating func skipSeparators() {
            while index < scalars.count {
                let c = scalars[index]
                if c.isWhitespace || c == "," { index += 1 } else { break }
            }
        }

        /// 读下一个数字（支持 1.5 -.5 1e-3 及 1-1 粘连形式）
        mutating func nextNumber() -> CGFloat? {
            skipSeparators()
            var text = ""
            while index < scalars.count {
                let c = scalars[index]
                if c.isNumber || c == "." || c == "e" || c == "E" {
                    text.append(c)
                    index += 1
                } else if (c == "-" || c == "+") {
                    // 符号只允许出现在开头或 e 之后，否则属于下一个数字
                    if text.isEmpty || text.hasSuffix("e") || text.hasSuffix("E") {
                        text.append(c)
                        index += 1
                    } else {
                        break
                    }
                } else {
                    break
                }
            }
            guard !text.isEmpty, let value = Double(text) else { return nil }
            return CGFloat(value)
        }

        /// 读下一个命令字母；若光标停在坐标上则复用上一命令（隐式重复）
        mutating func nextCommand() -> Character? {
            skipSeparators()
            guard index < scalars.count else { return nil }
            let c = scalars[index]
            if c.isLetter {
                index += 1
                return c
            }
            // 非字母：坐标组隐式复用上一命令；首次就遇到非字母则放弃
            return nil
        }

        // MARK: 坐标组读取

        mutating func readPoint(relative: Bool, from base: CGPoint) -> CGPoint? {
            guard let x = nextNumber(), let y = nextNumber() else { return nil }
            return relative ? CGPoint(x: base.x + x, y: base.y + y) : CGPoint(x: x, y: y)
        }

        mutating func readCurve(relative: Bool, from base: CGPoint) -> (CGPoint, CGPoint, CGPoint)? {
            guard let c1 = readPoint(relative: relative, from: base),
                  let c2 = readPoint(relative: relative, from: base),
                  let pt = readPoint(relative: relative, from: base) else { return nil }
            return (c1, c2, pt)
        }

        mutating func readPairToPoint(relative: Bool, from base: CGPoint) -> (CGPoint, CGPoint)? {
            guard let p1 = readPoint(relative: relative, from: base),
                  let p2 = readPoint(relative: relative, from: base) else { return nil }
            return (p1, p2)
        }

        struct ArcParams {
            var radiusX: CGFloat
            var radiusY: CGFloat
            var rotation: CGFloat // 度
            var largeArc: Bool
            var sweep: Bool
            var to: CGPoint
        }

        mutating func readArc(relative: Bool, from base: CGPoint) -> ArcParams? {
            guard let rx = nextNumber(), let ry = nextNumber(),
                  let rot = nextNumber(), let large = readFlag(),
                  let sweep = readFlag(),
                  let pt = readPoint(relative: relative, from: base) else { return nil }
            return ArcParams(radiusX: rx, radiusY: ry, rotation: rot, largeArc: large, sweep: sweep, to: pt)
        }

        /// 读弧线标志位（0/1，可能紧跟数字无分隔）
        mutating func readFlag() -> Bool? {
            skipSeparators()
            guard index < scalars.count, scalars[index] == "0" || scalars[index] == "1" else { return nil }
            defer { index += 1 }
            return scalars[index] == "1"
        }

        // MARK: 几何

        func reflect(_ p: CGPoint, around center: CGPoint) -> CGPoint {
            CGPoint(x: 2 * center.x - p.x, y: 2 * center.y - p.y)
        }

        /// 二次贝塞尔升阶为三次（SwiftUI Path 无 addQuad）
        func addQuad(_ path: inout Path, from: CGPoint, control: CGPoint, to: CGPoint) {
            let c1 = CGPoint(x: from.x + 2 / 3 * (control.x - from.x),
                             y: from.y + 2 / 3 * (control.y - from.y))
            let c2 = CGPoint(x: to.x + 2 / 3 * (control.x - to.x),
                             y: to.y + 2 / 3 * (control.y - to.y))
            path.addCurve(to: to, control1: c1, control2: c2)
        }

        /// 椭圆弧转三次贝塞尔（SVG 规范 F.6.5 端点参数化算法）
        func addArcSegments(_ path: inout Path, from: CGPoint, arc: ArcParams) {
            let rx = abs(arc.radiusX), ry = abs(arc.radiusY)
            guard rx > 0, ry > 0 else {
                path.addLine(to: arc.to)
                return
            }
            let phi = arc.rotation * .pi / 180
            let cosPhi = cos(phi), sinPhi = sin(phi)

            // 端点差旋转到圆坐标
            let dx = (from.x - arc.to.x) / 2
            let dy = (from.y - arc.to.y) / 2
            let x1p = cosPhi * dx + sinPhi * dy
            let y1p = -sinPhi * dx + cosPhi * dy

            // 半径修正（端点距超出直径时放大）
            let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
            var rx2 = rx, ry2 = ry
            if lambda > 1 {
                let s = sqrt(lambda)
                rx2 = rx * s
                ry2 = ry * s
            }

            // 圆心
            let sign: CGFloat = (arc.largeArc != arc.sweep) ? 1 : -1
            let num = rx2 * rx2 * ry2 * ry2 - rx2 * rx2 * y1p * y1p - ry2 * ry2 * x1p * x1p
            let den = rx2 * rx2 * y1p * y1p + ry2 * ry2 * x1p * x1p
            let coef = (den == 0) ? 0 : sign * sqrt(max(0, num / den))
            let cxp = coef * rx2 * y1p / ry2
            let cyp = -coef * ry2 * x1p / rx2
            let cx = cosPhi * cxp - sinPhi * cyp + (from.x + arc.to.x) / 2
            let cy = sinPhi * cxp + cosPhi * cyp + (from.y + arc.to.y) / 2

            // 起止角（带符号角度）
            func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
                let dot = ux * vx + uy * vy
                let len = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
                var a = acos(max(-1, min(1, dot / (len == 0 ? 1 : len))))
                if ux * vy - uy * vx < 0 { a = -a }
                return a
            }
            let theta1 = angle(1, 0, (x1p - cxp) / rx2, (y1p - cyp) / ry2)
            var dTheta = angle((x1p - cxp) / rx2, (y1p - cyp) / ry2,
                               (-x1p - cxp) / rx2, (-y1p - cyp) / ry2)
            if !arc.sweep && dTheta > 0 { dTheta -= 2 * .pi }
            if arc.sweep && dTheta < 0 { dTheta += 2 * .pi }

            // 分段贝塞尔（每段不超过 90 度）
            let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2))))
            let delta = dTheta / CGFloat(segments)
            let t = 4 / 3 * tan(delta / 4)
            var theta = theta1

            for _ in 0..<segments {
                let cos1 = cos(theta), sin1 = sin(theta)
                let cos2 = cos(theta + delta), sin2 = sin(theta + delta)

                let start = CGPoint(
                    x: cx + rx2 * cosPhi * cos1 - ry2 * sinPhi * sin1,
                    y: cy + rx2 * sinPhi * cos1 + ry2 * cosPhi * sin1
                )
                let end = CGPoint(
                    x: cx + rx2 * cosPhi * cos2 - ry2 * sinPhi * sin2,
                    y: cy + rx2 * sinPhi * cos2 + ry2 * cosPhi * sin2
                )
                let d1x = -rx2 * cosPhi * sin1 - ry2 * sinPhi * cos1
                let d1y = -rx2 * sinPhi * sin1 + ry2 * cosPhi * cos1
                let d2x = -rx2 * cosPhi * sin2 - ry2 * sinPhi * cos2
                let d2y = -rx2 * sinPhi * sin2 + ry2 * cosPhi * cos2

                path.addLine(to: start) // 对齐到精确段起点
                path.addCurve(
                    to: end,
                    control1: CGPoint(x: start.x + t * d1x, y: start.y + t * d1y),
                    control2: CGPoint(x: end.x - t * d2x, y: end.y - t * d2y)
                )

                theta += delta
            }
            path.addLine(to: arc.to) // 对齐到精确终点
        }
    }
}
