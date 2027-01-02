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

        // 1.3.0：按 URL / 帖子 key 单独存的键，统一用前缀，清理时按前缀扫
        /// 视频书签：`bookmarks:<归一化视频 URL>` → `[Int64]`（毫秒，升序去重）
        static let bookmarkPrefix = "bookmarks:"
        /// 每视频倍速：`video_speed:<归一化视频 URL>` → `Double`
        static let videoSpeedPrefix = "video_speed:"
        /// 阅读锚点：`reading_anchor:<帖子 key>` → `String`
        static let anchorPrefix = "reading_anchor:"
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

    /// 删除一条阅读历史（同时删掉它的阅读次数、阅读位置和阅读锚点），**不动收藏**。
    public func removeRead(_ post: Post) {
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return }
        guard removeReadEntry(key: k) else { return }

        store(historyList, key: Keys.history)
        store(readCountMap, key: Keys.readCounts)
        store(positionMap, key: Keys.readingPositions)
        touch()
    }

    /// 批量删除阅读历史（首页历史多选删除用）。**不动收藏**，也不动观看记录。
    ///
    /// - Parameter posts: 选中的帖子（按 `LibraryStore.key(for:)` 去重）
    /// - Returns: **实际删除的条数**（没有本地记录的帖子不计入）
    @discardableResult
    public func removeReads(_ posts: [Post]) -> Int {
        var seen = Set<String>()
        var removed = 0
        for p in posts {
            let k = LibraryStore.key(for: p)
            guard !k.isEmpty, !seen.contains(k) else { continue }
            seen.insert(k)
            if removeReadEntry(key: k) { removed += 1 }
        }
        guard removed > 0 else { return 0 }

        store(historyList, key: Keys.history)
        store(readCountMap, key: Keys.readCounts)
        store(positionMap, key: Keys.readingPositions)
        touch()
        return removed
    }

    /// 清空全部阅读历史 + 阅读次数 + 阅读位置 + 阅读锚点（**不动收藏**，也不动观看记录）。
    public func clearReading() {
        let anchors = anchorKeys()
        guard !historyList.isEmpty || !readCountMap.isEmpty || !positionMap.isEmpty || !anchors.isEmpty else { return }
        historyList.removeAll()
        readCountMap.removeAll()
        positionMap.removeAll()
        for k in anchors { defaults.removeObject(forKey: k) }
        store(historyList, key: Keys.history)
        store(readCountMap, key: Keys.readCounts)
        store(positionMap, key: Keys.readingPositions)
        touch()
    }

    // MARK: - 阅读锚点（1.3.0）

    /// 保存阅读锚点（长图文：`img:` / `video:` + 规范化 URL，或正文前 16 字）。
    /// 空锚点 = 删除该帖的锚点。无痕不写。
    public func saveAnchor(_ post: Post, anchor: String) {
        guard !isIncognito else { return }
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return }
        let key = Keys.anchorPrefix + k
        let trimmed = anchor.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(trimmed, forKey: key)
        touch()
    }

    /// 上次的阅读锚点。没有 / 无痕返回空串。
    public func readAnchor(for post: Post) -> String {
        if isIncognito { return "" }
        let k = LibraryStore.key(for: post)
        guard !k.isEmpty else { return "" }
        return defaults.string(forKey: Keys.anchorPrefix + k) ?? ""
    }

    // MARK: - 视频书签（1.3.0）

    /// 某个视频的全部书签（毫秒，升序去重）。无痕返回空数组。
    public func videoBookmarks(url: String) -> [Int64] {
        if isIncognito { return [] }
        let key = bookmarkKey(for: url)
        guard !key.isEmpty else { return [] }
        let stored = LibraryStore.decode([Int64].self, from: defaults, key: key) ?? []
        return LibraryStore.sortedUnique(stored)
    }

    /// 加一个书签（毫秒）。返回加完后的完整书签列表（升序去重）。
    ///
    ///  - 相同位置（毫秒值完全相等）不重复添加；
    ///  - 空 URL / 负数位置 / 无痕：不写，原样返回当前列表（无痕为空数组）。
    @discardableResult
    public func addVideoBookmark(url: String, positionMs: Int64) -> [Int64] {
        if isIncognito { return [] }
        let key = bookmarkKey(for: url)
        guard !key.isEmpty, positionMs >= 0 else { return videoBookmarks(url: url) }
        var list = videoBookmarks(url: url)
        if !list.contains(positionMs) {
            list.append(positionMs)
            list = LibraryStore.sortedUnique(list)
            store(list, key: key)
            touch()
        }
        return list
    }

    /// 删一个书签（毫秒）。返回删完后的完整书签列表（升序去重）。
    @discardableResult
    public func removeVideoBookmark(url: String, positionMs: Int64) -> [Int64] {
        if isIncognito { return [] }
        let key = bookmarkKey(for: url)
        guard !key.isEmpty else { return [] }
        var list = videoBookmarks(url: url)
        guard let idx = list.firstIndex(of: positionMs) else { return list }
        list.remove(at: idx)
        if list.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            store(list, key: key)
        }
        touch()
        return list
    }

    // MARK: - 每视频倍速（1.3.0）

    /// 某个视频单独记住的倍速（0.25...4）。没有 / 无痕返回 nil（调用方回落全局倍速）。
    public func videoSpeed(url: String) -> Double? {
        if isIncognito { return nil }
        let key = speedKey(for: url)
        guard !key.isEmpty else { return nil }
        guard let v = defaults.object(forKey: key) as? Double, v.isFinite else { return nil }
        return LibraryStore.clampSpeed(v)
    }

    /// 保存某个视频的倍速（夹到 0.25...4；NaN / 无穷回落 1.0）。无痕不写。
    public func setVideoSpeed(url: String, speed: Double) {
        if isIncognito { return }
        let key = speedKey(for: url)
        guard !key.isEmpty else { return }
        defaults.set(LibraryStore.clampSpeed(speed), forKey: key)
        touch()
    }

    // MARK: - 网络开关 / 快进灵敏度（1.3.0，透传 AppSettings）

    /// 是否允许非内网明文 http 服务器地址。
    ///
    /// 持久化在 `AppSettings`（键 `haijiao.allow_public_http`），这里只是只读透传，
    /// 保证「设置页」和「纯逻辑层」读的是同一份值，不会出现两处配置打架。
    public var allowPublicHttp: Bool {
        get { AppSettings.shared.allowPublicHttp }
        set { AppSettings.shared.allowPublicHttp = newValue }
    }

    /// 快进灵敏度（30 / 90 / 180 秒，默认 90）。
    ///
    /// 持久化在 `AppSettings`（键 `haijiao.seek_seconds_per_screen`），这里只是透传。
    public var seekSecondsPerScreen: Int {
        get { AppSettings.shared.seekSecondsPerScreen }
        set { AppSettings.shared.seekSecondsPerScreen = newValue }
    }

    // MARK: - 备份排除（1.3.0）

    /// 把可识别的本地数据排除 iCloud / iTunes 备份，返回成功标记的文件数。
    ///
    /// 说明：
    ///  - **UserDefaults 的 plist（`Library/Preferences/com.haijiao.player.plist`）**：
    ///    这里会尽力设 `isExcludedFromBackup`，但 iOS 在写入偏好设置后可能重建 plist，
    ///    该标记**不保证长期有效**，属于「能做就做」；
    ///  - **首页离线快照**（`HomeSnapshotStore`，`Application Support/HaiJiaoPlayer/HomeSnapshot`）：
    ///    文件型存储，写入时已标记排除，这里再补一次；
    ///  - 收藏 / 历史 / 进度 / 书签 / 倍速 / 锚点都走 UserDefaults，**无法可靠排除备份**。
    ///
    /// 这个方法幂等，重复调用无副作用（由 `RootView` 启动时调用一次）。
    @discardableResult
    public func applyBackupExclusion() -> Int {
        var count = HomeSnapshotStore.applyBackupExclusion()
        #if canImport(Darwin)
        let fm = FileManager.default
        if let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first {
            let prefs = lib.appendingPathComponent("Preferences", isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: prefs, includingPropertiesForKeys: nil) {
                for f in items where f.pathExtension == "plist" && f.lastPathComponent.hasPrefix("com.haijiao") {
                    if LibraryStore.markExcludedFromBackup(f) { count += 1 }
                }
            }
        }
        #endif
        return count
    }

    // MARK: - 内部：新键的清理 / 工具

    private func bookmarkKey(for url: String) -> String {
        let k = historyKey(url)
        return k.isEmpty ? "" : Keys.bookmarkPrefix + k
    }

    private func speedKey(for url: String) -> String {
        let k = historyKey(url)
        return k.isEmpty ? "" : Keys.videoSpeedPrefix + k
    }

    /// 当前所有锚点键（`reading_anchor:<postKey>`）
    private func anchorKeys() -> [String] {
        Array(defaults.dictionaryRepresentation().keys).filter { $0.hasPrefix(Keys.anchorPrefix) }
    }

    /// 删除某个视频的书签 + 倍速键
    private func removeVideoExtras(for url: String) {
        let bk = bookmarkKey(for: url)
        if !bk.isEmpty { defaults.removeObject(forKey: bk) }
        let sk = speedKey(for: url)
        if !sk.isEmpty { defaults.removeObject(forKey: sk) }
    }

    /// 清空所有书签键 + 倍速键（返回清掉的键数）
    @discardableResult
    private func removeAllVideoExtras() -> Int {
        var count = 0
        let keys = Array(defaults.dictionaryRepresentation().keys)
        for k in keys where k.hasPrefix(Keys.bookmarkPrefix) || k.hasPrefix(Keys.videoSpeedPrefix) {
            defaults.removeObject(forKey: k)
            count += 1
        }
        return count
    }

    /// 删一条阅读记录（历史 + 次数 + 位置 + 锚点，**不落盘、不 touch**）。返回是否有变化。
    private func removeReadEntry(key k: String) -> Bool {
        var changed = false
        if let idx = historyList.firstIndex(where: { LibraryStore.key(for: $0) == k }) {
            historyList.remove(at: idx)
            changed = true
        }
        if readCountMap.removeValue(forKey: k) != nil { changed = true }
        if positionMap.removeValue(forKey: k) != nil { changed = true }
        let anchorKey = Keys.anchorPrefix + k
        if defaults.object(forKey: anchorKey) != nil {
            defaults.removeObject(forKey: anchorKey)
            changed = true
        }
        return changed
    }

    /// 书签列表：去重 + 升序
    private static func sortedUnique(_ values: [Int64]) -> [Int64] {
        Array(Set(values.filter { $0 >= 0 })).sorted()
    }

    /// 倍速夹到 0.25...4，NaN / 无穷回落 1.0
    private static func clampSpeed(_ speed: Double) -> Double {
        guard speed.isFinite else { return 1.0 }
        return Swift.min(Swift.max(speed, 0.25), 4.0)
    }

    private static func markExcludedFromBackup(_ url: URL) -> Bool {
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

        // 1.3.0：书签 + 每视频倍速跟着一起清（删观看记录 = 这条视频的本地数据全清）
        removeVideoExtras(for: k)
        if !raw.isEmpty && raw != k { removeVideoExtras(for: raw) }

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
        // 1.3.0：书签 + 每视频倍速一起清
        removeAllVideoExtras()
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
