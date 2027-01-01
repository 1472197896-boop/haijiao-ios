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
    }

    public func clearAll() {
        cache.removeAll()
        defaults.removeObject(forKey: key)
    }

    /// 最近播放（按时间倒序）
    public func recent(limit: Int = 50) -> [PlayProgress] {
        Array(cache.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit))
    }
}

/// App 设置（服务器地址 / 上次选中的作者 / 倍速）。
///
/// 直译自安卓版 `SettingsStore`（DataStore）。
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

    private enum Keys {
        static let server = "haijiao.server_url"
        static let author = "haijiao.last_author"
        static let speed = "haijiao.play_speed"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.serverURL = defaults.string(forKey: Keys.server) ?? DefaultServerURL
        self.lastAuthor = defaults.string(forKey: Keys.author) ?? ""
        let sp = defaults.object(forKey: Keys.speed) as? Double
        self.playSpeed = sp ?? 1.0
    }

    /// 保存服务器地址（自动补协议和尾部斜杠）
    public func setServerURL(_ raw: String) {
        serverURL = APIClient.normalizeServerURL(raw)
    }
}
