import Foundation
import SwiftUI

/// 播放进度。按**视频 URL** 存（URL 唯一且稳定，比 post id 更可靠）。
///
/// 直译自安卓版 `PlayProgressEntity`（Room 实体）。
/// iOS 端用 **UserDefaults + JSON** 存，不用 SwiftData / Core Data：
///  - 零依赖、零 schema 迁移、十几行代码；
///  - 数据量极小（几百条），JSON 足够；
///  - 键是视频 URL，直接用字典存，不用建表。
///
/// 1.3.0 起新增的可选字段（全部带默认值 + `decodeIfPresent`，**旧 JSON 照常能读**）：
///  - `maxPositionMs`：历史最大播放位置（只升不降，用于「看到 mm:ss」）
///  - `finishedNaturally`：是否**自然播完**（不再用 95% 阈值直接判定）
///  - `postUrl` / `postTitle` / `author` / `date`：来源帖子元数据（首页「继续观看」展示）
///  - `videoIndex` / `videoTotal`：同帖多视频时的序号（0-based）与总数
public struct PlayProgress: Codable, Hashable {
    /// 视频直链（主键）
    public var url: String
    /// 已播放到（毫秒）
    public var positionMs: Int64
    /// 视频总时长（毫秒）
    public var durationMs: Int64
    /// 最后播放时间戳（毫秒）
    public var updatedAt: Int64
    /// 历史最大播放位置（毫秒，只升不降）
    public var maxPositionMs: Int64
    /// 是否自然播完（1.3.0：`finished` 只看这个字段）
    public var finishedNaturally: Bool
    /// 来源帖子页地址
    public var postUrl: String
    /// 来源帖子标题
    public var postTitle: String
    /// 作者
    public var author: String
    /// 日期（YYYY-MM-DD）
    public var date: String
    /// 同帖多视频：第几个（0-based，未知为 0）
    public var videoIndex: Int
    /// 同帖多视频：一共几个（未知为 0）
    public var videoTotal: Int

    /// 兼容旧 3 参调用：新字段全部有默认值。
    ///
    /// - `maxPositionMs` 传 0 / 不传时按 `positionMs` 记（`maxPositionMs` 永远不会小于 `positionMs`）；
    /// - `finishedNaturally` 默认 false。
    public init(url: String,
                positionMs: Int64,
                durationMs: Int64,
                updatedAt: Int64 = 0,
                maxPositionMs: Int64 = 0,
                finishedNaturally: Bool = false,
                postUrl: String = "",
                postTitle: String = "",
                author: String = "",
                date: String = "",
                videoIndex: Int = 0,
                videoTotal: Int = 0) {
        self.url = url
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.updatedAt = updatedAt
        self.maxPositionMs = PlayProgressRules.mergedMaxPosition(old: maxPositionMs, new: positionMs)
        self.finishedNaturally = finishedNaturally
        self.postUrl = postUrl
        self.postTitle = postTitle
        self.author = author
        self.date = date
        self.videoIndex = max(videoIndex, 0)
        self.videoTotal = max(videoTotal, 0)
    }

    private enum CodingKeys: String, CodingKey {
        case url, positionMs, durationMs, updatedAt
        case maxPositionMs, finishedNaturally
        case postUrl, postTitle, author, date
        case videoIndex, videoTotal
    }

