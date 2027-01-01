import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// iOS 1.1.0 本地收藏 / 历史纯逻辑单测（只依赖 Foundation，Linux 上 `swift test` 可跑）。
///
/// 对应安卓 1.1.1 `ViewHistoryMath` 的规则：
///  - key 归一化（trim / 去 # / UrlSanitizer.fix）
///  - 次数：缺失显示 1、旧记录（null）再开算 2、已有 +1、Int.max 饱和
///  - 会话：追加不覆盖、只保留最近 50 条、百分比只升不降、时长未知为 nil
///  - 旧进度合成 seq=0 的「旧记录」
///  - 持久化模型（VideoSession / ReadingPosition）编解码
final class ViewHistoryMathTests: XCTestCase {

    // MARK: - key 归一化

    func testHistoryKeyTrimsWhitespaceAndNewlines() {
        XCTAssertEqual(historyKey("  \n http://192.168.8.210:18765/a.html \t\n"),
                       "http://192.168.8.210:18765/a.html")
        XCTAssertEqual(normalizedHistoryKey(" http://192.168.8.210:18765/a.html "),
                       "http://192.168.8.210:18765/a.html")
    }

    func testHistoryKeyDropsFragment() {
        XCTAssertEqual(historyKey("http://192.168.8.210:18765/a.html#t=12"),
                       "http://192.168.8.210:18765/a.html")
        // 片段里的中文也要一起去掉，不能留在 key 里
        XCTAssertEqual(historyKey("http://h:1/v.mp4#播放=10"), "http://h:1/v.mp4")
    }

    func testHistoryKeyEmptyStaysEmpty() {
        XCTAssertEqual(historyKey(""), "")
        XCTAssertEqual(historyKey("   \n\t"), "")
    }

    /// 服务端 `posts[].post_url` 的双前缀要先去掉，才能和 `daily` 的单前缀记录合并成同一条历史
    func testHistoryKeyStripsDuplicatePrefixSoBothSourcesMatch() {
        let single = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a/x.html"
        let doubled = "http://192.168.8.210:18765http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a/x.html"
        XCTAssertEqual(historyKey(doubled), single)
        XCTAssertEqual(historyKey(doubled), historyKey(single))
    }

    /// 裸中文路径（daily 的 post_url）要编码，且解掉一层 `%25XX` 双重编码
    func testHistoryKeyEncodesRawChineseAndDecodesOneLevel() {
        let raw = "http://192.168.8.210:18765/帖子/作者/x.html"
        let key = historyKey(raw)
        XCTAssertFalse(key.contains("帖子"), key)
        XCTAssertTrue(key.contains("%E5%B8%96%E5%AD%90"), key)

        let doubleEncoded = "http://192.168.8.210:18765/%25E5%25B8%2596%25E5%25AD%2590/a.html"
        XCTAssertEqual(historyKey(doubleEncoded), "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a.html")
    }

    func testPostHistoryKeysUseNormalizedPostUrlAndVideoUrl() {
        let post = Post(id: "作者 1 标题", author: "作者", title: "标题", date: "2026-01-02",
                        hasVideo: true,
                        url: " http://192.168.8.210:18765/媒体/a.mp4#t=3 ",
                        postUrl: "http://192.168.8.210:18765http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a/x.html")
        XCTAssertEqual(post.historyKey, "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a/x.html")
        XCTAssertEqual(post.videoHistoryKey, "http://192.168.8.210:18765/%E5%AA%92%E4%BD%93/a.mp4")
        // 空 URL
        XCTAssertEqual(Post().historyKey, "")
        XCTAssertEqual(Post().videoHistoryKey, "")
    }

    // MARK: - 次数

    func testDisplayViewCountFallsBackToOne() {
        XCTAssertEqual(displayViewCount(nil), 1)
        XCTAssertEqual(displayViewCount(0), 1)
        XCTAssertEqual(displayViewCount(-3), 1)
        XCTAssertEqual(displayViewCount(1), 1)
        XCTAssertEqual(displayViewCount(7), 7)
    }

    func testNextViewCountForBrandNewEntry() {
        XCTAssertEqual(nextViewCount(stored: nil, existedBefore: false), 1)
        // 以前没见过这个条目时以「新条目」为准
        XCTAssertEqual(nextViewCount(stored: 9, existedBefore: false), 1)
    }

    /// 旧版本（安卓 1.1.0 之前 / iOS 1.0.x）只存了记录、没有次数：再打开一次算第 2 次
    func testNextViewCountLegacyNullBecomesTwo() {
        XCTAssertEqual(nextViewCount(stored: nil, existedBefore: true), 2)
        XCTAssertEqual(nextViewCount(stored: 0, existedBefore: true), 2)
        XCTAssertEqual(nextViewCount(stored: -1, existedBefore: true), 2)
    }

