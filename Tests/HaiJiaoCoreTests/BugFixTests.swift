import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// 三个用户报告 bug 的回归单测。
///
/// - Bug 1：每日一篇卡片缺失 / 详情页空白 → `DailyPostResolver`
/// - Bug 2：返回上一页视频还在播 → `PlayerTeardownPlan`（清理顺序）
/// - Bug 3：长按 2x 提示不消失 → `PlaybackSpeedMachine`
final class BugFixTests: XCTestCase {

    // MARK: - Bug 1：每日一篇

    /// 安卓版的帖子页路径格式：`/帖子/{作者}/{id}.html`
    ///
    /// `id` 本身就是 `"作者 序号 标题"`，所以作者名会出现两遍 —— 这与服务端真实路径一致。
    func testDailyPostPathFollowsAndroidFormat() {
        let path = DailyPostResolver.postPath(author: "示例作者",
                                              id: "示例作者 101 示例视频 示例标题")
        XCTAssertTrue(path.hasPrefix("/%E5%B8%96%E5%AD%90/"), path)
        XCTAssertTrue(path.hasSuffix(".html"), path)
        // 作者被编码且出现两次
        let authorEnc = "%E7%A4%BA%E4%BE%8B%E4%BD%9C%E8%80%85"
        XCTAssertEqual(path.components(separatedBy: authorEnc).count - 1, 2, path)
        // 空格必须编码成 %20（不是 +）
        XCTAssertFalse(path.contains(" "), path)
        XCTAssertTrue(path.contains("%20"), path)
    }

    /// 服务端 `daily` 的 `post_url` 是**单前缀 + 裸中文 `/帖子/`**（实测），
    /// `UrlSanitizer.fix()` 之后必须变成完全编码的合法 URL。
    func testDailyPostUrlIsSanitizedAndOpenable() {
        // 服务端 /api/posts 里 daily.post_url 的真实形态
        let raw = "http://travel.example.invalid:18765/帖子/%E7%A4%BA%E4%BE%8B%E4%BD%9C%E8%80%85/x.html"
        let post = Post(id: "示例作者 115 示例标题", author: "示例作者",
                        title: "115 示例标题", date: "2025-10-03",
                        hasVideo: true, url: "", postUrl: raw)
        let fixed = DailyPostResolver.normalize(post, baseUrl: "http://travel.example.invalid:18765/")

        // 裸中文必须被编码掉
        XCTAssertFalse(fixed.postUrl.contains("/帖子/"), fixed.postUrl)
        XCTAssertTrue(fixed.postUrl.contains("%E5%B8%96%E5%AD%90"), fixed.postUrl)
        // 单前缀，不能变成双前缀
        XCTAssertEqual(fixed.postUrl.components(separatedBy: "://").count - 1, 1, fixed.postUrl)
        // 能点进详情页
        XCTAssertTrue(DailyPostResolver.isDetailOpenable(fixed))
    }

    /// 服务端 `posts[].post_url` 是**双前缀**（实测）→ 必须去重。
    func testDailyPostUrlStripsDuplicatePrefix() {
        let raw = "http://travel.example.invalid:18765http://travel.example.invalid:18765/%E5%B8%96%E5%AD%90/x.html"
        let post = Post(id: "a b", author: "作者", title: "t", date: "", postUrl: raw)
        let fixed = DailyPostResolver.normalize(post, baseUrl: "http://travel.example.invalid:18765/")
        XCTAssertEqual(fixed.postUrl.components(separatedBy: "://").count - 1, 1, fixed.postUrl)
        XCTAssertTrue(fixed.postUrl.hasPrefix("http://travel.example.invalid:18765/"), fixed.postUrl)
    }

    /// `post_url` 缺失时，按安卓版约定自己拼 `/帖子/{author}/{id}.html`。
    func testDailyPostUrlIsSynthesizedWhenMissing() {
        let post = Post(id: "示例作者 101 示例视频 示例标题",
                        author: "示例作者", title: "101 示例视频 示例标题",
                        date: "2026-12-31", hasVideo: true, url: "", postUrl: "")
        let fixed = DailyPostResolver.normalize(post, baseUrl: "http://travel.example.invalid:18765/")
        XCTAssertFalse(fixed.postUrl.isEmpty)
        XCTAssertTrue(fixed.postUrl.hasSuffix(".html"), fixed.postUrl)
        XCTAssertTrue(fixed.postUrl.contains("%E5%B8%96%E5%AD%90"), fixed.postUrl)
        XCTAssertTrue(DailyPostResolver.isDetailOpenable(fixed))
    }

    /// 标题为空时用 id 兜底（详情页导航标题不至于空白）。
    func testDailyTitleFallsBackToId() {
        let post = Post(id: "示例作者 1 示例标题", author: "作者", title: "", date: "",
                        postUrl: "https://media.example.invalid/%E5%B8%96%E5%AD%90/x.html")
        let fixed = DailyPostResolver.normalize(post, baseUrl: "https://media.example.invalid/")
        XCTAssertEqual(fixed.title, "示例作者 1 示例标题")
    }

