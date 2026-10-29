import AppKit
import Foundation

/// 单实例锁：文件锁 + 分布式通知激活已有实例（设计文档 M0-5）
final class InstanceLock {
    static let shared = InstanceLock()
    static let activateNotification = "local.squall.activate"

    private var fd: Int32 = -1

    private init() {}

    /// 尝试持有实例锁；失败则通知已有实例激活并退出当前进程
    func activateExistingOrHold() {
        let lockPath = Self.lockFilePath()
        fd = open(lockPath, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return } // 无法建锁时放行，不影响启动
        let ok = flock(fd, LOCK_EX | LOCK_NB)
        if ok == 0 {
            // 首实例：监听激活通知
            DistributedNotificationCenter.default().addObserver(
                self,
                selector: #selector(handleActivate),
                name: Notification.Name(Self.activateNotification),
                object: nil
            )
        } else {
            // 已有实例：通知其激活后退出
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name(Self.activateNotification),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            exit(0)
        }
    }

    @objc private func handleActivate() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    private static func lockFilePath() -> String {
        let support = NSHomeDirectory() + "/Library/Application Support/Squall"
        try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        return support + "/.instance.lock"
    }
}
