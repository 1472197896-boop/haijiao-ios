import Foundation

// 1.3.0 新增：首页离线快照（只 import Foundation，Linux / CI 可测）。
//
// 用途：首页把最近一次成功的 `/api/posts` 结果（或 HTML 降级解析结果）落到本机，
// 下次启动 / 断网时先展示缓存内容（组 C 的 `HomeViewModel` 读它）。
//
// 存储位置：`Application Support/HaiJiaoPlayer/HomeSnapshot/<hash>.json`
//  - 用文件而不是 UserDefaults：数据量比历史记录大（整份首页 JSON），
//    而且文件可以设 `isExcludedFromBackup`（UserDefaults 的 plist 无法排除 iCloud 备份）；
//  - 文件名用 baseUrl 的 FNV-1a 64 位哈希，避免 URL 里的 `/` `:` 变成非法文件名；
//  - 快照里同时存一份 `baseUrl`，`load` 时校验，换服务器后旧缓存不会被误用。

/// 首页离线快照。
public struct HomeSnapshot: Codable, Hashable {

    /// 这份快照属于哪个服务器（归一化后的 base URL，带尾部斜杠）
    public var baseUrl: String
    /// 抓取时间（毫秒时间戳）
    public var savedAtMs: Int64
    /// 是否来自 `/api/posts`（true）还是 HTML 降级解析（false）
    public var fromJSON: Bool

    public var authors: [Author]
    public var daily: Post?
    public var recent: [Post]
    public var posts: [Post]
    public var videos: [Post]
    public var videoCount: Int
    public var postCount: Int

    public init(baseUrl: String,
                savedAtMs: Int64,
                fromJSON: Bool = true,
                authors: [Author] = [],
                daily: Post? = nil,
                recent: [Post] = [],
                posts: [Post] = [],
                videos: [Post] = [],
                videoCount: Int = 0,
                postCount: Int = 0) {
        self.baseUrl = baseUrl
        self.savedAtMs = savedAtMs
        self.fromJSON = fromJSON
        self.authors = authors
        self.daily = daily
        self.recent = recent
        self.posts = posts
        self.videos = videos
        self.videoCount = videoCount
        self.postCount = postCount
    }

    /// 从 `/api/posts` 的响应构造
    public init(baseUrl: String, response: PostsResponse, savedAtMs: Int64) {
        self.init(baseUrl: baseUrl,
                  savedAtMs: savedAtMs,
                  fromJSON: true,
                  authors: response.authors,
                  daily: response.daily,
                  recent: response.recent,
                  posts: response.posts,
                  videos: response.videos,
                  videoCount: response.videoCount,
                  postCount: response.postCount)
    }

    /// 从 HTML 降级解析结果构造
    public init(baseUrl: String, parsed: HomeHtmlParser.ParsedHome, savedAtMs: Int64) {
        self.init(baseUrl: baseUrl,
                  savedAtMs: savedAtMs,
                  fromJSON: false,
                  authors: parsed.authors,
                  daily: parsed.daily,
                  recent: parsed.recent,
                  posts: parsed.posts,
                  videos: parsed.videos,
                  videoCount: parsed.videos.count,
                  postCount: parsed.posts.count)
    }

    /// 没有任何可用内容（不写 / 不读这种快照）
    public var isEmpty: Bool {
        posts.isEmpty && recent.isEmpty && videos.isEmpty && authors.isEmpty && daily == nil
    }

    /// 快照年龄（秒）
    public func ageSeconds(nowMs: Int64 = HomeSnapshot.nowMs()) -> Double {
        Double(Swift.max(nowMs - savedAtMs, 0)) / 1000.0
    }

    /// 当前毫秒时间戳
    public static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}

/// 首页快照的读写（文件存储，失败一律静默降级为 nil / false，不影响在线流程）。
public enum HomeSnapshotStore {

    /// 目录名（`Application Support/HaiJiaoPlayer/HomeSnapshot`）
    public static let directoryName = "HomeSnapshot"
    /// 文件名前缀
    public static let filePrefix = "home-"

    // MARK: - 读

    /// 读缓存。`baseUrl` 不一致、文件缺失、JSON 损坏 → nil。
    public static func load(baseUrl: String, directory: URL? = nil) -> HomeSnapshot? {
        guard let url = fileURL(baseUrl: baseUrl, directory: directory) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(HomeSnapshot.self, from: data) else { return nil }
        let want = normalizedBase(baseUrl)
        if !want.isEmpty, !snapshot.baseUrl.isEmpty, snapshot.baseUrl != want { return nil }
        if snapshot.isEmpty { return nil }
        return snapshot
    }

