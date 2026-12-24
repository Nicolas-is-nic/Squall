import AppKit
import SwiftUI
import SwiftTerm

/// 每个窗格只持有自己的终端引用，搜索和菜单不遍历窗口中的其他终端。
@MainActor
final class TerminalViewReference {
    weak var view: SquallTerminalView?
}

// MARK: - Squall 终端视图（右键捕获子类）

final class SquallTerminalView: TerminalView {
    var onRightClick: ((NSPoint) -> Void)?
    var isInputTarget = false

    func requestInputFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isInputTarget, !self.overlayHitTestGate else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    /// 左键点击回调（分屏焦点跟随；先于 SwiftTerm 自身处理）
    var onFocusPick: (() -> Void)?
    /// 浮层命中门：设置抽屉/管理器/模态等 SwiftUI 浮层打开时置 true，
    /// hitTest 让出（NSView 子视图在 AppKit hitTest 中先于 overlay 命中，
    /// 渲染 z 序与命中序不一致——曾致连接态下抽屉按钮悬停变色但点击无反应，
    /// 按住拖动还会拖移窗口 + 终端文字被拖选）
    var overlayHitTestGate = false
    /// 右侧命中排除宽（快速命令侧栏占位，1.3.1）：命中点落在窗口右边缘该宽度内时让出。
    /// 侧栏是 SwiftUI 布局、终端是 AppKit 子视图，hitTest 先于 SwiftUI 命中——
    /// 终端 frame 未及时收窄时会把侧栏区域的点击吃掉（真机实测 x=1270 仍命中终端）。
    var trailingHitInset: CGFloat = 0

    override func mouseDown(with event: NSEvent) {
        onFocusPick?()
        super.mouseDown(with: event)
    }


    override func rightMouseDown(with event: NSEvent) {
        onFocusPick?()
        // 右键即聚焦：保证 Esc 能被本视图拦截（键盘事件走第一响应者）
        window?.makeFirstResponder(self)
        onRightClick?(NSEvent.mouseLocation)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if overlayHitTestGate { return nil }
        // 侧栏区域让出命中（优先于 super，避免布局滞后时抢走侧栏按钮点击）
        if trailingHitInset > 0, let window {
            let winPoint = convert(point, to: nil)
            if winPoint.x > window.frame.width - trailingHitInset {
                return nil
            }
        }
        let result = super.hitTest(point)
        return result
    }
}

// MARK: - SwiftTerm 终端视图的 SwiftUI 包装（AppKit 集成层，设计文档第 3 章）
///
/// 职责：NSViewRepresentable 包装、终端输出喂入、尺寸变化回传、
/// 链接点击走默认处理器（cmd+点击）、终端主题应用（3.2 联动）。
struct TerminalViewRepresentable: NSViewRepresentable {
    let session: TerminalSession
    var terminalReference: TerminalViewReference? = nil
    var isInputTarget = true
    var onRightClick: ((NSPoint) -> Void)?
    var onFocusPick: (() -> Void)?
    /// 浮层命中门（见 SquallTerminalView.overlayHitTestGate 注释）
    var overlayHitTestGate = false
    /// 右侧命中排除宽（快速命令侧栏占位，见 SquallTerminalView.trailingHitInset 注释）
    var trailingHitInset: CGFloat = 0
    /// 终端外观设置：由 TerminalTabView 观察 SettingsStore 后以「值」传入。
    /// 直接在这里读 SettingsStore 单例不会触发 updateNSView（全仓只有设置抽屉观察它），
    /// 曾致字号/回滚行数/光标样式改完不生效
    let terminalTheme: TerminalThemeID
    var fontSize: Double = 16
    var scrollback: Int = 3000
    var cursorStyleKey: String = "block"
    var cursorBlink: Bool = false

