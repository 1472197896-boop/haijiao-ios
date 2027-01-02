import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// iOS 1.3.0 播放器（组 B）纯逻辑单测。
///
/// 覆盖：后台起播意图（P0）、观看计次闸门、错误分类 / 自动重试、书签、睡眠定时、
/// 每视频倍速、快进三档、同帖 playlist 边界 / 自动连播、播放诊断、进度字段。
/// 全部数据虚构（`example.invalid`），不访问任何真实服务器 / 媒体。
final class Player130Tests: XCTestCase {

    // MARK: - 1. 后台起播意图（P0）

    func testFreshIntentCannotStartPlayback() {
        let intent = PlayerPlaybackIntent()
        XCTAssertFalse(intent.wantsToPlay)
        XCTAssertTrue(intent.allowsPlayback, "默认在前台")
        XCTAssertFalse(intent.canStartPlayback, "没有用户意图就不能起播")
    }

    func testRequestPlayAllowsStartWhenForeground() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        XCTAssertTrue(intent.wantsToPlay)
        XCTAssertTrue(intent.canStartPlayback)
    }

    func testPauseForBackgroundRevokesIntentAndBlocksStart() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        intent.pauseForBackground()
        XCTAssertFalse(intent.wantsToPlay, "进后台必须撤销起播意图")
        XCTAssertFalse(intent.allowsPlayback)
        XCTAssertFalse(intent.canStartPlayback, "加载中的条目就绪后也不能在后台起播")
    }

    func testReturningToForegroundDoesNotAutoResume() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        intent.pauseForBackground()
        intent.enterForeground()
        XCTAssertTrue(intent.allowsPlayback)
        XCTAssertFalse(intent.wantsToPlay, "回前台不自动起播，必须用户点播放")
        XCTAssertFalse(intent.canStartPlayback)
    }

    func testUserCanPlayAgainAfterReturningToForeground() {
        var intent = PlayerPlaybackIntent()
        intent.pauseForBackground()
        intent.enterForeground()
        intent.requestPlay()
        XCTAssertTrue(intent.canStartPlayback)
    }

    func testPictureInPictureKeepsPlaybackAllowedButNotIntent() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        intent.pauseForBackground(pipActive: true)
        XCTAssertTrue(intent.allowsPlayback, "小窗活跃时允许继续出声")
        XCTAssertFalse(intent.wantsToPlay, "后台仍然撤销自动起播意图")
        // 小窗里用户点播放：允许（前台或小窗）
        intent.requestPlay()
        XCTAssertTrue(intent.canStartPlayback)
    }

    func testClosingPictureInPictureInBackgroundStopsPlayback() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        intent.setPiPActive(true, isForeground: false)
        XCTAssertTrue(intent.allowsPlayback)
        intent.setPiPActive(false, isForeground: false)
        XCTAssertFalse(intent.allowsPlayback, "小窗关闭 / 失败且不在前台：不允许再出声")
        XCTAssertFalse(intent.wantsToPlay)
        XCTAssertFalse(intent.canStartPlayback)
    }

    func testPictureInPictureStopInForegroundKeepsPlaybackAllowed() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        intent.setPiPActive(false, isForeground: true)
        XCTAssertTrue(intent.allowsPlayback)
        XCTAssertTrue(intent.canStartPlayback)
    }

    func testUserPauseClearsIntentSoItNeverAutoResumes() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        intent.userPause()
        XCTAssertFalse(intent.wantsToPlay)
        XCTAssertFalse(intent.canStartPlayback)
    }

    func testResetRestoresInitialIntentState() {
        var intent = PlayerPlaybackIntent()
        intent.requestPlay()
        intent.pauseForBackground()
        intent.reset()
        XCTAssertFalse(intent.wantsToPlay)
        XCTAssertTrue(intent.allowsPlayback)
    }

    // MARK: - 2. 观看计次闸门

    func testPlayCountGateNeedsRealPlaybackAndAdvancingTime() {
        var gate = PlayerPlayCountGate()
        // 就绪但没播：不计次
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: false, positionMs: 0))
        XCTAssertFalse(gate.hasCounted)
        // 刚进 playing，位置还没推进：只记基准，不计次
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 0))
        XCTAssertFalse(gate.hasCounted)
        // 位置推进了：计次一次
        XCTAssertTrue(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 500))
        XCTAssertTrue(gate.hasCounted)
        // 之后同一会话再也不会重复计次
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 1_000))
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 5_000))
    }

    func testPlayCountGateHandlesResumePositionBaseline() {
        var gate = PlayerPlayCountGate()
        // 续播从 60s 开始
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 60_000))
        XCTAssertTrue(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 60_500))
    }

    func testPlayCountGateRebasesAfterSeekingBackwards() {
        var gate = PlayerPlayCountGate()
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 60_000))
        // 用户往回拖到 5s：基准跟着退，不能在旧位置之前永远不计次
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 5_000))
        XCTAssertTrue(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 5_500))
    }

    func testPlayCountGateResetStartsANewSession() {
        var gate = PlayerPlayCountGate()
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 0))
        XCTAssertTrue(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 1_000))
        gate.reset()
        XCTAssertFalse(gate.hasCounted)
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 2_000))
        XCTAssertTrue(gate.shouldRecordPlay(isActuallyPlaying: true, positionMs: 2_500))
    }

    func testPlayCountGateNeverCountsWhenNotPlaying() {
        var gate = PlayerPlayCountGate()
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: false, positionMs: 0))
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: false, positionMs: 10_000))
        XCTAssertFalse(gate.shouldRecordPlay(isActuallyPlaying: false, positionMs: 20_000))
        XCTAssertFalse(gate.hasCounted)
    }

    // MARK: - 3. 错误分类

    func testNetworkURLErrorsClassifyAsNetwork() {
        for code in [-1001, -1003, -1004, -1005, -1006, -1009, -1011] {
            let kind = PlayerErrorClassifier.classify(domain: PlayerErrorClassifier.urlErrorDomain, code: code)
            XCTAssertEqual(kind, .network, "NSURLError \(code) 应该是网络错误")
        }
    }

    func testFileNotFoundErrorsClassifyAsFileNotFound() {
        for code in [-1100, -1101, -1102] {
            let kind = PlayerErrorClassifier.classify(domain: PlayerErrorClassifier.urlErrorDomain, code: code)
            XCTAssertEqual(kind, .fileNotFound, "NSURLError \(code) 应该是文件不存在")
        }
    }

    func testAVFormatErrorsClassifyAsFormat() {
        for code in [-11814, -11815, -11816, -11828, -11829] {
            let kind = PlayerErrorClassifier.classify(domain: PlayerErrorClassifier.avFoundationErrorDomain, code: code)
            XCTAssertEqual(kind, .format, "AVFoundation \(code) 应该是格式不支持")
        }
    }

    func testGenericAVErrorFallsBackToUnderlyingOrMessage() {
        // -11800 是通用包装错误：单看它只能算未知
        let bare = PlayerErrorClassifier.classify(domain: PlayerErrorClassifier.avFoundationErrorDomain, code: -11800)
        XCTAssertEqual(bare, .unknown)
        // 底层是网络错误 → 按网络处理
        let wrapped = PlayerErrorClassifier.classify(
            signatures: [PlayerErrorSignature(domain: PlayerErrorClassifier.avFoundationErrorDomain, code: -11800),
                         PlayerErrorSignature(domain: PlayerErrorClassifier.urlErrorDomain, code: -1009)],
            message: "The operation could not be completed"
        )
        XCTAssertEqual(wrapped, .network)
    }

    func testMessageKeywordsClassify404AsFileNotFound() {
        XCTAssertEqual(PlayerErrorClassifier.classify(message: "HTTP 404 Not Found"), .fileNotFound)
        XCTAssertEqual(PlayerErrorClassifier.classify(message: "视频文件不存在"), .fileNotFound)
        XCTAssertEqual(PlayerErrorClassifier.classify(message: "The requested URL was not found on this server."), .fileNotFound)
    }

    func testMessageKeywordsClassifyChineseNetworkAndFormat() {
        XCTAssertEqual(PlayerErrorClassifier.classify(message: "请求超时，请检查网络"), .network)
        XCTAssertEqual(PlayerErrorClassifier.classify(message: "The Internet connection appears to be offline."), .network)
        XCTAssertEqual(PlayerErrorClassifier.classify(message: "不支持的视频格式"), .format)
        XCTAssertEqual(PlayerErrorClassifier.classify(message: "The decoder could not decode this file format."), .format)
        // 文案兜底只认关键词：看不出来时返回 nil（三参 `classify(signatures:message:)` 才兜底 .unknown）
        XCTAssertNil(PlayerErrorClassifier.classify(message: "something odd happened"))
        XCTAssertNil(PlayerErrorClassifier.classify(message: ""))
        XCTAssertNil(PlayerErrorClassifier.classify(message: nil))
        // 三参重载（生产调用路径）会把认不出来的错误归到 .unknown
        XCTAssertEqual(PlayerErrorClassifier.classify(signatures: [], message: "something odd happened"), .unknown)
        XCTAssertEqual(PlayerErrorClassifier.classify(signatures: [], message: nil), .unknown)
    }

    func testOnlyNetworkKindIsAutoRetryable() {
        XCTAssertTrue(PlayerErrorKind.network.isAutoRetryable)
        XCTAssertFalse(PlayerErrorKind.fileNotFound.isAutoRetryable)
        XCTAssertFalse(PlayerErrorKind.format.isAutoRetryable)
        XCTAssertFalse(PlayerErrorKind.unknown.isAutoRetryable)
    }

    func testErrorKindsHaveChineseTitlesAndDetails() {
        XCTAssertEqual(PlayerErrorKind.network.title, "网络错误")
        XCTAssertEqual(PlayerErrorKind.fileNotFound.title, "文件不存在")
        XCTAssertEqual(PlayerErrorKind.format.title, "格式不支持")
        XCTAssertEqual(PlayerErrorKind.unknown.title, "播放失败")
        for kind in PlayerErrorKind.allCases {
            XCTAssertFalse(kind.detail.isEmpty)
        }
    }

    // MARK: - 4. 重试策略

    func testNetworkErrorAutoRetriesExactlyOnce() {
        var policy = PlayerRetryPolicy()
        XCTAssertEqual(policy.action(for: .network), .autoRetry)
        XCTAssertEqual(policy.autoRetryCount, 1)
        XCTAssertFalse(policy.canAutoRetry)
        // 重试再失败：交给用户「重试 / 返回」
        XCTAssertEqual(policy.action(for: .network), .manual(kind: .network))
        XCTAssertEqual(policy.action(for: .network), .manual(kind: .network))
        XCTAssertEqual(policy.autoRetryCount, 1, "自动重试次数不会被手动重试重复消耗")
    }

    func testNonNetworkErrorsGoStraightToManual() {
        var policy = PlayerRetryPolicy()
        XCTAssertEqual(policy.action(for: .fileNotFound), .manual(kind: .fileNotFound))
        XCTAssertEqual(policy.action(for: .format), .manual(kind: .format))
        XCTAssertEqual(policy.action(for: .unknown), .manual(kind: .unknown))
        XCTAssertEqual(policy.autoRetryCount, 0)
        // 文件不存在的错误之后遇到网络抖动，仍然可以自动重试一次
        XCTAssertEqual(policy.action(for: .network), .autoRetry)
    }

    func testRetryPolicyResetRestoresOneAutoRetry() {
        var policy = PlayerRetryPolicy()
        XCTAssertEqual(policy.action(for: .network), .autoRetry)
        policy.reset()
        XCTAssertEqual(policy.autoRetryCount, 0)
        XCTAssertEqual(policy.action(for: .network), .autoRetry)
    }

    func testRetryPolicyWithZeroAutoRetriesNeverRetriesAutomatically() {
        var policy = PlayerRetryPolicy(maxAutoRetries: 0)
        XCTAssertEqual(policy.action(for: .network), .manual(kind: .network))
    }

    // MARK: - 5. 书签

    func testBookmarkNormalizationDedupesAndSortsAscending() {
        XCTAssertEqual(PlayerBookmarkRules.normalized([30_000, 5_000, 30_000, -1, 12_000]),
                       [5_000, 12_000, 30_000])
        XCTAssertEqual(PlayerBookmarkRules.normalized([]), [])
    }

    func testAddingBookmarkClampsToDurationAndKeepsSortedUnique() {
        let added = PlayerBookmarkRules.adding([10_000], positionMs: 500_000, durationMs: 120_000)
        XCTAssertEqual(added, [10_000, 120_000], "超过时长的位置夹到结尾")
        let duplicate = PlayerBookmarkRules.adding(added, positionMs: 120_000, durationMs: 120_000)
        XCTAssertEqual(duplicate, added, "同一位置不会重复添加")
        let negative = PlayerBookmarkRules.adding([], positionMs: -5_000, durationMs: 120_000)
        XCTAssertEqual(negative, [0], "负数夹到 0")
    }

    func testAddingBookmarkWithoutDurationOnlyClampsLowerBound() {
        XCTAssertEqual(PlayerBookmarkRules.adding([], positionMs: 42_000, durationMs: 0), [42_000])
    }

    func testRemovingBookmark() {
        let list: [Int64] = [5_000, 12_000, 30_000]
        XCTAssertEqual(PlayerBookmarkRules.removing(list, positionMs: 12_000), [5_000, 30_000])
        XCTAssertEqual(PlayerBookmarkRules.removing(list, positionMs: 12_400, toleranceMs: 500), [5_000, 30_000])
        XCTAssertEqual(PlayerBookmarkRules.removing(list, positionMs: 99_000), list, "删不存在的书签不动列表")
        XCTAssertEqual(PlayerBookmarkRules.removing([], positionMs: 1_000), [])
    }

    func testNearestBookmark() {
        let list: [Int64] = [5_000, 30_000, 90_000]
        XCTAssertEqual(PlayerBookmarkRules.nearest(list, toMs: 28_000), 30_000)
        XCTAssertEqual(PlayerBookmarkRules.nearest(list, toMs: 0), 5_000)
        XCTAssertNil(PlayerBookmarkRules.nearest([], toMs: 1_000))
    }

    func testBookmarkLabelUsesTimeLabel() {
        XCTAssertEqual(PlayerBookmarkRules.label(75_000), "01:15")
        XCTAssertEqual(PlayerBookmarkRules.label(0), "00:00")
    }

    // MARK: - 6. 睡眠定时

    func testSleepTimerAcceptsOnlyThreeTiers() {
        XCTAssertEqual(PlayerSleepTimerState.optionsMinutes, [15, 30, 60])
        var state = PlayerSleepTimerState()
        XCTAssertFalse(state.start(minutes: 45, now: 1_000))
        XCTAssertFalse(state.isActive)
        XCTAssertTrue(state.start(minutes: 30, now: 1_000))
        XCTAssertTrue(state.isActive)
        XCTAssertEqual(state.totalSeconds, 1_800)
    }

    func testSleepTimerCountsDownAndExpiresOnce() {
        var state = PlayerSleepTimerState()
        XCTAssertTrue(state.start(minutes: 15, now: 1_000))
        XCTAssertEqual(state.remainingSeconds(now: 1_000), 900)
        XCTAssertEqual(state.remainingSeconds(now: 1_400.2), 500, "剩余秒数向上取整")
        XCTAssertEqual(state.expire(now: 1_899, isPlaying: true, playWhenReady: true), .notDue)
        XCTAssertEqual(state.expire(now: 1_900, isPlaying: true, playWhenReady: true), .paused)
        XCTAssertFalse(state.isActive, "到点后定时器要清掉")
        XCTAssertEqual(state.expire(now: 2_000, isPlaying: true, playWhenReady: true), .notDue, "只触发一次")
    }

    func testSleepTimerNeverPlaysWhenAlreadyPaused() {
        var state = PlayerSleepTimerState()
        XCTAssertTrue(state.start(minutes: 60, now: 0))
        // 到点但当时已经暂停：只撤销意图，绝不反手播放
        XCTAssertEqual(state.expire(now: 3_600, isPlaying: false, playWhenReady: false), .alreadyStopped)
        XCTAssertFalse(state.isActive)
    }

    func testSleepTimerTreatsWaitingToPlayAsPlayWhenReady() {
        var state = PlayerSleepTimerState()
        XCTAssertTrue(state.start(minutes: 15, now: 0))
        // isPlaying=false 但 timeControlStatus != .paused（等待起播）：也要暂停
        XCTAssertEqual(state.expire(now: 900, isPlaying: false, playWhenReady: true), .paused)
    }

    func testSleepTimerCancelAndPoll() {
        var state = PlayerSleepTimerState()
        XCTAssertTrue(state.start(minutes: 15, now: 0))
        state.cancel()
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(state.remainingSeconds(now: 0), 0)
        XCTAssertEqual(state.expire(now: 10_000, isPlaying: true, playWhenReady: true), .notDue)

        XCTAssertTrue(state.start(minutes: 30, now: 0))
        XCTAssertFalse(state.poll(now: 100))
        XCTAssertTrue(state.poll(now: 1_800))
        XCTAssertFalse(state.isActive)
    }

    func testSleepTimerRejectsNonFiniteNow() {
        var state = PlayerSleepTimerState()
        XCTAssertFalse(state.start(minutes: 15, now: .nan))
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(state.remainingSeconds(now: .nan), 0)
    }

    // MARK: - 7. 每视频倍速

    func testSpeedSanitizeFallsBackToOne() {
        XCTAssertEqual(PlayerSpeedRules.sanitize(nil), 1.0)
        XCTAssertEqual(PlayerSpeedRules.sanitize(.nan), 1.0)
        XCTAssertEqual(PlayerSpeedRules.sanitize(.infinity), 1.0)
        XCTAssertEqual(PlayerSpeedRules.sanitize(0), 1.0)
        XCTAssertEqual(PlayerSpeedRules.sanitize(-2), 1.0)
    }

    func testSpeedSanitizeClampsToQuarterThroughFour() {
        XCTAssertEqual(PlayerSpeedRules.sanitize(0.1), 0.25, accuracy: 0.0001)
        XCTAssertEqual(PlayerSpeedRules.sanitize(9), 4.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerSpeedRules.sanitize(1.5), 1.5, accuracy: 0.0001)
    }

    func testPerVideoSpeedWinsOverGlobalSpeed() {
        XCTAssertEqual(PlayerSpeedRules.resolve(videoSpeed: 1.25, globalSpeed: 2.0), 1.25, accuracy: 0.0001)
        XCTAssertEqual(PlayerSpeedRules.resolve(videoSpeed: nil, globalSpeed: 2.0), 2.0, accuracy: 0.0001)
        // 存储里的脏数据（NaN / 0）回落全局设置
        XCTAssertEqual(PlayerSpeedRules.resolve(videoSpeed: .nan, globalSpeed: 1.5), 1.5, accuracy: 0.0001)
        XCTAssertEqual(PlayerSpeedRules.resolve(videoSpeed: 0, globalSpeed: 1.5), 1.5, accuracy: 0.0001)
        XCTAssertEqual(PlayerSpeedRules.resolve(videoSpeed: nil, globalSpeed: nil), 1.0, accuracy: 0.0001)
    }

    // MARK: - 8. 快进三档

    func testSeekTierSanitizeAcceptsOnlyThreeTiers() {
        XCTAssertEqual(PlayerSeekTierRules.options, [30, 90, 180])
        XCTAssertEqual(PlayerSeekTierRules.sanitize(30), 30)
        XCTAssertEqual(PlayerSeekTierRules.sanitize(90), 90)
        XCTAssertEqual(PlayerSeekTierRules.sanitize(180), 180)
        XCTAssertEqual(PlayerSeekTierRules.sanitize(45), 90, "非法档位回落默认 90")
        XCTAssertEqual(PlayerSeekTierRules.sanitize(0), 90)
    }

    func testSeekMathDefaultsToNinetySecondsPerScreen() {
        // 旧测试兼容：不传 secondsPerScreen 时仍是 90s / 整屏
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: 400, screenWidth: 400), 90)
        XCTAssertEqual(PlayerGestureMath.seekTarget(basePositionMs: 0, totalDx: 400,
                                                    screenWidth: 400, durationMs: 600_000), 90_000)
    }

    func testSeekMathHonoursThirtyAndOneEightyTiers() {
        // 30s / 整屏：400pt 屏滑满屏 = 30s
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: 400, screenWidth: 400, secondsPerScreen: 30), 30)
        XCTAssertEqual(PlayerGestureMath.seekTarget(basePositionMs: 60_000, totalDx: 400, screenWidth: 400,
                                                    durationMs: 600_000, secondsPerScreen: 30), 90_000)
        // 180s / 整屏：滑半屏 = 90s
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: 200, screenWidth: 400, secondsPerScreen: 180), 90)
        XCTAssertEqual(PlayerGestureMath.seekTarget(basePositionMs: 0, totalDx: 200, screenWidth: 400,
                                                    durationMs: 600_000, secondsPerScreen: 180), 90_000)
        // 180s 档往回拖会被夹到 0
        XCTAssertEqual(PlayerGestureMath.seekTarget(basePositionMs: 10_000, totalDx: -200, screenWidth: 400,
                                                    durationMs: 600_000, secondsPerScreen: 180), 0)
    }

    func testSeekMathSanitizesBadSecondsPerScreen() {
        XCTAssertEqual(PlayerGestureMath.sanitizeSecondsPerScreen(.nan), 90)
        XCTAssertEqual(PlayerGestureMath.sanitizeSecondsPerScreen(0), 90)
        XCTAssertEqual(PlayerGestureMath.sanitizeSecondsPerScreen(-30), 90)
        XCTAssertEqual(PlayerGestureMath.sanitizeSecondsPerScreen(180), 180)
        XCTAssertEqual(PlayerGestureMath.sanitizeSecondsPerScreen(9_999), 600)
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: 400, screenWidth: 400, secondsPerScreen: .nan), 90)
        XCTAssertEqual(PlayerSeekTierRules.seconds(forPerScreen: .nan), 90)
    }

    func testDragStatePassesSeekTierThrough() {
        var s = PlayerDragState()
        let update = s.update(startX: 200, translationX: 200, translationY: 0,
                              screenWidth: 400, screenHeight: 800,
                              currentPositionMs: 0, durationMs: 600_000,
                              currentBrightness: 0.5, currentVolume: 0.5,
                              secondsPerScreen: 180)
        XCTAssertEqual(update.mode, .seek)
        XCTAssertEqual(update.seekTargetMs, 90_000)
        XCTAssertEqual(update.seekFeedbackSeconds, 90)
        XCTAssertEqual(s.end().seekTargetMs, 90_000)
    }

    func testDragStateDefaultTierIsStillNinety() {
        var s = PlayerDragState()
        let update = s.update(startX: 200, translationX: 100, translationY: 0,
                              screenWidth: 400, screenHeight: 800,
                              currentPositionMs: 60_000, durationMs: 600_000,
                              currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(update.seekTargetMs, 82_500)
        XCTAssertEqual(update.seekFeedbackSeconds, 23)
    }

    // MARK: - 9. 同帖 playlist / 自动连播

    private func entries(_ count: Int) -> [PlayerPlaylistEntry] {
        (0..<count).map { PlayerPlaylistEntry(url: "https://media.example.invalid/v\($0).mp4", title: "第\($0)段") }
    }

    func testPlaylistNormalizationDropsEmptyAndDedupes() {
        let raw = [
            PlayerPlaylistEntry(url: "  ", title: "空"),
            PlayerPlaylistEntry(url: "https://media.example.invalid/a.mp4#t=1", title: " A "),
            PlayerPlaylistEntry(url: "https://media.example.invalid/a.mp4", title: "A 重复"),
            PlayerPlaylistEntry(url: "https://media.example.invalid/b.mp4", title: "B")
        ]
        let normalized = PlayerPlaylistRules.normalized(raw)
        XCTAssertEqual(normalized.count, 2)
        XCTAssertEqual(normalized[0].title, "A")
        XCTAssertEqual(normalized[0].url, "https://media.example.invalid/a.mp4", "去 fragment 后和第二条重复")
        XCTAssertEqual(normalized[1].url, "https://media.example.invalid/b.mp4")
    }

    func testPlaylistIndexLookupIgnoresFragment() {
        let list = entries(3)
        XCTAssertEqual(PlayerPlaylistRules.index(of: "https://media.example.invalid/v1.mp4#t=5", in: list), 1)
        XCTAssertNil(PlayerPlaylistRules.index(of: "https://media.example.invalid/none.mp4", in: list))
        XCTAssertNil(PlayerPlaylistRules.index(of: "", in: list))
    }

    func testPlaylistNextAndPreviousBoundaries() {
        XCTAssertNil(PlayerPlaylistRules.previousIndex(current: 0, count: 3), "第一段没有上一段")
        XCTAssertEqual(PlayerPlaylistRules.nextIndex(current: 0, count: 3), 1)
        XCTAssertEqual(PlayerPlaylistRules.previousIndex(current: 2, count: 3), 1)
        XCTAssertNil(PlayerPlaylistRules.nextIndex(current: 2, count: 3), "最后一段没有下一段")
        // 只有一段 / 空列表 / 非法下标
        XCTAssertNil(PlayerPlaylistRules.nextIndex(current: 0, count: 1))
        XCTAssertNil(PlayerPlaylistRules.previousIndex(current: 0, count: 1))
        XCTAssertNil(PlayerPlaylistRules.nextIndex(current: 0, count: 0))
        XCTAssertNil(PlayerPlaylistRules.nextIndex(current: -1, count: 3), "不在 playlist 里时没有下一段")
        XCTAssertNil(PlayerPlaylistRules.previousIndex(current: -1, count: 3))
        XCTAssertNil(PlayerPlaylistRules.nextIndex(current: 5, count: 3))
    }

    func testAutoAdvanceOnlyWhenEnabledAndHasNextAndFinishedNaturally() {
        XCTAssertFalse(PlayerPlaylistRules.shouldAutoAdvance(autoAdvanceEnabled: false, finishedNaturally: true, hasNext: true),
                       "自动连播默认关")
        XCTAssertTrue(PlayerPlaylistRules.shouldAutoAdvance(autoAdvanceEnabled: true, finishedNaturally: true, hasNext: true))
        XCTAssertFalse(PlayerPlaylistRules.shouldAutoAdvance(autoAdvanceEnabled: true, finishedNaturally: true, hasNext: false))
        XCTAssertFalse(PlayerPlaylistRules.shouldAutoAdvance(autoAdvanceEnabled: true, finishedNaturally: false, hasNext: true),
                       "中途出错 / 暂停不算自然播完")
    }

    func testAutoAdvanceCountdownCountsThreeSecondsAndCancels() {
        var countdown = PlayerAutoAdvanceCountdown()
        XCTAssertFalse(countdown.isActive)
        XCTAssertFalse(countdown.tick(), "没开始时不触发")
        XCTAssertTrue(countdown.start())
        XCTAssertEqual(countdown.remainingSeconds, 3)
        XCTAssertFalse(countdown.tick())
        XCTAssertEqual(countdown.remainingSeconds, 2)
        XCTAssertFalse(countdown.tick())
        XCTAssertEqual(countdown.remainingSeconds, 1)
        XCTAssertTrue(countdown.tick(), "第 3 秒到点：切下一段")
        XCTAssertNil(countdown.remainingSeconds)
        XCTAssertFalse(countdown.tick(), "只触发一次")
    }

    func testAutoAdvanceCountdownCanBeCancelledAndRejectsZero() {
        var countdown = PlayerAutoAdvanceCountdown()
        XCTAssertTrue(countdown.start(seconds: 3))
        countdown.cancel()
        XCTAssertFalse(countdown.isActive)
        XCTAssertFalse(countdown.tick())
        XCTAssertFalse(countdown.start(seconds: 0))
        XCTAssertFalse(countdown.isActive)
        XCTAssertTrue(countdown.start(seconds: 5))
        XCTAssertEqual(countdown.remainingSeconds, 5)
    }

    func testPlaylistProgressMetadataIsZeroBasedAndNilForSingleVideo() {
        // 和 PlayProgress.videoIndex / videoTotal 对齐：0-based（0 = 第一段 / 未知）
        let multi = PlayerPlaylistRules.progressMetadata(currentIndex: 1, count: 3)
        XCTAssertEqual(multi.index, 1)
        XCTAssertEqual(multi.total, 3)
        let first = PlayerPlaylistRules.progressMetadata(currentIndex: 0, count: 2)
        XCTAssertEqual(first.index, 0)
        XCTAssertEqual(first.total, 2)

        let single = PlayerPlaylistRules.progressMetadata(currentIndex: 0, count: 1)
        XCTAssertNil(single.index)
        XCTAssertNil(single.total)

        let none = PlayerPlaylistRules.progressMetadata(currentIndex: nil, count: 0)
        XCTAssertNil(none.index)
        XCTAssertNil(none.total)

        let notFound = PlayerPlaylistRules.progressMetadata(currentIndex: nil, count: 4)
        XCTAssertNil(notFound.index)
        XCTAssertEqual(notFound.total, 4)
    }

    // MARK: - 10. 续播提示

    func testResumePromptOnlyShowsForMeaningfulPosition() {
        var prompt = PlayerResumePromptState()
        XCTAssertFalse(prompt.isVisible)
        XCTAssertFalse(prompt.show(resumePositionMs: 1_000), "几乎从头开始不提示")
        XCTAssertFalse(prompt.isVisible)
        XCTAssertTrue(prompt.show(resumePositionMs: 60_000))
        XCTAssertTrue(prompt.isVisible)
        XCTAssertEqual(prompt.resumeMs, 60_000)
        prompt.dismiss()
        XCTAssertFalse(prompt.isVisible)
        XCTAssertEqual(prompt.resumeMs, 0)
        XCTAssertEqual(PlayerResumePromptState.visibleSeconds, 6)
    }

    func testResumePromptMinimumBoundary() {
        var prompt = PlayerResumePromptState()
        XCTAssertTrue(prompt.show(resumePositionMs: PlayerResumePromptState.minimumResumeMs))
        XCTAssertFalse(prompt.show(resumePositionMs: PlayerResumePromptState.minimumResumeMs - 1))
        XCTAssertFalse(prompt.isVisible, "不满足条件的 show 会把旧提示关掉")
    }

    // MARK: - 11. 播放诊断

    func testDiagnosticsElapsedMs() {
        XCTAssertEqual(PlayerDiagnosticsRules.elapsedMs(from: 10.0, to: 10.25), 250)
        XCTAssertNil(PlayerDiagnosticsRules.elapsedMs(from: nil, to: 10.0))
        XCTAssertNil(PlayerDiagnosticsRules.elapsedMs(from: 10.0, to: nil))
        XCTAssertNil(PlayerDiagnosticsRules.elapsedMs(from: 10.5, to: 10.0), "时间倒退不算耗时")
        XCTAssertNil(PlayerDiagnosticsRules.elapsedMs(from: .nan, to: 10.0))
    }

    func testDiagnosticsBitrate() {
        // 1 MB / 8s = 1_000_000 kbps / 1000 = 1000 kbps
        XCTAssertEqual(PlayerDiagnosticsRules.bitrateKbps(byteCount: 1_000_000, durationMs: 8_000), 1_000)
        XCTAssertNil(PlayerDiagnosticsRules.bitrateKbps(byteCount: nil, durationMs: 8_000))
        XCTAssertNil(PlayerDiagnosticsRules.bitrateKbps(byteCount: 1_000, durationMs: 0))
        XCTAssertNil(PlayerDiagnosticsRules.bitrateKbps(byteCount: 0, durationMs: 8_000))
    }

    func testDiagnosticsLabels() {
        XCTAssertEqual(PlayerDiagnosticsRules.resolutionLabel(width: 1920, height: 1080), "1920×1080")
        XCTAssertEqual(PlayerDiagnosticsRules.resolutionLabel(width: 0, height: 0), "未知")
        XCTAssertEqual(PlayerDiagnosticsRules.durationLabel(1_500), "1.5s")
        XCTAssertEqual(PlayerDiagnosticsRules.durationLabel(250), "250ms")
        XCTAssertEqual(PlayerDiagnosticsRules.durationLabel(nil), "—")
    }

    func testDiagnosticsSummaryLinesContainAllFields() {
        let snapshot = PlayerDiagnostics(prepareMs: 420, firstFrameMs: 900, bufferCount: 2,
                                         bufferedMs: 1_200, width: 1280, height: 720, bitrateKbps: 2_500,
                                         speed: 1.5, positionMs: 65_000, durationMs: 600_000,
                                         videoIndex: 1, videoTotal: 3, retryCount: 1)
        let lines = PlayerDiagnosticsRules.summaryLines(snapshot)
        let joined = lines.joined(separator: "\n")
        // durationLabel：< 1000ms 显示毫秒，>= 1000ms 显示秒（0.1s 精度）
        XCTAssertTrue(joined.contains("准备耗时：420ms"))
        XCTAssertTrue(joined.contains("首帧耗时：900ms"))
        XCTAssertTrue(joined.contains("缓冲次数：2"))
        XCTAssertTrue(joined.contains("累计缓冲：1.2s"))
        XCTAssertTrue(joined.contains("分辨率：1280×720"))
        XCTAssertTrue(joined.contains("码率：2500 kbps"))
        XCTAssertTrue(joined.contains("倍速：1.5×"))
        XCTAssertTrue(joined.contains("位置：01:05 / 10:00"))
        XCTAssertTrue(joined.contains("视频：第 2/3 段"))
        XCTAssertTrue(joined.contains("重试次数：1"))
        XCTAssertTrue(joined.contains("不上传"))
    }

    func testDiagnosticsSummaryHandlesUnknownBitrate() {
        let lines = PlayerDiagnosticsRules.summaryLines(PlayerDiagnostics())
        XCTAssertTrue(lines.joined().contains("码率：未知"))
        XCTAssertTrue(lines.joined().contains("分辨率：未知"))
    }

    // MARK: - 12. 进度字段

    func testFinishedNaturallyUsesEndEventOrPositionTolerance() {
        XCTAssertTrue(PlayerProgressRules.finishedNaturally(positionMs: 10_000, durationMs: 600_000, reachedEnd: true),
                      "收到 DidPlayToEndTime 就是自然播完")
        XCTAssertTrue(PlayerProgressRules.finishedNaturally(positionMs: 599_600, durationMs: 600_000, reachedEnd: false),
                      "容差 500ms 内也算播完")
        XCTAssertFalse(PlayerProgressRules.finishedNaturally(positionMs: 570_000, durationMs: 600_000, reachedEnd: false),
                       "95% 不再直接算看完")
        XCTAssertFalse(PlayerProgressRules.finishedNaturally(positionMs: 0, durationMs: 0, reachedEnd: false))
    }

    func testMaxPositionIsMonotonicAndNonNegative() {
        XCTAssertEqual(PlayerProgressRules.maxPosition(old: 30_000, new: 20_000), 30_000)
        XCTAssertEqual(PlayerProgressRules.maxPosition(old: 30_000, new: 45_000), 45_000)
        XCTAssertEqual(PlayerProgressRules.maxPosition(old: -10, new: -20), 0)
    }

    func testResumePositionIsZeroAfterFinishing() {
        XCTAssertEqual(PlayerProgressRules.resumePosition(positionMs: 600_000, durationMs: 600_000, finishedNaturally: true), 0)
        XCTAssertEqual(PlayerProgressRules.resumePosition(positionMs: 120_000, durationMs: 600_000, finishedNaturally: false), 120_000)
        XCTAssertEqual(PlayerProgressRules.resumePosition(positionMs: 700_000, durationMs: 600_000, finishedNaturally: false), 600_000)
        XCTAssertEqual(PlayerProgressRules.resumePosition(positionMs: 0, durationMs: 600_000, finishedNaturally: false), 0)
        XCTAssertEqual(PlayerProgressRules.resumePosition(positionMs: 12_000, durationMs: 0, finishedNaturally: false), 12_000)
    }

    func testPercent() {
        XCTAssertEqual(PlayerProgressRules.percent(positionMs: 300_000, durationMs: 600_000), 50)
        XCTAssertEqual(PlayerProgressRules.percent(positionMs: 600_000, durationMs: 600_000), 100)
        XCTAssertEqual(PlayerProgressRules.percent(positionMs: 0, durationMs: 600_000), 0)
        XCTAssertNil(PlayerProgressRules.percent(positionMs: 1_000, durationMs: 0))
        XCTAssertNil(PlayerProgressRules.percent(positionMs: -1, durationMs: 600_000))
    }

    func testNoAutoRestartUnlessAutoAdvanceWithNextItem() {
        XCTAssertFalse(PlayerProgressRules.shouldAutoRestart(autoAdvanceEnabled: false, hasNext: true))
        XCTAssertFalse(PlayerProgressRules.shouldAutoRestart(autoAdvanceEnabled: true, hasNext: false))
        XCTAssertTrue(PlayerProgressRules.shouldAutoRestart(autoAdvanceEnabled: true, hasNext: true))
    }
}
