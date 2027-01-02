import Foundation

/// 图片宽高比 / 占位 / 降采样 / 解码成本的**纯逻辑**（只依赖 Foundation，可在 Linux 上跑单测）。
///
/// 视图层（`RemoteImage` / `PostDetailView` / `ImageViewerView`）只做两件事：
///  1. 用 `ImageAspectRules` 算"占位高度 / 降采样目标像素 / 解码后字节成本"；
///  2. 用 `ImageAspectStore` 记住"这张图上次解码出来的宽高比"，下次进详情页直接按比例占位，
///     避免长图列表先撑成 4:3 再跳一下。
public enum ImageAspectRules {

    /// 未知比例时的估算值（4:3 → 宽 ÷ 高 ≈ 1.333）
    public static let defaultRatio: Double = 4.0 / 3.0
    /// 合理比例范围（极端值当脏数据丢掉）
    public static let ratioRange: ClosedRange<Double> = 0.2...5.0
    /// 最多记多少条（LRU 上限）
    public static let maxStoredAspects: Int = 300
    /// 正文图片默认降采样上限（长边像素）
    public static let detailMaxPixel: Int = 1600
    /// 查看器（可放大到 6x）降采样上限
    public static let viewerMaxPixel: Int = 2048
    /// 任何情况下的硬上限（避免一张超大图把内存吃光）
    public static let maxPixelCap: Int = 3072

    // MARK: - 宽高比

    /// 由像素宽高算宽高比（宽 ÷ 高）；非法值返回 nil
    public static func aspectRatio(width: Double, height: Double) -> Double? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let ratio = width / height
        guard ratio.isFinite, ratioRange.contains(ratio) else { return nil }
        return ratio
    }

    /// 由整数像素宽高算宽高比（标签与 `Double` 版区分开，避免整数字面量重载歧义）
    public static func aspectRatio(pixelWidth: Int, pixelHeight: Int) -> Double? {
        aspectRatio(width: Double(pixelWidth), height: Double(pixelHeight))
    }

    /// 把任意比例夹到合理范围；nil / NaN 返回 nil
    public static func sanitizeRatio(_ ratio: Double?) -> Double? {
        guard let ratio, ratio.isFinite, ratio > 0 else { return nil }
        return min(max(ratio, ratioRange.lowerBound), ratioRange.upperBound)
    }

    /// 占位用的比例：已知就用已知的，未知按 4:3 估算
    public static func placeholderRatio(_ stored: Double?) -> Double {
        sanitizeRatio(stored) ?? defaultRatio
    }

    /// 按已知比例算占位高度（宽度 = 容器宽度）
    public static func placeholderHeight(forWidth width: Double, ratio: Double) -> Double {
        guard width.isFinite, width > 0 else { return 0 }
        let r = placeholderRatio(ratio)
        return width / r
    }

    // MARK: - 降采样（ImageIO 用）

    /// 按显示像素算降采样目标：`显示宽度(pt) × 屏幕倍率`，封顶 `cap`
    public static func maxPixelTarget(displayWidth: Double, scale: Double, cap: Int = detailMaxPixel) -> Int {
        let safeCap = min(max(cap, 1), maxPixelCap)
        guard displayWidth.isFinite, scale.isFinite, displayWidth > 0, scale > 0 else { return safeCap }
        let pixels = (displayWidth * scale).rounded()
        guard pixels.isFinite, pixels >= 1 else { return safeCap }
        return min(safeCap, Int(pixels))
    }

    /// 降采样后的目标尺寸（保持比例、长边 ≤ `maxPixel`、**不放大**）
    public static func downsampleTarget(sourceWidth: Int, sourceHeight: Int, maxPixel: Int) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else { return (0, 0) }
        let cap = min(max(maxPixel, 1), maxPixelCap)
        let longSide = max(sourceWidth, sourceHeight)
        guard longSide > cap else { return (sourceWidth, sourceHeight) }
        let factor = Double(cap) / Double(longSide)
        let w = max(1, Int((Double(sourceWidth) * factor).rounded()))
        let h = max(1, Int((Double(sourceHeight) * factor).rounded()))
        return (w, h)
    }

    /// 解码后字节成本估算（RGBA 每像素 4 字节）—— 作为 `NSCache` 的 cost
    public static func decodedCost(width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return 0 }
        return width * height * 4
    }

    /// 解码后字节成本（按图片尺寸 × scale 的像素数）
    public static func decodedCost(pointWidth: Double, pointHeight: Double, scale: Double) -> Int {
        guard pointWidth.isFinite, pointHeight.isFinite, scale.isFinite,
              pointWidth > 0, pointHeight > 0, scale > 0 else { return 0 }
        return decodedCost(width: Int((pointWidth * scale).rounded()),
                           height: Int((pointHeight * scale).rounded()))
    }

    // MARK: - LRU

    /// 把 `key` 插到 LRU 队尾（最近使用），超出 `limit` 时从队首淘汰最旧的。
    ///
    /// 返回新的顺序数组（队尾 = 最近使用）。
    public static func lruOrder(_ order: [String], inserting key: String, limit: Int) -> [String] {
        let cap = max(limit, 1)
        var out = order.filter { $0 != key }
        out.append(key)
        if out.count > cap {
            out.removeFirst(out.count - cap)
        }
        return out
    }

    /// 由顺序数组得到"应该保留的 key 集合"
    public static func keptKeys(_ order: [String], limit: Int) -> Set<String> {
        let cap = max(limit, 1)
        return Set(order.suffix(cap))
    }

    // MARK: - 缓存键

    /// 宽高比缓存用的键：去首尾空白、去 `#fragment`（同一张图带不同锚点仍算同一张）
    public static func key(for url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        return s
    }
}

