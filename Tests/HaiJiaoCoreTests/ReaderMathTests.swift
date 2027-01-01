import XCTest
// SwiftPM 下模块叫 HaiJiaoCore；Xcode 工程里的测试 target 只能看到 App 模块 HaiJiaoPlayer
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// `ReaderMath`（阅读排版 / 阅读位置 / 图片缩放翻页）纯逻辑单测。
///
/// 全部用虚构数值，不访问任何网络与真实数据。
final class ReaderMathTests: XCTestCase {

    // MARK: - 排版：字号 / 行距 / 纸张

    func testFontSizeClampKeepsRange() {
        XCTAssertEqual(ReaderMath.clampFontSize(17), 17, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampFontSize(13), 13, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampFontSize(26), 26, accuracy: 0.0001)
        // 越界夹回边界
        XCTAssertEqual(ReaderMath.clampFontSize(4), 13, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampFontSize(99), 26, accuracy: 0.0001)
        // 非有限值回落到默认 17
        XCTAssertEqual(ReaderMath.clampFontSize(.nan), 17, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampFontSize(.infinity), 17, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampFontSize(-.infinity), 17, accuracy: 0.0001)
    }

    func testLineSpacingClampKeepsRange() {
        XCTAssertEqual(ReaderMath.clampLineSpacing(1.6), 1.6, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampLineSpacing(0.5), 1.2, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampLineSpacing(9.0), 2.2, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampLineSpacing(.nan), 1.6, accuracy: 0.0001)
    }

    func testPaperClamp() {
        XCTAssertEqual(ReaderMath.clampPaper(0), 0)
        XCTAssertEqual(ReaderMath.clampPaper(1), 1)
        XCTAssertEqual(ReaderMath.clampPaper(2), 2)
        XCTAssertEqual(ReaderMath.clampPaper(-3), 0)
        XCTAssertEqual(ReaderMath.clampPaper(42), 2)
    }

    func testReaderLineSpacingIsExtraSpacing() {
        // 1.2 = 系统默认行高 → 不额外加间距
        XCTAssertEqual(ReaderMath.readerLineSpacing(multiplier: 1.2, fontSize: 17), 0, accuracy: 0.0001)
        // 1.6 → 17 * 0.4 = 6.8
        XCTAssertEqual(ReaderMath.readerLineSpacing(multiplier: 1.6, fontSize: 17), 6.8, accuracy: 0.0001)
        // 2.2 → 17 * 1.0 = 17
        XCTAssertEqual(ReaderMath.readerLineSpacing(multiplier: 2.2, fontSize: 17), 17, accuracy: 0.0001)
        // 低于下限也被夹住，永远不会出现负间距
        XCTAssertEqual(ReaderMath.readerLineSpacing(multiplier: 0.1, fontSize: 20), 0, accuracy: 0.0001)
        // 字号同样被夹到 13...26
        XCTAssertEqual(ReaderMath.readerLineSpacing(multiplier: 1.6, fontSize: 100), 26 * 0.4, accuracy: 0.0001)
        // NaN 组合也不崩
        XCTAssertEqual(ReaderMath.readerLineSpacing(multiplier: .nan, fontSize: .nan), 17 * 0.4, accuracy: 0.0001)
    }

    func testTitleAndHeadingFontSizes() {
        XCTAssertEqual(ReaderMath.titleFontSize(base: 17), 25, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.headingFontSize(base: 17, level: 1), 21, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.headingFontSize(base: 17, level: 2), 21, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.headingFontSize(base: 17, level: 3), 19, accuracy: 0.0001)
        // 字号越界时先夹再加大
        XCTAssertEqual(ReaderMath.titleFontSize(base: 99), 34, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.headingFontSize(base: 1, level: 2), 17, accuracy: 0.0001)
    }

    // MARK: - 阅读位置

    private func samples(_ pairs: [(Int, Double, Double)]) -> [ReaderMath.BlockSample] {
        pairs.map { ReaderMath.BlockSample(index: $0.0, minY: $0.1, maxY: $0.2) }
    }

