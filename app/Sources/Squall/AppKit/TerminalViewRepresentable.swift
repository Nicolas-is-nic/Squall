import AppKit
import SwiftUI
import SwiftTerm

// MARK: - Squall 终端视图（右键捕获子类）

final class SquallTerminalView: TerminalView {
    var onRightClick: ((NSPoint) -> Void)?
    /// 左键点击回调（分屏焦点跟随；先于 SwiftTerm 自身处理）
    var onFocusPick: (() -> Void)?
    /// 浮层命中门：设置抽屉/管理器/模态等 SwiftUI 浮层打开时置 true，
    /// hitTest 让出（NSView 子视图在 AppKit hitTest 中先于 overlay 命中，
    /// 渲染 z 序与命中序不一致——曾致连接态下抽屉按钮悬停变色但点击无反应，
    /// 按住拖动还会拖移窗口 + 终端文字被拖选）
    var overlayHitTestGate = false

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
        return super.hitTest(point)
    }
}

// MARK: - SwiftTerm 终端视图的 SwiftUI 包装（AppKit 集成层，设计文档第 3 章）
///
/// 职责：NSViewRepresentable 包装、终端输出喂入、尺寸变化回传、
/// 链接点击走默认处理器（cmd+点击）、终端主题应用（3.2 联动）。
struct TerminalViewRepresentable: NSViewRepresentable {
    let session: TerminalSession
    var onRightClick: ((NSPoint) -> Void)?
    var onFocusPick: (() -> Void)?
    /// 浮层命中门（见 SquallTerminalView.overlayHitTestGate 注释）
    var overlayHitTestGate = false

    func makeNSView(context: Context) -> SquallTerminalView {
        let view = SquallTerminalView(frame: .zero)
        view.font = Self.terminalFont(size: SettingsStore.shared.fontSize)
        view.terminalDelegate = context.coordinator
        // 终端配色：按当前 UI 主题应用（3.2；UI 暗 → 琥珀暗，UI 亮 → 纸白）
        Self.applyTerminalTheme(to: view)
        view.onRightClick = onRightClick
        view.onFocusPick = onFocusPick
        view.overlayHitTestGate = overlayHitTestGate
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
        DispatchQueue.main.async { [weak view] in
            view?.window?.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ nsView: SquallTerminalView, context: Context) {
        Self.applyTerminalTheme(to: nsView)
        let size = SettingsStore.shared.fontSize
        if abs(nsView.font.pointSize - size) > 0.5 {
            nsView.font = Self.terminalFont(size: size)
        }
        nsView.onRightClick = onRightClick
        nsView.onFocusPick = onFocusPick
        nsView.overlayHitTestGate = overlayHitTestGate
    }
    /// 终端字体：Maple Mono（3.4，默认 16，设置可调 12~24）；缺失回退系统等宽
    static func terminalFont(size: CGFloat) -> NSFont {
        NSFont(name: "Maple Mono", size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// 应用终端主题（背景/前景/光标/选区/ANSI 16 色）
    @MainActor
    static func applyTerminalTheme(to view: TerminalView) {
        let theme = ThemeManager.shared.terminalTheme
        view.nativeBackgroundColor = theme.background
        view.nativeForegroundColor = theme.foreground
        view.caretColor = theme.cursor
        view.selectedTextBackgroundColor = theme.selection
        view.terminal.installPalette(colors: theme.ansi.map { SwiftTerm.Color(nsColor: $0) })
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
