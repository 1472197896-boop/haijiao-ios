import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// iOS 1.1.0 播放器手势状态机（`Core/PlayerGestureState.swift`）的纯逻辑单测。
///
/// 锁住安卓 1.1.1 / iOS 1.1.0 修过的几个坑：
///  - 拖动进度只预览，松手才 seek **一次**；取消不 seek
///  - 亮度 / 音量从拖动开始的**真实起始值**累计，不能每帧重设基准，也不能用写死的 50%
///  - 长按临时倍速读设置（默认 2，范围 1...4），松手 / 取消一定恢复用户原倍速
///  - 锁定后一次点击只显示解锁按钮，再点才解锁
///  - 时长未知（duration <= 0）时不瞎猜、不崩
///
/// 全部数据虚构，不访问任何真实服务器 / 媒体。
final class PlayerGestureStateTests: XCTestCase {

    // MARK: - 方向判定

    func testBelowTouchSlopDoesNotStartDragging() {
        var s = PlayerDragState()
        let u = s.update(startX: 100, translationX: 10, translationY: 5,
                         screenWidth: 400, screenHeight: 800,
                         currentPositionMs: 60_000, durationMs: 600_000,
                         currentBrightness: 0.5, currentVolume: 0.4)
        XCTAssertEqual(u.mode, .none)
        XCTAssertFalse(s.isDragging)
        XCTAssertNil(u.seekTargetMs)
        XCTAssertNil(u.indicatorLabel)
    }

    func testHorizontalDragResolvesToSeek() {
        var s = PlayerDragState()
        let u = s.update(startX: 200, translationX: 40, translationY: 5,
                         screenWidth: 400, screenHeight: 800,
                         currentPositionMs: 60_000, durationMs: 600_000,
                         currentBrightness: 0.5, currentVolume: 0.4)
        XCTAssertEqual(u.mode, .seek)
        XCTAssertEqual(s.mode, .seek)
        XCTAssertEqual(u.indicatorLabel, nil)
    }