    /// 旧 JSON 兼容解码：
    ///  - 缺 `maxPositionMs` → 用 `positionMs`；
    ///  - 缺 `finishedNaturally` → 按 1.1.x 旧语义推断（`durationMs > 0 && positionMs >= 95%`）；
    ///  - 其余新字段缺失 → 默认值（空串 / 0）。
    public init(from decoder: Decoder) throws {
        let f = try decoder.container(keyedBy: CodingKeys.self)
        let url = try f.decodeIfPresent(String.self, forKey: .url) ?? ""
        let positionMs = try f.decodeIfPresent(Int64.self, forKey: .positionMs) ?? 0
        let durationMs = try f.decodeIfPresent(Int64.self, forKey: .durationMs) ?? 0
        let updatedAt = try f.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
        let storedMax = try f.decodeIfPresent(Int64.self, forKey: .maxPositionMs)
        let finished = try f.decodeIfPresent(Bool.self, forKey: .finishedNaturally)

        self.url = url
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.updatedAt = updatedAt
        self.maxPositionMs = PlayProgressRules.mergedMaxPosition(old: storedMax ?? positionMs, new: positionMs)
        self.finishedNaturally = finished
            ?? PlayProgressRules.inferredFinishedNaturally(positionMs: positionMs, durationMs: durationMs)
        self.postUrl = try f.decodeIfPresent(String.self, forKey: .postUrl) ?? ""
        self.postTitle = try f.decodeIfPresent(String.self, forKey: .postTitle) ?? ""
        self.author = try f.decodeIfPresent(String.self, forKey: .author) ?? ""
        self.date = try f.decodeIfPresent(String.self, forKey: .date) ?? ""
        self.videoIndex = max(try f.decodeIfPresent(Int.self, forKey: .videoIndex) ?? 0, 0)
        self.videoTotal = max(try f.decodeIfPresent(Int.self, forKey: .videoTotal) ?? 0, 0)
    }

    /// 是否看完（1.3.0 起只看 `finishedNaturally`，不再用 95% 阈值）
    public var finished: Bool { finishedNaturally }

    /// 应该恢复的进度（看完则为 0）
    public var resumePosition: Int64 { finished ? 0 : positionMs }

    /// 观看百分比（0...100）；时长未知返回 nil
    public var watchedPercent: Int? {
        PlayProgressRules.watchedPercent(positionMs: positionMs, durationMs: durationMs)
    }

    /// 最大进度百分比（0...100）；时长未知返回 nil
    public var maxWatchedPercent: Int? {
        PlayProgressRules.watchedPercent(positionMs: maxPositionMs, durationMs: durationMs)
    }
}

/// 进度存储器（UserDefaults + JSON）。
///
/// 线程安全：内部用一把锁，读写都是同步的。
@MainActor
public final class PlayProgressStore: ObservableObject {

    public static let shared = PlayProgressStore()

    /// 每次本地修改（保存 / 单条删除 / 清空）+1。
    ///
    /// 原来这个类没有任何 `@Published`，`clear()` 之后观察它的视图（首页「继续观看」）
    /// 不会自动刷新；加一个版本号让视图可以 `@ObservedObject PlayProgressStore.shared`
    /// 并在 `revision` 变化时重新读 `recent(limit:)`。
    @Published public private(set) var revision: Int = 0

    private let defaults: UserDefaults
    /// 无痕判断（默认实时读 `AppSettings.shared.incognito`，测试可注入）。
    /// 无痕时**不写**任何进度（读取侧仍由 `PlayerViewModel` / 首页自己判断，双重保险）。
    private let incognitoProvider: @MainActor () -> Bool
    private let key = "haijiao.play_progress.v1"
    private var cache: [String: PlayProgress] = [:]

    public init(defaults: UserDefaults = .standard,
                incognitoProvider: (@MainActor () -> Bool)? = nil) {
        self.defaults = defaults
        self.incognitoProvider = incognitoProvider ?? { AppSettings.shared.incognito }
        self.cache = load()
    }

    /// 当前是否无痕（实时读设置，不缓存）
    public var isIncognito: Bool { incognitoProvider() }