    func testVisibleBlockPicksBlockContainingViewportCenter() {
        // 视口高 800，中心 400；块 1 覆盖 300...500
        let list = samples([(0, -120, 40), (1, 60, 300), (2, 320, 520), (3, 540, 900)])
        let anchor = ReaderMath.visibleReadingBlock(samples: list, viewportHeight: 800)
        XCTAssertEqual(anchor?.block, 2)
        // 块 2 中点 420，中心 400 → offset = (400-420)/800 = -0.025
        XCTAssertEqual(anchor?.offset ?? 9, -0.025, accuracy: 0.0001)
    }

    func testVisibleBlockPicksNearestWhenCenterInGap() {
        // 中心 400 落在块 1 (100...300) 与块 2 (500...700) 的空隙里
        let list = samples([(1, 100, 300), (2, 500, 700)])
        let anchor = ReaderMath.visibleReadingBlock(samples: list, viewportHeight: 800)
        // 两块中点 200 / 600 到 400 距离相同 → 取 index 小的，保证稳定
        XCTAssertEqual(anchor?.block, 1)
        XCTAssertEqual(anchor?.offset ?? 9, (400 - 200) / 800, accuracy: 0.0001)
    }

    func testVisibleBlockHandlesOverscrolledAndLongBlocks() {
        // 顶部回弹（整篇内容都被推到中心下方）：取离中心最近的块，结果稳定可重复
        let pulledDown = samples([(0, 200, 260), (1, 280, 340)])
        let a = ReaderMath.visibleReadingBlock(samples: pulledDown, viewportHeight: 800)
        XCTAssertEqual(a?.block, 1) // 中点 310 比 230 更接近 400
        XCTAssertEqual(a?.offset ?? 9, (400 - 310) / 800, accuracy: 0.0001)

        // 滚到底（内容已全部在中心上方）：取最后一个离中心最近的块
        let scrolledPast = samples([(3, -2000, -1800), (4, -1780, -1700)])
        let b = ReaderMath.visibleReadingBlock(samples: scrolledPast, viewportHeight: 800)
        XCTAssertEqual(b?.block, 4) // 中点 -1740 比 -1900 更接近 400
        // (400 - (-1740)) / 800 = 2.675 → 夹到 0.5
        XCTAssertEqual(b?.offset ?? 0, 0.5, accuracy: 0.0001)

        // 一个超高块：中心落在块里，但中点离得很远 → offset 仍夹在 ±0.5 内
        let long = samples([(0, -5000, 5000)])
        let longAnchor = ReaderMath.visibleReadingBlock(samples: long, viewportHeight: 800)
        XCTAssertEqual(longAnchor?.block, 0)
        XCTAssertEqual(longAnchor?.offset ?? 0, 0.5, accuracy: 0.0001)
    }

    func testVisibleBlockOffsetIsClampedToHalfViewport() {
        // 块中点离中心非常远（块已经快出屏了）→ offset 夹到 -0.5
        let list = samples([(0, -1000, -600), (1, -580, -520)])
        let anchor = ReaderMath.visibleReadingBlock(samples: list, viewportHeight: 800)
        XCTAssertEqual(anchor?.block, 1) // 中点 -550 比 -800 更近
        XCTAssertEqual(anchor?.offset ?? 9, 0.5, accuracy: 0.0001) // (400 - (-550))/800 → 夹到 0.5
    }

    func testVisibleBlockReturnsNilForInvalidInput() {
        XCTAssertNil(ReaderMath.visibleReadingBlock(samples: [], viewportHeight: 800))
        XCTAssertNil(ReaderMath.visibleReadingBlock(samples: samples([(0, 0, 10)]), viewportHeight: 0))
        XCTAssertNil(ReaderMath.visibleReadingBlock(samples: samples([(0, 0, 10)]), viewportHeight: -20))
        XCTAssertNil(ReaderMath.visibleReadingBlock(samples: samples([(0, 0, 10)]), viewportHeight: .nan))
        // 全是非法数值 → nil，不崩
        XCTAssertNil(ReaderMath.visibleReadingBlock(
            samples: [ReaderMath.BlockSample(index: 0, minY: .nan, maxY: .infinity)],
            viewportHeight: 800))
        // 负 index 被过滤掉
        XCTAssertNil(ReaderMath.visibleReadingBlock(samples: samples([(-1, 0, 800)]), viewportHeight: 800))
    }

