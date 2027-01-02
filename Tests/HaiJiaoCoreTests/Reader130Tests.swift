import XCTest
// SwiftPM 下模块叫 HaiJiaoCore；Xcode 工程里的测试 target 只能看到 App 模块 HaiJiaoPlayer
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// 1.3.0 阅读页纯逻辑单测：长图锚点 / 阅读进度百分比 / 快速切篇请求身份闸门。
///
/// 依赖 `Package.swift` 的 HaiJiaoCore sources 已包含 `Core/ReaderMath.swift`（已有）与
/// `Core/Reader130Rules.swift`（1.3.0 新增，契约要求加入）。
///
/// 全部用虚构数据（`example.invalid`），不访问网络、不读写真实用户数据。
final class Reader130Tests: XCTestCase {

    // MARK: - 锚点：URL 规范化

    func testNormalizeAnchorURLStripsFragmentAndCollapsesWhitespace() {
        XCTAssertEqual(ReaderMath.normalizeAnchorURL("https://cdn.example.invalid/a.jpg#top"),
                       "https://cdn.example.invalid/a.jpg")
        XCTAssertEqual(ReaderMath.normalizeAnchorURL("  https://cdn.example.invalid/a.jpg  "),
                       "https://cdn.example.invalid/a.jpg")
        // 中间空白折叠成一个空格
        XCTAssertEqual(ReaderMath.normalizeAnchorURL("https://cdn.example.invalid/a  b.jpg"),
                       "https://cdn.example.invalid/a b.jpg")
        // 换行 / 制表 / 全角空格都算空白
        XCTAssertEqual(ReaderMath.normalizeAnchorURL("https://cdn.example.invalid/\n\t a.jpg"),
                       "https://cdn.example.invalid/ a.jpg")
        // 查询串保留（同一路径不同 ?v= 视为不同资源）
        XCTAssertEqual(ReaderMath.normalizeAnchorURL("https://cdn.example.invalid/a.jpg?v=2#frag"),
                       "https://cdn.example.invalid/a.jpg?v=2")
        XCTAssertEqual(ReaderMath.normalizeAnchorURL(""), "")
        XCTAssertEqual(ReaderMath.normalizeAnchorURL("   "), "")
    }

    func testNormalizeAnchorURLKeepsPercentEncoding() {
        // 已经编码过的 %XX **不**解码（否则和另一份编码形式对不上）
        let raw = "https://cdn.example.invalid/%E4%B8%AD%E6%96%87/%20space.jpg"
        XCTAssertEqual(ReaderMath.normalizeAnchorURL(raw), raw)
        XCTAssertTrue(ReaderMath.normalizeAnchorURL(raw).contains("%E4%B8%AD"))
    }

    // MARK: - 锚点：媒体 / 文本

    func testMediaAnchorPrefixes() {
        XCTAssertEqual(ReaderMath.mediaAnchor(kind: "img", url: "https://cdn.example.invalid/1.jpg"),
                       "img:https://cdn.example.invalid/1.jpg")
        XCTAssertEqual(ReaderMath.mediaAnchor(kind: "video", url: "https://cdn.example.invalid/1.mp4#t=3"),
                       "video:https://cdn.example.invalid/1.mp4")
        // 空 URL → 空锚点（= 不记）
        XCTAssertEqual(ReaderMath.mediaAnchor(kind: "img", url: "   "), "")
    }

    func testTextAnchorTakesFirst16Characters() {
        let long = "一二三四五六七八九十一二三四五六七八九十"
        XCTAssertEqual(ReaderMath.textAnchor(long), "一二三四五六七八九十一二三四五六")
        XCTAssertEqual(ReaderMath.textAnchor(long).count, 16)
        // 空白折叠后再取
        XCTAssertEqual(ReaderMath.textAnchor("  你好   世界  "), "你好 世界")
        XCTAssertEqual(ReaderMath.textAnchor("   \n\t "), "")
    }

    func testAnchorForBlocks() {
        XCTAssertEqual(ReaderMath.anchor(for: .image("https://cdn.example.invalid/a.jpg", "alt")),
                       "img:https://cdn.example.invalid/a.jpg")
        XCTAssertEqual(ReaderMath.anchor(for: .video("https://cdn.example.invalid/v.mp4", "片")),
                       "video:https://cdn.example.invalid/v.mp4")
        XCTAssertEqual(ReaderMath.anchor(for: .paragraph("正文第一段，足够长足够长足够长")), "正文第一段，足够长足够长足够长")
        XCTAssertEqual(ReaderMath.anchor(for: .heading("小标题", 2)), "小标题")
    }