    func testVerticalDragOnLeftHalfIsBrightnessAndRightHalfIsVolume() {
        var left = PlayerDragState()
        let lu = left.update(startX: 50, translationX: 4, translationY: 120,
                             screenWidth: 400, screenHeight: 800,
                             currentPositionMs: 0, durationMs: 0,
                             currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(lu.mode, .brightness)
        XCTAssertEqual(lu.indicatorLabel, "亮度")

        var right = PlayerDragState()
        let ru = right.update(startX: 350, translationX: 4, translationY: 120,
                              screenWidth: 400, screenHeight: 800,
                              currentPositionMs: 0, durationMs: 0,
                              currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(ru.mode, .volume)
        XCTAssertEqual(ru.indicatorLabel, "音量")
    }

    // MARK: - 拖动进度：预览 → 松手提交一次

    /// 整屏宽 = 90s：400pt 屏，滑 200pt = 45s。
    func testSeekPreviewFollowsCumulativeTranslationAndDoesNotSeekWhileDragging() {
        var s = PlayerDragState()
        let first = s.update(startX: 200, translationX: 100, translationY: 0,
                             screenWidth: 400, screenHeight: 800,
                             currentPositionMs: 60_000, durationMs: 600_000,
                             currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(first.mode, .seek)
        XCTAssertEqual(first.seekTargetMs, 60_000 + 22_500)   // 100pt -> 22.5s
        XCTAssertEqual(first.seekFeedbackSeconds, 23)
        // 仍在拖动：还没有任何"提交"
        XCTAssertTrue(s.isDragging)

        // 累计位移变大到 200pt -> 45s（而不是在上一帧基础上再加）
        let second = s.update(startX: 200, translationX: 200, translationY: 0,
                              screenWidth: 400, screenHeight: 800,
                              currentPositionMs: 999_000, durationMs: 600_000,
                              currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(second.seekTargetMs, 60_000 + 45_000)
        XCTAssertEqual(s.previewPositionMs, 105_000)
    }

    func testSeekCommitsExactlyOnceOnRelease() {
        var s = PlayerDragState()
        s.update(startX: 200, translationX: 100, translationY: 0,
                 screenWidth: 400, screenHeight: 800,
                 currentPositionMs: 30_000, durationMs: 600_000,
                 currentBrightness: 0.5, currentVolume: 0.5)

        let commit = s.end()
        XCTAssertEqual(commit.seekTargetMs, 30_000 + 22_500)
        XCTAssertNotNil(commit.seekFeedbackSeconds)
        XCTAssertFalse(s.isDragging)

        // 重复收尾（例如 onEnded + GestureState 复位都触发）不能再 seek 第二次
        let again = s.end()
        XCTAssertNil(again.seekTargetMs)
        XCTAssertTrue(again.isEmpty)
        XCTAssertTrue(s.isCommitted)
    }

    func testCancelledDragNeverSeeks() {
        var s = PlayerDragState()
        s.update(startX: 200, translationX: -160, translationY: 0,
                 screenWidth: 400, screenHeight: 800,
                 currentPositionMs: 120_000, durationMs: 600_000,
                 currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertNotNil(s.previewPositionMs)

        let commit = s.cancel()
        XCTAssertNil(commit.seekTargetMs, "取消的拖动绝不能 seek")
        XCTAssertNil(commit.brightness)
        XCTAssertNil(commit.volume)
        XCTAssertFalse(s.isDragging)

        // 取消之后再走一次 onEnded 也不能补一次 seek
        let late = s.end()
        XCTAssertNil(late.seekTargetMs)
    }

    func testSeekPreviewIsClampedToZeroAndDuration() {
        var s = PlayerDragState()
        // 往回拖太多 -> 夹到 0
        let back = s.update(startX: 300, translationX: -390, translationY: 0,
                            screenWidth: 400, screenHeight: 800,
                            currentPositionMs: 2_000, durationMs: 600_000,
                            currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(back.seekTargetMs, 0)
        XCTAssertEqual(s.end().seekTargetMs, 0)

        // 往前拖超时长 -> 夹到 durationMs
        var s2 = PlayerDragState()
        let forward = s2.update(startX: 10, translationX: 380, translationY: 0,
                                screenWidth: 400, screenHeight: 800,
                                currentPositionMs: 590_000, durationMs: 600_000,
                                currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(forward.seekTargetMs, 600_000)
        XCTAssertEqual(s2.end().seekTargetMs, 600_000)
    }

    /// 时长未知（直播 / 还没拿到 duration）：只夹下限，不产生负值也不崩。
    func testSeekWithUnknownDurationOnlyClampsLowerBound() {
        var s = PlayerDragState()
        let u = s.update(startX: 200, translationX: 120, translationY: 0,
                         screenWidth: 400, screenHeight: 800,
                         currentPositionMs: 15_000, durationMs: 0,
                         currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(u.mode, .seek)
        XCTAssertEqual(u.seekTargetMs, 15_000 + 27_000)
        XCTAssertEqual(s.end().seekTargetMs, 42_000)

        var back = PlayerDragState()
        let b = back.update(startX: 300, translationX: -300, translationY: 0,
                            screenWidth: 400, screenHeight: 800,
                            currentPositionMs: 5_000, durationMs: 0,
                            currentBrightness: 0.5, currentVolume: 0.5)
        XCTAssertEqual(b.seekTargetMs, 0)
        XCTAssertEqual(back.end().seekTargetMs, 0)
    }

    func testSeekWithZeroScreenWidthReturnsBasePosition() {
        var s = PlayerDragState()
        let u = s.update(startX: 10, translationX: 100, translationY: 0,
                         screenWidth: 0, screenHeight: 0,
                         currentPositionMs: 8_000, durationMs: 100_000,
                         currentBrightness: 0.5, currentVolume: 0.5)
        // 屏宽无效时 seekTarget 退回 base，但模式仍然按位移判断（此处 startX=10 > 0 视为不在左半区）
        XCTAssertEqual(u.seekTargetMs, 8_000)
        XCTAssertEqual(u.seekFeedbackSeconds, 0)
    }

    // MARK: - 亮度 / 音量：真实起点 + 累计位移

    func testBrightnessUsesRealStartValueAndAccumulatesFromIt() {
        var s = PlayerDragState()
        // 起始真实亮度 0.30（不是写死的 0.5），屏高 800；向下拖 80pt -> 变暗 0.10
        let u1 = s.update(startX: 40, translationX: 2, translationY: 80,
                          screenWidth: 400, screenHeight: 800,
                          currentPositionMs: 0, durationMs: 0,
                          currentBrightness: 0.30, currentVolume: 0.6)
        XCTAssertEqual(u1.mode, .brightness)
        XCTAssertEqual(u1.brightness ?? -1, 0.20, accuracy: 0.0001)
        XCTAssertEqual(u1.indicatorValue ?? -1, 0.20, accuracy: 0.0001)
        XCTAssertEqual(s.baseBrightness, 0.30, accuracy: 0.0001)

        // 同一累计位移再来一帧：预览值必须**不变**（旧实现每帧重设基准，会越拖越快）
        let u2 = s.update(startX: 40, translationX: 2, translationY: 80,
                          screenWidth: 400, screenHeight: 800,
                          currentPositionMs: 0, durationMs: 0,
                          currentBrightness: 0.99, currentVolume: 0.6)
        XCTAssertEqual(u2.brightness ?? -1, 0.20, accuracy: 0.0001)
        XCTAssertEqual(s.baseBrightness, 0.30, accuracy: 0.0001, "起始亮度只能取一次")

        // 向上拖 400pt（总位移 -400）-> 0.30 + 0.5 = 0.80
        let u3 = s.update(startX: 40, translationX: 2, translationY: -400,
                          screenWidth: 400, screenHeight: 800,
                          currentPositionMs: 0, durationMs: 0,
                          currentBrightness: 0.99, currentVolume: 0.6)
        XCTAssertEqual(u3.brightness ?? -1, 0.80, accuracy: 0.0001)
    }

    func testBrightnessAndVolumeClampToValidRange() {
        XCTAssertEqual(PlayerGestureMath.brightness(startValue: 0.1, totalDy: 9_000, screenHeight: 800),
                       PlayerGestureMath.brightnessFloor, accuracy: 0.0001)
        XCTAssertEqual(PlayerGestureMath.brightness(startValue: 0.9, totalDy: -9_000, screenHeight: 800),
                       1.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerGestureMath.volume(startValue: 0.1, totalDy: 9_000, screenHeight: 800),
                       0.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerGestureMath.volume(startValue: 0.9, totalDy: -9_000, screenHeight: 800),
                       1.0, accuracy: 0.0001)
    }

    func testVolumeUsesRealStartValue() {
        var s = PlayerDragState()
        // 真实音量 0.80，屏高 800，向上拖 160pt -> 1.0（被夹住）；向下拖 240pt -> 0.50
        let up = s.update(startX: 350, translationX: 0, translationY: -160,
                          screenWidth: 400, screenHeight: 800,
                          currentPositionMs: 0, durationMs: 0,
                          currentBrightness: 0.5, currentVolume: 0.80)
        XCTAssertEqual(up.mode, .volume)
        XCTAssertEqual(up.volume ?? -1, 1.0, accuracy: 0.0001)
        XCTAssertEqual(s.baseVolume, 0.80, accuracy: 0.0001)

        let down = s.update(startX: 350, translationX: 0, translationY: 240,
                            screenWidth: 400, screenHeight: 800,
                            currentPositionMs: 0, durationMs: 0,
                            currentBrightness: 0.5, currentVolume: 0.05)
        XCTAssertEqual(down.volume ?? -1, 0.50, accuracy: 0.0001, "要从拖动开始的真实音量累计，不能用过期的当前值")
    }

    func testCancelledBrightnessAndVolumeRollBackToStartValues() {
        var b = PlayerDragState()
        b.update(startX: 40, translationX: 0, translationY: 240,
                 screenWidth: 400, screenHeight: 800,
                 currentPositionMs: 0, durationMs: 0,
                 currentBrightness: 0.70, currentVolume: 0.5)
        let bCommit = b.cancel()
        XCTAssertEqual(bCommit.brightness ?? -1, 0.70, accuracy: 0.0001)
        XCTAssertNil(bCommit.volume)
        XCTAssertNil(bCommit.seekTargetMs)

        var v = PlayerDragState()
        v.update(startX: 360, translationX: 0, translationY: 240,
                 screenWidth: 400, screenHeight: 800,
                 currentPositionMs: 0, durationMs: 0,
                 currentBrightness: 0.5, currentVolume: 0.60)
        let vCommit = v.cancel()
        XCTAssertEqual(vCommit.volume ?? -1, 0.60, accuracy: 0.0001)
        XCTAssertNil(vCommit.brightness)
        XCTAssertNil(vCommit.seekTargetMs)
    }

    func testNormalEndOfBrightnessDoesNotEmitRestoreValues() {
        var s = PlayerDragState()
        s.update(startX: 40, translationX: 0, translationY: 80,
                 screenWidth: 400, screenHeight: 800,
                 currentPositionMs: 0, durationMs: 0,
                 currentBrightness: 0.5, currentVolume: 0.5)
        let commit = s.end()
        // 亮度已经在拖动过程中实时应用了，松手不需要再改
        XCTAssertNil(commit.brightness)
        XCTAssertNil(commit.seekTargetMs)
        XCTAssertTrue(commit.isEmpty)
    }

    // MARK: - 手势接管条件

    func testLockedOrHoldingSpeedBlocksDrag() {
        XCTAssertTrue(PlayerDragState().canBeginDrag(isLocked: false, isHoldingSpeed: false, isActive: true))
        XCTAssertFalse(PlayerDragState().canBeginDrag(isLocked: true, isHoldingSpeed: false, isActive: true))
        XCTAssertFalse(PlayerDragState().canBeginDrag(isLocked: false, isHoldingSpeed: true, isActive: true))
        XCTAssertFalse(PlayerDragState().canBeginDrag(isLocked: false, isHoldingSpeed: false, isActive: false))
    }

    // MARK: - 长按临时倍速

    func testHoldSpeedBeginsAndReleasesBackToUserSpeed() {
        var h = PlayerHoldSpeedState(baseSpeed: 1.5, holdSpeed: 2.0)
        XCTAssertFalse(h.isHolding)
        XCTAssertEqual(h.effectiveSpeed, 1.5)
        XCTAssertFalse(h.showsIndicator)

        XCTAssertTrue(h.begin())
        XCTAssertTrue(h.isHolding)
        XCTAssertTrue(h.showsIndicator)
        XCTAssertEqual(h.effectiveSpeed, 2.0)
        XCTAssertEqual(h.indicatorLabel, "2×")

        XCTAssertTrue(h.end())
        XCTAssertFalse(h.isHolding)
        XCTAssertFalse(h.showsIndicator)
        XCTAssertEqual(h.effectiveSpeed, 1.5, "松手必须恢复用户自己选的倍速")
    }

    func testHoldSpeedCancelAlsoRestores() {
        var h = PlayerHoldSpeedState(baseSpeed: 1.25, holdSpeed: 3.0)
        h.begin()
        XCTAssertEqual(h.effectiveSpeed, 3.0)
        XCTAssertEqual(h.indicatorLabel, "3×")
        // 手势被系统取消 / 暂停 / 结束 / 进后台 / 退页都走 cancel()
        XCTAssertTrue(h.cancel())
        XCTAssertFalse(h.isHolding)
        XCTAssertEqual(h.effectiveSpeed, 1.25)
        XCTAssertTrue(h.indicatorLabel == "3×", "提示文本描述的是长按倍速设置，不随状态变化")
    }

    func testHoldSpeedIsIdempotent() {
        var h = PlayerHoldSpeedState(baseSpeed: 1.0, holdSpeed: 2.5)
        XCTAssertTrue(h.begin())
        XCTAssertFalse(h.begin(), "重复开始不应产生第二次状态变化")
        XCTAssertEqual(h.effectiveSpeed, 2.5)
        XCTAssertTrue(h.end())
        XCTAssertFalse(h.end())
        XCTAssertEqual(h.effectiveSpeed, 1.0)
    }

    func testHoldSpeedDoesNotAccelerateWhenCannotAccelerate() {
        var h = PlayerHoldSpeedState(baseSpeed: 1.0, holdSpeed: 2.0)
        XCTAssertFalse(h.begin(canAccelerate: false), "暂停 / 未起播时长按不应加速")
        XCTAssertFalse(h.isHolding)
        XCTAssertEqual(h.effectiveSpeed, 1.0)
        XCTAssertFalse(h.showsIndicator)
    }

    func testHoldSpeedIsClampedToOneThroughFour() {
        XCTAssertEqual(PlayerHoldSpeedState.clampHoldSpeed(0.2), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerHoldSpeedState.clampHoldSpeed(-3), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerHoldSpeedState.clampHoldSpeed(9), 4.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerHoldSpeedState.clampHoldSpeed(.nan), 2.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerHoldSpeedState.clampHoldSpeed(.infinity), 2.0, accuracy: 0.0001)
        XCTAssertEqual(PlayerHoldSpeedState.clampHoldSpeed(2.5), 2.5, accuracy: 0.0001)

        var h = PlayerHoldSpeedState(baseSpeed: 1.0, holdSpeed: 99)
        XCTAssertEqual(h.holdSpeed, 4.0, accuracy: 0.0001)
        h.setHoldSpeed(0.1)
        XCTAssertEqual(h.holdSpeed, 1.0, accuracy: 0.0001)
    }

    func testChangingUserSpeedWhileHoldingKeepsHoldSpeedUntilRelease() {
        var h = PlayerHoldSpeedState(baseSpeed: 1.0, holdSpeed: 3.0)
        h.begin()
        XCTAssertEqual(h.effectiveSpeed, 3.0)
        h.setBaseSpeed(1.5)
        XCTAssertEqual(h.effectiveSpeed, 3.0, "加速中仍然生效长按倍速")
        h.end()
        XCTAssertEqual(h.effectiveSpeed, 1.5, "松手后用新的用户倍速")
    }

    func testChangingHoldSpeedSettingTakesEffectImmediately() {
        var h = PlayerHoldSpeedState(baseSpeed: 1.0, holdSpeed: 2.0)
        h.begin()
        XCTAssertEqual(h.effectiveSpeed, 2.0)
        h.setHoldSpeed(2.75)
        XCTAssertEqual(h.effectiveSpeed, 2.75, accuracy: 0.0001)
        XCTAssertEqual(h.indicatorLabel, "2.75×")
        h.end()
        XCTAssertEqual(h.effectiveSpeed, 1.0)
    }

    func testCompositeResetHoldSpeedRestoresBase() {
        var g = PlayerGestureState(baseSpeed: 1.5, holdSpeed: 2.25)
        g.hold.begin()
        XCTAssertEqual(g.hold.effectiveSpeed, 2.25, accuracy: 0.0001)
        XCTAssertEqual(g.hold.indicatorLabel, "2.25×")
        g.resetHoldSpeed()
        XCTAssertFalse(g.hold.isHolding)
        XCTAssertEqual(g.hold.effectiveSpeed, 1.5, accuracy: 0.0001)
    }

    // MARK: - 锁定防误触

    func testLockedTapOnlyRevealsUnlockButtonThenUnlocks() {
        var lock = PlayerLockState()
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.showsUnlockButton)
        // 未锁定时点击屏幕不算"被吃掉"
        XCTAssertFalse(lock.tapOnScreen())

        lock.lock()
        XCTAssertTrue(lock.isLocked)
        XCTAssertFalse(lock.showsUnlockButton, "刚锁定时不显示解锁按钮")

        // 锁定后第一次点击：只显示解锁按钮，仍然锁着
        XCTAssertTrue(lock.tapOnScreen())
        XCTAssertTrue(lock.isLocked, "一次点击不能直接解锁（防误触）")
        XCTAssertTrue(lock.showsUnlockButton)

        // 再点一次屏幕还是锁着
        XCTAssertTrue(lock.tapOnScreen())
        XCTAssertTrue(lock.isLocked)

        // 点解锁按钮才解锁
        lock.tapUnlockButton()
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.showsUnlockButton)

        // 重新上锁后解锁按钮重新隐藏
        lock.lock()
        XCTAssertTrue(lock.isLocked)
        XCTAssertFalse(lock.showsUnlockButton)
    }

    func testCompositeBlocksGesturesWhileLocked() {
        var g = PlayerGestureState()
        XCTAssertTrue(g.acceptsGestures)
        g.lock.lock()
        XCTAssertFalse(g.acceptsGestures)
        g.lock.unlock()
        XCTAssertTrue(g.acceptsGestures)
    }

    // MARK: - 纯函数

    func testTapZoneSplitsLeftCenterRight() {
        XCTAssertEqual(PlayerGestureMath.tapZone(x: 10, screenWidth: 400), .seekBack)
        XCTAssertEqual(PlayerGestureMath.tapZone(x: 200, screenWidth: 400), .playPause)
        XCTAssertEqual(PlayerGestureMath.tapZone(x: 395, screenWidth: 400), .seekForward)
        // 宽屏（iPad 横屏）边缘最多 360pt
        XCTAssertEqual(PlayerGestureMath.tapZone(x: 370, screenWidth: 2000), .playPause)
        XCTAssertEqual(PlayerGestureMath.tapZone(x: 350, screenWidth: 2000), .seekBack)
        XCTAssertEqual(PlayerGestureMath.tapZone(x: 1700, screenWidth: 2000), .seekForward)
        XCTAssertEqual(PlayerGestureMath.doubleTapSeekSeconds, 10)
    }

    func testSpeedLabelShowsRealSpeed() {
        XCTAssertEqual(PlayerGestureMath.speedLabel(2.0), "2×")
        XCTAssertEqual(PlayerGestureMath.speedLabel(1.0), "1×")
        XCTAssertEqual(PlayerGestureMath.speedLabel(1.5), "1.5×")
        XCTAssertEqual(PlayerGestureMath.speedLabel(2.25), "2.25×")
        XCTAssertEqual(PlayerGestureMath.speedLabel(2.333), "2.33×")
        XCTAssertEqual(PlayerGestureMath.speedLabel(0.75), "0.75×")
        XCTAssertEqual(PlayerGestureMath.speedLabel(0), "1×")
        XCTAssertEqual(PlayerGestureMath.speedLabel(.nan), "1×")
    }

    func testTimeLabelFormats() {
        XCTAssertEqual(PlayerGestureMath.timeLabel(0), "00:00")
        XCTAssertEqual(PlayerGestureMath.timeLabel(-500), "00:00")
        XCTAssertEqual(PlayerGestureMath.timeLabel(65_000), "01:05")
        XCTAssertEqual(PlayerGestureMath.timeLabel(3_725_000), "1:02:05")
    }

    func testClampTimeMs() {
        XCTAssertEqual(PlayerGestureMath.clampTimeMs(-10, durationMs: 1000), 0)
        XCTAssertEqual(PlayerGestureMath.clampTimeMs(2000, durationMs: 1000), 1000)
        XCTAssertEqual(PlayerGestureMath.clampTimeMs(500, durationMs: 1000), 500)
        // 时长未知：只夹下限
        XCTAssertEqual(PlayerGestureMath.clampTimeMs(4321, durationMs: 0), 4321)
        XCTAssertEqual(PlayerGestureMath.clampTimeMs(-1, durationMs: -1), 0)
    }

    func testSeekFeedbackSecondsForFullScreenDrag() {
        // 整屏宽 = 90 秒
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: 400, screenWidth: 400), 90)
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: -200, screenWidth: 400), -45)
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: 100, screenWidth: 0), 0)
        XCTAssertEqual(PlayerGestureMath.seekFeedbackSeconds(totalDx: .nan, screenWidth: 400), 0)
    }