    func testVisibleBlockIgnoresNegativeIndexAndKeepsValidOnes() {
        let list = samples([(-2, 0, 800), (3, 380, 420)])
        let anchor = ReaderMath.visibleReadingBlock(samples: list, viewportHeight: 800)
        XCTAssertEqual(anchor?.block, 3)
        XCTAssertEqual(anchor?.offset ?? 9, 0, accuracy: 0.0001)
    }

    func testShouldRestoreReadingPosition() {
        // 顶部且在正中 → 不必强制滚
        XCTAssertFalse(ReaderMath.shouldRestoreReadingPosition(block: 0, offset: 0, blockCount: 10))
        XCTAssertFalse(ReaderMath.shouldRestoreReadingPosition(block: 0, offset: 0.01, blockCount: 10))
        // 第 0 块但有明显偏移 → 恢复
        XCTAssertTrue(ReaderMath.shouldRestoreReadingPosition(block: 0, offset: -0.2, blockCount: 10))
        // 中间块一律恢复
        XCTAssertTrue(ReaderMath.shouldRestoreReadingPosition(block: 5, offset: 0, blockCount: 10))
        // 越界 / 空内容 → 不恢复
        XCTAssertFalse(ReaderMath.shouldRestoreReadingPosition(block: 10, offset: 0, blockCount: 10))
        XCTAssertFalse(ReaderMath.shouldRestoreReadingPosition(block: 3, offset: 0, blockCount: 0))
        XCTAssertFalse(ReaderMath.shouldRestoreReadingPosition(block: -1, offset: 0, blockCount: 10))
        // NaN offset 当作 0 处理：第 0 块不恢复，其他块恢复
        XCTAssertFalse(ReaderMath.shouldRestoreReadingPosition(block: 0, offset: .nan, blockCount: 10))
        XCTAssertTrue(ReaderMath.shouldRestoreReadingPosition(block: 2, offset: .nan, blockCount: 10))
    }

    // MARK: - 图片缩放

    func testClampScale() {
        XCTAssertEqual(ReaderMath.clampScale(1), 1, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampScale(2.5), 2.5, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampScale(0.2), 1, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampScale(99), 6, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampScale(.nan), 1, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.clampScale(.infinity), 1, accuracy: 0.0001)
    }

    func testMagnifiedScaleMultipliesFromCommittedValue() {
        // 起手 1x，捏到 2x → 2x
        XCTAssertEqual(ReaderMath.magnifiedScale(committed: 1, magnification: 2), 2, accuracy: 0.0001)
        // 起手 2x，继续捏到 1.5x → 3x（不是每帧叠加）
        XCTAssertEqual(ReaderMath.magnifiedScale(committed: 2, magnification: 1.5), 3, accuracy: 0.0001)
        // 超上限被夹到 6
        XCTAssertEqual(ReaderMath.magnifiedScale(committed: 4, magnification: 3), 6, accuracy: 0.0001)
        // 缩到小于 1x 被夹回 1
        XCTAssertEqual(ReaderMath.magnifiedScale(committed: 1, magnification: 0.3), 1, accuracy: 0.0001)
        // 非有限值回落到起手倍率
        XCTAssertEqual(ReaderMath.magnifiedScale(committed: 2, magnification: .nan), 2, accuracy: 0.0001)
    }

    func testDoubleTapTogglesBetweenOneAndTarget() {
        XCTAssertEqual(ReaderMath.doubleTapScale(current: 1), 2.5, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.doubleTapScale(current: 1.1), 2.5, accuracy: 0.0001)
        // 已放大（> 1.2）→ 回到 1x
        XCTAssertEqual(ReaderMath.doubleTapScale(current: 2.5), 1, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.doubleTapScale(current: 1.21), 1, accuracy: 0.0001)
        // 自定义目标倍率
        XCTAssertEqual(ReaderMath.doubleTapScale(current: 1, target: 3), 3, accuracy: 0.0001)
        // 目标超出上限也被夹住
        XCTAssertEqual(ReaderMath.doubleTapScale(current: 1, target: 99), 6, accuracy: 0.0001)
        // 反复双击在两个状态间来回
        var s = 1.0
        s = ReaderMath.doubleTapScale(current: s)
        XCTAssertEqual(s, 2.5, accuracy: 0.0001)
        s = ReaderMath.doubleTapScale(current: s)
        XCTAssertEqual(s, 1, accuracy: 0.0001)
    }

