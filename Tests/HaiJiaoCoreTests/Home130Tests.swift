import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// iOS 1.3.0 组 C（首页 / 历史 / 路由）的纯逻辑测试。
///
/// 数据全部是虚构的旅行、摄影样本，域名统一 `example.invalid`，只做内存计算：
/// 不请求网络、不读写 UserDefaults / 文件、不依赖 SwiftUI。
final class Home130Tests: XCTestCase {

    // MARK: - 夹具

    private func post(_ author: String,
                      _ title: String,
                      _ date: String = "",
                      video: Bool = false,
                      url: String = "",
                      postUrl: String = "") -> Post {
        Post(id: "\(author)-\(title)", author: author, title: title, date: date,
             hasVideo: video, url: url, postUrl: postUrl)
    }

    /// 测试用的「继续观看」条目（Core 不能引用 `PlayProgress`，用协议注入）
    private struct FakeProgress: HomeContinueWatchingItem, Equatable {
        var url: String
        var positionMs: Int64
        var durationMs: Int64
        var updatedAt: Int64
        var finishedNaturally: Bool = false

        var finished: Bool { finishedNaturally }
        var resumePosition: Int64 { finished ? 0 : positionMs }
    }

    // MARK: - 继续观看

    func testContinueWatchingPicksLatestUnfinished() {
        let old = FakeProgress(url: "https://a.example.invalid/1.mp4",
                               positionMs: 60_000, durationMs: 600_000, updatedAt: 100)
        let fresh = FakeProgress(url: "https://a.example.invalid/2.mp4",
                                 positionMs: 120_000, durationMs: 600_000, updatedAt: 900)
        let middle = FakeProgress(url: "https://a.example.invalid/3.mp4",
                                  positionMs: 30_000, durationMs: 600_000, updatedAt: 500)
        // 传入顺序不是时间序：结果必须按 updatedAt 取最新
        let picked = HomeCatalog.continueWatching(progress: [old, fresh, middle])
        XCTAssertEqual(picked?.url, "https://a.example.invalid/2.mp4")
    }

    func testContinueWatchingSkipsFinishedAndZeroPosition() {
        let finished = FakeProgress(url: "https://a.example.invalid/fin.mp4",
                                    positionMs: 599_000, durationMs: 600_000, updatedAt: 999,
                                    finishedNaturally: true)
        let zero = FakeProgress(url: "https://a.example.invalid/zero.mp4",
                                positionMs: 0, durationMs: 600_000, updatedAt: 998)
        let valid = FakeProgress(url: "https://a.example.invalid/ok.mp4",
                                 positionMs: 10_000, durationMs: 600_000, updatedAt: 10)
        let picked = HomeCatalog.continueWatching(progress: [finished, zero, valid])
        XCTAssertEqual(picked?.url, "https://a.example.invalid/ok.mp4")
        // 只有看完的和刚开头的 → 没有「继续观看」
        XCTAssertNil(HomeCatalog.continueWatching(progress: [finished, zero]))
    }

    func testContinueWatchingSkipsBlankURLAndEmptyInput() {
        let blank = FakeProgress(url: "   ", positionMs: 5_000, durationMs: 60_000, updatedAt: 500)
        let valid = FakeProgress(url: "https://a.example.invalid/x.mp4",
                                 positionMs: 5_000, durationMs: 60_000, updatedAt: 100)
        XCTAssertEqual(HomeCatalog.continueWatching(progress: [blank, valid])?.url,
                       "https://a.example.invalid/x.mp4")
        XCTAssertNil(HomeCatalog.continueWatching(progress: [FakeProgress]()))
    }

    func testContinueWatchingKeepsFirstOnTie() {
        let first = FakeProgress(url: "https://a.example.invalid/first.mp4",
                                 positionMs: 1_000, durationMs: 60_000, updatedAt: 700)
        let second = FakeProgress(url: "https://a.example.invalid/second.mp4",
                                  positionMs: 1_000, durationMs: 60_000, updatedAt: 700)
        XCTAssertEqual(HomeCatalog.continueWatching(progress: [first, second])?.url,
                       "https://a.example.invalid/first.mp4")
    }

    // MARK: - 继续阅读

