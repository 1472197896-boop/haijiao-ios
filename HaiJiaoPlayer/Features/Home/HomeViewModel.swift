import SwiftUI

/// 首页数据模型（对应安卓版 `HomeViewModel`）。
///
/// 1.1.1：
///  - **不再 ping + load 双探测**：`load` 一次请求直接走「JSON API → HTML 降级」，
///    连不上时把错误落到 `errorMessage`，已有数据保留，界面不闪空。
///  - **并发保护**：每次 `load` / `shuffleDaily` / `randomVideo` 都会递增令牌，
///    只有最新一次的结果能落地（旧的响应直接丢弃），避免慢请求覆盖新数据。
///  - 每日一篇只认服务端给的真实推荐：缺失时不本地随机冒充。
///
/// 1.3.0：
///  - **离线快照**：`load` 先读 `HomeSnapshotStore`（组 A，`Core/HomeSnapshot.swift`）把缓存顶上来，
///    网络成功后再落盘；网络失败保留缓存并置 `offline`，界面显示离线横幅 + 刷新按钮。
///  - **`fromCache` / `offline`** 两个状态位交给各 Tab 显示横幅。
///  - **「随便看」去重**：避开最近看过的（无痕只用内存）和上一次挑中的；池子只剩一条时允许重复。
@MainActor
public final class HomeViewModel: ObservableObject {

    @Published public var authors: [Author] = []
    @Published public var posts: [Post] = []
    @Published public var videos: [Post] = []
    @Published public private(set) var daily: Post?
    @Published public var loading = false
    @Published public var errorMessage: String?
    /// 「换一篇」进行中
    @Published public var shuffling = false
    /// 「随便看」解析视频直链中
    @Published public var randomLoading = false
    /// 最近一次成功加载是否来自 JSON API（HTML 降级时为 false）
    @Published public private(set) var loadedFromJSON = false

    // MARK: - 1.3.0：离线状态

    /// 当前展示的数据来自本机快照（还没拿到网络数据，或网络失败后回退到快照）
    @Published public private(set) var fromCache = false
    /// 最近一次网络加载失败（离线横幅）
    @Published public private(set) var offline = false
    /// 当前数据的抓取时间（毫秒时间戳；nil = 没有快照）
    @Published public private(set) var snapshotSavedAtMs: Int64?

    private let api = APIClient()
    private var loadToken = 0
    private var shuffleToken = 0
    private var randomToken = 0
    /// 服务端 `recent`（只用于写快照，界面不直接用）
    private var recentPosts: [Post] = []
    /// 「随便看」去重记忆（只在内存里；无痕模式也只靠它）
    private var randomMemory = HomeCatalog.RandomMemory(limit: 8)

    public init() {}

    /// 只在接收数据时归一化一次，视图重绘时不再处理 URL。
    public var dailyPost: Post? { daily }

    /// 是否已经有可展示的数据（用于「刷新保留旧数据」的判断）
    public var hasData: Bool {
        !authors.isEmpty || !posts.isEmpty || daily != nil
    }

    /// 是否应该显示离线横幅（离线或正在看缓存）
    public var showsOfflineBanner: Bool {
        offline || fromCache
    }

    private func resolvedDaily(_ candidate: Post?, baseUrl: String) -> Post? {
        guard let candidate = candidate else { return nil }
        let post = DailyPostResolver.normalize(candidate, baseUrl: baseUrl)
        guard let url = URL(string: post.postUrl),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              !url.path.isEmpty, url.path != "/" else { return nil }
        return post
    }

    /// 按作者分组的帖子
    public var postsByAuthor: [String: [Post]] {
        var dict: [String: [Post]] = [:]
        for p in posts {
            dict[p.author, default: []].append(p)
        }
        return dict
    }

    // MARK: - 加载

