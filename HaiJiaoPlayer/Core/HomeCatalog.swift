import Foundation

/// 首页 / 收藏 / 历史的**纯逻辑**（只依赖 Foundation，可在 Linux 上 `swift test`）。
///
/// 对应安卓版 `ui/home/HomeCatalog.kt`：
///  - 默认首页不铺开全部帖子：只有用户选了作者或主动搜索才产出列表
///  - 筛选（全部 / 仅视频 / 纯图文、不限 / 已读 / 未读、日期最新 / 最早）
///  - 视频标题解析（找不到就退回地址尾名，不伪造标题）
///  - 「随便看」候选池（逐级回退，绝不凭空造帖子）
///
/// 注意：这里**不碰** UserDefaults / 网络 / SwiftUI；阅读次数、收藏状态由调用方
/// 通过闭包（`isRead`）注入，保持纯函数、可单测。
public enum HomeCatalog {

    // MARK: - 筛选项

    /// 内容类型筛选
    public enum MediaFilter: String, CaseIterable, Identifiable, Hashable {
        case all
        case videoOnly
        case imageOnly

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .all: return "全部"
            case .videoOnly: return "仅视频"
            case .imageOnly: return "纯图文"
            }
        }
    }

    /// 阅读状态筛选
    public enum ReadFilter: String, CaseIterable, Identifiable, Hashable {
        case all
        case read
        case unread

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .all: return "不限"
            case .read: return "已读"
            case .unread: return "未读"
            }
        }
    }

    /// 日期排序
    public enum DateOrder: String, CaseIterable, Identifiable, Hashable {
        case newest
        case oldest

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .newest: return "日期最新"
            case .oldest: return "日期最早"
            }
        }
    }

    /// 三个筛选条件的组合
    public struct Filter: Hashable {
        public var media: MediaFilter
        public var read: ReadFilter
        public var order: DateOrder

        public init(media: MediaFilter = .all, read: ReadFilter = .all, order: DateOrder = .newest) {
            self.media = media
            self.read = read
            self.order = order
        }

        /// 默认筛选（全部 / 不限 / 日期最新）
        public static let standard = Filter()

        /// 是否还是默认值（用于「重置筛选」按钮的可用状态）
        public var isDefault: Bool {
            media == .all && read == .all && order == .newest
        }
    }

    /// 宽屏阈值：达到即两列（iPad / 横屏），否则单列（手机）
    public static let wideWidthThreshold: Double = 700

    /// 列表列数：iPhone 单列，iPad 宽屏两列
    public static func columnCount(forWidth width: Double) -> Int {
        width >= wideWidthThreshold ? 2 : 1
    }

    // MARK: - 展示

    /// 列表标题：空标题兜底，不伪造内容
    public static func displayTitle(_ post: Post) -> String {
        let title = post.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "（无标题）" : title
    }

    /// 本地索引用的地址键：去首尾空白、去 `#` 片段、再过 `UrlSanitizer.fix`。
    ///
    /// 仅用于首页内部把「收藏/历史里存的旧元数据」对回「服务端刚给的列表」；
    /// 持久化的阅读次数/观看次数键由 Core 的 `historyKey` 统一负责。
    public static func pageKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var cut = ""
        for ch in trimmed {
            if ch == "#" { break }
            cut.append(ch)
        }
        return UrlSanitizer.fix(cut)
    }

    /// 作者列表：优先用服务端给的 `authors`（去空白、去重）；
    /// 服务端没给就按帖子分组兜底（保持首次出现顺序）。
    public static func authors(api: [Author], posts: [Post]) -> [Author] {
        var seen = Set<String>()
        var result: [Author] = []
        for item in api {
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || seen.contains(name) { continue }
            seen.insert(name)
            result.append(Author(name: name, count: max(0, item.count)))
        }
        if !result.isEmpty { return result }

        var counts: [String: Int] = [:]
        var order: [String] = []
        for post in posts {
            let name = post.author.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { continue }
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        return order.map { Author(name: $0, count: counts[$0] ?? 0) }
    }

    // MARK: - 筛选 / 搜索 / 排序

    /// 只有用户主动选了作者或搜索时才产出帖子；默认首页不铺开全部帖子。
    ///
    /// - author 非空：按作者精确匹配（去首尾空白）
    /// - query 非空：按**空格 / 全角空格分隔的多关键词**匹配，**每个**关键词都要命中
    ///   （标题或作者任一命中即可，忽略大小写）；单个关键词的行为与 1.1.1 完全一致
    /// - 两者都空：返回空数组（首页只展示每日一篇 + 随便看 + 作者列表）
    /// - 排序：日期新的在前（`oldest` 时反序），短日期会补零再比（`2027-1-2` → `2027-01-02`），
    ///   没有日期的排最后，同日期保持原顺序
    public static func select(posts: [Post],
                              author: String = "",
                              query: String = "",
                              filter: Filter = .standard,
                              isRead: (Post) -> Bool = { _ in false }) -> [Post] {
        let name = author.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = searchTokens(query)
        if name.isEmpty && tokens.isEmpty { return [] }

        var matched: [Post] = []
        for post in posts {
            let postAuthor = post.author.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && postAuthor != name { continue }
            if !tokens.isEmpty && !matchesAllTokens(post, tokens: tokens) { continue }
            let hasVideo = post.showsVideoBadge
            switch filter.media {
            case .all:
                break
            case .videoOnly:
                if !hasVideo { continue }
            case .imageOnly:
                if hasVideo { continue }
            }
            switch filter.read {
            case .all:
                break
            case .read:
                if !isRead(post) { continue }
            case .unread:
                if isRead(post) { continue }
            }
            matched.append(post)
        }
        return sortedByDate(matched, order: filter.order)
    }

    /// 大小写不敏感的包含判断（`query` 已去空白）
    private static func contains(_ haystack: String, _ needle: String) -> Bool {
        if needle.isEmpty { return true }
        return haystack.range(of: needle, options: [.caseInsensitive]) != nil
    }

    /// 按日期排序：空日期永远排最后；同日期保持原有相对顺序（稳定排序）。
    ///
    /// 1.3.0：比较前先用 `dateSortKey` 归一化（`2027-1-2`、`2027/1/2` 都当成 `2027-01-02`），
    /// 标准 `YYYY-MM-DD` 的结果与 1.1.1 完全一致。
    public static func sortedByDate(_ posts: [Post], order: DateOrder) -> [Post] {
        let indexed = posts.enumerated().map { (index: $0.offset, post: $0.element) }
        let sorted = indexed.sorted { lhs, rhs in
            let ld = dateSortKey(lhs.post.date)
            let rd = dateSortKey(rhs.post.date)
            let lEmpty = ld.isEmpty
            let rEmpty = rd.isEmpty
            if lEmpty != rEmpty { return rEmpty }
            if ld != rd { return order == .oldest ? ld < rd : ld > rd }
            return lhs.index < rhs.index
        }
        return sorted.map { $0.post }
    }

    /// 按 key 去重（保留首次出现）；key 为空时不参与去重，原样保留。
    public static func dedupe(_ posts: [Post], by key: (Post) -> String) -> [Post] {
        var seen = Set<String>()
        var result: [Post] = []
        for post in posts {
            let k = key(post)
            if k.isEmpty {
                result.append(post)
                continue
            }
            if seen.insert(k).inserted { result.append(post) }
        }
        return result
    }

    // MARK: - 视频 / 标题

    /// 把收藏/历史里存下的帖子元数据还原成完整帖子（列表里没有就原样返回）。
    public static func restore(_ saved: Post, in posts: [Post]) -> Post {
        let key = pageKey(saved.postUrl)
        if key.isEmpty { return saved }
        for post in posts where pageKey(post.postUrl) == key { return post }
        return saved
    }

    /// 按视频直链在目录里找帖子：`videos[]` 优先，其次 `posts[]`，最后 `daily`。
    public static func videoPost(for url: String,
                                 in posts: [Post],
                                 videos: [Post] = [],
                                 daily: Post? = nil) -> Post? {
        let key = pageKey(url)
        if key.isEmpty { return nil }
        for post in videos where post.playable && pageKey(post.url) == key { return post }
        for post in posts where post.playable && pageKey(post.url) == key { return post }
        if let d = daily, d.playable, pageKey(d.url) == key { return d }
        return nil
    }

    /// 进度条目显示用的标题：先用目录里的帖子标题（或它所属帖子页的标题），
    /// 再退回地址尾部；绝不伪造标题。
    public static func playTitle(url: String,
                                 in posts: [Post],
                                 videos: [Post] = [],
                                 daily: Post? = nil) -> String {
        if let hit = videoPost(for: url, in: posts, videos: videos, daily: daily) {
            let own = hit.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !own.isEmpty { return own }
            if !hit.postUrl.isEmpty {
                let parent = restore(hit, in: posts)
                let parentTitle = parent.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !parentTitle.isEmpty { return parentTitle }
            }
        }
        return tailName(url)
    }

    /// URL 尾名（去 `#` 片段、查询串、尾斜杠），用于找不到标题时兜底。
    public static func tailName(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = s.firstIndex(of: "#") { s = String(s[s.startIndex..<hash]) }
        if let q = s.firstIndex(of: "?") { s = String(s[s.startIndex..<q]) }
        while s.hasSuffix("/") && s.count > 1 { s.removeLast() }
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        let tail = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { return tail }
        return url.isEmpty ? "未命名视频" : url
    }

    /// 观看进度百分比（不知道时长就返回 nil，不猜 0%）。
    public static func percent(positionMs: Int64, durationMs: Int64) -> Int? {
        guard durationMs > 0, positionMs >= 0 else { return nil }
        let raw = Double(positionMs) / Double(durationMs) * 100
        if !raw.isFinite { return nil }
        let value = Int(raw.rounded())
        return min(max(value, 0), 100)
    }

    /// 进度文案："已看完" / "已看 X%" / "继续观看"（无时长不猜百分比）
    public static func progressText(positionMs: Int64, durationMs: Int64) -> String {
        guard durationMs > 0, positionMs >= 0 else { return "继续观看" }
        if positionMs >= Int64(Double(durationMs) * 0.95) { return "已看完" }
        let pct = percent(positionMs: positionMs, durationMs: durationMs) ?? 0
        return "已看 \(pct)%"
    }

    /// 「随便看」的候选池，逐级回退；绝不凭空造一个帖子出来。
    public static func randomPool(videos: [Post],
                                  posts: [Post],
                                  recent: [Post] = [],
                                  daily: Post? = nil) -> [Post] {
        func eligible(_ items: [Post]) -> [Post] {
            items.filter { $0.playable || ($0.hasVideo && !$0.safePostUrl.isEmpty) }
        }
        let dailyList: [Post] = daily.map { [$0] } ?? []
        let stages: [[Post]] = [eligible(videos), eligible(posts), eligible(recent), eligible(dailyList)]
        for stage in stages where !stage.isEmpty { return stage }
        return []
    }
}

