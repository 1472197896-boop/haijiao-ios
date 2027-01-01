import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// 用**服务端真实抓下来的数据**做回归。
///
/// Fixtures 目录：
///  - `Fixtures/home.html`       —— 服务器首页
///  - `Fixtures/api_posts.json`  —— `/api/posts` 的 daily 段 + 一个普通帖子
///  - `Fixtures/daily_post.html` —— 「每日一篇」的帖子页（**真实抓取**，见下）
///  - `Fixtures/daily_post_2.html` —— 另一篇带视频的帖子页（对照组：段落/图片分布不同）
///  - `Fixtures/normal_post.html`—— 普通帖子的帖子页（对照组）
///
/// 这些是 bug 1 的**真实数据**：详情页空白的根因就在 daily 的 `post_url`
/// 形态（单前缀 + 裸中文 `/帖子/`）和首页 daily 锚点的形态上。
final class DailyPostFixtureTests: XCTestCase {

    /// Fixture 目录。
    ///
    /// 用 `#filePath` 定位：Linux 上的 SwiftPM 没有 resource bundle，
    /// `Bundle(for:)` 找不到 Fixtures 目录。
    private var fixtureDir: URL {
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
    }

    private func load(_ name: String) throws -> String {
        let url = fixtureDir.appendingPathComponent(name)
        guard let s = try? String(contentsOf: url, encoding: .utf8) else {
            throw XCTSkip("缺少 fixture: \(name)（本地跑需要把 Fixtures 目录拷过来）")
        }
        return s
    }

    /// 服务端 `/api/posts` 的 `daily`：**单前缀 + 裸中文 `/帖子/`**。
    ///
    /// 这一条就是 bug 1 的核心：iOS 之前根本没渲染每日卡片；
    /// 现在渲染了，就必须保证这个 URL 清洗后能打开。
    func testApiDailyPostUrlIsUsable() throws {
        let json = try load("api_posts.json")
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let daily = obj["daily"] as? [String: Any],
              let raw = daily["post_url"] as? String else {
            throw XCTSkip("fixture 解析失败")
        }

        // 真实数据里确实带裸中文的「帖子」目录
        XCTAssertTrue(raw.contains("/帖子/"), "fixture 应保留裸中文形态，实际：\(raw)")

        let post = Post(id: daily["id"] as? String ?? "",
                        author: daily["author"] as? String ?? "",
                        title: daily["title"] as? String ?? "",
                        date: daily["date"] as? String ?? "",
                        hasVideo: daily["has_video"] as? Bool ?? false,
                        url: daily["url"] as? String ?? "",
                        postUrl: raw)

        let fixed = DailyPostResolver.normalize(post, baseUrl: "http://192.168.8.210:18765/")

        // 清洗后：没有裸中文、单前缀、以 .html 结尾 → 详情页能抓到内容
        XCTAssertFalse(fixed.postUrl.contains("/帖子/"), fixed.postUrl)
        XCTAssertEqual(fixed.postUrl.components(separatedBy: "://").count - 1, 1, fixed.postUrl)
        XCTAssertTrue(fixed.postUrl.hasSuffix(".html"), fixed.postUrl)
        XCTAssertTrue(DailyPostResolver.isDetailOpenable(fixed))

        // 作者 / 标题都要有值（卡片上要显示）
        XCTAssertFalse(fixed.author.isEmpty)
        XCTAssertFalse(fixed.title.isEmpty)
    }

    /// 首页 HTML 的 daily 锚点解析出来的帖子，必须**能打开详情页**。
    func testHomeHtmlDailyIsOpenable() throws {
        let home = try load("home.html")
        let parsed = HomeHtmlParser.parseHome(home, baseUrl: "http://192.168.8.210:18765/")
        guard let daily = parsed.daily else {
            throw XCTSkip("fixture 里没有 daily")
        }
        XCTAssertFalse(daily.title.isEmpty)
        XCTAssertFalse(daily.safePostUrl.isEmpty)
        XCTAssertTrue(DailyPostResolver.isDetailOpenable(daily))
        // 锚点里的路径第一段是「帖子」
        XCTAssertTrue(daily.safePostUrl.contains("%E5%B8%96%E5%AD%90"), daily.safePostUrl)
    }

