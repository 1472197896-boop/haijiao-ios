import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// 首页筛选 / 排序 / 标题解析的纯逻辑测试。
/// 数据全部是虚构的旅行、摄影样本，只做内存计算，不请求网络、不读写真实数据。
final class HomeCatalogTests: XCTestCase {

    private func post(_ author: String,
                      _ title: String,
                      _ date: String = "",
                      video: Bool = false,
                      url: String = "",
                      postUrl: String = "") -> Post {
        Post(id: "\(author)-\(title)", author: author, title: title, date: date,
             hasVideo: video, url: url, postUrl: postUrl)
    }

    // MARK: - 布局

    func testColumnCount() {
        XCTAssertEqual(HomeCatalog.columnCount(forWidth: 390), 1)
        XCTAssertEqual(HomeCatalog.columnCount(forWidth: 699), 1)
        XCTAssertEqual(HomeCatalog.columnCount(forWidth: 700), 2)
        XCTAssertEqual(HomeCatalog.columnCount(forWidth: 1024), 2)
    }

    func testDisplayTitleFallsBack() {
        XCTAssertEqual(HomeCatalog.displayTitle(post("甲", "  海边日落  ")), "海边日落")
        XCTAssertEqual(HomeCatalog.displayTitle(post("甲", "   ")), "（无标题）")
        XCTAssertEqual(HomeCatalog.displayTitle(post("甲", "")), "（无标题）")
    }

    // MARK: - 作者

    func testAuthorsPreferAPIAndDedupe() {
        let api = [Author(name: "甲", count: 3), Author(name: " 甲 ", count: 9), Author(name: "", count: 1), Author(name: "乙", count: 2)]
        let list = HomeCatalog.authors(api: api, posts: [post("丙", "别的")])
        XCTAssertEqual(list.map { $0.name }, ["甲", "乙"])
        XCTAssertEqual(list.first?.count, 3)
    }

    func testAuthorsFallbackFromPosts() {
        let posts = [post("甲", "一"), post("乙", "二"), post("甲", "三"), post("", "无作者")]
        let list = HomeCatalog.authors(api: [], posts: posts)
        XCTAssertEqual(list.map { $0.name }, ["甲", "乙"])
        XCTAssertEqual(list.map { $0.count }, [2, 1])
    }

    // MARK: - 默认首页不铺开全部帖子

    func testSelectReturnsEmptyWithoutAuthorOrQuery() {
        let posts = [post("甲", "海边日落"), post("乙", "山路骑行")]
        XCTAssertTrue(HomeCatalog.select(posts: posts).isEmpty)
        XCTAssertTrue(HomeCatalog.select(posts: posts, author: "   ", query: "  ").isEmpty)
    }

    func testSelectByAuthorIsExactAndTrimmed() {
        let posts = [post("甲", "一", "2026-01-01"), post("甲老师", "二", "2026-01-02"), post("乙", "三", "2026-01-03")]
        let hit = HomeCatalog.select(posts: posts, author: " 甲 ")
        XCTAssertEqual(hit.map { $0.title }, ["一"])
    }

    func testSelectByQueryMatchesTitleAndAuthor() {
        let posts = [
            post("Traveler", "Sunset by the pier", "2026-01-02"),
            post("摄影日记", "旅行 TRAVEL 笔记", "2026-01-01"),
            post("山野", "无关内容", "2026-01-03"),
        ]
        let byTitle = HomeCatalog.select(posts: posts, query: "travel")
        XCTAssertEqual(byTitle.map { $0.title }, ["Sunset by the pier", "旅行 TRAVEL 笔记"])
        let byAuthor = HomeCatalog.select(posts: posts, query: "山野")
        XCTAssertEqual(byAuthor.map { $0.title }, ["无关内容"])
        XCTAssertTrue(HomeCatalog.select(posts: posts, query: "找不到的词").isEmpty)
    }

    // MARK: - 筛选

