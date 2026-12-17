import Foundation
@testable import SNS
import XCTest

/// iOS 15 has no `Locale.identifier(.bcp47)`; `LocaleTag.fromLegacy` turns
/// its ICU identifier into the tag iOS 16 would report for the language,
/// script and region.
final class LocaleTagTests: XCTestCase {
    func testLegacyIdentifiersBecomeBCP47() {
        XCTAssertEqual(LocaleTag.fromLegacy("en_US"), "en-US")
        XCTAssertEqual(LocaleTag.fromLegacy("zh_Hans_CN"), "zh-Hans-CN")
        XCTAssertEqual(LocaleTag.fromLegacy("pt_BR@calendar=gregorian"), "pt-BR")
        XCTAssertEqual(LocaleTag.fromLegacy("fr"), "fr")
        XCTAssertEqual(LocaleTag.fromLegacy(""), "")
    }

    /// The fallback agrees with Foundation's own BCP 47 tag for a language
    /// and region. (Foundation also drops a script that is the default for
    /// the region, zh-Hans-CN becoming zh-CN; the fallback keeps it.)
    func testLegacyMatchesFoundationWithoutKeywords() {
        for id in ["en_US", "en_GB", "de_DE", "ja_JP", "es_419", "pt_BR", "fr"] {
            XCTAssertEqual(LocaleTag.fromLegacy(id), Locale(identifier: id).identifier(.bcp47), id)
        }
    }
}
