import Foundation

/// 阅读页 / 图片查看器的**纯逻辑**（只依赖 Foundation，可在 Linux 上跑 SwiftPM 单测）。
///
/// 对应安卓版：
///  - `ui/post/PostDetailScreen.kt` 里的排版换算（字号 / 行距 / 纸张）
///  - `ImageZoomMath.kt`（缩放 / 偏移夹取）
///  - `ImagePagerMath.kt`（翻页判定）
///
/// 这里**只放不依赖 SwiftUI/UIKit 的数学**，视图层直接调用；
/// 这样"滚到哪一块算阅读位置""拖多远才翻页"这类容易出错的边界都能被单测覆盖。
public enum ReaderMath {

    // MARK: - 排版范围（与 AppSettings 的持久化范围一致）

    /// 正文字号范围（pt）
    public static let fontSizeRange: ClosedRange<Double> = 13...26
    /// 行距倍数范围（相对字号）
    public static let lineSpacingRange: ClosedRange<Double> = 1.2...2.2
    /// 纸张模式：0 跟随系统 / 1 暖纸 / 2 夜间
    public static let paperModeRange: ClosedRange<Int> = 0...2

    /// 正文字号默认值（= 系统 body 的 17pt）
    public static let defaultFontSize: Double = 17
    /// 行距默认值
    public static let defaultLineSpacing: Double = 1.6
    /// 默认纸张
    public static let defaultPaper: Int = 0