    func testZoomPercent() {
        XCTAssertEqual(ReaderMath.zoomPercent(1), 100)
        XCTAssertEqual(ReaderMath.zoomPercent(1.5), 150)
        XCTAssertEqual(ReaderMath.zoomPercent(2.504), 250)
        XCTAssertEqual(ReaderMath.zoomPercent(6), 600)
        // 低于 1x 被夹到 100%
        XCTAssertEqual(ReaderMath.zoomPercent(0.4), 100)
        XCTAssertEqual(ReaderMath.zoomPercent(.nan), 100)
    }

    // MARK: - 尺寸与偏移夹取

    func testFittedSizeAspectFit() {
        // 图片 800x600，容器 400x800 → 按宽度缩放 0.5 → 400x300
        let a = ReaderMath.fittedSize(imageWidth: 800, imageHeight: 600,
                                      containerWidth: 400, containerHeight: 800)
        XCTAssertEqual(a.width, 400, accuracy: 0.0001)
        XCTAssertEqual(a.height, 300, accuracy: 0.0001)

        // 图片 600x1200，容器 600x600 → 按高度缩放 0.5 → 300x600
        let b = ReaderMath.fittedSize(imageWidth: 600, imageHeight: 1200,
                                      containerWidth: 600, containerHeight: 600)
        XCTAssertEqual(b.width, 300, accuracy: 0.0001)
        XCTAssertEqual(b.height, 600, accuracy: 0.0001)

        // 非法尺寸 → 0，不返回 NaN/inf
        let c = ReaderMath.fittedSize(imageWidth: 0, imageHeight: 100,
                                      containerWidth: 400, containerHeight: 400)
        XCTAssertEqual(c.width, 0, accuracy: 0.0001)
        XCTAssertEqual(c.height, 0, accuracy: 0.0001)
        let d = ReaderMath.fittedSize(imageWidth: 100, imageHeight: 100,
                                      containerWidth: .nan, containerHeight: 400)
        XCTAssertEqual(d.width, 0, accuracy: 0.0001)
    }