// MARK: - 1.3.0：继续观看 / 继续阅读、多关键词搜索、日期键、随机去重、离线状态、批量删除

/// 播放页 playlist 的一条（`HomeRoute.player` 的关联值，必须 Hashable）。
///
/// 对应组 B 的 `PlayerView.init(url:title:author:date:playlist:postTitle:)`：
/// 路由里用结构体（元组数组不是 Hashable），传给播放器时再映射成 `(url:title:)` 元组。
public struct PlayerVideo: Hashable, Identifiable, Codable {
    public var url: String
    public var title: String

    public var id: String { url }

    public init(url: String, title: String = "") {
        self.url = url
        self.title = title
    }
}

/// 「继续观看」候选需要的最小字段集合。
///
/// Core 只依赖 Foundation，不能引用 `Storage/PlayProgressStore.swift`（那边 `import SwiftUI`，
/// 不参与 Linux 单测）；`PlayProgress` 在 App 侧空扩展一行即可满足（属性名与这里完全一致）。
public protocol HomeContinueWatchingItem {
    var url: String { get }
    var positionMs: Int64 { get }
    var durationMs: Int64 { get }
    var updatedAt: Int64 { get }
    var finished: Bool { get }
    var resumePosition: Int64 { get }
}

public extension HomeCatalog {