    func testNextViewCountIncrementsAndSaturates() {
        XCTAssertEqual(nextViewCount(stored: 1, existedBefore: true), 2)
        XCTAssertEqual(nextViewCount(stored: 2, existedBefore: true), 3)
        XCTAssertEqual(nextViewCount(stored: 41, existedBefore: true), 42)
        XCTAssertEqual(nextViewCount(stored: Int.max, existedBefore: true), Int.max)
        XCTAssertEqual(nextViewCount(stored: Int.max - 1, existedBefore: true), Int.max)
    }

    // MARK: - 会话百分比

    func testSessionPercentUnknownDurationIsNil() {
        XCTAssertNil(sessionPercent(positionMs: 30_000, durationMs: 0))
        XCTAssertNil(sessionPercent(positionMs: 30_000, durationMs: -1))
        XCTAssertNil(sessionPercent(positionMs: 0, durationMs: 0))
    }

    func testSessionPercentRoundsToNearest() {
        XCTAssertEqual(sessionPercent(positionMs: 0, durationMs: 60_000), 0)
        XCTAssertEqual(sessionPercent(positionMs: 30_000, durationMs: 60_000), 50)
        XCTAssertEqual(sessionPercent(positionMs: 500, durationMs: 1_000), 50)
        // 1/3 = 33.33% → 33；2/3 = 66.66% → 67
        XCTAssertEqual(sessionPercent(positionMs: 1, durationMs: 3), 33)
        XCTAssertEqual(sessionPercent(positionMs: 2, durationMs: 3), 67)
        // 12.5% 四舍五入（远离 0）→ 13
        XCTAssertEqual(sessionPercent(positionMs: 1, durationMs: 8), 13)
    }

    func testSessionPercentClampsToZeroThroughHundred() {
        XCTAssertEqual(sessionPercent(positionMs: -5_000, durationMs: 60_000), 0)
        XCTAssertEqual(sessionPercent(positionMs: 60_000, durationMs: 60_000), 100)
        XCTAssertEqual(sessionPercent(positionMs: 90_000, durationMs: 60_000), 100)
        XCTAssertEqual(sessionPercent(positionMs: Int64.max, durationMs: 1), 100)
    }

    // MARK: - 追加会话

