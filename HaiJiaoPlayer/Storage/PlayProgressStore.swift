import Foundation
import SwiftUI

/// 播放进度。按**视频 URL** 存（URL 唯一且稳定，比 post id 更可靠）。
///
/// 直译自安卓版 `PlayProgressEntity`（Room 实体）。
/// iOS 端用 **UserDefaults + JSON** 存，不用 SwiftData / Core Data：
///  - 零依赖、零 schema 迁移、十几行代码；
///  - 数据量极小（几百条），JSON 足够；
///  - 键是视频 URL，直接用字典存，不用建表。
public struct PlayProgress: Codable, Hashable {
    /// 视频直链（主键）
    public var url: String
    /// 已播放到（毫秒）
    public var positionMs: Int64
    /// 视频总时长（毫秒），用来算 95% 阈值
    public var durationMs: Int64
    /// 最后播放时间戳（毫秒）
    public var updatedAt: Int64

    public init(url: String, positionMs: Int64, durationMs: Int64, updatedAt: Int64 = 0) {
        self.url = url
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.updatedAt = updatedAt
    }

    /// 看过 95% 就算看完，下次从头播
    public var finished: Bool {
        durationMs > 0 && positionMs >= Int64(Double(durationMs) * 0.95)
    }

    /// 应该恢复的进度（看完则为 0）
    public var resumePosition: Int64 { finished ? 0 : positionMs }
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
    private let key = "haijiao.play_progress.v1"
    private var cache: [String: PlayProgress] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.cache = load()
    }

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

    public func save(url: String, positionMs: Int64, durationMs: Int64) {
        guard !url.isEmpty, durationMs > 0, positionMs > 0 else { return }
        cache[url] = PlayProgress(url: url, positionMs: positionMs, durationMs: durationMs,
                                  updatedAt: Int64(Date().timeIntervalSince1970 * 1000))
        persist()
        touch()
    }

    /// 删除**单个 URL** 的播放进度。
    ///
    /// 观看历史里长按删除一条视频记录时调用（`LibraryStore.deleteVideoRecord`），
    /// 只影响这一条，不会动其它视频。
    public func clear(url: String) {
        guard !url.isEmpty else { return }
        guard cache.removeValue(forKey: url) != nil else { return }
        persist()
        touch()
    }

    public func clearAll() {
        cache.removeAll()
        defaults.removeObject(forKey: key)
        touch()
    }

    private func touch() { revision &+= 1 }

    /// 最近播放（按时间倒序）
    public func recent(limit: Int = 50) -> [PlayProgress] {
        Array(cache.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit))
    }
}

/// App 设置（服务器地址 / 上次选中的作者 / 倍速 / 隐私 / 阅读）。
///
/// 直译自安卓版 `SettingsStore`（DataStore）。1.1.0 起新增：
///  - 隐私：无痕模式 `incognito`、屏幕保护 `protectScreen`
///  - 播放：长按临时倍速 `holdSpeed`、自动旋转 `autoRotate`
///  - 阅读：字号 `readerSize`、行距 `readerSpacing`、纸张 `readerPaper`
///
/// 全部走 UserDefaults，`didSet` 写、`init` 读；越界值会被自动夹回合法范围。
@MainActor
public final class AppSettings: ObservableObject {

    public static let shared = AppSettings()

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
        static let holdSpeed = "haijiao.hold_speed"
        static let autoRotate = "haijiao.auto_rotate"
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

        let held = defaults.object(forKey: Keys.holdSpeed) as? Double
        self.holdSpeed = AppSettings.clampDouble(held ?? 2.0, min: 1, max: 4, fallback: 2.0)
        self.autoRotate = defaults.object(forKey: Keys.autoRotate) as? Bool ?? false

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

    /// 保存服务器地址（自动补协议和尾部斜杠）
    public func setServerURL(_ raw: String) {
        serverURL = APIClient.normalizeServerURL(raw)
    }
}