    func testAnchorForBlockAtOutOfRangeReturnsEmpty() {
        let blocks: [ContentBlock] = [.paragraph("a")]
        XCTAssertEqual(ReaderMath.anchor(forBlockAt: 0, blocks: blocks), "a")
        XCTAssertEqual(ReaderMath.anchor(forBlockAt: 3, blocks: blocks), "")
        XCTAssertEqual(ReaderMath.anchor(forBlockAt: -1, blocks: blocks), "")
    }

    // MARK: - 锚点：重复取最近 / 恢复

    private func sampleBlocks() -> [ContentBlock] {
        [
            .paragraph("开场白开场白开场白开场白开场白"),          // 0
            .image("https://cdn.example.invalid/x.jpg", "图一"),   // 1
            .paragraph("中间段落"),                                // 2
            .image("https://cdn.example.invalid/x.jpg", "重复图"), // 3
            .video("https://cdn.example.invalid/v.mp4", "视频"),   // 4
            .image("https://cdn.example.invalid/x.jpg", "第三次"), // 5
            .paragraph("结尾")                                     // 6
        ]
    }

    func testDuplicateAnchorPicksNearestToHint() {
        let blocks = sampleBlocks()
        let anchor = "img:https://cdn.example.invalid/x.jpg"
        XCTAssertEqual(ReaderMath.blockIndex(matchingAnchor: anchor, blocks: blocks, nearestTo: 0), 1)
        XCTAssertEqual(ReaderMath.blockIndex(matchingAnchor: anchor, blocks: blocks, nearestTo: 3), 3)
        XCTAssertEqual(ReaderMath.blockIndex(matchingAnchor: anchor, blocks: blocks, nearestTo: 4), 3)
        XCTAssertEqual(ReaderMath.blockIndex(matchingAnchor: anchor, blocks: blocks, nearestTo: 6), 5)
        // 没有旧位置 → 取第一块
        XCTAssertEqual(ReaderMath.blockIndex(matchingAnchor: anchor, blocks: blocks), 1)
        // 距离相同 → 取更靠前的
        XCTAssertEqual(ReaderMath.blockIndex(matchingAnchor: anchor, blocks: blocks, nearestTo: 2), 1)
    }

    func testBlockIndexWithUnknownAnchorReturnsNil() {
        let blocks = sampleBlocks()
        XCTAssertNil(ReaderMath.blockIndex(matchingAnchor: "img:https://cdn.example.invalid/none.jpg", blocks: blocks))
        XCTAssertNil(ReaderMath.blockIndex(matchingAnchor: "", blocks: blocks))
        XCTAssertNil(ReaderMath.blockIndex(matchingAnchor: "img:x", blocks: []))
    }

    func testRestoreWithAnchorPrefersAnchorOverIndex() {
        let blocks = sampleBlocks()
        // 旧位置说第 6 块，但锚点指向视频（第 4 块）→ 以锚点为准
        let restored = ReaderMath.restoreWithAnchor(position: ReadingPosition(block: 6, offset: 0.1),
                                                   anchor: "video:https://cdn.example.invalid/v.mp4",
                                                   blocks: blocks)
        XCTAssertEqual(restored?.block, 4)
        XCTAssertEqual(restored?.offset ?? 9, 0.1, accuracy: 0.0001)
    }

    func testRestoreWithAnchorFallsBackToClampedIndexAndOffset() {
        let blocks = sampleBlocks()
        // 锚点失配 → 退回 index/offset，并夹取越界值
        let restored = ReaderMath.restoreWithAnchor(position: ReadingPosition(block: 99, offset: 9),
                                                   anchor: "img:https://cdn.example.invalid/gone.jpg",
                                                   blocks: blocks)
        XCTAssertEqual(restored?.block, blocks.count - 1)
        XCTAssertEqual(restored?.offset ?? 9, 0.5, accuracy: 0.0001)

        let negative = ReaderMath.restoreWithAnchor(position: ReadingPosition(block: -5, offset: -3),
                                                   anchor: "",
                                                   blocks: blocks)
        XCTAssertEqual(negative?.block, 0)
        XCTAssertEqual(negative?.offset ?? 9, -0.5, accuracy: 0.0001)
    }

    func testRestoreWithAnchorReturnsNilWhenNothingToRestore() {
        let blocks = sampleBlocks()
        XCTAssertNil(ReaderMath.restoreWithAnchor(position: nil, anchor: "", blocks: blocks))
        XCTAssertNil(ReaderMath.restoreWithAnchor(position: nil,
                                                 anchor: "img:https://cdn.example.invalid/none.jpg",
                                                 blocks: blocks))
        // 空内容：什么都不恢复
        XCTAssertNil(ReaderMath.restoreWithAnchor(position: ReadingPosition(block: 3, offset: 0),
                                                 anchor: "img:x",
                                                 blocks: []))
    }