    private func load() -> [String: PlayProgress] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        let arr = (try? JSONDecoder().decode([PlayProgress].self, from: data)) ?? []
        var dict: [String: PlayProgress] = [:]
        for p in arr { dict[p.url] = p }
        return dict
    }

    private func persist() {
        let arr = cache.values.sorted { $0.updatedAt > $1.updatedAt }
        if let data = try? JSONEncoder().encode(arr) {
            defaults.set(data, forKey: key)
        }
    }

    public func progress(for url: String) -> PlayProgress? {
        cache[url]
    }

    /// 要恢复的位置（看完则为 0）
    public func resumePosition(for url: String) -> Int64 {
        cache[url]?.resumePosition ?? 0
    }

    /// 保存进度。
    ///
    /// 1.3.0 起参数扩展为：
    /// `save(url:positionMs:durationMs:maxPositionMs:finishedNaturally:postUrl:postTitle:author:date:videoIndex:videoTotal:)`
    ///
    /// 兼容细节（保证旧调用 / 组 B 的增量写入都不会丢信息）：
    ///  - `maxPositionMs` 传 `nil`（或 0）→ 取 `max(旧值, positionMs)`，**只升不降**；
    ///  - `finishedNaturally` 传 `nil` → 保留旧值（新记录默认 false）；
    ///  - `postUrl` / `postTitle` / `author` / `date` 传空串 → 保留旧值；
    ///  - `videoIndex` / `videoTotal` 传 0 → 保留旧值；
    ///  - 无痕模式（`incognito`）不写任何数据。
    public func save(url: String,
                     positionMs: Int64,
                     durationMs: Int64,
                     maxPositionMs: Int64? = nil,
                     finishedNaturally: Bool? = nil,
                     postUrl: String = "",
                     postTitle: String = "",
                     author: String = "",
                     date: String = "",
                     videoIndex: Int = 0,
                     videoTotal: Int = 0) {
        guard !url.isEmpty, durationMs > 0, positionMs > 0 else { return }
        if isIncognito { return }

        let old = cache[url]
        let newMax = PlayProgressRules.mergedMaxPosition(old: old?.maxPositionMs ?? 0,
                                                         new: max(maxPositionMs ?? 0, positionMs))
        let finished = finishedNaturally ?? (old?.finishedNaturally ?? false)
        let updated = PlayProgress(
            url: url,
            positionMs: positionMs,
            durationMs: durationMs,
            updatedAt: Int64(Date().timeIntervalSince1970 * 1000),
            maxPositionMs: newMax,
            finishedNaturally: finished,
            postUrl: postUrl.isEmpty ? (old?.postUrl ?? "") : postUrl,
            postTitle: postTitle.isEmpty ? (old?.postTitle ?? "") : postTitle,
            author: author.isEmpty ? (old?.author ?? "") : author,
            date: date.isEmpty ? (old?.date ?? "") : date,
            videoIndex: videoIndex > 0 ? videoIndex : (old?.videoIndex ?? 0),
            videoTotal: videoTotal > 0 ? videoTotal : (old?.videoTotal ?? 0)
        )
        cache[url] = updated
        persist()
        touch()
    }

    /// 删除**单个 URL** 的播放进度。
    ///
    /// 观看历史里长按删除一条视频记录时调用（`LibraryStore.deleteVideoRecord`），
    /// 只影响这一条，不会动其它视频。
    public func clear(url: String) {
        let key = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        var removed = cache.removeValue(forKey: key) != nil
        if key != url, cache.removeValue(forKey: url) != nil { removed = true }
        guard removed else { return }
        persist()
        touch()
    }

    /// 批量删除（首页历史多选删除用）。返回**实际删掉的条数**。
    @discardableResult
    public func clear(urls: [String]) -> Int {
        var removed = 0
        for raw in urls {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            if cache.removeValue(forKey: key) != nil { removed += 1 }
            if key != raw, cache.removeValue(forKey: raw) != nil { removed += 1 }
        }
        guard removed > 0 else { return 0 }
        persist()
        touch()
        return removed
    }

    public func clearAll() {
        cache.removeAll()
        defaults.removeObject(forKey: key)
        touch()
    }

    private func touch() { revision &+= 1 }

    /// 最近播放（按时间倒序）
    public func recent(limit: Int = 50) -> [PlayProgress] {
        Array(cache.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(max(limit, 0)))
    }
}