/// 图片宽高比缓存：`UserDefaults` 键 `image_aspects`，**LRU 上限 300**，无痕不写。
///
/// 只存"宽 ÷ 高"这个 Double，不存图；设置页"清除图片缓存"会调用 `clear()`。
public final class ImageAspectStore {

    public static let shared = ImageAspectStore()
    /// `UserDefaults` 键
    public static let defaultsKey: String = "image_aspects"
    /// LRU 上限
    public static let limit: Int = ImageAspectRules.maxStoredAspects

    /// 无痕判定兜底（默认 nil = 只看显式传入的 `incognito:`）。
    ///
    /// **单测注入点**：单测把它设成 `{ true }` 模拟无痕，设回 `nil` 复位。
    /// App 侧**不注入** `{ AppSettings.shared.incognito }` —— 这个闭包类型是 nonisolated 的
    /// `() -> Bool`，捕获 `@MainActor` 的 `AppSettings` 会触发并发隔离诊断；
    /// App 侧所有调用点（`RemoteImageLoader.load` / `RemoteImageLoader.prefetch` /
    /// `PostDetailView.placeholderRatio`）都**显式**传了无痕标记。
    public static var incognitoResolver: (() -> Bool)?

    private struct Payload: Codable {
        var order: [String]
        var ratios: [String: Double]
    }

    private let defaults: UserDefaults
    private let key: String
    private let limit: Int
    private let lock = NSLock()
    private var ratios: [String: Double] = [:]
    /// 队尾 = 最近使用
    private var order: [String] = []
    private var loaded = false

    public init(defaults: UserDefaults = .standard,
                key: String = ImageAspectStore.defaultsKey,
                limit: Int = ImageAspectStore.limit) {
        self.defaults = defaults
        self.key = key
        self.limit = max(limit, 1)
    }

    // MARK: - 读

    /// 上次解码出来的宽高比（宽 ÷ 高）。没有记录 / 非法 / 无痕 → nil
    public func aspectRatio(for url: String) -> Double? {
        let k = ImageAspectRules.key(for: url)
        guard !k.isEmpty else { return nil }
        if isIncognito(false) { return nil }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        guard let raw = ratios[k] else { return nil }
        return ImageAspectRules.sanitizeRatio(raw)
    }

    /// 当前记录条数（测试 / 诊断用）
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        return ratios.count
    }

    /// 当前 LRU 顺序（队尾最近使用；测试用）
    public var lruKeys: [String] {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        return order
    }

    // MARK: - 写

    /// 记录一张图的宽高比（由像素宽高算）。非法尺寸 / 空 URL / 无痕 → 不写。
    public func record(url: String, width: Double, height: Double, incognito: Bool = false) {
        guard let ratio = ImageAspectRules.aspectRatio(width: width, height: height) else { return }
        record(url: url, ratio: ratio, incognito: incognito)
    }

    /// 记录一张图的宽高比（像素尺寸版）
    public func record(url: String, pixelWidth: Int, pixelHeight: Int, incognito: Bool = false) {
        guard let ratio = ImageAspectRules.aspectRatio(pixelWidth: pixelWidth, pixelHeight: pixelHeight) else { return }
        record(url: url, ratio: ratio, incognito: incognito)
    }

    /// 记录一张图的宽高比。无痕不写。
    public func record(url: String, ratio: Double, incognito: Bool = false) {
        if isIncognito(incognito) { return }
        let k = ImageAspectRules.key(for: url)
        guard !k.isEmpty, let safe = ImageAspectRules.sanitizeRatio(ratio) else { return }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        // 已经在队尾且值没变 → 什么都不用做（不触发磁盘写）
        if order.last == k, let old = ratios[k], abs(old - safe) < 0.0001 { return }
        ratios[k] = safe
        order = ImageAspectRules.lruOrder(order, inserting: k, limit: limit)
        let kept = ImageAspectRules.keptKeys(order, limit: limit)
        if ratios.count > kept.count {
            ratios = ratios.filter { kept.contains($0.key) }
        }
        persistLocked()
    }

    // MARK: - 清空

    /// 清空全部记录（设置页"清除图片缓存"调用）。
    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        ratios = [:]
        order = []
        loaded = true
        defaults.removeObject(forKey: key)
    }

    // MARK: - 内部

    private func isIncognito(_ explicit: Bool) -> Bool {
        if explicit { return true }
        if let resolver = ImageAspectStore.incognitoResolver, resolver() { return true }
        return false
    }

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = defaults.data(forKey: key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            ratios = [:]
            order = []
            return
        }
        var clean: [String: Double] = [:]
        for (k, v) in payload.ratios {
            if let safe = ImageAspectRules.sanitizeRatio(v) { clean[k] = safe }
        }
        ratios = clean
        // 只保留仍然有值的键；去重后按 limit 截断（队尾 = 最近使用）
        var ordered: [String] = []
        var seen = Set<String>()
        for k in payload.order {
            guard clean[k] != nil, !seen.contains(k) else { continue }
            seen.insert(k)
            ordered.append(k)
        }
        if ordered.count > limit {
            ordered = Array(ordered.suffix(limit))
        }
        order = ordered
        let kept = Set(ordered)
        if ratios.count > kept.count {
            ratios = ratios.filter { kept.contains($0.key) }
        }
    }

    private func persistLocked() {
        let payload = Payload(order: order, ratios: ratios)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        defaults.set(data, forKey: key)
    }
}
