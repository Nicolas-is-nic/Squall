import SwiftUI

// MARK: - 字体资产注册与取用（3.4 字体体系）

/// 打包字体：Maple Mono（终端）+ IBM Plex Mono（品牌/标注/kv 数值），均 SIL OFL。
/// SPM resources 声明见 Package.swift（Resources 目录），注册走 CTFontManager。
enum FontAssets {
    private static let registerOnce: Void = {
        for name in ["MapleMono-Regular", "IBMPlexMono-Regular"] {
            guard let url = Bundle.module.url(forResource: name, withExtension: "ttf") else {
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

