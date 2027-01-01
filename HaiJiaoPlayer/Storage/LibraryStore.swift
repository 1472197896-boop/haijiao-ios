import Foundation
import SwiftUI

/// 本地收藏的图片 / 视频（对应安卓版 `SavedMedia`）。
///
/// `url` 存的是**归一化之后**的直链（`historyKey`），拿来就能喂给播放器 / 图片加载器。
public struct SavedMedia: Codable, Identifiable, Hashable {

    public var url: String
    public var title: String
    public var isVideo: Bool

    /// 以 URL 做唯一 id
    public var id: String { url }

    public init(url: String, title: String = "", isVideo: Bool = false) {
        self.url = url
        self.title = title
        self.isVideo = isVideo
    }
}

/// 本地收藏 / 阅读历史 / 观看历史的统一数据层。
///
/// 对应安卓 1.1.1 的 `LibraryStore`（Room：收藏帖子、收藏作者、收藏媒体、阅读历史、阅读次数、
/// 阅读位置、观看次数、每次观看的会话）。iOS 用 **UserDefaults + JSON** 存：
///  - 数据量极小（几百条），零迁移、零依赖；
///  - 每个集合一个独立的 key，和 `PlayProgressStore`（`haijiao.play_progress.v1`）、
///    `AppSettings`（`haijiao.server_url` / `haijiao.play_speed` …）互不干扰。
///
/// 使用约定：
///  - 视图用 `@ObservedObject private var library = LibraryStore.shared`，
///    任何**成功**的本地修改都会让 `version` +1，视图据此刷新。
///  - 无痕模式（`AppSettings.incognito`）下：不写也不返回任何历史 / 次数 / 位置 / 会话数据；
///    **收藏照常读写**。无痕判断是实时的（每次调用都问一次 `AppSettings.shared`），
///    所以设置页一开关就立刻生效。
///  - 所有方法都在 `@MainActor` 上同步执行（数据量小，不涉及磁盘 IO 以外的开销）。
@MainActor
public final class LibraryStore: ObservableObject {

    public static let shared = LibraryStore()

    /// 任何成功的本地修改后 +1（供 `@ObservedObject` 的视图刷新）
    @Published public private(set) var version: Int = 0

    private let defaults: UserDefaults
    /// 无痕判断（默认实时读 `AppSettings.shared.incognito`，测试可注入）
    private let incognitoProvider: @MainActor () -> Bool

    private enum Keys {
        static let savedPosts = "haijiao.library.saved_posts.v1"
        static let savedAuthors = "haijiao.library.saved_authors.v1"
        static let savedMedia = "haijiao.library.saved_media.v1"
        static let history = "haijiao.library.history.v1"
        static let readCounts = "haijiao.library.read_counts.v1"
        static let readingPositions = "haijiao.library.reading_positions.v1"
        static let videoCounts = "haijiao.library.video_counts.v1"
        static let videoSessions = "haijiao.library.video_sessions.v1"
    }

    // 内存缓存（读写都在 @MainActor 上同步完成）
    private var savedPostList: [Post]
    private var savedAuthorList: [String]
    private var savedMediaList: [SavedMedia]
    private var historyList: [Post]
    private var readCountMap: [String: Int]
    private var positionMap: [String: ReadingPosition]
    private var videoCountMap: [String: Int]
    private var videoSessionMap: [String: [VideoSession]]