    func testContinueReadingTakesFirstOpenable() {
        let a = post("甲", "海边日落", "2027-01-02", postUrl: "https://a.example.invalid/p/1")
        let b = post("乙", "山里清晨", "2027-01-01", postUrl: "https://a.example.invalid/p/2")
        XCTAssertEqual(HomeCatalog.continueReading(history: [a, b])?.title, "海边日落")
    }

    func testContinueReadingSkipsEntriesWithoutPostURL() {
        let broken = post("甲", "没有地址", "2027-01-02")
        let ok = post("乙", "有地址", "2027-01-01", postUrl: "https://a.example.invalid/p/2")
        XCTAssertEqual(HomeCatalog.continueReading(history: [broken, ok])?.title, "有地址")
        XCTAssertNil(HomeCatalog.continueReading(history: [broken]))
        XCTAssertNil(HomeCatalog.continueReading(history: []))
    }

    // MARK: - 进度文案

    func testClockTextAndResumeText() {
        XCTAssertEqual(HomeCatalog.clockText(ms: 0), "00:00")
        XCTAssertEqual(HomeCatalog.clockText(ms: -5_000), "00:00")
        XCTAssertEqual(HomeCatalog.clockText(ms: 65_000), "01:05")
        XCTAssertEqual(HomeCatalog.clockText(ms: 3_725_000), "1:02:05")
        XCTAssertEqual(HomeCatalog.resumeText(positionMs: 754_000), "看到 12:34")
        XCTAssertEqual(HomeCatalog.percent(positionMs: 300_000, durationMs: 600_000), 50)
        XCTAssertNil(HomeCatalog.percent(positionMs: 300_000, durationMs: 0))
    }

    // MARK: - 搜索：多关键词

    func testSearchTokensSplitsOnSpaceAndFullWidthSpace() {
        XCTAssertEqual(HomeCatalog.searchTokens("海边 日落"), ["海边", "日落"])
        // 全角空格（U+3000）
        XCTAssertEqual(HomeCatalog.searchTokens("海边　日落"), ["海边", "日落"])
        XCTAssertEqual(HomeCatalog.searchTokens("  海边 \t 日落 \n 摄影 "), ["海边", "日落", "摄影"])
        // 忽略大小写并去重
        XCTAssertEqual(HomeCatalog.searchTokens("Travel travel TRAVEL"), ["travel"])
        XCTAssertEqual(HomeCatalog.searchTokens("   "), [])
        XCTAssertEqual(HomeCatalog.searchTokens(""), [])
    }

    func testSelectRequiresEveryKeyword() {
        let sea = post("甲", "海边日落 摄影笔记", "2027-01-02")
        let mountain = post("甲", "山里日落", "2027-01-01")
        let other = post("乙", "海边清晨", "2027-01-03")
        let posts = [sea, mountain, other]

        // 两个词都要命中（标题或作者任一命中即可）
        let hit = HomeCatalog.select(posts: posts, query: "海边 日落")
        XCTAssertEqual(hit.map { $0.title }, ["海边日落 摄影笔记"])

        // 一个词命中标题、另一个命中作者
        let cross = HomeCatalog.select(posts: posts, query: "甲 海边")
        XCTAssertEqual(cross.map { $0.title }, ["海边日落 摄影笔记"])

        // 有词没命中 → 不返回
        XCTAssertTrue(HomeCatalog.select(posts: posts, query: "海边 星空").isEmpty)

        // 全角空格同样生效
        XCTAssertEqual(HomeCatalog.select(posts: posts, query: "海边　清晨").map { $0.title },
                       ["海边清晨"])
    }

    func testSelectSingleKeywordBehaviourUnchanged() {
        let posts = [
            post("山野", "Travel Notes", "2027-01-02"),
            post("甲", "海边日落", "2027-01-01")
        ]
        XCTAssertEqual(HomeCatalog.select(posts: posts, query: "travel").map { $0.title },
                       ["Travel Notes"])
        XCTAssertEqual(HomeCatalog.select(posts: posts, query: "山野").map { $0.title },
                       ["Travel Notes"])
        // 作者过滤 + 关键词仍要同时满足
        XCTAssertTrue(HomeCatalog.select(posts: posts, author: "甲", query: "travel").isEmpty)
        // 空查询 + 空作者 → 首页不铺开
        XCTAssertTrue(HomeCatalog.select(posts: posts).isEmpty)
    }