    func testRestoreWithAnchorWithoutSavedPositionUsesAnchor() {
        let blocks = sampleBlocks()
        let restored = ReaderMath.restoreWithAnchor(position: nil,
                                                   anchor: "video:https://cdn.example.invalid/v.mp4",
                                                   blocks: blocks)
        XCTAssertEqual(restored?.block, 4)
        XCTAssertEqual(restored?.offset ?? 9, 0, accuracy: 0.0001)
    }

    func testTextAnchorRestoreMatchesSameParagraph() {
        let blocks: [ContentBlock] = [
            .paragraph("第一段"),
            .paragraph("重复的段落内容重复的段落内容"),
            .paragraph("第三段"),
            .paragraph("重复的段落内容重复的段落内容")
        ]
        let anchor = ReaderMath.textAnchor("重复的段落内容重复的段落内容")
        let restored = ReaderMath.restoreWithAnchor(position: ReadingPosition(block: 3, offset: 0),
                                                   anchor: anchor,
                                                   blocks: blocks)
        XCTAssertEqual(restored?.block, 3)
    }

    func testClampHelpers() {
        XCTAssertEqual(ReaderMath.clampBlock(5, blockCount: 3), 2)
        XCTAssertEqual(ReaderMath.clampBlock(-1, blockCount: 3), 0)
        XCTAssertEqual(ReaderMath.clampBlock(1, blockCount: 0), 0)
        XCTAssertEqual(ReaderMath.clampAnchorOffset(2), 0.5)
        XCTAssertEqual(ReaderMath.clampAnchorOffset(-2), -0.5)
        XCTAssertEqual(ReaderMath.clampAnchorOffset(.nan), 0)
        XCTAssertEqual(ReaderMath.clampAnchorOffset(.infinity), 0)
    }

    // MARK: - 阅读进度百分比

    func testReadingPercentCoversWholeRange() {
        // 10 块：第 0 块居中 → 5%；最后一块居中偏下 → 100%
        XCTAssertEqual(ReaderMath.readingPercent(block: 0, offset: 0, blockCount: 10), 5)
        XCTAssertEqual(ReaderMath.readingPercent(block: 9, offset: 0.5, blockCount: 10), 100)
        XCTAssertEqual(ReaderMath.readingPercent(block: 4, offset: 0, blockCount: 10), 45)
        // 没有内容 → 0
        XCTAssertEqual(ReaderMath.readingPercent(block: 3, offset: 0, blockCount: 0), 0)
    }

    func testReadingPercentIsMonotonicAndClamped() {
        let blocks = 8
        var last = -1
        for i in 0..<blocks {
            let p = ReaderMath.readingPercent(block: i, offset: 0, blockCount: blocks)
            XCTAssertGreaterThan(p, last, "进度应随块号单调递增")
            XCTAssertTrue((0...100).contains(p))
            last = p
        }
        // 越界块号夹取到边界，不产生 >100 / <0
        XCTAssertEqual(ReaderMath.readingPercent(block: 999, offset: 99, blockCount: blocks), 100)
        XCTAssertEqual(ReaderMath.readingPercent(block: -3, offset: -99, blockCount: blocks), 0)
        // NaN 偏移按 0 处理
        XCTAssertEqual(ReaderMath.readingPercent(block: 0, offset: .nan, blockCount: 10), 5)
    }

    func testReadingPercentOfSingleBlock() {
        // 单块长图：居中时算 50%，允许滚到下方到 100%
        XCTAssertEqual(ReaderMath.readingPercent(block: 0, offset: 0, blockCount: 1), 50)
        XCTAssertEqual(ReaderMath.readingPercent(block: 0, offset: 0.5, blockCount: 1), 100)
    }

    // MARK: - Reader130Rules

    func testProgressTextAndFractionClamp() {
        XCTAssertEqual(Reader130Rules.progressText(percent: 42), "已读 42%")
        XCTAssertEqual(Reader130Rules.progressText(percent: -5), "已读 0%")
        XCTAssertEqual(Reader130Rules.progressText(percent: 300), "已读 100%")
        XCTAssertEqual(Reader130Rules.progressFraction(percent: 50), 0.5, accuracy: 0.0001)
        XCTAssertEqual(Reader130Rules.progressFraction(percent: 999), 1.0, accuracy: 0.0001)
    }