    public init(defaults: UserDefaults = .standard,
                incognitoProvider: (@MainActor () -> Bool)? = nil) {
        self.defaults = defaults
        self.incognitoProvider = incognitoProvider ?? { AppSettings.shared.incognito }

        self.savedPostList = LibraryStore.decode([Post].self, from: defaults, key: Keys.savedPosts) ?? []
        self.savedAuthorList = LibraryStore.decode([String].self, from: defaults, key: Keys.savedAuthors) ?? []
        self.savedMediaList = LibraryStore.decode([SavedMedia].self, from: defaults, key: Keys.savedMedia) ?? []

        let rawHistory = LibraryStore.decode([Post].self, from: defaults, key: Keys.history) ?? []
        self.historyList = LibraryStore.deduplicated(rawHistory, limit: ViewHistoryLimits.maxHistoryPosts)

        self.readCountMap = LibraryStore.decode([String: Int].self, from: defaults, key: Keys.readCounts) ?? [:]
        self.positionMap = LibraryStore.decode([String: ReadingPosition].self, from: defaults, key: Keys.readingPositions) ?? [:]
        self.videoCountMap = LibraryStore.decode([String: Int].self, from: defaults, key: Keys.videoCounts) ?? [:]
        self.videoSessionMap = LibraryStore.decode([String: [VideoSession]].self, from: defaults, key: Keys.videoSessions) ?? [:]
    }

    // MARK: - 无痕

    /// 当前是否无痕模式（实时读设置，不缓存）
    public var isIncognito: Bool { incognitoProvider() }

    // MARK: - key

    /// 帖子的本地 key：优先归一化 `postUrl`（与 `Post.historyKey` 完全一致），
    /// 没有帖子页地址时退回视频直链 / id，避免空键把不同帖子并成一条。
    public func postHistoryKey(_ post: Post) -> String {
        LibraryStore.key(for: post)
    }

    /// 媒体（视频 / 图片）的本地 key = 归一化 URL
    public func mediaKey(_ url: String) -> String {
        historyKey(url)
    }

    // MARK: - 收藏：帖子

    /// 收藏的帖子（最近收藏在前）
    public func savedPosts() -> [Post] { savedPostList }

