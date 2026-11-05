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
