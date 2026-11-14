import SwiftUI

/// Squall 应用入口：单窗口 + 终端主界面
@main
struct SquallApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(L10n.t("app.title")) {
            MainWindowView()
                .frame(minWidth: LayoutMetrics.windowMinWidth,
                       minHeight: LayoutMetrics.windowMinHeight)
        }
        .defaultSize(width: LayoutMetrics.windowDefaultWidth,
                     height: LayoutMetrics.windowDefaultHeight)
    }
}

/// 应用代理：接管单实例锁与激活事件
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var instanceLock: InstanceLock?

    func applicationDidFinishLaunching(_ notification: Notification) {
        instanceLock = InstanceLock.shared
        instanceLock?.activateExistingOrHold()

        // 注册打包字体（Maple Mono / IBM Plex Mono，SIL OFL）
        FontAssets.registerAll()
        // 外部编辑暂存清理：上次退出遗留的暂存没有基线可依，启动即清
        ExternalEditStore.wipeStale()
        // 前台激活（swift run 启动时确保成为常规应用并开窗）
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // 冒烟自证：0.2 秒后上报窗口数（M0-9 验证辅助）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let titles = NSApp.windows.compactMap { $0.title }.filter { !$0.isEmpty }
            NSLog("[Squall] 冒烟: 窗口数=%d 标题=%@ 主窗口=%@",
                  NSApp.windows.count,
                  titles.joined(separator: ","),
                  NSApp.mainWindow != nil ? "有" : "无")
        }
    }
}
