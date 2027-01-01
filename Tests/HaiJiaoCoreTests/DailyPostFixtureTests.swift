import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// 全部是手写的虚构旅行、摄影样本。只解析本地字符串，不请求网络。
/// API 和 HTML 模拟不同日期的首页，各自指向对应的每日游记。
/// 详情页都包含一段带无 src 的 <img> 模板的脚本，不应计入正文图片。
final class DailyPostFixtureTests: XCTestCase {
    private let baseURL = "http://travel.example.invalid:8080/"

    /// 在源码目录读取，找不到或无法解码时直接让测试失败。
    private var fixtureDir: URL {
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
    }

    private func load(_ name: String) throws -> String {
        let url = fixtureDir.appendingPathComponent(name)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// API 的 daily 使用单前缀和裸中文目录，其余路径已经编码。
    func testApiDailyPostUrlIsUsable() throws {
        let json = try load("api_posts.json")
        let data = Data(json.utf8)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let daily = try XCTUnwrap(obj["daily"] as? [String: Any])
        let raw = try XCTUnwrap(daily["post_url"] as? String)
        XCTAssertTrue(raw.contains("/帖子/"), "样本应保留裸中文目录：\(raw)")
        XCTAssertTrue(raw.contains("%20"))

        let post = Post(id: daily["id"] as? String ?? "",
                        author: daily["author"] as? String ?? "",
                        title: daily["title"] as? String ?? "",
                        date: daily["date"] as? String ?? "",
                        hasVideo: daily["has_video"] as? Bool ?? false,
                        url: daily["url"] as? String ?? "",
                        postUrl: raw)

        let fixed = DailyPostResolver.normalize(post, baseUrl: baseURL)
        XCTAssertFalse(fixed.postUrl.contains("/帖子/"), fixed.postUrl)
        XCTAssertEqual(fixed.postUrl.components(separatedBy: "://").count - 1, 1, fixed.postUrl)
        XCTAssertTrue(fixed.postUrl.hasSuffix(".html"), fixed.postUrl)
        XCTAssertTrue(DailyPostResolver.isDetailOpenable(fixed))
        XCTAssertFalse(fixed.author.isEmpty)
        XCTAssertFalse(fixed.title.isEmpty)
        XCTAssertEqual(fixed.postUrl.removingPercentEncoding,
                       baseURL + "帖子/云阶手记/云阶手记 02 松风岭的秋色.html")

        // 对照：列表项有双前缀，视频路径还多编码了一层。
        let posts = try XCTUnwrap(obj["posts"] as? [[String: Any]])
        let first = try XCTUnwrap(posts.first)
        let video = try XCTUnwrap(first["url"] as? String)
        let page = try XCTUnwrap(first["post_url"] as? String)
        XCTAssertTrue(video.contains("%25"))
        XCTAssertEqual(page.components(separatedBy: "://").count - 1, 2)
        XCTAssertEqual(UrlSanitizer.fix(video).removingPercentEncoding,
                       baseURL + "视频/青藤游影/青藤游影 03 石桥小镇漫步.mp4")
        XCTAssertEqual(UrlSanitizer.fix(page).removingPercentEncoding,
                       baseURL + "帖子/青藤游影/青藤游影 03 石桥小镇漫步.html")
    }

    /// HTML 的每日链接使用已编码的根相对路径，不能再编码一次。
    func testHomeHtmlDailyIsOpenable() throws {
        let home = try load("home.html")
        let parsed = HomeHtmlParser.parseHome(home, baseUrl: baseURL)
        let daily = try XCTUnwrap(parsed.daily)
        XCTAssertFalse(daily.title.isEmpty)
        XCTAssertFalse(daily.safePostUrl.isEmpty)
        XCTAssertTrue(DailyPostResolver.isDetailOpenable(daily))
        XCTAssertTrue(daily.safePostUrl.contains("%E5%B8%96%E5%AD%90"), daily.safePostUrl)
        XCTAssertEqual(daily.safePostUrl.removingPercentEncoding,
                       baseURL + "帖子/露湾光影/露湾光影 01 白鹭湖的晨雾.html")
    }

    /// 七段文字、七张图片和一段视频，视频后还有正文。
    func testDailyPostPageParsesIntoContent() throws {
        let html = try load("daily_post.html")
        let postUrl = baseURL + "%E5%B8%96%E5%AD%90/%E9%9C%B2%E6%B9%BE%E5%85%89%E5%BD%B1/x.html"
        let c = PostContentParser.parse(postHtml: html, postUrl: postUrl)

        XCTAssertFalse(c.title.isEmpty, "标题不能为空")
        XCTAssertEqual(c.title, "白鹭湖的晨雾")
        XCTAssertEqual(c.author, "露湾光影")
        XCTAssertEqual(c.date, "2025-02-03")
        XCTAssertEqual(c.blocks.count, 15, "应按原顺序解析全部正文块")
        XCTAssertTrue(html.contains("<script>"))
        XCTAssertTrue(html.contains("<img alt=\"相册预览占位\">"))
        XCTAssertEqual(c.images.count, 7, "脚本里的无 src 占位图不属于正文")
        XCTAssertEqual(c.videos.count, 1)
        XCTAssertTrue(c.hasVideo)

        var kinds: [String] = []
        for b in c.blocks {
            switch b {
            case .paragraph: kinds.append("p")
            case .heading(_, let lv): kinds.append("h\(lv)")
            case .image: kinds.append("img")
            case .video: kinds.append("video")
            }
        }
        XCTAssertEqual(kinds.joined(separator: ","),
                       "p,p,img,img,p,img,img,p,img,p,img,p,img,video,p",
                       "每日游记的混排顺序不应改变")
        XCTAssertEqual(kinds.filter { $0 == "p" }.count, 7)
        XCTAssertEqual(kinds.filter { $0 == "img" }.count, 7)
        XCTAssertEqual(kinds.filter { $0 == "video" }.count, 1)
        XCTAssertTrue(kinds.first == "p", kinds.joined(separator: ","))

        guard c.blocks.count == 15 else { return }
        guard case .video(let videoUrl, _) = c.blocks[13] else {
            return XCTFail("第 14 块应当是视频")
        }
        XCTAssertTrue(videoUrl.hasSuffix(".mp4"), videoUrl)
        XCTAssertTrue(videoUrl.contains("%E8%A7%86%E9%A2%91"), videoUrl)
        XCTAssertEqual(videoUrl.removingPercentEncoding,
                       baseURL + "视频/露湾光影/露湾光影 01 白鹭湖的晨雾.mp4")

        guard case .paragraph(let lastText) = c.blocks[14] else {
            return XCTFail("第 15 块应当是视频后的段落")
        }
        XCTAssertTrue(lastText.contains("湖上的晨雾已经散尽"), lastText)

        for (i, imgUrl) in c.images.enumerated() {
            XCTAssertTrue(imgUrl.hasPrefix(baseURL), imgUrl)
            XCTAssertTrue(imgUrl.contains("%20"), imgUrl)
            XCTAssertTrue(imgUrl.contains("%5B"), imgUrl)
            XCTAssertFalse(imgUrl.contains("%25"), imgUrl)
            let decoded = try XCTUnwrap(imgUrl.removingPercentEncoding)
            XCTAssertTrue(decoded.hasSuffix("_照片\(i + 1).jpg"),
                          "第 \(i + 1) 张图片的文件名不正确：\(decoded)")
            XCTAssertEqual(decoded, baseURL + "照片/露湾光影/露湾光影 01 白鹭湖的晨雾 [冬日]_照片\(i + 1).jpg")
        }
    }

    /// 九段文字、六张图片和一段视频，保留连续两段文字的情况。
    func testSecondDailyPostFixtureParsesIntoContent() throws {
        let html = try load("daily_post_2.html")
        let postUrl = baseURL + "%E5%B8%96%E5%AD%90/%E4%BA%91%E9%98%B6%E6%89%8B%E8%AE%B0/x.html"
        let c = PostContentParser.parse(postHtml: html, postUrl: postUrl)

        XCTAssertFalse(c.title.isEmpty)
        XCTAssertEqual(c.title, "松风岭的秋色")
        XCTAssertEqual(c.author, "云阶手记")
        XCTAssertEqual(c.date, "2025-10-03")
        XCTAssertEqual(c.blocks.count, 16)
        XCTAssertEqual(c.images.count, 6, "脚本中的预览模板不应增加图片数")
        XCTAssertEqual(c.videos.count, 1)
        XCTAssertTrue(c.hasVideo)

        var kinds: [String] = []
        for b in c.blocks {
            switch b {
            case .paragraph: kinds.append("p")
            case .heading(_, let lv): kinds.append("h\(lv)")
            case .image: kinds.append("img")
            case .video: kinds.append("video")
            }
        }
        XCTAssertEqual(kinds.joined(separator: ","),
                       "p,img,p,img,p,img,p,img,p,p,img,p,img,p,video,p",
                       "第二篇游记的混排顺序不应改变")
        XCTAssertTrue(kinds.last == "p", kinds.joined(separator: ","))
    }

    /// 普通游记作为对照，包含两个小标题。
    func testNormalPostPageStillParses() throws {
        let html = try load("normal_post.html")
        let postUrl = baseURL + "%E5%B8%96%E5%AD%90/%E9%9D%92%E8%97%A4%E6%B8%B8%E5%BD%B1/x.html"
        let c = PostContentParser.parse(postHtml: html, postUrl: postUrl)
        XCTAssertFalse(c.title.isEmpty)
        XCTAssertGreaterThan(c.blocks.count, 5)
        XCTAssertGreaterThan(c.images.count, 0)
        XCTAssertEqual(c.blocks.count, 21)
        XCTAssertEqual(c.images.count, 12)
        XCTAssertEqual(c.videos.count, 1)
    }
}