/// App 设置（服务器地址 / 上次选中的作者 / 倍速 / 隐私 / 阅读）。
///
/// 直译自安卓版 `SettingsStore`（DataStore）。1.1.0 起新增：
///  - 隐私：无痕模式 `incognito`、屏幕保护 `protectScreen`
///  - 播放：长按临时倍速 `holdSpeed`、自动旋转 `autoRotate`
///  - 阅读：字号 `readerSize`、行距 `readerSpacing`、纸张 `readerPaper`
///
/// 1.3.0 起新增：
///  - `allowPublicHttp`：允许非内网明文 http 服务器地址（默认 false）
///  - `seekSecondsPerScreen`：全屏手势快进灵敏度（30 / 90 / 180 秒，默认 90）
///
/// 全部走 UserDefaults，`didSet` 写、`init` 读；越界值会被自动夹回合法范围。
@MainActor
public final class AppSettings: ObservableObject {

    public static let shared = AppSettings()

    /// 快进灵敏度的三个合法档位（秒）
    public static let seekOptions: [Int] = [30, 90, 180]
    /// 快进灵敏度默认值（秒）
    public static let defaultSeekSeconds = 90

    private let defaults: UserDefaults

    @Published public var serverURL: String {
        didSet { defaults.set(serverURL, forKey: Keys.server) }
    }
    /// 上次选的作者（空串 = 全部）
    @Published public var lastAuthor: String {
        didSet { defaults.set(lastAuthor, forKey: Keys.author) }
    }
    /// 记住的倍速
    @Published public var playSpeed: Double {
        didSet { defaults.set(playSpeed, forKey: Keys.speed) }
    }

    // MARK: - 隐私

    /// 无痕模式：不记阅读历史 / 阅读次数 / 阅读位置 / 观看次数 / 每次观看进度，
    /// 也不记录和恢复播放进度。收藏不受影响。
    @Published public var incognito: Bool {
        didSet { defaults.set(incognito, forKey: Keys.incognito) }
    }

    /// 屏幕保护：App 不在前台时用不透明遮罩盖住内容（最近任务保护）。
    @Published public var protectScreen: Bool {
        didSet { defaults.set(protectScreen, forKey: Keys.protectScreen) }
    }

    // MARK: - 网络（1.3.0）

    /// 允许非内网明文 http 服务器地址（默认 false）。
    ///
    /// 关闭时：`http://` 只允许内网 / 本机主机（见 `LanHostPolicy`），`https://` 一律允许。
    /// 打开时：公网 `http://` 也放行（`APIClient.normalizeServerURLStrict` / `urlError` 用）。
    @Published public var allowPublicHttp: Bool {
        didSet { defaults.set(allowPublicHttp, forKey: Keys.allowPublicHttp) }
    }

    // MARK: - 播放

    /// 长按屏幕时的临时倍速（1...4，默认 2.0）
    @Published public var holdSpeed: Double {
        didSet {
            let clamped = AppSettings.clampDouble(holdSpeed, min: 1, max: 4, fallback: 2.0)
            if clamped != holdSpeed { holdSpeed = clamped }
            defaults.set(holdSpeed, forKey: Keys.holdSpeed)
        }
    }

    /// 自动旋转：true 时播放器不主动锁方向
    @Published public var autoRotate: Bool {
        didSet { defaults.set(autoRotate, forKey: Keys.autoRotate) }
    }

    /// 全屏手势快进灵敏度：划满一屏跳多少秒（只允许 30 / 90 / 180，默认 90）
    @Published public var seekSecondsPerScreen: Int {
        didSet {
            let clamped = AppSettings.clampSeekSeconds(seekSecondsPerScreen)
            if clamped != seekSecondsPerScreen { seekSecondsPerScreen = clamped }
            defaults.set(seekSecondsPerScreen, forKey: Keys.seekSeconds)
        }
    }

    // MARK: - 阅读

    /// 正文字号（13...26，默认 17）
    @Published public var readerSize: Double {
        didSet {
            let clamped = AppSettings.clampDouble(readerSize, min: 13, max: 26, fallback: 17)
            if clamped != readerSize { readerSize = clamped }
            defaults.set(readerSize, forKey: Keys.readerSize)
        }
    }