    func testMediaFilter() {
        let posts = [
            post("甲", "有直链", "2026-01-03", video: true, url: "http://travel.example.invalid/v1.mp4"),
            post("甲", "只有标记", "2026-01-02", video: true),
            post("甲", "纯图文", "2026-01-01"),
        ]
        let videoOnly = HomeCatalog.select(posts: posts, author: "甲", filter: .init(media: .videoOnly))
        XCTAssertEqual(videoOnly.map { $0.title }, ["有直链", "只有标记"])
        let imageOnly = HomeCatalog.select(posts: posts, author: "甲", filter: .init(media: .imageOnly))
        XCTAssertEqual(imageOnly.map { $0.title }, ["纯图文"])
        let all = HomeCatalog.select(posts: posts, author: "甲")
        XCTAssertEqual(all.map { $0.title }, ["有直链", "只有标记", "纯图文"])
    }

    func testReadFilterUsesInjectedClosure() {
        let posts = [post("甲", "读过", "2026-01-02"), post("甲", "没读", "2026-01-01")]
        let readSet: (Post) -> Bool = { $0.title == "读过" }
        let read = HomeCatalog.select(posts: posts, author: "甲", filter: .init(read: .read), isRead: readSet)
        XCTAssertEqual(read.map { $0.title }, ["读过"])
        let unread = HomeCatalog.select(posts: posts, author: "甲", filter: .init(read: .unread), isRead: readSet)
        XCTAssertEqual(unread.map { $0.title }, ["没读"])
    }

    func testDateOrderIsStableAndBlankGoesLast() {
        let posts = [
            post("甲", "无日期A", ""),
            post("甲", "二号", "2026-01-02"),
            post("甲", "一号", "2026-01-01"),
            post("甲", "无日期B", "   "),
            post("甲", "二号重复", "2026-01-02"),
        ]
        let newest = HomeCatalog.sortedByDate(posts, order: .newest)
        XCTAssertEqual(newest.map { $0.title }, ["二号", "二号重复", "一号", "无日期A", "无日期B"])
        let oldest = HomeCatalog.sortedByDate(posts, order: .oldest)
        XCTAssertEqual(oldest.map { $0.title }, ["一号", "二号", "二号重复", "无日期A", "无日期B"])
    }

    func testDedupeKeepsFirstAndBlankKeys() {
        let posts = [
            post("甲", "一", postUrl: "http://travel.example.invalid/p/1.html"),
            post("甲", "重复", postUrl: "http://travel.example.invalid/p/1.html"),
            post("甲", "无地址1"),
            post("甲", "无地址2"),
        ]
        let out = HomeCatalog.dedupe(posts) { HomeCatalog.pageKey($0.postUrl) }
        XCTAssertEqual(out.map { $0.title }, ["一", "无地址1", "无地址2"])
    }

    func testFilterIsDefault() {
        XCTAssertTrue(HomeCatalog.Filter.standard.isDefault)
        XCTAssertFalse(HomeCatalog.Filter(media: .videoOnly).isDefault)
        XCTAssertFalse(HomeCatalog.Filter(read: .read).isDefault)
        XCTAssertFalse(HomeCatalog.Filter(order: .oldest).isDefault)
    }

    // MARK: - 地址键 / 还原

    func testPageKeyStripsWhitespaceAndFragment() {
        XCTAssertEqual(HomeCatalog.pageKey("  http://travel.example.invalid/p/1.html#top "),
                       "http://travel.example.invalid/p/1.html")
        XCTAssertEqual(HomeCatalog.pageKey(""), "")
    }

    func testRestoreMatchesByPostUrl() {
        let full = post("甲", "完整标题", "2026-01-02", postUrl: "http://travel.example.invalid/p/9.html")
        let saved = post("甲", "", "", postUrl: "http://travel.example.invalid/p/9.html#frag")
        let other = post("乙", "无关", "2026-01-01", postUrl: "http://travel.example.invalid/p/8.html")
        XCTAssertEqual(HomeCatalog.restore(saved, in: [other, full]).title, "完整标题")
        XCTAssertEqual(HomeCatalog.restore(saved, in: [other]).title, "")
        XCTAssertEqual(HomeCatalog.restore(saved, in: []).title, "")
    }

    // MARK: - 视频标题