    // MARK: - 日期

    func testDateSortKeyNormalizesShortDates() {
        XCTAssertEqual(HomeCatalog.dateSortKey("2027-1-2"), "2027-01-02")
        XCTAssertEqual(HomeCatalog.dateSortKey("2027/1/2"), "2027-01-02")
        XCTAssertEqual(HomeCatalog.dateSortKey("2027-01-02"), "2027-01-02")
        XCTAssertEqual(HomeCatalog.dateSortKey(" 2027-1-2 "), "2027-01-02")
        XCTAssertEqual(HomeCatalog.dateSortKey("2027年1月2日"), "2027-01-02")
        XCTAssertEqual(HomeCatalog.dateSortKey("２０２７-１-２"), "2027-01-02")
        XCTAssertEqual(HomeCatalog.dateSortKey(""), "")
        XCTAssertEqual(HomeCatalog.dateSortKey("   "), "")
        // 解析不出年月日 → 原串小写兜底（排序仍然稳定，不丢条目）
        XCTAssertEqual(HomeCatalog.dateSortKey("昨天"), "昨天")
    }

    func testShortDateZeroPads() {
        XCTAssertEqual(HomeCatalog.shortDate("2027-1-2"), "01-02")
        XCTAssertEqual(HomeCatalog.shortDate("2027/1/2"), "01-02")
        XCTAssertEqual(HomeCatalog.shortDate("2027-01-02"), "01-02")
        XCTAssertEqual(HomeCatalog.shortDate("2027/12/31"), "12-31")
        XCTAssertEqual(HomeCatalog.shortDate("2027年1月2日"), "01-02")
        XCTAssertEqual(HomeCatalog.shortDate(""), "")
        XCTAssertEqual(HomeCatalog.shortDate("昨天"), "昨天")
    }

    func testSortedByDateUsesNormalizedKeys() {
        let jan2 = post("甲", "一月二日", "2027-1-2")
        let dec31 = post("甲", "十二月三十一", "2027/12/31")
        let jan10 = post("甲", "一月十日", "2027-01-10")
        let blank = post("甲", "没有日期", "")
        let posts = [jan2, dec31, jan10, blank]

        let newest = HomeCatalog.sortedByDate(posts, order: .newest)
        XCTAssertEqual(newest.map { $0.title }, ["十二月三十一", "一月十日", "一月二日", "没有日期"])

        let oldest = HomeCatalog.sortedByDate(posts, order: .oldest)
        XCTAssertEqual(oldest.map { $0.title }, ["一月二日", "一月十日", "十二月三十一", "没有日期"])
    }

    func testSortedByDateKeepsOriginalOrderForSameDay() {
        let a = post("甲", "同一天 A", "2027-1-2")
        let b = post("甲", "同一天 B", "2027/01/02")
        let sorted = HomeCatalog.sortedByDate([a, b], order: .newest)
        XCTAssertEqual(sorted.map { $0.title }, ["同一天 A", "同一天 B"])
    }

    // MARK: - 随机去重

    func testRandomKeyPrefersDirectURL() {
        let both = post("甲", "x", url: "https://a.example.invalid/v/1.mp4",
                        postUrl: "https://a.example.invalid/p/1")
        XCTAssertEqual(HomeCatalog.randomKey(both), "https://a.example.invalid/v/1.mp4")
        let onlyPost = post("甲", "x", postUrl: "https://a.example.invalid/p/2")
        XCTAssertEqual(HomeCatalog.randomKey(onlyPost), "https://a.example.invalid/p/2")
        XCTAssertEqual(HomeCatalog.randomKey(post("甲", "x")), "")
    }

    func testRandomPoolAvoidingDropsRecentAndLast() {
        let v1 = post("甲", "一", url: "https://a.example.invalid/v/1.mp4")
        let v2 = post("甲", "二", url: "https://a.example.invalid/v/2.mp4")
        let v3 = post("甲", "三", url: "https://a.example.invalid/v/3.mp4")
        let pool = [v1, v2, v3]
        let poolKeys = HomeCatalog.randomPoolAvoiding(pool: pool,
                                                      avoiding: ["https://a.example.invalid/v/1.mp4"],
                                                      lastKey: "https://a.example.invalid/v/2.mp4")
        XCTAssertEqual(poolKeys.map { $0.title }, ["三"])
    }

