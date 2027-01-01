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
    /// - query 非空：标题或作者包含关键词（忽略大小写）
    /// - 两者都空：返回空数组（首页只展示每日一篇 + 随便看 + 作者列表）
    /// - 排序：日期新的在前（`oldest` 时反序），没有日期的排最后，同日期保持原顺序
    public static func select(posts: [Post],
                              author: String = "",
                              query: String = "",
                              filter: Filter = .standard,
                              isRead: (Post) -> Bool = { _ in false }) -> [Post] {
        let name = author.trimmingCharacters(in: .whitespacesAndNewlines)
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty && term.isEmpty { return [] }

        var matched: [Post] = []
        for post in posts {
            let postAuthor = post.author.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && postAuthor != name { continue }
            if !term.isEmpty {
                let hitTitle = contains(post.title, term)
                let hitAuthor = contains(post.author, term)
                if !hitTitle && !hitAuthor { continue }
            }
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
    public static func sortedByDate(_ posts: [Post], order: DateOrder) -> [Post] {
        let indexed = posts.enumerated().map { (index: $0.offset, post: $0.element) }
        let sorted = indexed.sorted { lhs, rhs in
            let ld = lhs.post.date.trimmingCharacters(in: .whitespacesAndNewlines)
            let rd = rhs.post.date.trimmingCharacters(in: .whitespacesAndNewlines)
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