    /// 把任意值夹到合法字号范围；NaN / 无穷回落到默认值
    public static func clampFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return defaultFontSize }
        return min(max(value, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }

    /// 把任意值夹到合法行距范围
    public static func clampLineSpacing(_ value: Double) -> Double {
        guard value.isFinite else { return defaultLineSpacing }
        return min(max(value, lineSpacingRange.lowerBound), lineSpacingRange.upperBound)
    }

    /// 把任意整数夹到 0...2
    public static func clampPaper(_ raw: Int) -> Int {
        min(max(raw, paperModeRange.lowerBound), paperModeRange.upperBound)
    }

    /// 换算成 SwiftUI `.lineSpacing`（**额外**行间距，不是总行高）。
    ///
    /// 系统文字的默认行高约等于 `1.2 × 字号`，所以：
    ///  - 行距 1.2 → 额外 0（最紧，等于系统默认）
    ///  - 行距 2.2 → 额外 = 字号（最松）
    ///
    /// 结果永远 >= 0，避免负行距把文字叠在一起。
    public static func readerLineSpacing(multiplier: Double, fontSize: Double) -> Double {
        let m = clampLineSpacing(multiplier)
        let size = clampFontSize(fontSize)
        return max(0, size * (m - 1.2))
    }

    /// 标题字号：比正文大 8pt
    public static func titleFontSize(base: Double) -> Double {
        clampFontSize(base) + 8
    }

    /// 小标题字号：h1/h2 比正文大 4pt，h3 大 2pt
    public static func headingFontSize(base: Double, level: Int) -> Double {
        clampFontSize(base) + (level <= 2 ? 4 : 2)
    }

    // MARK: - 阅读位置（按屏幕中心所在的块记录）

    /// 一个内容块在**滚动视口坐标系**里的纵向范围（y 越小越靠上，已滚过的块为负）
    public struct BlockSample: Equatable {
        public let index: Int
        public let minY: Double
        public let maxY: Double

        public init(index: Int, minY: Double, maxY: Double) {
            self.index = index
            self.minY = minY
            self.maxY = maxY
        }

        /// 块中点
        public var midY: Double { (minY + maxY) / 2 }
    }

    /// 阅读锚点：第 `block` 块 + 相对偏移（块中点相对屏幕中心的偏移 / 视口高度，范围 -0.5...0.5）
    public struct ReadingAnchor: Equatable {
        public let block: Int
        public let offset: Double

        public init(block: Int, offset: Double) {
            self.block = block
            self.offset = offset
        }
    }

    /// 根据各块在视口里的位置，判断"现在读到哪一块"。
    ///
    /// 规则（稳定、不抖）：
    ///  1. 屏幕**中心**落在哪一块里，就是哪一块；
    ///  2. 中心落在空隙（块间距）里时，取中点离中心最近的那一块；
    ///  3. 越界（滚过头 / 还没滚到）同样取最近的一块。
    ///
    /// `offset` 记录块中点相对屏幕中心的位置，恢复时用 `.center` 锚点滚动即可近似还原。
    public static func visibleReadingBlock(samples: [BlockSample], viewportHeight: Double) -> ReadingAnchor? {
        guard viewportHeight > 0, viewportHeight.isFinite else { return nil }
        let valid = samples.filter {
            $0.index >= 0 && $0.minY.isFinite && $0.maxY.isFinite && $0.maxY >= $0.minY
        }
        guard !valid.isEmpty else { return nil }

        let centerY = viewportHeight / 2

        // 1) 中心落在块内：取最靠上的那一块（同位置多块时按 index 稳定排序）
        let containing = valid
            .filter { $0.minY <= centerY && centerY <= $0.maxY }
            .sorted { ($0.index, $0.minY) < ($1.index, $1.minY) }
        let picked: BlockSample
        if let first = containing.first {
            picked = first
        } else {
            // 2)/3) 取中点离中心最近的块
            picked = valid.min { a, b in
                let da = abs(a.midY - centerY)
                let db = abs(b.midY - centerY)
                if da == db { return a.index < b.index }
                return da < db
            } ?? valid[0]
        }

        let raw = (centerY - picked.midY) / viewportHeight
        let offset = min(max(raw, -0.5), 0.5)
        return ReadingAnchor(block: picked.index, offset: offset)
    }

    /// 已保存的位置是否值得恢复。
    ///
    /// 顶部（第 0 块且几乎居中）本来就贴着顶，不必强制滚动 —— 避免每次进帖子都抖一下。
    public static func shouldRestoreReadingPosition(block: Int, offset: Double, blockCount: Int) -> Bool {
        guard blockCount > 0, block >= 0, block < blockCount else { return false }
        let safeOffset = offset.isFinite ? offset : 0
        if block == 0 && abs(safeOffset) < 0.02 { return false }
        return true
    }

    // MARK: - 大小 / 偏移（图片查看器）

    /// 宽高（纯值，避免 UI 层再转一遍 CGSize）
    public struct ReaderSize: Equatable {
        public var width: Double
        public var height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    /// 平移量
    public struct ReaderOffset: Equatable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    /// 缩放范围
    public static let minScale: Double = 1.0
    public static let maxScale: Double = 6.0
    /// 双击放大到的倍率
    public static let doubleTapTargetScale: Double = 2.5
    /// 判定"已放大"的阈值（略大于 1，抵消浮点误差）
    public static let zoomedThreshold: Double = 1.02
    /// 视为"回到 1x"的阈值
    public static let resetScaleThreshold: Double = 1.2

    /// 把缩放倍率夹到 1...6；NaN 回落到 1
    public static func clampScale(_ value: Double, min lower: Double = minScale, max upper: Double = maxScale) -> Double {
        guard value.isFinite else { return lower }
        let lo = Swift.min(lower, upper)
        let hi = Swift.max(lower, upper)
        return Swift.min(Swift.max(value, lo), hi)
    }

    /// 捏合过程中的新倍率：`起手倍率 × 手势倍率`，再夹取
    public static func magnifiedScale(committed: Double, magnification: Double) -> Double {
        guard magnification.isFinite else { return clampScale(committed) }
        return clampScale(clampScale(committed) * magnification)
    }

    /// 双击：已经放大 → 回到 1x；否则放大到 `target`
    public static func doubleTapScale(current: Double, target: Double = doubleTapTargetScale) -> Double {
        let cur = clampScale(current)
        if cur > resetScaleThreshold { return minScale }
        return clampScale(target)
    }

    /// 缩放百分比（用于顶部显示的 "150%"）
    public static func zoomPercent(_ scale: Double) -> Int {
        guard scale.isFinite else { return 100 }
        return max(0, Int((clampScale(scale) * 100).rounded()))
    }

    /// 等比适应（aspect-fit）后的显示尺寸
    public static func fittedSize(imageWidth: Double,
                                  imageHeight: Double,
                                  containerWidth: Double,
                                  containerHeight: Double) -> ReaderSize {
        guard imageWidth > 0, imageHeight > 0, containerWidth > 0, containerHeight > 0,
              imageWidth.isFinite, imageHeight.isFinite,
              containerWidth.isFinite, containerHeight.isFinite else {
            return ReaderSize(width: 0, height: 0)
        }
        let ratio = min(containerWidth / imageWidth, containerHeight / imageHeight)
        return ReaderSize(width: imageWidth * ratio, height: imageHeight * ratio)
    }

    /// 放大后允许的最大平移量（半个"超出视口"的宽高）
    public static func maxOffset(scale: Double,
                                 contentWidth: Double,
                                 contentHeight: Double,
                                 viewportWidth: Double,
                                 viewportHeight: Double) -> ReaderOffset {
        let s = clampScale(scale)
        guard s > 1, contentWidth.isFinite, contentHeight.isFinite,
              viewportWidth.isFinite, viewportHeight.isFinite,
              contentWidth > 0, contentHeight > 0 else {
            return ReaderOffset(x: 0, y: 0)
        }
        let scaledW = contentWidth * s
        let scaledH = contentHeight * s
        return ReaderOffset(x: max(0, (scaledW - max(0, viewportWidth)) / 2),
                            y: max(0, (scaledH - max(0, viewportHeight)) / 2))
    }

    /// 把平移量夹到合法范围（没放大时强制归零；NaN 归零）
    public static func clampedOffset(x: Double,
                                     y: Double,
                                     scale: Double,
                                     contentWidth: Double,
                                     contentHeight: Double,
                                     viewportWidth: Double,
                                     viewportHeight: Double) -> ReaderOffset {
        let limit = maxOffset(scale: scale,
                              contentWidth: contentWidth,
                              contentHeight: contentHeight,
                              viewportWidth: viewportWidth,
                              viewportHeight: viewportHeight)
        let sx = x.isFinite ? x : 0
        let sy = y.isFinite ? y : 0
        return ReaderOffset(x: min(max(sx, -limit.x), limit.x),
                            y: min(max(sy, -limit.y), limit.y))
    }

    // MARK: - 翻页（未放大时横滑切图）

    /// 相邻页索引；越界返回 nil（**不循环**：第一张再往前就是没有了）
    public static func pagerStep(index: Int, delta: Int, count: Int) -> Int? {
        guard count > 0, delta != 0 else { return nil }
        let next = index + delta
        guard next >= 0, next < count else { return nil }
        return next
    }

    /// 松手时是否翻页：返回 -1（上一张）/ 0（不翻）/ +1（下一张）
    ///
    ///  - 放大状态（scale > 1.02）只拖图片，绝不翻页
    ///  - 横向位移不到阈值不翻页
    ///  - 已经到头/到尾不翻页（不越界、不循环）
    public static func pageFlipTarget(translationX: Double,
                                      scale: Double,
                                      index: Int,
                                      count: Int,
                                      threshold: Double = 60) -> Int {
        guard translationX.isFinite, threshold > 0, count > 1 else { return 0 }
        if clampScale(scale) > zoomedThreshold { return 0 }
        guard abs(translationX) >= threshold else { return 0 }
        // 手指往左滑（负数）→ 看下一张
        let delta = translationX < 0 ? 1 : -1
        return pagerStep(index: index, delta: delta, count: count) == nil ? 0 : delta
    }

    /// 拖动过程中图片跟随手指的横向位移。
    ///
    ///  - 放大：不走翻页预览（返回 0，由平移逻辑接管）
    ///  - 边界（第一张往右拖 / 最后一张往左拖）：只跟 25%（橡皮筋），提示"到头了"
    public static func pageDragPreview(translationX: Double,
                                       index: Int,
                                       count: Int,
                                       zoomed: Bool) -> Double {
        guard translationX.isFinite, !zoomed, count > 1 else { return 0 }
        let delta = translationX < 0 ? 1 : -1
        if pagerStep(index: index, delta: delta, count: count) == nil {
            return translationX * 0.25
        }
        return translationX
    }
}