    /// 加载首页数据。
    ///
    /// 单次探测：先 `/api/posts` JSON，不可用再降级解析首页 HTML。
    /// 失败时保留上一次成功的数据（断网时收藏/历史仍然能用）。
    /// 1.3.0：加载前先把本机快照顶上来（仅当当前没有数据时），成功后落盘快照。
    public func load(_ baseUrl: String) async {
        let base = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else {
            errorMessage = "服务器地址为空，请到设置里填写"
            return
        }
        loadToken += 1
        let token = loadToken
        loading = true
        errorMessage = nil
        defer { if token == loadToken { loading = false } }

        // ---- 0) 本机快照先顶上来（已有数据时不覆盖，避免下拉刷新闪回旧内容）----
        var showingCache = fromCache
        if !hasData, let cached = HomeSnapshotStore.load(baseUrl: base) {
            guard token == loadToken else { return }
            apply(cached)
            showingCache = true
            fromCache = true
        }

        // ---- 1) JSON API ----
        if let json = await api.fetchPostsJSON(baseUrl: base) {
            guard token == loadToken else { return }
            let apiDaily = resolvedDaily(json.daily, baseUrl: base)
            if !json.posts.isEmpty || apiDaily != nil {
                let listAuthors = HomeCatalog.authors(api: json.authors, posts: json.posts)
                let listVideos = json.videos.isEmpty ? json.posts.filter { $0.playable } : json.videos
                authors = listAuthors
                posts = json.posts
                videos = listVideos
                daily = apiDaily
                recentPosts = json.recent
                loadedFromJSON = true
                // 列表可用时只补每日一篇，HTML 失败也不覆盖 API 列表。
                if apiDaily == nil, let home = await api.fetchHomeHTML(baseUrl: base) {
                    guard token == loadToken else { return }
                    if let htmlDaily = resolvedDaily(home.daily, baseUrl: base) {
                        daily = htmlDaily
                    }
                }
                guard token == loadToken else { return }
                finishSuccess(base: base)
                return
            }
        }
        guard token == loadToken else { return }

        // ---- 2) 降级：解析首页 HTML ----
        guard let parsed = await api.fetchHomeHTML(baseUrl: base) else {
            guard token == loadToken else { return }
            errorMessage = "无法连接 \(base)"
            finishFailure(showingCache: showingCache)
            return
        }
        guard token == loadToken else { return }
        let htmlDaily = resolvedDaily(parsed.daily, baseUrl: base)
        if parsed.posts.isEmpty && parsed.authors.isEmpty && htmlDaily == nil {
            errorMessage = "无法读取首页"
            finishFailure(showingCache: showingCache)
            return
        }
        authors = HomeCatalog.authors(api: parsed.authors, posts: parsed.posts)
        posts = parsed.posts
        videos = parsed.videos.isEmpty ? parsed.posts.filter { $0.playable } : parsed.videos
        daily = htmlDaily
        recentPosts = parsed.recent
        loadedFromJSON = false
        finishSuccess(base: base)
    }

    /// 网络成功：清掉离线/缓存标记并落盘快照
    private func finishSuccess(base: String) {
        fromCache = false
        offline = false
        let now = HomeSnapshot.nowMs()
        snapshotSavedAtMs = now
        let snapshot = HomeSnapshot(baseUrl: HomeSnapshotStore.normalizedBase(base),
                                    savedAtMs: now,
                                    fromJSON: loadedFromJSON,
                                    authors: authors,
                                    daily: daily,
                                    recent: recentPosts,
                                    posts: posts,
                                    videos: videos,
                                    videoCount: videos.count,
                                    postCount: posts.count)
        HomeSnapshotStore.save(snapshot)
    }

    /// 网络失败：保留已有数据，按「有没有缓存」决定离线状态
    private func finishFailure(showingCache: Bool) {
        let state = HomeCatalog.loadState(networkSucceeded: false,
                                          cacheAvailable: showingCache && hasData)
        fromCache = state.fromCache
        offline = state.offline
    }