    func testPlaceholderRatioDefaultsToFourThree() {
        XCTAssertEqual(Reader130Rules.placeholderRatio(nil), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(Reader130Rules.placeholderRatio(0), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(Reader130Rules.placeholderRatio(-1), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(Reader130Rules.placeholderRatio(1.5), 1.5, accuracy: 0.0001)
        // 极端值夹到 0.2...5
        XCTAssertEqual(Reader130Rules.placeholderRatio(100), 5.0, accuracy: 0.0001)
        XCTAssertEqual(Reader130Rules.placeholderRatio(0.01), 0.2, accuracy: 0.0001)
    }

    // MARK: - 请求身份闸门（P0 快速切篇）

    func testLoadGateAcceptsOnlyLatestToken() {
        var gate = PostDetailLoadGate()
        let first = gate.begin(key: "https://example.invalid/p/1")
        XCTAssertTrue(gate.accepts(token: first, key: "https://example.invalid/p/1"))
        // 第二次加载（同一篇重试 / 换篇）让第一个令牌立刻失效
        let second = gate.begin(key: "https://example.invalid/p/2")
        XCTAssertFalse(gate.accepts(token: first, key: "https://example.invalid/p/1"))
        XCTAssertFalse(gate.accepts(token: first, key: "https://example.invalid/p/2"))
        XCTAssertTrue(gate.accepts(token: second, key: "https://example.invalid/p/2"))
    }

    func testLoadGateRejectsStaleKey() {
        var gate = PostDetailLoadGate()
        let token = gate.begin(key: "https://example.invalid/p/1")
        // 令牌对，但帖子键不是当前这篇 → 也不能写状态
        XCTAssertFalse(gate.accepts(token: token, key: "https://example.invalid/p/9"))
    }

    func testLoadGateInvalidateMakesEverythingStale() {
        var gate = PostDetailLoadGate()
        let token = gate.begin(key: "https://example.invalid/p/1")
        gate.invalidate()
        XCTAssertFalse(gate.accepts(token: token, key: "https://example.invalid/p/1"))
        // 失效后再开始一次加载仍然可用
        let next = gate.begin(key: "https://example.invalid/p/1")
        XCTAssertTrue(gate.accepts(token: next, key: "https://example.invalid/p/1"))
    }

    func testCanReuseAndShouldClear() {
        let key = "https://example.invalid/p/1"
        XCTAssertTrue(PostDetailLoadGate.canReuse(loadedKey: key, requestedKey: key, hasContent: true, force: false))
        // 强制刷新 / 没有内容 / 换了篇 / 空键 → 不复用
        XCTAssertFalse(PostDetailLoadGate.canReuse(loadedKey: key, requestedKey: key, hasContent: true, force: true))
        XCTAssertFalse(PostDetailLoadGate.canReuse(loadedKey: key, requestedKey: key, hasContent: false, force: false))
        XCTAssertFalse(PostDetailLoadGate.canReuse(loadedKey: key,
                                                   requestedKey: "https://example.invalid/p/2",
                                                   hasContent: true,
                                                   force: false))
        XCTAssertFalse(PostDetailLoadGate.canReuse(loadedKey: key, requestedKey: "", hasContent: true, force: false))

        // 换篇 / 强制刷新要先清空旧内容
        XCTAssertTrue(PostDetailLoadGate.shouldClear(loadedKey: key,
                                                     requestedKey: "https://example.invalid/p/2",
                                                     force: false))
        XCTAssertTrue(PostDetailLoadGate.shouldClear(loadedKey: key, requestedKey: key, force: true))
        XCTAssertFalse(PostDetailLoadGate.shouldClear(loadedKey: key, requestedKey: key, force: false))
    }

    func testShouldMarkReadOnlyWhenLoadedAndSamePost() {
        let key = "https://example.invalid/p/1"
        XCTAssertTrue(PostDetailLoadGate.shouldMarkRead(outcome: .loaded, loadedKey: key, requestedKey: key))
        // 复用（没发请求）、失败、过期响应都不记"已读"
        XCTAssertFalse(PostDetailLoadGate.shouldMarkRead(outcome: .reused, loadedKey: key, requestedKey: key))
        XCTAssertFalse(PostDetailLoadGate.shouldMarkRead(outcome: .failed, loadedKey: key, requestedKey: key))
        XCTAssertFalse(PostDetailLoadGate.shouldMarkRead(outcome: .stale, loadedKey: key, requestedKey: key))
        // 写的内容不是当前这篇 → 不记
        XCTAssertFalse(PostDetailLoadGate.shouldMarkRead(outcome: .loaded,
                                                         loadedKey: "https://example.invalid/p/2",
                                                         requestedKey: key))
        XCTAssertFalse(PostDetailLoadGate.shouldMarkRead(outcome: .loaded, loadedKey: key, requestedKey: ""))
    }
}