    /// 正文行距倍数（1.2...2.2，默认 1.6）
    @Published public var readerSpacing: Double {
        didSet {
            let clamped = AppSettings.clampDouble(readerSpacing, min: 1.2, max: 2.2, fallback: 1.6)
            if clamped != readerSpacing { readerSpacing = clamped }
            defaults.set(readerSpacing, forKey: Keys.readerSpacing)
        }
    }

    /// 阅读纸张：0 跟随系统 / 1 暖纸 / 2 夜间（默认 0）
    @Published public var readerPaper: Int {
        didSet {
            if !(0...2).contains(readerPaper) { readerPaper = 0 }
            defaults.set(readerPaper, forKey: Keys.readerPaper)
        }
    }

    private enum Keys {
        static let server = "haijiao.server_url"
        static let author = "haijiao.last_author"
        static let speed = "haijiao.play_speed"
        static let incognito = "haijiao.incognito"
        static let protectScreen = "haijiao.protect_screen"
        static let allowPublicHttp = "haijiao.allow_public_http"
        static let holdSpeed = "haijiao.hold_speed"
        static let autoRotate = "haijiao.auto_rotate"
        static let seekSeconds = "haijiao.seek_seconds_per_screen"
        static let readerSize = "haijiao.reader_size"
        static let readerSpacing = "haijiao.reader_spacing"
        static let readerPaper = "haijiao.reader_paper"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.serverURL = defaults.string(forKey: Keys.server) ?? DefaultServerURL
        self.lastAuthor = defaults.string(forKey: Keys.author) ?? ""
        let sp = defaults.object(forKey: Keys.speed) as? Double
        self.playSpeed = sp ?? 1.0

        self.incognito = defaults.object(forKey: Keys.incognito) as? Bool ?? false
        self.protectScreen = defaults.object(forKey: Keys.protectScreen) as? Bool ?? false
        self.allowPublicHttp = defaults.object(forKey: Keys.allowPublicHttp) as? Bool ?? false

        let held = defaults.object(forKey: Keys.holdSpeed) as? Double
        self.holdSpeed = AppSettings.clampDouble(held ?? 2.0, min: 1, max: 4, fallback: 2.0)
        self.autoRotate = defaults.object(forKey: Keys.autoRotate) as? Bool ?? false
        let seek = defaults.object(forKey: Keys.seekSeconds) as? Int
        self.seekSecondsPerScreen = AppSettings.clampSeekSeconds(seek ?? AppSettings.defaultSeekSeconds)

        let size = defaults.object(forKey: Keys.readerSize) as? Double
        self.readerSize = AppSettings.clampDouble(size ?? 17, min: 13, max: 26, fallback: 17)
        let spacing = defaults.object(forKey: Keys.readerSpacing) as? Double
        self.readerSpacing = AppSettings.clampDouble(spacing ?? 1.6, min: 1.2, max: 2.2, fallback: 1.6)
        let paper = defaults.object(forKey: Keys.readerPaper) as? Int
        self.readerPaper = (0...2).contains(paper ?? 0) ? (paper ?? 0) : 0
    }

    /// 夹到合法范围；NaN / 无穷等异常值用默认值兜底
    private static func clampDouble(_ value: Double, min lower: Double, max upper: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return Swift.min(Swift.max(value, lower), upper)
    }

    /// 快进灵敏度只允许 30 / 90 / 180，其它值一律回落 90
    public static func clampSeekSeconds(_ value: Int) -> Int {
        seekOptions.contains(value) ? value : defaultSeekSeconds
    }

    /// 保存服务器地址（自动补协议和尾部斜杠）
    public func setServerURL(_ raw: String) {
        serverURL = APIClient.normalizeServerURL(raw)
    }

    /// 严格校验后保存服务器地址。
    ///
    /// - Returns: 校验通过并保存返回 `true`；校验失败**不改动**当前配置，返回 `false`
    ///   （错误文案用 `APIClient.urlError(_:allowPublicHttp:)` 取）。
    @discardableResult
    public func setServerURLStrict(_ raw: String) -> Bool {
        guard let normalized = APIClient.normalizeServerURLStrict(raw, allowPublicHttp: allowPublicHttp) else {
            return false
        }
        serverURL = normalized
        return true
    }
}
