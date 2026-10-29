import AppKit
import SwiftUI
import SwiftTerm

/// SwiftTerm 终端视图的 SwiftUI 包装（AppKit 集成层，设计文档第 3 章）。
///
/// 职责：NSViewRepresentable 包装、终端输出喂入、尺寸变化回传、
/// 链接点击走默认处理器（cmd+点击）。
struct TerminalViewRepresentable: NSViewRepresentable {
    let session: TerminalSession

    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.font = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        view.terminalDelegate = context.coordinator

        // 输出流：Rust → actor → SwiftTerm 喂入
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

    func updateNSView(_ nsView: TerminalView, context: Context) {}

    static func dismantleNSView(_ nsView: TerminalView, coordinator: Coordinator) {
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
