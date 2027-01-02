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

    // MARK: - 长图阅读锚点（1.3.0）

    /// 文本锚点长度（正文前 16 字）
    public static let textAnchorLength: Int = 16
    /// 图片锚点前缀
    public static let imageAnchorPrefix: String = "img:"
    /// 视频锚点前缀
    public static let videoAnchorPrefix: String = "video:"

    /// 折叠空白：把任意连续空白（含换行、制表、全角空格）压成一个半角空格，并去掉首尾空白。
    public static func collapseWhitespace(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        var pendingSpace = false
        for ch in raw {
            if ch.isWhitespace {
                pendingSpace = true
                continue
            }
            if pendingSpace && !out.isEmpty { out.append(" ") }
            pendingSpace = false
            out.append(ch)
        }
        return out
    }

    /// 规范化媒体 URL（用于锚点比较）：
    ///  - 去掉 `#fragment`（同一张图带不同锚点仍是同一张）
    ///  - 折叠空白并去首尾空白
    ///  - **不做百分号解码**，保留原有 `%XX`（避免"编码一次/解码一次"导致锚点对不上）
    ///  - 保留查询串（同一路径不同 `?v=` 视为不同资源）
    public static func normalizeAnchorURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        s = collapseWhitespace(s)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 媒体锚点：`img:<规范化 URL>` / `video:<规范化 URL>`；URL 为空返回空串（= 不记锚点）
    public static func mediaAnchor(kind: String, url: String) -> String {
        let normalized = normalizeAnchorURL(url)
        guard !normalized.isEmpty else { return "" }
        let prefix: String
        switch kind.lowercased() {
        case "img", "image", "photo": prefix = imageAnchorPrefix
        case "video", "movie": prefix = videoAnchorPrefix
        default: prefix = kind.lowercased() + ":"
        }
        return prefix + normalized
    }

    /// 文本锚点：折叠空白后取前 16 个字符；空文本返回空串
    public static func textAnchor(_ text: String) -> String {
        let collapsed = collapseWhitespace(text)
        guard !collapsed.isEmpty else { return "" }
        return String(collapsed.prefix(textAnchorLength))
    }

    /// 某个内容块的锚点（图片 / 视频 → 媒体锚点；段落 / 小标题 → 文本前 16 字）
    public static func anchor(for block: ContentBlock) -> String {
        switch block {
        case .image(let url, _):
            return mediaAnchor(kind: "img", url: url)
        case .video(let url, _):
            return mediaAnchor(kind: "video", url: url)
        case .paragraph(let text):
            return textAnchor(text)
        case .heading(let text, _):
            return textAnchor(text)
        }
    }

    /// 第 `index` 块的锚点；越界返回空串
    public static func anchor(forBlockAt index: Int, blocks: [ContentBlock]) -> String {
        guard blocks.indices.contains(index) else { return "" }
        return anchor(for: blocks[index])
    }

    /// 找锚点对应的块下标。
    ///
    /// 长图里同一张图 / 同一段文字可能重复出现（"重复取最近"）：
    /// 有旧位置时取离旧位置最近的那一块（距离相同取更靠前的），没有旧位置时取第一块。
    public static func blockIndex(matchingAnchor anchor: String,
                                  blocks: [ContentBlock],
                                  nearestTo hint: Int? = nil) -> Int? {
        let target = anchor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !blocks.isEmpty else { return nil }
        var matches: [Int] = []
        for (i, b) in blocks.enumerated() where ReaderMath.anchor(for: b) == target {
            matches.append(i)
        }
        guard !matches.isEmpty else { return nil }
        guard let hint, hint >= 0 else { return matches[0] }
        var best = matches[0]
        var bestDistance = abs(best - hint)
        for m in matches.dropFirst() {
            let d = abs(m - hint)
            if d < bestDistance { best = m; bestDistance = d }
        }
        return best
    }

    /// 把块下标夹到合法范围（越界夹取，空内容返回 0）
    public static func clampBlock(_ block: Int, blockCount: Int) -> Int {
        guard blockCount > 0 else { return 0 }
        return Swift.min(Swift.max(block, 0), blockCount - 1)
    }

    /// 把块内偏移夹到 -0.5...0.5（NaN / 无穷归零）
    public static func clampAnchorOffset(_ offset: Double) -> Double {
        guard offset.isFinite else { return 0 }
        return Swift.min(Swift.max(offset, -0.5), 0.5)
    }

    /// 恢复阅读位置：**优先锚点**，失配时退回旧的 `index/offset` 并夹取。
    ///
    /// 返回 `nil` 表示"没有可恢复的位置"（锚点失配且没有旧位置）。
    public static func restoreWithAnchor(position: ReadingPosition?,
                                         anchor: String,
                                         blocks: [ContentBlock]) -> ReadingAnchor? {
        guard !blocks.isEmpty else { return nil }
        let hint = position.map { $0.block }
        let offset = clampAnchorOffset(position?.offset ?? 0)
        if let idx = blockIndex(matchingAnchor: anchor, blocks: blocks, nearestTo: hint) {
            return ReadingAnchor(block: idx, offset: offset)
        }
        guard let position else { return nil }
        return ReadingAnchor(block: clampBlock(position.block, blockCount: blocks.count),
                             offset: offset)
    }

    // MARK: - 阅读进度百分比（1.3.0）

    /// 阅读进度百分比（0...100）：按"块序号 + 块内偏移"估算当前读到整篇的哪个位置。
    ///
    ///  - 第 0 块居中 → `0.5 / 块数`（短篇不会一进来就 100%）
    ///  - 最后一块居中偏下 → 100%
    ///  - 没有内容 → 0
    public static func readingPercent(block: Int, offset: Double, blockCount: Int) -> Int {
        guard blockCount > 0 else { return 0 }
        let b = Double(clampBlock(block, blockCount: blockCount))
        let fraction = (b + 0.5 + clampAnchorOffset(offset)) / Double(blockCount)
        let clamped = Swift.min(Swift.max(fraction, 0), 1)
        return Int((clamped * 100).rounded())
    }
}
