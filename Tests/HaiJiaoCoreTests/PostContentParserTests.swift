import XCTest
// SwiftPM 下模块叫 HaiJiaoCore；Xcode 工程里的测试 target 只能看到 App 模块 HaiJiaoPlayer
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// PostContentParser / MediaUrlResolver 的单测。
///
/// 期望值对齐安卓版 `PostContentParserTest.kt` + `HomeHtmlParserTest.kt`。
final class PostContentParserTests: XCTestCase {

    /// 真实结构的帖子页（实测服务端生成的 HTML）
    private let sampleHTML = """
    <!DOCTYPE html><html><head><title>测试帖子</title></head>
    <body><main>
      <h1>测试标题</h1>
      <div class="meta">2026-12-31 · 奶爸</div>
      <p>第一段正文</p>
      <img loading="lazy" src="../../照片/图片1.jpg" alt="插图1">
      <video controls src="../../视频/视频1.mp4"></video>
      <h2>小标题一</h2>
      <p>第二段正文</p>
      <h3>小标题二</h3>
      <p>第三段 &amp; 带实体</p>
    </main></body></html>
    """

    private let postURL = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E6%B5%8B%E8%AF%95.html"

    func testParseTitleAuthorDate() {
        let c = PostContentParser.parse(postHtml: sampleHTML, postUrl: postURL)
        XCTAssertEqual(c.title, "测试标题")
        XCTAssertEqual(c.author, "奶爸")
        XCTAssertEqual(c.date, "2026-12-31")
    }

    /// 关键：必须**还原页面混排顺序**
    func testParsePreservesMixedOrder() {
        let c = PostContentParser.parse(postHtml: sampleHTML, postUrl: postURL)
        let kinds = c.blocks.map { block -> String in
            switch block {
            case .paragraph: return "p"
            case .heading(_, let lv): return "h\(lv)"
            case .image: return "img"
            case .video: return "video"
            }
        }
        XCTAssertEqual(kinds, ["p", "img", "video", "h2", "p", "h3", "p"])
    }

    func testParseParagraphText() {
        let c = PostContentParser.parse(postHtml: sampleHTML, postUrl: postURL)
        guard case .paragraph(let t) = c.blocks[0] else { return XCTFail("第 0 块应是段落") }
        XCTAssertEqual(t, "第一段正文")
    }

    func testParseEntitiesDecoded() {
        let c = PostContentParser.parse(postHtml: sampleHTML, postUrl: postURL)
        guard case .paragraph(let t) = c.blocks.last else { return XCTFail("最后一块应是段落") }
        XCTAssertEqual(t, "第三段 & 带实体")
    }

    /// 图片 / 视频的相对路径必须 resolve + percent-encode
    func testParseMediaUrlsAreAbsoluteAndEncoded() {
        let c = PostContentParser.parse(postHtml: sampleHTML, postUrl: postURL)
        XCTAssertEqual(c.images.count, 1)
        XCTAssertEqual(c.videos.count, 1)
        XCTAssertTrue(c.images[0].hasPrefix("http://192.168.8.210:18765/"))
        XCTAssertTrue(c.videos[0].hasPrefix("http://192.168.8.210:18765/"))
        // 中文必须被编码
        XCTAssertTrue(c.images[0].contains("%E5%9B%BE%E7%89%87"), c.images[0])
        XCTAssertTrue(c.videos[0].contains("%E8%A7%86%E9%A2%91"), c.videos[0])
    }

    /// ../../ 应该回退两级：/帖子/xxx.html -> /视频/xxx.mp4
    func testResolveMediaUrlRelativeParentTraversal() {
        let out = MediaUrlResolver.resolveMediaUrl("../../视频/a.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/a.mp4")
    }

    /// base 的 path 已是编码态，**不能**再解码（否则二次编码 → 404）
    func testResolveMediaUrlKeepsBaseEncoded() {
        let out = MediaUrlResolver.resolveMediaUrl("../../视频/a.mp4",
                                                   baseUrl: "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/x.html")
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/a.mp4")
    }

    func testResolveMediaUrlEncodesSpacesAndBrackets() {
        let out = MediaUrlResolver.resolveMediaUrl("../../视频/a [b].mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/a%20%5Bb%5D.mp4")
    }

    /// 编码路径段：空格必须是 %20 而不是 +；`+` 是合法的 sub-delim，保持原样
    func testEncodePathSegmentUsesPercent20() {
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("a b"), "a%20b")
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("a+b"), "a+b")
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("a/b"), "a%2Fb")
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("a(b)c"), "a(b)c")
    }

    /// fileId = 文件名去 .html；author = 路径第 2 段（/帖子/{作者}/xxx.html）
    func testFileIdAndAuthorExtraction() {
        // %E5%A7%90 = "姐"，%E6%A0%87%E9%A2%98 = "标题"
        let u = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E5%A7%90%E5%A7%90/%E6%A0%87%E9%A2%98.html"
        XCTAssertEqual(MediaUrlResolver.fileId(of: u), "标题")
        XCTAssertEqual(MediaUrlResolver.author(from: u), "姐姐")
    }

    /// 首页 HTML 降级解析
    func testParseHomeHTML() {
        let home = """
        <html><body>
          <a class="daily" href="/帖子/甲/每日一篇.html">每日一篇</a>
          <a class="achip" data-a="奶爸">奶爸 154</a>
          <a class="achip" data-a="小明">小明 12</a>
          <div id="plist"><ul>
            <li data-author="奶爸"><b style="color:#e67e22">[2026-12-31]</b><a href="/帖子/奶爸/标题一.html">标题一</a><span class="vyes"></span></li>
            <li data-author="小明"><b>[12-30]</b><a href="/帖子/小明/标题二.html">标题二</a></li>
          </ul></div>
        </body></html>
        """
        let p = HomeHtmlParser.parseHome(home, baseUrl: "http://192.168.8.210:18765/")
        XCTAssertEqual(p.authors.map { $0.name }, ["奶爸", "小明"])
        XCTAssertEqual(p.authors.first?.count, 154)
        XCTAssertEqual(p.posts.count, 2)
        XCTAssertEqual(p.posts[0].author, "奶爸")
        XCTAssertEqual(p.posts[0].title, "标题一")
        XCTAssertEqual(p.posts[0].date, "2026-12-31")
        XCTAssertTrue(p.posts[0].hasVideo)
        XCTAssertEqual(p.posts[1].date, "\(Calendar(identifier: .gregorian).component(.year, from: Date()))-12-30")
        XCTAssertNotNil(p.daily)
        XCTAssertEqual(p.daily?.title, "每日一篇")
    }
}