    func testAppendVideoSessionStartsAtOne() {
        let list = appendVideoSession([], at: 1_000, percent: 0)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].seq, 1)
        XCTAssertEqual(list[0].at, 1_000)
        XCTAssertEqual(list[0].percent, 0)
    }

    func testAppendVideoSessionUsesMaxPlusOne() {
        let old = [VideoSession(seq: 1, at: 10, percent: 50),
                   VideoSession(seq: 3, at: 30, percent: 20)]
        let list = appendVideoSession(old, at: 40, percent: 0)
        XCTAssertEqual(list.map(\.seq), [1, 3, 4])
        XCTAssertEqual(list.last?.at, 40)
    }

    /// 追加**绝不覆盖**已有会话（旧会话的 seq / at / percent 原样保留）
    func testAppendVideoSessionNeverOverwritesOldSessions() {
        let old = [VideoSession(seq: 1, at: 10, percent: 50)]
        let list = appendVideoSession(old, at: 20, percent: 5)
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list[0], VideoSession(seq: 1, at: 10, percent: 50))
        XCTAssertEqual(list[1].seq, 2)
        XCTAssertEqual(list[1].at, 20)
        XCTAssertEqual(list[1].percent, 5)
        XCTAssertEqual(old.count, 1, "原数组不能被改动")
    }

    /// 旧记录 seq=0 在前，新会话从 1 开始
    func testAppendVideoSessionKeepsLegacyZeroSeq() {
        let legacy = [VideoSession(seq: 0, at: 0, percent: 50)]
        let list = appendVideoSession(legacy, at: 1_000, percent: 0)
        XCTAssertEqual(list.map(\.seq), [0, 1])
        XCTAssertEqual(list[0].percent, 50)
        XCTAssertEqual(list[0].at, 0)
    }

    func testAppendVideoSessionUnknownDurationKeepsNil() {
        let list = appendVideoSession([], at: 10, percent: nil)
        XCTAssertNil(list[0].percent)
        XCTAssertEqual(videoSessionChip(list[0]), "第1次 时长未知")
    }

    func testAppendVideoSessionClampsPercent() {
        XCTAssertEqual(appendVideoSession([], at: 1, percent: 150)[0].percent, 100)
        XCTAssertEqual(appendVideoSession([], at: 1, percent: -20)[0].percent, 0)
    }

    /// 只保留最近 50 条，且保留各自的原始 seq（不是重新编号）
    func testAppendVideoSessionKeepsOnlyLatestFifty() {
        XCTAssertEqual(ViewHistoryLimits.maxVideoSessions, 50)
        var list: [VideoSession] = []
        for i in 1...60 {
            list = appendVideoSession(list, at: Int64(i), percent: 10)
        }
        XCTAssertEqual(list.count, 50)
        XCTAssertEqual(list.first?.seq, 11)
        XCTAssertEqual(list.last?.seq, 60)
        XCTAssertEqual(list.map(\.seq), Array(11...60))
        // 保留的窗口里 at 也跟着一起保留
        XCTAssertEqual(list.first?.at, 11)
        XCTAssertEqual(list.first?.percent, 10)
    }

    // MARK: - 只升不降

    func testMergeVideoSessionPercentRaises() {
        let old = [VideoSession(seq: 1, at: 0, percent: 10)]
        let merged = mergeVideoSessionPercent(old, seq: 1, percent: 40)
        XCTAssertEqual(merged[0].percent, 40)
        XCTAssertEqual(old[0].percent, 10, "原数组不能被改动")
    }

    func testMergeVideoSessionPercentNeverLowers() {
        let old = [VideoSession(seq: 1, at: 0, percent: 40)]
        XCTAssertEqual(mergeVideoSessionPercent(old, seq: 1, percent: 40), old)
        XCTAssertEqual(mergeVideoSessionPercent(old, seq: 1, percent: 10), old)
        XCTAssertEqual(mergeVideoSessionPercent(old, seq: 1, percent: 0), old)
    }

    func testMergeVideoSessionPercentIgnoresNil() {
        let old = [VideoSession(seq: 1, at: 0, percent: 40)]
        XCTAssertEqual(mergeVideoSessionPercent(old, seq: 1, percent: nil), old)
        // 原本是 nil 时也不能被 nil 改写
        let unknown = [VideoSession(seq: 1, at: 0, percent: nil)]
        XCTAssertEqual(mergeVideoSessionPercent(unknown, seq: 1, percent: nil), unknown)
    }

    func testMergeVideoSessionPercentFillsNilExisting() {
        let old = [VideoSession(seq: 2, at: 0, percent: nil)]
        let merged = mergeVideoSessionPercent(old, seq: 2, percent: 33)
        XCTAssertEqual(merged[0].percent, 33)
    }

    func testMergeVideoSessionPercentOnlyTouchesMatchingSeq() {
        let old = [VideoSession(seq: 1, at: 0, percent: 50),
                   VideoSession(seq: 2, at: 0, percent: 5),
                   VideoSession(seq: 3, at: 0, percent: 80)]
        let merged = mergeVideoSessionPercent(old, seq: 2, percent: 60)
        XCTAssertEqual(merged.map(\.percent), [50, 60, 80])
        // 找不到该 seq：原样返回
        XCTAssertEqual(mergeVideoSessionPercent(old, seq: 99, percent: 90), old)
        XCTAssertEqual(mergeVideoSessionPercent(old, seq: 0, percent: 90), old)
    }

    func testMergeVideoSessionPercentClampsToHundred() {
        let old = [VideoSession(seq: 1, at: 0, percent: nil)]
        XCTAssertEqual(mergeVideoSessionPercent(old, seq: 1, percent: 150)[0].percent, 100)
        let low = [VideoSession(seq: 1, at: 1, percent: nil)]
        XCTAssertEqual(mergeVideoSessionPercent(low, seq: 1, percent: -10)[0].percent, 0)
    }

    // MARK: - 展示（旧记录合成）

    func testDisplayVideoSessionsUsesStoredSessionsSortedBySeq() {
        let stored = [VideoSession(seq: 3, at: 30, percent: 80),
                      VideoSession(seq: 1, at: 10, percent: 50),
                      VideoSession(seq: 2, at: 20, percent: 5)]
        let shown = displayVideoSessions(stored: stored, legacyPercent: 90, hasProgress: true)
        XCTAssertEqual(shown.map(\.seq), [1, 2, 3])
        XCTAssertEqual(shown.map(\.percent), [50, 5, 80])
        XCTAssertEqual(shown.count, 3, "已有会话时不能再补一条旧记录")
    }

    func testDisplayVideoSessionsSynthesizesLegacyRecord() {
        let shown = displayVideoSessions(stored: [], legacyPercent: 50, hasProgress: true)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown[0].seq, 0)
        XCTAssertEqual(shown[0].at, 0)
        XCTAssertEqual(shown[0].percent, 50)
        XCTAssertEqual(videoSessionLabel(shown[0]), "旧记录")
        XCTAssertEqual(videoSessionChip(shown[0]), "旧记录 50%")
    }

    func testDisplayVideoSessionsLegacyRecordWithUnknownDuration() {
        let shown = displayVideoSessions(stored: [], legacyPercent: nil, hasProgress: true)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown[0].seq, 0)
        XCTAssertNil(shown[0].percent)
        XCTAssertEqual(videoSessionChip(shown[0]), "旧记录 时长未知")
    }

    func testDisplayVideoSessionsEmptyWhenNoProgress() {
        XCTAssertTrue(displayVideoSessions(stored: [], legacyPercent: 50, hasProgress: false).isEmpty)
        XCTAssertTrue(displayVideoSessions(stored: [], legacyPercent: nil, hasProgress: false).isEmpty)
    }

    // MARK: - 标签 / chip

    func testVideoSessionLabel() {
        XCTAssertEqual(videoSessionLabel(VideoSession(seq: 0, at: 0, percent: nil)), "旧记录")
        XCTAssertEqual(videoSessionLabel(VideoSession(seq: -1, at: 0, percent: nil)), "旧记录")
        XCTAssertEqual(videoSessionLabel(VideoSession(seq: 1, at: 0, percent: nil)), "第1次")
        XCTAssertEqual(videoSessionLabel(VideoSession(seq: 12, at: 0, percent: nil)), "第12次")
    }

    func testVideoSessionChip() {
        XCTAssertEqual(videoSessionChip(VideoSession(seq: 0, at: 0, percent: 50)), "旧记录 50%")
        XCTAssertEqual(videoSessionChip(VideoSession(seq: 2, at: 0, percent: 5)), "第2次 5%")
        XCTAssertEqual(videoSessionChip(VideoSession(seq: 3, at: 0, percent: nil)), "第3次 时长未知")
        XCTAssertEqual(videoSessionChip(VideoSession(seq: 1, at: 0, percent: 100)), "第1次 100%")
        // 存储里被写坏的百分比在展示时夹回 0...100
        XCTAssertEqual(videoSessionChip(VideoSession(seq: 4, at: 0, percent: 180)), "第4次 100%")
    }

    // MARK: - 完整流程

    /// 旧续播进度 → 本次起播补旧记录 + 追加新会话 → 播放中只升不降 → 再次播放继续追加（seq=2 不覆盖旧会话）
    func testLegacyProgressThenPlaySessionsFlow() {
        // 1) 旧版本（安卓 1.1.0 / iOS 1.0.x）只存了续播进度 30s / 60s
        let legacyPercent = sessionPercent(positionMs: 30_000, durationMs: 60_000)
        XCTAssertEqual(legacyPercent, 50)

        // 2) 起播：旧进度且没有会话 → 先补 seq=0 的旧记录，再追加本次 seq=1
        let displayed = displayVideoSessions(stored: [], legacyPercent: legacyPercent, hasProgress: true)
        XCTAssertEqual(displayed.map(\.seq), [0])
        var stored = appendVideoSession(displayed, at: 1_000, percent: 0)
        XCTAssertEqual(stored.map(\.seq), [0, 1])

        // 旧记录 null 次数再开 → 观看次数 2 次（注意：次数 2 ≠ 会话标签「第2次」，
        // 会话标签只跟 seq 走 —— 旧记录是 seq=0「旧记录」，本次是 seq=1「第1次」）
        let count2 = nextViewCount(stored: nil, existedBefore: true)
        XCTAssertEqual(count2, 2)

        // 3) 播放中：进度只升不降，null（时长未知）忽略
        stored = mergeVideoSessionPercent(stored, seq: 1, percent: 12)
        stored = mergeVideoSessionPercent(stored, seq: 1, percent: 8)
        stored = mergeVideoSessionPercent(stored, seq: 1, percent: nil)
        XCTAssertEqual(stored.last?.percent, 12)
        XCTAssertEqual(videoSessionChip(stored[0]), "旧记录 50%")
        XCTAssertEqual(videoSessionChip(stored[1]), "第1次 12%")

        // 4) 再次播放：追加 seq=2，不覆盖本次（seq=1 / 第1次）的 12%
        stored = appendVideoSession(stored, at: 2_000, percent: 0)
        XCTAssertEqual(stored.map(\.seq), [0, 1, 2])
        XCTAssertEqual(stored[1].percent, 12)
        XCTAssertEqual(stored[2].percent, 0)
        XCTAssertEqual(nextViewCount(stored: count2, existedBefore: true), 3)

        // 5) 已有会话时展示不再重复补旧记录
        let shown = displayVideoSessions(stored: stored, legacyPercent: legacyPercent, hasProgress: true)
        XCTAssertEqual(shown.map(\.seq), [0, 1, 2])
        XCTAssertEqual(shown.count, 3)
    }

    // MARK: - 持久化模型

    func testVideoSessionCodableRoundTrip() throws {
        let sessions = [VideoSession(seq: 0, at: 0, percent: 50),
                        VideoSession(seq: 1, at: 1_700_000_000_000, percent: nil),
                        VideoSession(seq: 2, at: 42, percent: 100)]
        let data = try JSONEncoder().encode(sessions)
        let decoded = try JSONDecoder().decode([VideoSession].self, from: data)
        XCTAssertEqual(decoded, sessions)
        // Identifiable 的 id 就是 seq
        XCTAssertEqual(decoded.map(\.id), [0, 1, 2])
        // 为 nil 的 percent 编解码后仍然是 nil（不能变成 0）
        XCTAssertNil(decoded[1].percent)
        XCTAssertEqual(decoded[0].percent, 50)
    }

    func testVideoSessionDictionaryRoundTrip() throws {
        // LibraryStore 用 [归一化 URL: [VideoSession]] 存观看会话
        let map: [String: [VideoSession]] = [
            "http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/a.mp4": [
                VideoSession(seq: 0, at: 0, percent: 50),
                VideoSession(seq: 1, at: 1_000, percent: 12)
            ],
            "http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/b.mp4": []
        ]
        let data = try JSONEncoder().encode(map)
        let decoded = try JSONDecoder().decode([String: [VideoSession]].self, from: data)
        XCTAssertEqual(decoded, map)
        XCTAssertEqual(decoded["http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/b.mp4"]?.isEmpty, true)
    }

    /// 缺字段的老数据 / 安卓迁移数据不能解码失败
    func testVideoSessionDecodesMissingFieldsWithDefaults() throws {
        let json = #"[{"seq":7,"at":123},{"seq":0},{"percent":40}]"#
        let data = Data(json.utf8)
        let decoded = try JSONDecoder().decode([VideoSession].self, from: data)
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[0].seq, 7)
        XCTAssertEqual(decoded[0].at, 123)
        XCTAssertNil(decoded[0].percent)
        XCTAssertEqual(decoded[1].seq, 0)
        XCTAssertEqual(decoded[1].at, 0)
        XCTAssertNil(decoded[1].percent)
        XCTAssertEqual(decoded[2].seq, 0)
        XCTAssertEqual(decoded[2].percent, 40)
    }

    func testReadingPositionCodableRoundTrip() throws {
        let pos = ReadingPosition(block: 12, offset: 345.5)
        let data = try JSONEncoder().encode(pos)
        XCTAssertEqual(try JSONDecoder().decode(ReadingPosition.self, from: data), pos)

        let map = ["http://h:1/%E5%B8%96%E5%AD%90/a/x.html": pos]
        let mapData = try JSONEncoder().encode(map)
        XCTAssertEqual(try JSONDecoder().decode([String: ReadingPosition].self, from: mapData), map)
    }

    func testReadingPositionDefaultAndDecodeDefaults() throws {
        XCTAssertEqual(ReadingPosition(), ReadingPosition(block: 0, offset: 0))
        let decoded = try JSONDecoder().decode(ReadingPosition.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded, ReadingPosition(block: 0, offset: 0))
    }

    /// 阅读历史存的是 Post 本身：编解码后 key 必须稳定（否则历史会「丢」）
    func testPostHistoryKeyStableAcrossCodableRoundTrip() throws {
        let post = Post(id: "作者 1 标题", author: "作者", title: "标题", date: "2026-01-02",
                        hasVideo: true,
                        url: "http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/a.mp4",
                        postUrl: "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a/x.html")
        let data = try JSONEncoder().encode([post])
        let decoded = try JSONDecoder().decode([Post].self, from: data)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].historyKey, post.historyKey)
        XCTAssertEqual(decoded[0].videoHistoryKey, post.videoHistoryKey)
        XCTAssertEqual(decoded[0].title, "标题")
    }

    func testHistoryLimits() {
        XCTAssertEqual(ViewHistoryLimits.maxHistoryPosts, 200)
        XCTAssertEqual(ViewHistoryLimits.maxVideoSessions, 50)
    }
}