    /// 「每日一篇」的帖子页用 iOS 版的解析器解析，必须**有正文、有图、有视频**。
    ///
    /// 这条锁住 bug 1 的最终结果：详情页不能空白。
    ///
    /// ## 为什么图片是 7 张而不是 8 张（别再改解析器！）
    ///
    /// 真实页面里 `<img>` 标签一共 **8 个**，但只有 **7 个在正文里**：
    /// 第 8 个是页面末尾那段灯箱 JS 里动态插进去的浮层占位图：
    ///
    /// ```html
    /// <script>... d.innerHTML='<span class="x">✕</span><img alt="">'; ...</script>
    /// ```
    ///
    /// 它没有 `src`（空 img），而且位于 `<main>` 之外，是浮层 UI 不是正文内容。
    /// `PostContentParser` 只取**有 `src` 且能解析成绝对地址**的 img，
    /// 所以正确的图片数就是 **7**。这是**正确行为**，不是 bug。
    /// （安卓版用 jsoup `select("main")` 同样只会在 main 里拿到 7 张。）
    func testDailyPostPageParsesIntoContent() throws {
        let html = try load("daily_post.html")
        // 服务端 `daily.post_url` 清洗后的形态（作者=奶气草莓）
        let postUrl = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E5%A5%B6%E6%B0%94%E8%8D%89%E8%8E%93/x.html"
        let c = PostContentParser.parse(postHtml: html, postUrl: postUrl)

        // ---- 基本信息 ----
        XCTAssertFalse(c.title.isEmpty, "标题不能为空")
        XCTAssertEqual(c.author, "奶气草莓")
        XCTAssertEqual(c.date, "2025-02-03")

        // ---- 数量（真实抓取数据实测值）----
        XCTAssertEqual(c.blocks.count, 15, "内容块数量不对，详情页会是空的")
        XCTAssertEqual(c.images.count, 7, "应为 7 张正文图（页面里第 8 个 img 是浮层 JS 的空 img）")
        XCTAssertEqual(c.videos.count, 1)
        XCTAssertTrue(c.hasVideo)

        // ---- 块顺序必须是 p,p,img,img,p,img,img,p,img,p,img,p,img,video,p ----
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
                       "正文/图片/视频的混排顺序错了")
        XCTAssertEqual(kinds.filter { $0 == "p" }.count, 7)
        XCTAssertEqual(kinds.filter { $0 == "img" }.count, 7)
        XCTAssertEqual(kinds.filter { $0 == "video" }.count, 1)
        XCTAssertTrue(kinds.first == "p", kinds.joined(separator: ","))

        // ---- 第 13 个块是视频、第 14 个块是「本文关键词」结尾段 ----
        guard case .video(let videoUrl, _) = c.blocks[13] else {
            return XCTFail("第 13 个块应是视频，实际：\(c.blocks[13])")
        }
        XCTAssertTrue(videoUrl.hasSuffix(".mp4"), videoUrl)
        XCTAssertTrue(videoUrl.contains("%E8%A7%86%E9%A2%91"), videoUrl)

        guard case .paragraph(let lastText) = c.blocks[14] else {
            return XCTFail("第 14 个块应是段落，实际：\(c.blocks[14])")
        }
        XCTAssertTrue(lastText.contains("本文关键词"), lastText)

        // ---- 图片 URL 形态：绝对地址、以 `_图片N.jpg` 结尾、顺序递增 ----
        for (i, imgUrl) in c.images.enumerated() {
            XCTAssertTrue(imgUrl.hasPrefix("http://192.168.8.210:18765/"), imgUrl)
            // 文件名形如 `..._图片1.jpg`（中文部分是百分号编码的）
            let decoded = imgUrl.removingPercentEncoding ?? imgUrl
            XCTAssertTrue(decoded.hasSuffix("_图片\(i + 1).jpg"),
                          "第 \(i + 1) 张图文件名不对：\(decoded)")
        }
    }

    /// 对照组 A：**另一篇**带视频的帖子页（段落/图片分布与 daily 那篇不同），
    /// 用来证明解析器不是"刚好对上"某一篇帖子的巧合。
    func testSecondDailyPostFixtureParsesIntoContent() throws {
        let html = try load("daily_post_2.html")
        let postUrl = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E6%88%91%E6%98%AF%E5%A5%B6%E6%B0%94%E8%8D%89%E8%8E%93/x.html"
        let c = PostContentParser.parse(postHtml: html, postUrl: postUrl)

        XCTAssertFalse(c.title.isEmpty)
        XCTAssertEqual(c.author, "我是奶气草莓")
        XCTAssertEqual(c.date, "2025-10-03")
        // 实测：16 块 = 9 段 + 6 图 + 1 视频
        // （这篇的正文里只有 6 张真图；页面里第 7 个 <img> 是浮层 JS 的空 img）
        XCTAssertEqual(c.blocks.count, 16)
        XCTAssertEqual(c.images.count, 6)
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
                       "正文/图片/视频的混排顺序错了")
        XCTAssertTrue(kinds.last == "p", kinds.joined(separator: ","))
    }

    /// 对照组 B：普通帖子的帖子页也必须能解析（防止改坏通用路径）。
    func testNormalPostPageStillParses() throws {
        let html = try load("normal_post.html")
        let postUrl = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E5%A7%90%E5%A7%90%E7%9A%84%E6%B8%A9%E6%9F%94%E8%AE%A9%E6%88%91%E6%B2%89%E9%86%89/x.html"
        let c = PostContentParser.parse(postHtml: html, postUrl: postUrl)
        XCTAssertFalse(c.title.isEmpty)
        XCTAssertGreaterThan(c.blocks.count, 5)
        XCTAssertGreaterThan(c.images.count, 0)
    }
}