    // MARK: 继续观看 / 继续阅读

    /// 最近一条「没看完、且能续播」的观看记录；没有就返回 nil。
    ///
    /// 规则：
    ///  - 地址为空、`finished == true`（自然播完）、`resumePosition <= 0` 的条目一律跳过
    ///    —— 看完的和刚开头的不算「继续观看」；
    ///  - 多条候选按 `updatedAt` 倒序取最新；时间相同时保留传入顺序里靠前的那条。
    static func continueWatching<T: HomeContinueWatchingItem>(progress: [T]) -> T? {
        var best: T?
        for item in progress {
            guard !item.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard !item.finished, item.resumePosition > 0 else { continue }
            if let current = best {
                if item.updatedAt > current.updatedAt { best = item }
            } else {
                best = item
            }
        }
        return best
    }

    /// 最近阅读的一篇：`LibraryStore.history()` 已是「最近优先」，取第一条能打开的
    /// （有帖子页地址的；没有地址的条目打不开，跳过而不是伪造）。
    static func continueReading(history: [Post]) -> Post? {
        for post in history {
            let url = post.postUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if !url.isEmpty { return post }
        }
        return nil
    }

    /// 毫秒 → `mm:ss` / `h:mm:ss`（负数与非法值按 0，返回 `00:00`）。
    static func clockText(ms: Int64) -> String {
        let total = (ms > 0 ? ms : 0) / 1000
        let seconds = Int(total % 60)
        let minutes = Int((total / 60) % 60)
        let hours = Int(total / 3600)
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// 观看卡片的「看到 mm:ss」文案。
    static func resumeText(positionMs: Int64) -> String {
        "看到 " + clockText(ms: positionMs)
    }

    // MARK: 搜索：多关键词

    /// 把搜索框输入切成关键词：空格 / 全角空格 / Tab / 换行都算分隔符；
    /// 忽略大小写、去重、丢掉空串（保持首次出现顺序）。
    static func searchTokens(_ query: String) -> [String] {
        var tokens: [String] = []
        var seen = Set<String>()
        var current = ""
        func flush() {
            let token = current.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            current = ""
            guard !token.isEmpty else { return }
            if seen.insert(token).inserted { tokens.append(token) }
        }
        for ch in query {
            if ch.isWhitespace {
                flush()
            } else {
                current.append(ch)
            }
        }
        flush()
        return tokens
    }

    /// 多关键词匹配：**每个**关键词都要命中；单个关键词命中标题**或**作者即可（忽略大小写）。
    static func matchesAllTokens(_ post: Post, tokens: [String]) -> Bool {
        if tokens.isEmpty { return true }
        for token in tokens {
            let hitTitle = contains(post.title, token)
            let hitAuthor = contains(post.author, token)
            if !hitTitle && !hitAuthor { return false }
        }
        return true
    }

    // MARK: 日期：短日期补零 + 排序键

    /// 日期排序键：`2027-1-2`、`2027/1/2`、`2027年1月2日`、全角数字统一成 `2027-01-02`。
    ///
    /// - 空串返回 `""`（排序时永远排最后）；
    /// - 解析不出 3 段数字的（如「昨天」）按原串小写兜底，保证排序稳定、不丢条目。
    static func dateSortKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        var groups: [String] = []
        var current = ""
        for ch in trimmed {
            if let value = ch.wholeNumberValue {
                current.append(String(value))
            } else if !current.isEmpty {
                groups.append(current)
                current = ""
            }
        }
        if !current.isEmpty { groups.append(current) }
        guard groups.count >= 3 else { return trimmed.lowercased() }
        return padLeft(groups[0], 4) + "-" + padLeft(groups[1], 2) + "-" + padLeft(groups[2], 2)
    }