    func testNonFiniteInputsDoNotCrash() {
        var s = PlayerDragState()
        let u = s.update(startX: 200, translationX: .nan, translationY: .nan,
                         screenWidth: 400, screenHeight: 800,
                         currentPositionMs: 10_000, durationMs: 100_000,
                         currentBrightness: .nan, currentVolume: .nan)
        XCTAssertEqual(u.mode, .none, "非有限位移不能开始拖动")
        // NaN 起始值退回安全默认（亮度 1.0 / 音量 0）后再按位移计算，结果必须仍在合法区间
        let brightness = PlayerGestureMath.brightness(startValue: .nan, totalDy: 100, screenHeight: 800)
        XCTAssertTrue(brightness.isFinite)
        XCTAssertGreaterThanOrEqual(brightness, PlayerGestureMath.brightnessFloor)
        XCTAssertLessThanOrEqual(brightness, 1.0)
        let volume = PlayerGestureMath.volume(startValue: .nan, totalDy: 100, screenHeight: 800)
        XCTAssertTrue(volume.isFinite)
        XCTAssertGreaterThanOrEqual(volume, 0)
        XCTAssertLessThanOrEqual(volume, 1)
        let clamped = PlayerGestureMath.brightness(startValue: .nan, totalDy: 100, screenHeight: 0)
        XCTAssertEqual(clamped, 1.0, accuracy: 0.0001)
    }
}