    func testVideoPostAndPlayTitle() {
        let video = post("甲", "视频标题", "2026-01-02", video: true,
                         url: "http://travel.example.invalid/media/a.mp4",
                         postUrl: "http://travel.example.invalid/p/1.html")
        let posts = [post("甲", "帖子页标题", "2026-01-02", postUrl: "http://travel.example.invalid/p/1.html")]
        let hit = HomeCatalog.videoPost(for: "http://travel.example.invalid/media/a.mp4", in: posts, videos: [video])
        XCTAssertEqual(hit?.title, "视频标题")
        XCTAssertEqual(HomeCatalog.playTitle(url: "http://travel.example.invalid/media/a.mp4",
                                             in: posts, videos: [video]), "视频标题")

        // videos[] 没标题时，退回它所属帖子页的标题
        let untitled = post("甲", "", "", video: true,
                            url: "http://travel.example.invalid/media/b.mp4",
                            postUrl: "http://travel.example.invalid/p/1.html")
        XCTAssertEqual(HomeCatalog.playTitle(url: "http://travel.example.invalid/media/b.mp4",
                                             in: posts, videos: [untitled]), "帖子页标题")

        // 目录里没有就退回地址尾名，不伪造标题
        XCTAssertEqual(HomeCatalog.playTitle(url: "http://travel.example.invalid/media/c.mp4?token=1",
                                             in: posts, videos: [video]), "c.mp4")
        XCTAssertEqual(HomeCatalog.playTitle(url: "http://travel.example.invalid/media/c.mp4#t=3",
                                             in: posts, videos: [video]), "c.mp4")
    }

    func testTailName() {
        XCTAssertEqual(HomeCatalog.tailName("http://travel.example.invalid/a/b/clip.mp4"), "clip.mp4")
        XCTAssertEqual(HomeCatalog.tailName("http://travel.example.invalid/a/b/"), "b")
        XCTAssertEqual(HomeCatalog.tailName("http://travel.example.invalid/a/b/clip.mp4?x=1#y"), "clip.mp4")
        XCTAssertEqual(HomeCatalog.tailName(""), "未命名视频")
    }

    // MARK: - 进度文案

    func testPercentAndProgressText() {
        XCTAssertNil(HomeCatalog.percent(positionMs: 5000, durationMs: 0))
        XCTAssertNil(HomeCatalog.percent(positionMs: 5000, durationMs: -1))
        XCTAssertEqual(HomeCatalog.percent(positionMs: 0, durationMs: 10000), 0)
        XCTAssertEqual(HomeCatalog.percent(positionMs: 5000, durationMs: 10000), 50)
        XCTAssertEqual(HomeCatalog.percent(positionMs: 10000, durationMs: 10000), 100)
        XCTAssertEqual(HomeCatalog.percent(positionMs: 20000, durationMs: 10000), 100)

        XCTAssertEqual(HomeCatalog.progressText(positionMs: 5000, durationMs: 10000), "已看 50%")
        XCTAssertEqual(HomeCatalog.progressText(positionMs: 9600, durationMs: 10000), "已看完")
        XCTAssertEqual(HomeCatalog.progressText(positionMs: 10000, durationMs: 10000), "已看完")
        XCTAssertEqual(HomeCatalog.progressText(positionMs: 5000, durationMs: 0), "继续观看")
    }

    // MARK: - 随便看

    func testRandomPoolFallsBackInOrder() {
        let withURL = post("甲", "有直链", video: true, url: "http://travel.example.invalid/v.mp4")
        let onlyBadge = post("甲", "只有标记", video: true, postUrl: "http://travel.example.invalid/p/1.html")
        let plain = post("甲", "纯图文", postUrl: "http://travel.example.invalid/p/2.html")

        XCTAssertEqual(HomeCatalog.randomPool(videos: [withURL], posts: [plain]).map { $0.title }, ["有直链"])
        XCTAssertEqual(HomeCatalog.randomPool(videos: [], posts: [plain, onlyBadge]).map { $0.title }, ["只有标记"])
        XCTAssertTrue(HomeCatalog.randomPool(videos: [], posts: [plain]).isEmpty)
        XCTAssertEqual(HomeCatalog.randomPool(videos: [], posts: [], recent: [withURL]).map { $0.title }, ["有直链"])
        XCTAssertEqual(HomeCatalog.randomPool(videos: [], posts: [], recent: [], daily: withURL).map { $0.title }, ["有直链"])
        XCTAssertTrue(HomeCatalog.randomPool(videos: [], posts: [], recent: [], daily: plain).isEmpty)
    }
}