    /// 把快照内容装进内存
    private func apply(_ snapshot: HomeSnapshot) {
        authors = snapshot.authors
        posts = snapshot.posts
        videos = snapshot.videos.isEmpty ? snapshot.posts.filter { $0.playable } : snapshot.videos
        daily = resolvedDaily(snapshot.daily, baseUrl: snapshot.baseUrl)
        recentPosts = snapshot.recent
        loadedFromJSON = snapshot.fromJSON
        snapshotSavedAtMs = snapshot.savedAtMs
    }

    // MARK: - 换一篇 / 随便看

    /// 「换一个」：服务端洗牌（`GET /random-video` → 302 → 首页 HTML），
    /// 跟安卓版 `HomeViewModel.shuffle()` 一致。
    ///
    /// 注意：**每日一篇只能是服务端真实返回的**，洗牌失败就保持原来那篇，
    /// 绝不用本地帖子随机冒充。
    public func shuffleDaily(_ baseUrl: String) async {
        guard !shuffling else { return }
        shuffleToken += 1
        let token = shuffleToken
        shuffling = true
        defer { if token == shuffleToken { shuffling = false } }
        let candidate = await api.shuffleDaily(baseUrl: baseUrl)
        guard token == shuffleToken else { return }
        if let post = resolvedDaily(candidate, baseUrl: baseUrl) {
            daily = post
        }
    }

    /// 某作者的帖子（按日期倒序，空日期排最后）
    public func posts(for author: String) -> [Post] {
        HomeCatalog.select(posts: posts, author: author, filter: HomeCatalog.Filter(order: .newest))
    }

    /// "随便看"：随机给一个有视频的帖子直链；没有可播的就返回 nil（不伪造）。
    ///
    /// 1.3.0：避开 `avoiding`（调用方传「最近看过的」，无痕时传空 → 只用内存记忆）
    /// 和上一次挑中的；池子只剩一条时允许重复。
    public func randomVideo(_ baseUrl: String, avoiding: Set<String> = []) async -> Post? {
        guard !randomLoading else { return nil }
        randomToken += 1
        let token = randomToken
        randomLoading = true
        defer { if token == randomToken { randomLoading = false } }

        let avoid = avoiding.union(randomMemory.avoiding)
        let last = randomMemory.lastKey ?? ""
        let rawPool = HomeCatalog.randomPool(videos: videos, posts: posts, daily: daily)
            .filter { $0.playable || !$0.safePostUrl.isEmpty }
        let candidates = HomeCatalog.randomPoolAvoiding(pool: rawPool, avoiding: avoid, lastKey: last)

        if let p = await api.fetchRandomVideo(baseUrl: baseUrl, pool: candidates), p.playable {
            guard token == randomToken else { return nil }
            let pickedKey = HomeCatalog.randomKey(p)
            // 服务端随机可能给到刚看过的：本地池子里还有别的就换一个，只剩它就允许重复
            if HomeCatalog.isAvoided(key: pickedKey, avoiding: avoid, lastKey: last),
               let alt = candidates.randomElement() {
                randomMemory.remember(HomeCatalog.randomKey(alt))
                return alt
            }
            randomMemory.remember(pickedKey)
            return p
        }
        guard token == randomToken else { return nil }

        guard let picked = candidates.randomElement() else { return nil }
        randomMemory.remember(HomeCatalog.randomKey(picked))
        if picked.playable { return picked }
        guard let url = await api.resolveVideoURL(postUrl: picked.safePostUrl) else { return nil }
        guard token == randomToken else { return nil }
        var out = picked
        out.url = url
        randomMemory.remember(HomeCatalog.randomKey(out))
        return out
    }

    /// 清掉错误提示（例如用户已经看到过）
    public func clearError() {
        errorMessage = nil
    }

    /// 清掉「随便看」的内存记忆（换服务器 / 清缓存时用）
    public func resetRandomMemory() {
        randomMemory.reset()
    }
}