/// 单指触摸流（`PlayerTapState`）的单测。
///
/// 1.1.1 修的真机问题：播放中点屏幕唤不出 / 藏不掉控制栏（多识别器互相抢事件），
/// 以及锁定后点屏幕不出解锁按钮。视图里现在只有一个 `DragGesture(minimumDistance: 0)`，
/// 单击 / 双击 / 长按 / 拖动全部由这个状态机判定。
final class PlayerTapStateTests: XCTestCase {

    private func down(_ s: inout PlayerTapState, x: Double = 200, y: Double = 400, t: Double = 1.0) {
        s.touchDown(x: x, y: y, time: t)
    }

    func testConstantsMatchGestureMath() {
        XCTAssertEqual(PlayerTapState.moveTolerance, PlayerGestureMath.touchSlop, accuracy: 0.0001)
        XCTAssertEqual(PlayerTapState.moveTolerance, 12, accuracy: 0.0001)
        XCTAssertEqual(PlayerTapState.longPressDuration, PlaybackSpeedMachine.longPressMinimumDuration, accuracy: 0.0001)
        // 单击延迟必须**大于**双击间隔，否则第二下点击还没到单击就已经执行（控制栏会闪）
        XCTAssertEqual(PlayerTapState.singleTapDelay, 0.32, accuracy: 0.0001)
        XCTAssertEqual(PlayerTapState.doubleTapInterval, 0.28, accuracy: 0.0001)
        XCTAssertGreaterThan(PlayerTapState.singleTapDelay, PlayerTapState.doubleTapInterval)
    }