    // MARK: - 写

    /// 写 `/api/posts` 的响应。
    ///
    /// - Parameters:
    ///   - baseUrl: 服务器 base URL（会归一化成带尾部斜杠）
    ///   - data: `/api/posts` 的解析结果
    ///   - savedAt: 毫秒时间戳，默认当前时间
    ///   - directory: 测试可注入目录，默认 Application Support
    /// - Returns: 是否写入成功
    @discardableResult
    public static func save(baseUrl: String,
                            data: PostsResponse,
                            savedAt: Int64 = HomeSnapshot.nowMs(),
                            directory: URL? = nil) -> Bool {
        let snapshot = HomeSnapshot(baseUrl: normalizedBase(baseUrl),
                                    response: data,
                                    savedAtMs: savedAt)
        return save(snapshot, directory: directory)
    }

    /// 写 HTML 降级解析结果
    @discardableResult
    public static func save(baseUrl: String,
                            parsed: HomeHtmlParser.ParsedHome,
                            savedAt: Int64 = HomeSnapshot.nowMs(),
                            directory: URL? = nil) -> Bool {
        let snapshot = HomeSnapshot(baseUrl: normalizedBase(baseUrl),
                                    parsed: parsed,
                                    savedAtMs: savedAt)
        return save(snapshot, directory: directory)
    }

    /// 直接写一个快照（空快照不写）
    @discardableResult
    public static func save(_ snapshot: HomeSnapshot, directory: URL? = nil) -> Bool {
        if snapshot.isEmpty { return false }
        guard let url = fileURL(baseUrl: snapshot.baseUrl, directory: directory) else { return false }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        do {
            try data.write(to: url, options: [.atomic])
        } catch {
            return false
        }
        markExcludedFromBackup(url)
        return true
    }

    // MARK: - 清

    /// 删除某个 baseUrl 的缓存
    public static func clear(baseUrl: String, directory: URL? = nil) {
        guard let url = fileURL(baseUrl: baseUrl, directory: directory) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 删除全部首页缓存（换服务器 / 用户手动清缓存）
    public static func clearAll(directory: URL? = nil) {
        guard let dir = directoryURL(directory) else { return }
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir,
                                                                      includingPropertiesForKeys: nil) else { return }
        for f in items where f.lastPathComponent.hasPrefix(filePrefix) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    // MARK: - 备份排除

    /// 把快照文件（以及目录）标记为不参与 iCloud / iTunes 备份。
    ///
    /// 快照是可以随时重新下载的缓存，没必要占备份空间。
    /// 非 Darwin 平台（Linux 单测）上 `isExcludedFromBackup` 不存在，直接返回 false。
    @discardableResult
    public static func markExcludedFromBackup(_ url: URL) -> Bool {
        #if canImport(Darwin)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try target.setResourceValues(values)
            return true
        } catch {
            return false
        }
        #else
        _ = url
        return false
        #endif
    }

    /// 把整个快照目录标记为不参与备份；返回成功标记的数量（0 / 1）。
    @discardableResult
    public static func applyBackupExclusion(directory: URL? = nil) -> Int {
        guard let dir = directoryURL(directory) else { return 0 }
        var count = 0
        if markExcludedFromBackup(dir) { count += 1 }
        if let items = try? FileManager.default.contentsOfDirectory(at: dir,
                                                                    includingPropertiesForKeys: nil) {
            for f in items where f.lastPathComponent.hasPrefix(filePrefix) {
                if markExcludedFromBackup(f) { count += 1 }
            }
        }
        return count
    }

    // MARK: - 路径

    /// 快照文件路径（目录不可用时返回 nil）
    public static func fileURL(baseUrl: String, directory: URL? = nil) -> URL? {
        guard let dir = directoryURL(directory) else { return nil }
        return dir.appendingPathComponent(filePrefix + stableHash(normalizedBase(baseUrl)) + ".json")
    }

    /// 快照目录
    public static func directoryURL(_ override: URL? = nil) -> URL? {
        if let override { return override }
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("HaiJiaoPlayer", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// base URL 归一化：去空白、补尾部斜杠（只做文件名 / 校验用，不做严格校验）
    public static func normalizedBase(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        while s.hasSuffix("/") { s.removeLast() }
        return s + "/"
    }

    /// FNV-1a 64 位哈希 → 16 位十六进制字符串（稳定、无依赖、跨平台一致）
    public static func stableHash(_ s: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in Array(s.utf8) {
            hash ^= UInt64(b)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16, uppercase: false)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }
}