    func testMaxOffsetIsZeroWhenNotZoomed() {
        let limit = ReaderMath.maxOffset(scale: 1, contentWidth: 400, contentHeight: 300,
                                         viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(limit.x, 0, accuracy: 0.0001)
        XCTAssertEqual(limit.y, 0, accuracy: 0.0001)
    }

    func testMaxOffsetForZoomedContent() {
        // 2x：400x300 → 800x600；视口 400x800
        // 横向可拖 (800-400)/2 = 200；纵向图片比视口矮（600 < 800）→ 0
        let limit = ReaderMath.maxOffset(scale: 2, contentWidth: 400, contentHeight: 300,
                                         viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(limit.x, 200, accuracy: 0.0001)
        XCTAssertEqual(limit.y, 0, accuracy: 0.0001)

        // 3x：高 900 > 视口 800 → 纵向 (900-800)/2 = 50
        let limit3 = ReaderMath.maxOffset(scale: 3, contentWidth: 400, contentHeight: 300,
                                          viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(limit3.x, 400, accuracy: 0.0001)
        XCTAssertEqual(limit3.y, 50, accuracy: 0.0001)
    }

    func testClampedOffsetForcesZeroWhenNotZoomedAndClampsWhenZoomed() {
        let atOne = ReaderMath.clampedOffset(x: 120, y: -80, scale: 1,
                                             contentWidth: 400, contentHeight: 300,
                                             viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(atOne.x, 0, accuracy: 0.0001)
        XCTAssertEqual(atOne.y, 0, accuracy: 0.0001)

        // 2x 横向上限 200：拖 500 → 夹到 200；拖 -500 → -200
        let right = ReaderMath.clampedOffset(x: 500, y: 0, scale: 2,
                                             contentWidth: 400, contentHeight: 300,
                                             viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(right.x, 200, accuracy: 0.0001)
        XCTAssertEqual(right.y, 0, accuracy: 0.0001)

        let left = ReaderMath.clampedOffset(x: -500, y: 0, scale: 2,
                                            contentWidth: 400, contentHeight: 300,
                                            viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(left.x, -200, accuracy: 0.0001)

        // 范围内的值原样保留
        let inside = ReaderMath.clampedOffset(x: 60, y: 0, scale: 2,
                                              contentWidth: 400, contentHeight: 300,
                                              viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(inside.x, 60, accuracy: 0.0001)

        // NaN 归零
        let broken = ReaderMath.clampedOffset(x: .nan, y: .nan, scale: 2,
                                              contentWidth: 400, contentHeight: 300,
                                              viewportWidth: 400, viewportHeight: 800)
        XCTAssertEqual(broken.x, 0, accuracy: 0.0001)
        XCTAssertEqual(broken.y, 0, accuracy: 0.0001)
    }

    // MARK: - 翻页

    func testPagerStepStaysInBounds() {
        XCTAssertEqual(ReaderMath.pagerStep(index: 0, delta: 1, count: 3), 1)
        XCTAssertEqual(ReaderMath.pagerStep(index: 2, delta: -1, count: 3), 1)
        // 边界：第一张往前 / 最后一张往后 → nil（不循环、不越界）
        XCTAssertNil(ReaderMath.pagerStep(index: 0, delta: -1, count: 3))
        XCTAssertNil(ReaderMath.pagerStep(index: 2, delta: 1, count: 3))
        // 单张/空列表不动
        XCTAssertNil(ReaderMath.pagerStep(index: 0, delta: 1, count: 1))
        XCTAssertNil(ReaderMath.pagerStep(index: 0, delta: 1, count: 0))
        // delta 0 不算翻页
        XCTAssertNil(ReaderMath.pagerStep(index: 1, delta: 0, count: 3))
    }

    func testPageFlipTarget() {
        // 未放大，往左滑超过阈值 → 下一张
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -120, scale: 1, index: 0, count: 3), 1)
        // 往右滑 → 上一张
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: 120, scale: 1, index: 1, count: 3), -1)
        // 不到阈值不翻
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -30, scale: 1, index: 1, count: 3), 0)
        // 放大状态只拖图片，绝不翻页（哪怕滑得很远）
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -400, scale: 2.5, index: 0, count: 3), 0)
        // 第一张往右 / 最后一张往左 → 不翻
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: 200, scale: 1, index: 0, count: 3), 0)
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -200, scale: 1, index: 2, count: 3), 0)
        // 单张图：怎么滑都不翻
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -200, scale: 1, index: 0, count: 1), 0)
        // 刚超过阈值刚好能翻（阈值边界）
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -60, scale: 1, index: 0, count: 3), 1)
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -59.9, scale: 1, index: 0, count: 3), 0)
        // 浮点噪声（scale 1.01）仍算未放大
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: -120, scale: 1.01, index: 0, count: 3), 1)
        // NaN 不翻
        XCTAssertEqual(ReaderMath.pageFlipTarget(translationX: .nan, scale: 1, index: 0, count: 2), 0)
    }

    func testPageDragPreview() {
        // 还能翻：完全跟手
        XCTAssertEqual(ReaderMath.pageDragPreview(translationX: -80, index: 0, count: 3, zoomed: false),
                       -80, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.pageDragPreview(translationX: 80, index: 1, count: 3, zoomed: false),
                       80, accuracy: 0.0001)
        // 到头了：只跟 25%（橡皮筋）
        XCTAssertEqual(ReaderMath.pageDragPreview(translationX: 80, index: 0, count: 3, zoomed: false),
                       20, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.pageDragPreview(translationX: -80, index: 2, count: 3, zoomed: false),
                       -20, accuracy: 0.0001)
        // 放大中 / 只有一张：不跟手（不产生翻页位移）
        XCTAssertEqual(ReaderMath.pageDragPreview(translationX: -80, index: 0, count: 3, zoomed: true),
                       0, accuracy: 0.0001)
        XCTAssertEqual(ReaderMath.pageDragPreview(translationX: -80, index: 0, count: 1, zoomed: false),
                       0, accuracy: 0.0001)
        // NaN 保护
        XCTAssertEqual(ReaderMath.pageDragPreview(translationX: .nan, index: 0, count: 3, zoomed: false),
                       0, accuracy: 0.0001)
    }
}