    /// 按下 → 抬起（没移动）= 单击，令牌只能被取走一次
    func testTapWithoutMovingYieldsSingleTapToken() {
        var s = PlayerTapState()
        XCTAssertFalse(s.isTouching)
        down(&s)
        XCTAssertTrue(s.isTouching)
        XCTAssertEqual(s.phase, .pressing)

        let result = s.touchUp(x: 200, y: 400, time: 1.08)
        XCTAssertEqual(result, .singleTap(token: 1))
        XCTAssertFalse(s.isTouching, "抬起后必须回到 idle，下一次触摸才会重新 touchDown")
        XCTAssertTrue(s.hasPendingSingleTap)

        // 延迟到点后取走令牌：只有第一次成功
        XCTAssertTrue(s.takePendingSingleTap(token: 1))
        XCTAssertFalse(s.takePendingSingleTap(token: 1))
        XCTAssertFalse(s.hasPendingSingleTap)
    }

    /// 抖动小于阈值仍然是单击
    func testSmallJitterIsStillATap() {
        var s = PlayerTapState()
        down(&s)
        XCTAssertFalse(s.touchMoved(x: 206, y: 404), "6pt 抖动不算拖动")
        XCTAssertEqual(s.phase, .pressing)
        XCTAssertEqual(s.touchUp(x: 206, y: 404, time: 1.1), .singleTap(token: 1))
    }

