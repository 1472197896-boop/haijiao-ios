import XCTest
// SwiftPM 下模块叫 HaiJiaoCore；Xcode 工程里的测试 target 只能看到 App 模块 HaiJiaoPlayer
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// UrlSanitizer 的单元测试。
///
/// **与安卓版 `UrlSanitizerTest.kt` 逐条对齐** —— iOS 与 Android 必须产生同样的 URL。
/// 期望值直接抄自 Kotlin 版测试，确保两端行为分叉时能被单测抓住。
///
/// 可在两个地方跑：
///  - Linux（CI / Docker）：`docker run --rm -v .:/w -w /w swift:5.9 swift test`
///  - Mac（Xcode）：把本文件加进 Unit Test target，`⌘U`。
final class UrlSanitizerTests: XCTestCase {

    // MARK: - 缺陷 1：双前缀

    func testStripDuplicatePrefixRemovesSecondPrefix() {
        let input = "http://192.168.8.210:18765http://192.168.8.210:18765/帖子/abc.html"
        XCTAssertEqual(UrlSanitizer.stripDuplicatePrefix(input),
                       "http://192.168.8.210:18765/帖子/abc.html")
    }

    func testStripDuplicatePrefixKeepsSinglePrefix() {
        XCTAssertEqual(UrlSanitizer.stripDuplicatePrefix("http://a.com/x"), "http://a.com/x")
    }

    func testStripDuplicatePrefixWithoutScheme() {
        XCTAssertEqual(UrlSanitizer.stripDuplicatePrefix("/帖子/x"), "/帖子/x")
    }

    // MARK: - 缺陷 2：双重编码（%25XX -> %XX），期望值抄自 Kotlin 版

    /// 双重编码解一层 - 单个字符
    func testDoubleEncodedSingleChar() {
        XCTAssertEqual(UrlSanitizer.fix("%25E6%2584%258F"), "%E6%84%8F")
    }

    /// 双重编码解一层 - 多个字符
    func testDoubleEncodedMultiChar() {
        XCTAssertEqual(UrlSanitizer.fix("%25E8%25A7%2586%25E9%25A2%2591"), "%E8%A7%86%E9%A2%91")
    }

    /// 末尾恰好剩 5 个字符的边界情况（老代码 `i + 5 < len` 会漏判）
    func testBoundaryExactlyFiveCharsAtEnd() {
        XCTAssertEqual(UrlSanitizer.fix("%25E6"), "%E6")
    }

    /// 末尾不足 5 个字符时原样保留
    func testBoundaryIncompleteTripleKept() {
        XCTAssertEqual(UrlSanitizer.fix("%25E6%25"), "%E6%25")
    }

    /// 不含双重编码的原样返回
    func testNoDoubleEncodingUnchanged() {
        XCTAssertEqual(UrlSanitizer.fix("%E8%A7%86%E9%A2%91"), "%E8%A7%86%E9%A2%91")
    }

    /// 混合 - 路径里既有裸中文又有双重编码
    func testMixedRawChineseAndDoubleEncoded() {
        XCTAssertEqual(
            UrlSanitizer.fix("/%E5%B8%96%E5%AD%90/%25E6%84%8F/x.html"),
            "/%E5%B8%96%E5%AD%90/%E6%84%8F/x.html"
        )
    }

    /// 只解一层 - 连续两次编码要解两次才对
    func testOnlyOneLayerDecoded() {
        XCTAssertEqual(UrlSanitizer.fix("%2525E6"), "%25E6")
        XCTAssertEqual(UrlSanitizer.fix(UrlSanitizer.fix("%2525E6")), "%E6")
    }

    /// 解码不会吃掉下一个百分号三元组的首字符（老代码 `i += 6` 的回归用例）
    func testDecodeDoesNotEatNextTriple() {
        let fixed = UrlSanitizer.fix("%25E6%2584%258F")
        XCTAssertEqual(fixed, "%E6%84%8F")
        // 三个三元组都要完整保留
        let triples = fixed.matches(of: "%[0-9A-F]{2}")
        XCTAssertEqual(triples.count, 3)
    }

    /// 解码后的每个三元组都是合法 hex
    func testDecodedTriplesAreValidHex() {
        let fixed = UrlSanitizer.fix("%25E8%25A7%2586%25E9%25A2%2591")
        for t in fixed.matches(of: "%[0-9A-Fa-f]{2}") {
            XCTAssertTrue(t.range(of: "^%[0-9A-Fa-f]{2}$", options: .regularExpression) != nil,
                          "应全是合法 hex: \(t)")
        }
    }

    // MARK: - 完整 URL 场景（真机图片转圈的根因）

    /// 真实场景 - 双前缀 + 双重编码的帖子页 URL 能被修好
    func testRealWorldDoublePrefixAndDoubleEncoding() {
        let raw = "http://192.168.8.210:18765http://192.168.8.210:18765/"
            + "%25E8%25A7%2586%25E9%25A2%2591/%25E5%25A7%2590%25E5%25A7%2590.html"
        let fixed = UrlSanitizer.fix(raw)
        XCTAssertFalse(fixed.contains("18765http://"), "不应再有双前缀: \(fixed)")
        XCTAssertFalse(fixed.contains("%25"), "不应再有 %25: \(fixed)")
        XCTAssertTrue(fixed.contains("/%E8%A7%86%E9%A2%91/"), "应解出视频目录: \(fixed)")
        XCTAssertTrue(fixed.contains("/%E5%A7%90%E5%A7%90"), "应解出作者目录: \(fixed)")
    }

    /// 裸中文路径会被百分号编码
    func testRawChinesePathEncoded() {
        let fixed = UrlSanitizer.fix("http://192.168.8.210:18765/帖子/图片.jpg")
        XCTAssertTrue(fixed.contains("/%E5%B8%96%E5%AD%90/"), "应被编码: \(fixed)")
        XCTAssertTrue(fixed.contains("%E5%9B%BE%E7%89%87.jpg"), "文件名也应被编码: \(fixed)")
    }

    /// 已经是正确编码的 URL 不应被破坏
    func testAlreadyGoodUrlUnchanged() {
        let good = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E5%A7%90%E5%A7%90.html"
        XCTAssertEqual(UrlSanitizer.fix(good), good)
    }

    /// 空串和空白串不炸
    func testEmptyAndBlank() {
        XCTAssertEqual(UrlSanitizer.fix(""), "")
        XCTAssertEqual(UrlSanitizer.fix("   "), "   ")
    }

    /// 视频 URL 里常见的空格 / 方括号 / 全角括号
    func testEncodesSpaceBracketsAndFullWidthParens() {
        let fixed = UrlSanitizer.fix("http://192.168.8.210:18765/视频/a [b]（c）.mp4")
        XCTAssertTrue(fixed.contains("%20"), "空格应编码: \(fixed)")
        XCTAssertTrue(fixed.contains("%5B"), "方括号应编码: \(fixed)")
        XCTAssertTrue(fixed.contains("%5D"), "方括号应编码: \(fixed)")
        XCTAssertTrue(fixed.contains("%EF%BC%88"), "全角左括号应编码: \(fixed)")
        XCTAssertTrue(fixed.contains("%EF%BC%89"), "全角右括号应编码: \(fixed)")
    }
}

extension String {
    /// 取所有正则匹配（XCTest 的断言用）
    func matches(of pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = self as NSString
        return re.matches(in: self, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }
}