    /// 作者为空时，从帖子页地址的第 2 段反解出来。
    func testDailyAuthorRecoveredFromPostUrl() {
        let post = Post(id: "", author: "", title: "示例标题", date: "",
                        postUrl: "http://travel.example.invalid:18765/%E5%B8%96%E5%AD%90/%E7%A4%BA%E4%BE%8B%E4%BD%9C%E8%80%85/x.html")
        let fixed = DailyPostResolver.normalize(post, baseUrl: "http://travel.example.invalid:18765/")
        XCTAssertEqual(fixed.author, "示例作者")
        XCTAssertFalse(fixed.id.isEmpty)
    }

    /// 没有任何帖子页地址 → 详情页不可能有内容（所以卡片不该给出可点的假象）。
    func testDailyWithoutAnyUrlIsNotOpenable() {
        let post = Post(id: "", author: "", title: "", date: "")
        XCTAssertFalse(DailyPostResolver.isDetailOpenable(
            DailyPostResolver.normalize(post, baseUrl: "http://travel.example.invalid:18765/")))
    }

    // MARK: - Bug 2：返回后还在播

    /// 清理顺序是硬要求：**先拆观察者，再停播，最后才释放 item / player**。
    ///
    /// 观察者不先拆就释放 AVPlayerItem，iOS 直接崩：
    /// "An instance of AVPlayerItem was deallocated while there were observers"
    func testTeardownOrderRemovesObserversBeforeReleasingItem() {
        let order = PlayerTeardownStep.standardOrder
        func idx(_ s: PlayerTeardownStep) -> Int { order.firstIndex(of: s)! }

        XCTAssertLessThan(idx(.removeTimeObserver), idx(.detachPlayerItem))
        XCTAssertLessThan(idx(.removeNotificationObserver), idx(.detachPlayerItem))
        XCTAssertLessThan(idx(.invalidateKeyValueObservations), idx(.detachPlayerItem))
        // 停播必须在摘 item 之前
        XCTAssertLessThan(idx(.pausePlayer), idx(.detachPlayerItem))
        // 释放 item 必须在释放 player 之前
        XCTAssertLessThan(idx(.releasePlayerItem), idx(.releasePlayer))
        // 观察者三步都在释放之前
        for o in PlayerTeardownStep.observerSteps {
            XCTAssertLessThan(idx(o), idx(.releasePlayerItem))
        }
    }

    /// 清理步骤必须覆盖"停播"和"摘 item"这两步 —— 少了它们就是 bug 2 的根因。
    func testTeardownPlanIncludesPauseAndDetach() {
        let steps = PlayerTeardownStep.standardOrder
        XCTAssertTrue(steps.contains(.pausePlayer))
        XCTAssertTrue(steps.contains(.detachPlayerItem))
        XCTAssertTrue(steps.contains(.releasePlayer))
        XCTAssertEqual(steps.count, PlayerTeardownStep.allCases.count)
    }

    // MARK: - Bug 3：长按 2x 提示不消失

    /// 按住 → 2x；松手 → 恢复 1x 且提示消失。
    func testLongPressAcceleratesAndReleases() {
        var m = PlaybackSpeedMachine()
        XCTAssertFalse(m.accelerating)
        XCTAssertFalse(m.showsSpeedIndicator)
        XCTAssertEqual(m.effectiveSpeed, 1.0)

        m.beginAccelerating()
        XCTAssertTrue(m.accelerating)
        XCTAssertTrue(m.showsSpeedIndicator)
        XCTAssertEqual(m.effectiveSpeed, 2.0)

        m.endAccelerating()
        XCTAssertFalse(m.accelerating)
        XCTAssertFalse(m.showsSpeedIndicator)
        XCTAssertEqual(m.effectiveSpeed, 1.0)
    }

    /// 松手后要恢复的是**用户自己选的倍速**，不是硬编码 1x。
    func testLongPressRestoresUserSelectedSpeed() {
        var m = PlaybackSpeedMachine(baseSpeed: 1.5)
        m.beginAccelerating()
        XCTAssertEqual(m.effectiveSpeed, 2.0)
        m.endAccelerating()
        XCTAssertEqual(m.effectiveSpeed, 1.5)
    }

    /// 反复 begin/end 必须幂等（UI 层可能重复回调）。
    func testLongPressIsIdempotent() {
        var m = PlaybackSpeedMachine()
        m.beginAccelerating()
        m.beginAccelerating()
        XCTAssertEqual(m.effectiveSpeed, 2.0)
        m.endAccelerating()
        m.endAccelerating()
        XCTAssertEqual(m.effectiveSpeed, 1.0)
        XCTAssertFalse(m.showsSpeedIndicator)
    }

    /// 长按期间改用户倍速：加速中仍然生效 2x，松手后用新的倍速。
    func testLongPressWithSpeedChangeDuringAcceleration() {
        var m = PlaybackSpeedMachine(baseSpeed: 1.0)
        m.beginAccelerating()
        m.setBaseSpeed(3.0)
        XCTAssertEqual(m.effectiveSpeed, 2.0)   // 加速优先
        m.endAccelerating()
        XCTAssertEqual(m.effectiveSpeed, 3.0)
    }

    /// 长按判定时长与安卓版一致（350ms）。
    func testLongPressDurationMatchesAndroid() {
        XCTAssertEqual(PlaybackSpeedMachine.longPressMinimumDuration, 0.35, accuracy: 0.001)
        XCTAssertEqual(PlaybackSpeedMachine.fastSpeed, 2.0, accuracy: 0.001)
    }
}