    func makeNSView(context: Context) -> SquallTerminalView {
        let view = SquallTerminalView(frame: .zero)
        view.font = Self.terminalFont(size: fontSize)
        view.terminalDelegate = context.coordinator
        // 终端配色：按当前 UI 主题应用（3.2；UI 暗 → 琥珀暗，UI 亮 → 纸白）
        Self.applyTerminalTheme(terminalTheme.colors, to: view)
        terminalReference?.view = view
        view.isInputTarget = isInputTarget
        view.onRightClick = onRightClick
        view.onFocusPick = onFocusPick
        view.overlayHitTestGate = overlayHitTestGate
        view.trailingHitInset = trailingHitInset
        // 输出流：Rust → actor → SwiftTerm 喂入（订阅即冲积压）
        let session = self.session
        let streamTask = Task { @MainActor [weak view] in
            let dataStream = await session.subscribeData()
            for await chunk in dataStream {
                guard let view else { return }
                let bytes = [UInt8](chunk)
                view.feed(byteArray: bytes[...])
            }
        }
        context.coordinator.streamTask = streamTask

        // 视图就绪后请求焦点，键盘输入直达
        view.requestInputFocus()
        return view
    }
    func updateNSView(_ nsView: SquallTerminalView, context: Context) {
        Self.applyTerminalTheme(terminalTheme.colors, to: nsView)
        Self.applyAppearance(to: nsView, fontSize: fontSize, scrollback: scrollback,
                             cursorStyleKey: cursorStyleKey, cursorBlink: cursorBlink)
        let shouldFocus = isInputTarget && (!nsView.isInputTarget
            || (nsView.overlayHitTestGate && !overlayHitTestGate))
        nsView.isInputTarget = isInputTarget
        terminalReference?.view = nsView
        nsView.onRightClick = onRightClick
        nsView.onFocusPick = onFocusPick
        nsView.overlayHitTestGate = overlayHitTestGate
        nsView.trailingHitInset = trailingHitInset
        if shouldFocus { nsView.requestInputFocus() }
    }

    /// 外观下发：逐项比对后应用。没有比对时每次 body 求值都会重建调色板并触发终端重排
    @MainActor
    static func applyAppearance(to view: SquallTerminalView, fontSize: Double, scrollback: Int,
                                cursorStyleKey: String, cursorBlink: Bool) {
        if abs(view.font.pointSize - fontSize) > 0.5 {
            view.font = terminalFont(size: fontSize)
        }
        if view.terminal.options.scrollback != scrollback {
            view.terminal.changeScrollback(max(100, scrollback))
        }
        let style = cursorStyle(key: cursorStyleKey, blink: cursorBlink)
        if view.terminal.options.cursorStyle != style {
            // 必须走 setCursorStyle：直接写 options.cursorStyle 不会触发 cursorStyleChanged，光标不重绘
            view.terminal.setCursorStyle(style)
        }
    }

    /// 设置项 → SwiftTerm 光标样式（block/bar/underline × 闪烁）
    static func cursorStyle(key: String, blink: Bool) -> CursorStyle {
        switch key {
        case "bar": return blink ? .blinkBar : .steadyBar
        case "underline": return blink ? .blinkUnderline : .steadyUnderline
        default: return blink ? .blinkBlock : .steadyBlock
        }
    }

    /// 终端字体：Maple Mono（3.4，默认 16，设置可调 12~24）；缺失回退系统等宽
    static func terminalFont(size: CGFloat) -> NSFont {
        NSFont(name: "Maple Mono", size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// 应用终端主题（背景/前景/光标/选区/ANSI 16 色）
    @MainActor
    /// 应用终端主题（背景/前景/光标/选区/ANSI 16 色）；已一致时直接返回，
    /// 否则任何设置项变化都会重建调色板并触发整屏重排
    static func applyTerminalTheme(_ theme: TerminalTheme, to view: TerminalView) {
        if view.nativeBackgroundColor == theme.background,
           view.nativeForegroundColor == theme.foreground,
           view.caretColor == theme.cursor,
           view.selectedTextBackgroundColor == theme.selection {
            return
        }
        view.nativeBackgroundColor = theme.background
        view.nativeForegroundColor = theme.foreground
        view.caretColor = theme.cursor
        view.selectedTextBackgroundColor = theme.selection
        view.installColors(theme.ansi.map { SwiftTerm.Color(nsColor: $0) })
    }

    static func dismantleNSView(_ nsView: SquallTerminalView, coordinator: Coordinator) {
        coordinator.streamTask?.cancel()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    /// 终端事件协调器：实现 SwiftTerm 委托，桥接会话 actor。
    /// 委托方法在主线程回调（SwiftTerm 保证），故显式标注 @MainActor 分派。
    final class Coordinator: NSObject, TerminalViewDelegate {
        let session: TerminalSession
        var streamTask: Task<Void, Never>?

        init(session: TerminalSession) {
            self.session = session
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            let cols = UInt16(clamping: newCols)
            let rows = UInt16(clamping: newRows)
            Task {
                try? await session.resize(cols: cols, rows: rows)
            }
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            // 标签标题更新在 M1 多标签接入
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let payload = Data(data)
            Task {
                try? await session.write(payload)
            }
        }
        func scrolled(source: TerminalView, position: Double) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