    /// 展示用短日期：`2027-1-2` / `2027/1/2` / `2027-01-02` → `01-02`；
    /// 解析不出年月日就原样返回（不猜）。
    static func shortDate(_ raw: String) -> String {
        let key = dateSortKey(raw)
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].count == 4 {
            return String(parts[1]) + "-" + String(parts[2])
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 左补零（超长不截断，排序仍然稳定）。
    private static func padLeft(_ value: String, _ width: Int) -> String {
        if value.count >= width { return value }
        return String(repeating: "0", count: width - value.count) + value
    }

    // MARK: 随机：避免最近看过的和上一次的

    /// 「随便看」去重用的 key：优先视频直链，其次帖子页地址。
    static func randomKey(_ post: Post) -> String {
        let direct = pageKey(post.url)
        if !direct.isEmpty { return direct }
        return pageKey(post.postUrl)
    }

    /// 该 key 是否属于「最近看过 / 上一次」的集合（空 key 不算，避免把没有地址的条目全排掉）。
    static func isAvoided(key: String, avoiding: Set<String>, lastKey: String) -> Bool {
        guard !key.isEmpty else { return false }
        if !lastKey.isEmpty && key == lastKey { return true }
        return avoiding.contains(key)
    }

    /// 从候选池里去掉「最近看过 + 上一次」的条目，逐级放宽，**绝不凭空造帖子**。
    ///
    /// 顺序：先排除 `avoiding ∪ {lastKey}` → 只剩「上一次」时只排除上一次 →
    /// 池子只有一条时允许重复（原样返回池子）。
    static func randomPoolAvoiding(pool: [Post],
                                   avoiding: Set<String>,
                                   lastKey: String,
                                   key: (Post) -> String = { HomeCatalog.randomKey($0) }) -> [Post] {
        guard !pool.isEmpty else { return [] }
        let strict = pool.filter { !isAvoided(key: key($0), avoiding: avoiding, lastKey: lastKey) }
        if !strict.isEmpty { return strict }
        let relaxed = pool.filter { lastKey.isEmpty || key($0) != lastKey }
        if !relaxed.isEmpty { return relaxed }
        return pool
    }

    /// 「随便看」的内存记忆（无痕模式只放内存，不落盘）：最近挑过的 key + 上一次。
    ///
    /// 只通过 `remember(_:)` / `reset()` 修改；`recentKeys` / `lastKey` 只读使用。
    struct RandomMemory: Equatable {
        /// 最近挑过的 key（最新在前，最多 `limit` 条）
        var recentKeys: [String]
        /// 上一次挑的 key
        var lastKey: String?
        /// 最多记几条
        let limit: Int

        init(limit: Int = 8) {
            self.limit = limit > 0 ? limit : 1
            self.recentKeys = []
            self.lastKey = nil
        }

        /// 最近挑过的 key 集合
        var avoiding: Set<String> { Set(recentKeys) }

        /// 记一次挑中的 key（空 key 忽略；重复的提到最前）
        mutating func remember(_ key: String) {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            lastKey = trimmed
            recentKeys.removeAll { $0 == trimmed }
            recentKeys.insert(trimmed, at: 0)
            if recentKeys.count > limit {
                recentKeys = Array(recentKeys.prefix(limit))
            }
        }

        /// 清空记忆（例如换了服务器）
        mutating func reset() {
            recentKeys = []
            lastKey = nil
        }
    }

    // MARK: 离线状态

    /// 首页数据来源
    enum DataOrigin: String, Hashable {
        /// 本次网络请求成功
        case network
        /// 本机快照（`HomeSnapshotStore`）
        case cache
        /// 没有数据
        case none
    }

    /// 首页加载状态（决定离线横幅怎么显示）
    struct LoadState: Equatable {
        /// 当前展示的数据来自本机快照
        var fromCache: Bool
        /// 最近一次网络加载失败
        var offline: Bool
        /// 数据来源
        var origin: DataOrigin

        init(fromCache: Bool, offline: Bool, origin: DataOrigin) {
            self.fromCache = fromCache
            self.offline = offline
            self.origin = origin
        }
    }

    /// 由「网络是否成功」+「本机有没有可用缓存」推出展示状态：
    /// 成功 → 在线；失败但有缓存 → 缓存 + 离线；失败且没缓存 → 离线无数据。
    static func loadState(networkSucceeded: Bool, cacheAvailable: Bool) -> LoadState {
        if networkSucceeded { return LoadState(fromCache: false, offline: false, origin: .network) }
        if cacheAvailable { return LoadState(fromCache: true, offline: true, origin: .cache) }
        return LoadState(fromCache: false, offline: true, origin: .none)
    }

    // MARK: 批量删除

    /// 批量删除阅读记录时要删的帖子：按历史 key 去重、丢掉没有 key 的条目，保持首次出现顺序。
    static func uniqueReadPosts(_ posts: [Post]) -> [Post] {
        var seen = Set<String>()
        var out: [Post] = []
        for post in posts {
            var key = post.historyKey
            if key.isEmpty { key = post.videoHistoryKey }
            if key.isEmpty { continue }
            if seen.insert(key).inserted { out.append(post) }
        }
        return out
    }

    /// 批量删除后的提示文案：按**实际删除数**说，不按选中数说。
    static func deleteMessage(kind: String, removed: Int) -> String {
        if removed > 0 { return "已删除 \(removed) 条\(kind)" }
        return "没有删除任何\(kind)（可能已经被删掉了）"
    }

    /// 视频所属帖子页的标题（找不到就返回视频自己的标题，不伪造）。
    static func parentTitle(for url: String,
                            in posts: [Post],
                            videos: [Post] = [],
                            daily: Post? = nil) -> String {
        guard let hit = videoPost(for: url, in: posts, videos: videos, daily: daily) else { return "" }
        if !hit.postUrl.isEmpty {
            let parent = restore(hit, in: posts)
            let title = parent.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
        }
        return hit.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
