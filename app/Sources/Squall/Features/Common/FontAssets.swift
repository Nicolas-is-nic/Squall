import SwiftUI

// MARK: - 字体资产注册与取用（3.4 字体体系）

/// 打包字体：Maple Mono（终端）+ IBM Plex Mono（品牌/标注/kv 数值），均 SIL OFL。
/// SPM resources 声明见 Package.swift（Resources 目录），注册走 CTFontManager。
///
/// 资源定位（1.3.0 修复可分发性）：发布包从 `Bundle.main/Contents/Resources/Squall_Squall.bundle`
/// 加载——这是标准 app 资源位置，打包脚本已拷入，与构建机路径无关。
/// **禁止在 Release 里用 `Bundle.module`**：SPM 生成的访问器只认 `.app` 根目录与构建机绝对路径，
/// 两者都不可依赖（曾因项目目录改名导致 .app 启动即 fatal，2026-11-16）。
/// 开发期（swift run / swift test）无 Contents/Resources，才回落 Bundle.module。
enum FontAssets {
    /// 字体资源 bundle：发布包走 Bundle.main（可分发），开发期回落 SPM（仅 DEBUG）
    private static let resourceBundle: Bundle? = {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("Squall_Squall.bundle"),
           FileManager.default.fileExists(atPath: url.path),
           let bundle = Bundle(url: url) {
            return bundle
        }
        #if DEBUG
        return Bundle.module
        #else
        // Release 下资源缺失只报日志不崩溃：宁字体回落，也不让 app fatal
        return nil
        #endif
    }()

    private static let registerOnce: Void = {
        for name in ["MapleMono-Regular", "IBMPlexMono-Regular"] {
            guard let url = resourceBundle?.url(forResource: name, withExtension: "ttf") else {
                NSLog("[Squall] 字体资源缺失: %@", name)
                continue
            }
            var error: Unmanaged<CFError>?
            let ok = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
            if !ok {
                let msg = error?.takeRetainedValue().localizedDescription ?? "未知错误"
                NSLog("[Squall] 字体注册失败 %@: %@", name, msg)
            }
        }
    }()

    /// 启动时调用一次；重复调用无害
    static func registerAll() {
        _ = registerOnce
    }

    /// IBM Plex Mono（品牌字、cap 标注、kv 数值、序号、脚注）
    static func plexMono(_ size: CGFloat) -> Font {
        .custom("IBM Plex Mono", size: size)
    }

    /// Maple Mono（终端正文，默认 16px，设置可调 12~24）
    static func mapleMono(_ size: CGFloat) -> Font {
        .custom("Maple Mono", size: size)
    }

    /// cap 标注通用样式：IBM Plex Mono + 全大写 + letter-spacing 2px（3.4）
    static func cap(_ size: CGFloat = 10) -> Font {
        .custom("IBM Plex Mono", size: size).weight(.regular)
    }
}