    /// 移动超过 12pt → 变成拖动，抬起是 `.drag`，不会产生单击
    func testMoveBeyondToleranceBecomesDrag() {
        var s = PlayerTapState()
        down(&s)
        XCTAssertTrue(s.touchMoved(x: 220, y: 400), "移动 20pt 超过阈值 → 拖动")
        XCTAssertEqual(s.phase, .moved)
        XCTAssertFalse(s.touchMoved(x: 260, y: 400), "已经在拖动中，不再重复报告")
        XCTAssertEqual(s.touchUp(x: 260, y: 400, time: 1.2), .drag)
        XCTAssertFalse(s.hasPendingSingleTap)
        XCTAssertFalse(s.isTouching)
    }

    /// 0.28s 内同位置再点一次 = 双击，并取消待执行的单击
    func testDoubleTapWithinIntervalCancelsPendingSingleTap() {
        var s = PlayerTapState()
        down(&s, x: 200, y: 400, t: 1.0)
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.05), .singleTap(token: 1))
        XCTAssertTrue(s.hasPendingSingleTap)

        down(&s, x: 208, y: 404, t: 1.15)
        XCTAssertEqual(s.touchUp(x: 208, y: 404, time: 1.2), .doubleTap(x: 208))
        XCTAssertFalse(s.hasPendingSingleTap, "双击要取消待执行的单击")
        XCTAssertFalse(s.takePendingSingleTap(token: 1), "令牌已被双击清掉")
    }

    /// 两次点击间隔太久 → 两次单击（第二次用新令牌）
    func testSlowSecondTapIsTwoSingleTaps() {
        var s = PlayerTapState()
        down(&s, t: 1.0)
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.02), .singleTap(token: 1))
        down(&s, t: 1.6)
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.62), .singleTap(token: 2))
        XCTAssertFalse(s.takePendingSingleTap(token: 1), "第一次的单击已经被第二次覆盖")
        XCTAssertTrue(s.takePendingSingleTap(token: 2))
    }

    /// 位置差太多不算双击（比如左右两个分区各点一下）
    func testSecondTapAtDifferentPositionIsSingleTap() {
        var s = PlayerTapState()
        down(&s, x: 60, y: 400, t: 1.0)
        XCTAssertEqual(s.touchUp(x: 60, y: 400, time: 1.05), .singleTap(token: 1))
        down(&s, x: 340, y: 400, t: 1.15)
        XCTAssertEqual(s.touchUp(x: 340, y: 400, time: 1.2), .singleTap(token: 2))
        XCTAssertFalse(s.takePendingSingleTap(token: 1))
        XCTAssertTrue(s.takePendingSingleTap(token: 2))
    }

    /// 长按只能成立一次；抬起报告 `.longPress`（调用方复位临时倍速）
    func testLongPressFiresOnceAndReleaseReportsLongPress() {
        var s = PlayerTapState()
        down(&s, t: 1.0)
        XCTAssertTrue(s.longPressDidFire())
        XCTAssertTrue(s.longPressFired)
        XCTAssertFalse(s.longPressDidFire(), "重复到点不能重复触发")
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.5), .longPress)
        XCTAssertFalse(s.longPressFired)
        XCTAssertFalse(s.hasPendingSingleTap, "长按松手不能变成单击")
    }

    /// 长按成立后再移动：仍然是长按（不能一边加速一边拖动 seek）
    func testMoveAfterLongPressStillReportsLongPress() {
        var s = PlayerTapState()
        down(&s, t: 1.0)
        XCTAssertTrue(s.longPressDidFire())
        XCTAssertTrue(s.touchMoved(x: 300, y: 400))
        XCTAssertEqual(s.touchUp(x: 300, y: 400, time: 1.6), .longPress)
    }

    /// 手指还在按时长按不能触发（移动过就不算长按）
    func testLongPressDoesNotFireAfterMove() {
        var s = PlayerTapState()
        down(&s, t: 1.0)
        XCTAssertTrue(s.touchMoved(x: 240, y: 400))
        XCTAssertFalse(s.longPressDidFire())
        XCTAssertEqual(s.touchUp(x: 240, y: 400, time: 1.5), .drag)
    }

    /// 被系统取消：不产生点击，也不残留长按状态
    func testCancelTouchProducesNoTap() {
        var s = PlayerTapState()
        down(&s, t: 1.0)
        XCTAssertTrue(s.longPressDidFire())
        s.cancelTouch()
        XCTAssertFalse(s.isTouching)
        XCTAssertFalse(s.longPressFired)
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.4), .none)
        XCTAssertFalse(s.hasPendingSingleTap)
    }

    func testCancelPendingSingleTapAndWrongToken() {
        var s = PlayerTapState()
        down(&s, t: 1.0)
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.02), .singleTap(token: 1))
        XCTAssertFalse(s.takePendingSingleTap(token: 0))
        XCTAssertFalse(s.takePendingSingleTap(token: 99))
        XCTAssertTrue(s.hasPendingSingleTap)
        s.cancelPendingSingleTap()
        XCTAssertFalse(s.hasPendingSingleTap)
        XCTAssertFalse(s.takePendingSingleTap(token: 1))
    }

    /// 连点三下：第二下是双击，第三下重新变成单击
    func testTripleTapGivesDoubleThenSingle() {
        var s = PlayerTapState()
        down(&s, x: 200, y: 400, t: 1.0)
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.04), .singleTap(token: 1))
        down(&s, x: 200, y: 400, t: 1.12)
        XCTAssertEqual(s.touchUp(x: 200, y: 400, time: 1.16), .doubleTap(x: 200))
        down(&s, x: 200, y: 400, t: 1.24)
        let third = s.touchUp(x: 200, y: 400, time: 1.28)
        guard case .singleTap(let token) = third else {
            return XCTFail("第三下应该是单击，实际：\(third)")
        }
        XCTAssertTrue(s.takePendingSingleTap(token: token))
    }

    /// 触摸抬起后必须回到 idle，否则下一次按下不会被识别成新的 touchDown（就是"点屏幕没反应"）
    func testRepeatedTapsAlwaysRestartTouch() {
        var s = PlayerTapState()
        for i in 0..<5 {
            let t = Double(i) * 2.0
            XCTAssertFalse(s.isTouching)
            down(&s, t: t)
            XCTAssertTrue(s.isTouching)
            let result = s.touchUp(x: 200, y: 400, time: t + 0.05)
            if case .singleTap = result {
                // ok
            } else {
                XCTFail("第 \(i) 次点击应该是单击，实际：\(result)")
            }
            XCTAssertFalse(s.isTouching)
        }
    }
}
