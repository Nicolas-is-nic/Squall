import XCTest
@testable import Squall

/// 品牌与键完整性回归：防 L10n 键改名漏网（键缺失时 L10n.t 返回键名本身，编译期不报错）
final class BrandL10nTests: XCTestCase {

    /// 标题栏品牌：中英文齐备且值正确
    func test标题栏品牌文案() {
        let saved = L10n.language
        defer { L10n.language = saved }

        L10n.language = "zh"
        XCTAssertEqual(L10n.t("app.brand"), "Squall", "中文品牌大字")
        XCTAssertEqual(L10n.t("app.brandSub"), "疾风终端", "中文品牌小字")

        L10n.language = "en"
        XCTAssertEqual(L10n.t("app.brand"), "Squall", "英文品牌大字")
        XCTAssertEqual(L10n.t("app.brandSub"), "Squall Terminal", "英文品牌小字")
    }

    func test广播文案使用实际窗格数() {
        let saved = L10n.language
        defer { L10n.language = saved }
        for count in [1, 2, 6] {
            let sheet = BroadcastInputSheet(paneCount: count, onSend: { _ in }, onClose: {})
            L10n.language = "zh"
            XCTAssertEqual(sheet.summaryText, "输入将发送到当前标签的全部 \(count) 个窗格")
            L10n.language = "en"
            XCTAssertEqual(sheet.summaryText, "Input will be sent to all \(count) panes of current tab")
        }
    }

    func test仅映射明确的RSA签名错误并区分私钥角色() {
        let message = "服务器不支持 RSA SHA-2 签名"
        XCTAssertEqual(L10n.rsaSignatureError(code: 2001, message: message), L10n.t("ssh.error.rsaSha2"))
        XCTAssertNil(L10n.rsaSignatureError(code: 2001, message: message + "。"))
        XCTAssertNil(L10n.rsaSignatureError(code: 3002, message: message))
        for language in ["zh", "en"] {
            let keys = Set(L10n.allKeys(language: language))
            XCTAssertTrue(keys.contains("ssh.error.rsaSha2"))
            for suffix in ["target", "jump", "empty", "directory", "missing", "permission", "unreadable"] {
                XCTAssertTrue(keys.contains("ssh.keyError.\(suffix)"))
            }
        }
        let target = BookmarkKeyError(role: .target, reason: .directory)
        let jump = BookmarkKeyError(role: .jump, reason: .directory)
        XCTAssertTrue(target.localizedDescription.contains(L10n.t("ssh.keyError.target")))
        XCTAssertTrue(jump.localizedDescription.contains(L10n.t("ssh.keyError.jump")))
    }

    /// 旧 anchor.* 键必须彻底移除（存在即视为去关联化不彻底）
    func test旧品牌键已移除() {
        let zh = L10n.allKeys(language: "zh")
        let en = L10n.allKeys(language: "en")
        for keys in [zh, en] {
            XCTAssertFalse(keys.contains("anchor.brand"), "anchor.brand 应已改名为 app.brand")
            XCTAssertFalse(keys.contains("anchor.brandSub"), "anchor.brandSub 应已改名为 app.brandSub")
        }
    }

    /// 双语字典键集合一致（防单侧漏键）
    func test中英键集合一致() {
        let zh = Set(L10n.allKeys(language: "zh"))
        let en = Set(L10n.allKeys(language: "en"))
        XCTAssertEqual(zh.symmetricDifference(en), [], "中英字典键不一致: \(zh.symmetricDifference(en).sorted())")
    }
}