    func testRandomPoolAvoidingFallsBackToLastOnly() {
        let v1 = post("甲", "一", url: "https://a.example.invalid/v/1.mp4")
        let v2 = post("甲", "二", url: "https://a.example.invalid/v/2.mp4")
        // 全部都被「最近看过」覆盖 → 只排除上一次
        let picked = HomeCatalog.randomPoolAvoiding(pool: [v1, v2],
                                                    avoiding: ["https://a.example.invalid/v/1.mp4",
                                                               "https://a.example.invalid/v/2.mp4"],
                                                    lastKey: "https://a.example.invalid/v/2.mp4")
        XCTAssertEqual(picked.map { $0.title }, ["一"])
    }

    func testRandomPoolAvoidingAllowsSingleItemPool() {
        let only = post("甲", "唯一", url: "https://a.example.invalid/v/only.mp4")
        let picked = HomeCatalog.randomPoolAvoiding(pool: [only],
                                                    avoiding: ["https://a.example.invalid/v/only.mp4"],
                                                    lastKey: "https://a.example.invalid/v/only.mp4")
        XCTAssertEqual(picked.map { $0.title }, ["唯一"])
        // 空池子仍然是空（绝不凭空造帖子）
        XCTAssertTrue(HomeCatalog.randomPoolAvoiding(pool: [], avoiding: [], lastKey: "").isEmpty)
    }

    func testRandomPoolAvoidingIgnoresBlankKeys() {
        let blank = post("甲", "没有地址", "2027-01-01")
        let v1 = post("甲", "有地址", url: "https://a.example.invalid/v/1.mp4")
        let picked = HomeCatalog.randomPoolAvoiding(pool: [blank, v1],
                                                    avoiding: ["https://a.example.invalid/v/1.mp4"],
                                                    lastKey: "https://a.example.invalid/v/1.mp4")
        // 空 key 不参与排除：不会被 avoiding 误伤
        XCTAssertEqual(picked.map { $0.title }, ["没有地址"])
    }

    func testIsAvoided() {
        XCTAssertFalse(HomeCatalog.isAvoided(key: "", avoiding: ["a"], lastKey: "a"))
        XCTAssertTrue(HomeCatalog.isAvoided(key: "a", avoiding: [], lastKey: "a"))
        XCTAssertTrue(HomeCatalog.isAvoided(key: "a", avoiding: ["a"], lastKey: "b"))
        XCTAssertFalse(HomeCatalog.isAvoided(key: "c", avoiding: ["a"], lastKey: "b"))
    }

    func testRandomMemoryTracksLastAndLimitedHistory() {
        var memory = HomeCatalog.RandomMemory(limit: 2)
        XCTAssertNil(memory.lastKey)
        XCTAssertTrue(memory.avoiding.isEmpty)

        memory.remember("a")
        memory.remember("b")
        XCTAssertEqual(memory.lastKey, "b")
        XCTAssertEqual(memory.avoiding, ["a", "b"])

        // 超过上限：最旧的被挤掉
        memory.remember("c")
        XCTAssertEqual(memory.lastKey, "c")
        XCTAssertEqual(memory.avoiding, ["c", "b"])

        // 重复记住同一个：提到最前，不重复计数
        memory.remember("b")
        XCTAssertEqual(memory.lastKey, "b")
        XCTAssertEqual(memory.avoiding, ["b", "c"])

        // 空 key 不记
        memory.remember("   ")
        XCTAssertEqual(memory.lastKey, "b")

        memory.reset()
        XCTAssertNil(memory.lastKey)
        XCTAssertTrue(memory.avoiding.isEmpty)
    }

    // MARK: - 离线状态