    public func isPostSaved(_ post: Post) -> Bool {
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return false }
        return savedPostList.contains { LibraryStore.key(for: $0) == k }
    }

    /// 切换帖子收藏。返回 `true` 表示现在是**已收藏**。
    @discardableResult
    public func togglePost(_ post: Post) -> Bool {
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return false }

        if let idx = savedPostList.firstIndex(where: { LibraryStore.key(for: $0) == k }) {
            savedPostList.remove(at: idx)
            store(savedPostList, key: Keys.savedPosts)
            touch()
            return false
        }

        var saved = post
        if !saved.url.isEmpty { saved.url = saved.safeUrl }
        if !saved.postUrl.isEmpty { saved.postUrl = saved.safePostUrl }
        savedPostList.insert(saved, at: 0)
        store(savedPostList, key: Keys.savedPosts)
        touch()
        return true
    }

    // MARK: - 收藏：作者

    /// 收藏的作者（最近收藏在前，已 trim）
    public func savedAuthors() -> [String] { savedAuthorList }

    public func isAuthorSaved(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return false }
        return savedAuthorList.contains { $0 == n }
    }

    /// 切换作者收藏。返回 `true` 表示现在是**已收藏**（空名字直接返回 false）。
    @discardableResult
    public func toggleAuthor(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return false }

        if let idx = savedAuthorList.firstIndex(of: n) {
            savedAuthorList.remove(at: idx)
            store(savedAuthorList, key: Keys.savedAuthors)
            touch()
            return false
        }
        savedAuthorList.insert(n, at: 0)
        store(savedAuthorList, key: Keys.savedAuthors)
        touch()
        return true
    }

    // MARK: - 收藏：视频 / 图片

    /// 收藏的全部媒体（视频 + 图片，最近收藏在前）
    public func savedMedia() -> [SavedMedia] { savedMediaList }

    /// 只取收藏的视频
    public func savedVideos() -> [SavedMedia] { savedMediaList.filter { $0.isVideo } }

    /// 只取收藏的图片
    public func savedImages() -> [SavedMedia] { savedMediaList.filter { !$0.isVideo } }

    public func isMediaSaved(_ url: String) -> Bool {
        let k = historyKey(url)
        guard !k.isEmpty else { return false }
        return savedMediaList.contains { historyKey($0.url) == k }
    }

    /// 切换媒体收藏（图片查看器 / 播放器顶部收藏按钮）。
    /// 返回 `true` 表示现在是**已收藏**；空 URL 返回 false。
    @discardableResult
    public func toggleMedia(url: String, title: String, isVideo: Bool) -> Bool {
        let k = historyKey(url)
        guard !k.isEmpty else { return false }

        if let idx = savedMediaList.firstIndex(where: { historyKey($0.url) == k }) {
            savedMediaList.remove(at: idx)
            store(savedMediaList, key: Keys.savedMedia)
            touch()
            return false
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        savedMediaList.insert(SavedMedia(url: k, title: cleanTitle, isVideo: isVideo), at: 0)
        store(savedMediaList, key: Keys.savedMedia)
        touch()
        return true
    }

    /// 清空全部收藏（帖子 + 作者 + 视频/图片）。不动历史 / 进度。
    public func clearFavorites() {
        guard !savedPostList.isEmpty || !savedAuthorList.isEmpty || !savedMediaList.isEmpty else { return }
        savedPostList.removeAll()
        savedAuthorList.removeAll()
        savedMediaList.removeAll()
        store(savedPostList, key: Keys.savedPosts)
        store(savedAuthorList, key: Keys.savedAuthors)
        store(savedMediaList, key: Keys.savedMedia)
        touch()
    }

    // MARK: - 阅读历史

    /// 最近阅读（最近优先，最多 200 条，按归一化 postUrl 去重）。无痕返回空。
    public func history() -> [Post] {
        if isIncognito { return [] }
        return historyList
    }

    /// 这篇帖子是否读过（有阅读次数）。无痕返回 false。
    public func isRead(_ post: Post) -> Bool {
        if isIncognito { return false }
        return (readCountMap[LibraryStore.key(for: post)] ?? 0) > 0
    }

    /// 帖子详情**加载成功后**调用：写一条阅读历史（最近优先、去重、最多 200 条）、
    /// 阅读次数 +1，并更新已有的元数据（新数据缺字段时保留旧值）。无痕不写。
    public func markRead(_ post: Post) {
        guard !isIncognito else { return }
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return }

        let existedBefore = historyList.contains { LibraryStore.key(for: $0) == k }

        let entry: Post
        if let idx = historyList.firstIndex(where: { LibraryStore.key(for: $0) == k }) {
            entry = mergedHistoryPost(old: historyList[idx], new: post)
            historyList.remove(at: idx)
        } else {
            entry = normalizedPost(post)
        }
        historyList.insert(entry, at: 0)
        if historyList.count > ViewHistoryLimits.maxHistoryPosts {
            historyList = Array(historyList.prefix(ViewHistoryLimits.maxHistoryPosts))
        }

        readCountMap[k] = nextViewCount(stored: readCountMap[k], existedBefore: existedBefore)

        store(historyList, key: Keys.history)
        store(readCountMap, key: Keys.readCounts)
        touch()
    }

    /// 删除一条阅读历史（同时删掉它的阅读次数和阅读位置），**不动收藏**。
    public func removeRead(_ post: Post) {
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return }

        var changed = false
        if let idx = historyList.firstIndex(where: { LibraryStore.key(for: $0) == k }) {
            historyList.remove(at: idx)
            changed = true
        }
        if readCountMap.removeValue(forKey: k) != nil { changed = true }
        if positionMap.removeValue(forKey: k) != nil { changed = true }
        guard changed else { return }

        store(historyList, key: Keys.history)
        store(readCountMap, key: Keys.readCounts)
        store(positionMap, key: Keys.readingPositions)
        touch()
    }

    /// 清空全部阅读历史 + 阅读次数 + 阅读位置（**不动收藏**，也不动观看记录）。
    public func clearReading() {
        guard !historyList.isEmpty || !readCountMap.isEmpty || !positionMap.isEmpty else { return }
        historyList.removeAll()
        readCountMap.removeAll()
        positionMap.removeAll()
        store(historyList, key: Keys.history)
        store(readCountMap, key: Keys.readCounts)
        store(positionMap, key: Keys.readingPositions)
        touch()
    }

    /// 阅读次数表：key = 归一化 postUrl（`post.historyKey`），value = 次数。无痕返回空字典。
    public func readCounts() -> [String: Int] {
        if isIncognito { return [:] }
        return readCountMap
    }

    /// 单篇阅读次数（没有记录返回 nil，交给 `displayViewCount` 兜底成 1）。无痕返回 nil。
    public func readCount(for post: Post) -> Int? {
        if isIncognito { return nil }
        return readCountMap[LibraryStore.key(for: post)]
    }

    // MARK: - 阅读位置

    /// 上次读到的位置。无痕返回 nil。
    public func readingPosition(for post: Post) -> ReadingPosition? {
        if isIncognito { return nil }
        return positionMap[LibraryStore.key(for: post)]
    }

    /// 保存阅读位置（视图侧防抖后调用）。无痕不写。
    public func saveReadingPosition(_ post: Post, position: ReadingPosition) {
        guard !isIncognito else { return }
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return }
        let normalized = ReadingPosition(block: max(position.block, 0), offset: position.offset.isFinite ? max(position.offset, 0) : 0)
        if positionMap[k] == normalized { return }
        positionMap[k] = normalized
        store(positionMap, key: Keys.readingPositions)
        touch()
    }

    // MARK: - 观看记录

    /// 观看次数表：key = 归一化视频 URL（`post.videoHistoryKey`），value = 次数。无痕返回空字典。
    public func videoCounts() -> [String: Int] {
        if isIncognito { return [:] }
        return videoCountMap
    }

    /// 单个视频的观看次数（没有记录返回 0）。无痕返回 0。
    public func videoCount(for url: String) -> Int {
        if isIncognito { return 0 }
        return videoCountMap[historyKey(url)] ?? 0
    }

    /// 某个视频的会话列表（按 seq 升序，最新的在最后）。无痕返回空。
    ///
    /// 注意：这里只返回**已存储**的会话；「只有旧续播进度」的情况由
    /// `displayVideoSessions(stored:legacyPercent:hasProgress:)` 在展示时合成旧记录。
    public func videoSessions(for url: String) -> [VideoSession] {
        if isIncognito { return [] }
        return videoSessionMap[historyKey(url)] ?? []
    }

    /// 播放器**真正起播**时调用一次（`readyToPlay` 之后）：
    ///
    ///  - 旧版本只有续播进度（`hadProgress == true`）且没有任何会话时，先补一条 `seq = 0` 的旧记录
    ///    （百分比用 `legacyPercent`，也就是旧进度换算出来的百分比）；
    ///  - 再追加本次的新会话（`seq = 旧最大 + 1`，起始百分比 0，之后由
    ///    `updateVideoSession(url:seq:percent:)` 只升不降地更新）；
    ///  - 观看次数 +1（旧记录第一次重开算第 2 次，见 `nextViewCount`）；
    ///  - 返回本次会话的 `seq`，播放器保存它用于后续更新。
    ///
    /// 无痕模式：不写任何数据，返回 0。
    @discardableResult
    public func recordVideoPlay(url: String, hadProgress: Bool, legacyPercent: Int?) -> Int {
        guard !isIncognito else { return 0 }
        let k = historyKey(url)
        guard !k.isEmpty else { return 0 }

        let existing = videoSessionMap[k] ?? []
        let existedBefore = hadProgress || !existing.isEmpty || videoCountMap[k] != nil

        // 旧进度且没有会话 → displayVideoSessions 会补一条 seq=0 的旧记录
        let base = displayVideoSessions(stored: existing,
                                        legacyPercent: legacyPercent,
                                        hasProgress: hadProgress)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let updated = appendVideoSession(base, at: now, percent: 0)
        let newSeq = updated.last?.seq ?? 0

        videoSessionMap[k] = updated
        videoCountMap[k] = nextViewCount(stored: videoCountMap[k], existedBefore: existedBefore)

        store(videoSessionMap, key: Keys.videoSessions)
        store(videoCountMap, key: Keys.videoCounts)
        touch()
        return newSeq
    }

    /// 更新本次会话的进度百分比：**只升不降**，`percent == nil`（时长未知）忽略。无痕不写。
    public func updateVideoSession(url: String, seq: Int, percent: Int?) {
        guard !isIncognito else { return }
        guard let percent else { return }
        let k = historyKey(url)
        guard !k.isEmpty else { return }

        let old = videoSessionMap[k] ?? []
        let updated = mergeVideoSessionPercent(old, seq: seq, percent: percent)
        guard updated != old else { return }

        videoSessionMap[k] = updated
        store(videoSessionMap, key: Keys.videoSessions)
        touch()
    }

    /// 删除一个视频的观看记录：会话 + 次数 + 续播进度（`PlayProgressStore`），**不动收藏**。
    public func deleteVideoRecord(_ url: String) {
        let k = historyKey(url)
        guard !k.isEmpty else { return }

        videoSessionMap.removeValue(forKey: k)
        videoCountMap.removeValue(forKey: k)
        store(videoSessionMap, key: Keys.videoSessions)
        store(videoCountMap, key: Keys.videoCounts)

        // 续播进度按 URL 存：归一化 key 和原始 URL 都清一遍（兼容 1.0.x 的老记录）
        PlayProgressStore.shared.clear(url: k)
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty && raw != k { PlayProgressStore.shared.clear(url: raw) }

        // 即使本地没有会话（只有续播进度）也要让列表刷新
        touch()
    }

    /// 清空全部观看次数和会话。**不自动清 `PlayProgressStore`** ——
    /// 设置页「清除观看进度」会同时调用 `PlayProgressStore.shared.clearAll()`。
    public func clearVideoHistory() {
        guard !videoSessionMap.isEmpty || !videoCountMap.isEmpty else { return }
        videoSessionMap.removeAll()
        videoCountMap.removeAll()
        store(videoSessionMap, key: Keys.videoSessions)
        store(videoCountMap, key: Keys.videoCounts)
        touch()
    }

    // MARK: - 持久化 / 内部

    private static func decode<T: Decodable>(_ type: T.Type, from defaults: UserDefaults, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func store<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    private func touch() { version &+= 1 }

    /// 帖子 → 本地 key（静态版，init 里也能用）
    private static func key(for post: Post) -> String {
        let byPost = post.historyKey
        if !byPost.isEmpty { return byPost }
        let byVideo = post.videoHistoryKey
        if !byVideo.isEmpty { return byVideo }
        return normalizedHistoryKey(post.id)
    }

    /// 读盘时顺手清掉重复 / 超量的历史（异常数据兜底）
    private static func deduplicated(_ posts: [Post], limit: Int) -> [Post] {
        var seen = Set<String>()
        var out: [Post] = []
        for p in posts {
            let k = key(for: p)
            if seen.contains(k) { continue }
            seen.insert(k)
            out.append(p)
            if out.count >= limit { break }
        }
        return out
    }

    /// 统一 URL 形态（收藏 / 历史里存的 URL 都能直接拿去播 / 加载）
    private func normalizedPost(_ post: Post) -> Post {
        var p = post
        if !p.url.isEmpty { p.url = p.safeUrl }
        if !p.postUrl.isEmpty { p.postUrl = p.safePostUrl }
        return p
    }

    /// 新数据优先，新数据缺字段时保留旧值（阅读历史不能因为列表接口少了字段就丢标题）
    private func mergedHistoryPost(old: Post, new: Post) -> Post {
        var p = new
        if p.id.isEmpty { p.id = old.id }
        if p.author.isEmpty { p.author = old.author }
        if p.title.isEmpty { p.title = old.title }
        if p.date.isEmpty { p.date = old.date }
        if p.url.isEmpty { p.url = old.url }
        if p.postUrl.isEmpty { p.postUrl = old.postUrl }
        p.hasVideo = new.hasVideo || old.hasVideo
        return normalizedPost(p)
    }
}