    func testLoadState() {
        let online = HomeCatalog.loadState(networkSucceeded: true, cacheAvailable: true)
        XCTAssertFalse(online.fromCache)
        XCTAssertFalse(online.offline)
        XCTAssertEqual(online.origin, .network)

        let cached = HomeCatalog.loadState(networkSucceeded: false, cacheAvailable: true)
        XCTAssertTrue(cached.fromCache)
        XCTAssertTrue(cached.offline)
        XCTAssertEqual(cached.origin, .cache)

        let none = HomeCatalog.loadState(networkSucceeded: false, cacheAvailable: false)
        XCTAssertFalse(none.fromCache)
        XCTAssertTrue(none.offline)
        XCTAssertEqual(none.origin, .none)
    }

    // MARK: - 批量删除

    func testUniqueReadPostsDeduplicatesByHistoryKey() {
        let a1 = post("甲", "第一篇", "2027-01-02", postUrl: "https://a.example.invalid/p/1")
        let a2 = post("甲", "第一篇（重复）", "2027-01-02", postUrl: "https://a.example.invalid/p/1")
        let b = post("乙", "第二篇", "2027-01-01", postUrl: "https://a.example.invalid/p/2")
        let noKey = post("丙", "没有地址")
        let unique = HomeCatalog.uniqueReadPosts([a1, a2, b, noKey])
        XCTAssertEqual(unique.map { $0.title }, ["第一篇", "第二篇"])
    }

    func testUniqueReadPostsFallsBackToVideoKey() {
        let videoOnly = post("甲", "只有直链", video: true, url: "https://a.example.invalid/v/1.mp4")
        let unique = HomeCatalog.uniqueReadPosts([videoOnly])
        XCTAssertEqual(unique.map { $0.title }, ["只有直链"])
    }

    func testDeleteMessageUsesActualCount() {
        XCTAssertEqual(HomeCatalog.deleteMessage(kind: "阅读记录", removed: 3), "已删除 3 条阅读记录")
        XCTAssertEqual(HomeCatalog.deleteMessage(kind: "观看记录", removed: 1), "已删除 1 条观看记录")
        // 实际一条都没删掉时不能谎报「已删除」
        let none = HomeCatalog.deleteMessage(kind: "阅读记录", removed: 0)
        XCTAssertFalse(none.hasPrefix("已删除"))
        XCTAssertTrue(none.contains("阅读记录"))
    }

    // MARK: - 帖子标题 / playlist 路由

    func testParentTitleFallsBackToVideoTitle() {
        let parent = post("甲", "帖子标题", "2027-01-02", postUrl: "https://a.example.invalid/p/1")
        let video = post("甲", "视频标题", "2027-01-02", video: true,
                         url: "https://a.example.invalid/v/1.mp4",
                         postUrl: "https://a.example.invalid/p/1")
        XCTAssertEqual(HomeCatalog.parentTitle(for: video.url, in: [parent], videos: [video]),
                       "帖子标题")
        // 目录里找不到 → 空串（不伪造）
        XCTAssertEqual(HomeCatalog.parentTitle(for: "https://a.example.invalid/v/unknown.mp4",
                                               in: [parent], videos: [video]), "")
        // 视频没有帖子页地址 → 用自己的标题
        let orphan = post("甲", "孤儿视频", video: true, url: "https://a.example.invalid/v/2.mp4")
        XCTAssertEqual(HomeCatalog.parentTitle(for: orphan.url, in: [parent], videos: [orphan]),
                       "孤儿视频")
    }

    func testPlayerVideoIsHashableAndIdentifiable() {
        let a = PlayerVideo(url: "https://a.example.invalid/v/1.mp4", title: "一")
        let b = PlayerVideo(url: "https://a.example.invalid/v/1.mp4", title: "一")
        let c = PlayerVideo(url: "https://a.example.invalid/v/2.mp4", title: "二")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertEqual(a.id, "https://a.example.invalid/v/1.mp4")
        XCTAssertEqual(Set([a, b, c]).count, 2)
        // 可以放进 Hashable 的路由里做相等比较
        let routes: Set<HomeRouteStub> = [HomeRouteStub(playlist: [a, b]), HomeRouteStub(playlist: [a])]
        XCTAssertEqual(routes.count, 2)
    }

    /// 只用来验证 `[PlayerVideo]` 能放进 Hashable 值（真路由 `HomeRoute` 依赖 SwiftUI 模块，这里不引用）
    private struct HomeRouteStub: Hashable {
        let playlist: [PlayerVideo]
    }
}
