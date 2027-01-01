import SwiftUI

/// 首页数据模型（对应安卓版 `HomeViewModel`）。
///
/// 相比 1.0.1 的改动：
///  - **不再 ping + load 双探测**：`load` 一次请求直接走「JSON API → HTML 降级」，
///    连不上时把错误落到 `errorMessage`，已有数据保留，界面不闪空。
///  - **并发保护**：每次 `load` / `shuffleDaily` / `randomVideo` 都会递增令牌，
///    只有最新一次的结果能落地（旧的响应直接丢弃），避免慢请求覆盖新数据。
///  - 每日一篇只认服务端给的真实推荐：缺失时不本地随机冒充。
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

    private let api = APIClient()
    private var loadToken = 0
    private var shuffleToken = 0
    private var randomToken = 0

    public init() {}

    /// 只在接收数据时归一化一次，视图重绘时不再处理 URL。
    public var dailyPost: Post? { daily }

    /// 是否已经有可展示的数据（用于「刷新保留旧数据」的判断）
    public var hasData: Bool {
        !authors.isEmpty || !posts.isEmpty || daily != nil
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

    /// 加载首页数据。
    ///
    /// 单次探测：先 `/api/posts` JSON，不可用再降级解析首页 HTML。
    /// 失败时保留上一次成功的数据（断网时收藏/历史仍然能用）。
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
                loadedFromJSON = true
                // 列表可用时只补每日一篇，HTML 失败也不覆盖 API 列表。
                if apiDaily == nil, let home = await api.fetchHomeHTML(baseUrl: base) {
                    guard token == loadToken else { return }
                    if let htmlDaily = resolvedDaily(home.daily, baseUrl: base) {
                        daily = htmlDaily
                    }
                }
                return
            }
        }
        guard token == loadToken else { return }

        // ---- 2) 降级：解析首页 HTML ----
        guard let parsed = await api.fetchHomeHTML(baseUrl: base) else {
            guard token == loadToken else { return }
            errorMessage = "无法连接 \(base)"
            return
        }
        guard token == loadToken else { return }
        let htmlDaily = resolvedDaily(parsed.daily, baseUrl: base)
        if parsed.posts.isEmpty && parsed.authors.isEmpty && htmlDaily == nil {
            errorMessage = "无法读取首页"
            return
        }
        authors = HomeCatalog.authors(api: parsed.authors, posts: parsed.posts)
        posts = parsed.posts
        videos = parsed.videos.isEmpty ? parsed.posts.filter { $0.playable } : parsed.videos
        daily = htmlDaily
        loadedFromJSON = false
    }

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
    public func randomVideo(_ baseUrl: String) async -> Post? {
        guard !randomLoading else { return nil }
        randomToken += 1
        let token = randomToken
        randomLoading = true
        defer { if token == randomToken { randomLoading = false } }

        if let p = await api.fetchRandomVideo(baseUrl: baseUrl, pool: videos), p.playable {
            guard token == randomToken else { return nil }
            return p
        }
        guard token == randomToken else { return nil }

        let pool = HomeCatalog.randomPool(videos: videos, posts: posts, daily: daily)
        let candidates = pool.filter { $0.playable || !$0.safePostUrl.isEmpty }
        guard let picked = candidates.randomElement() else { return nil }
        if picked.playable { return picked }
        guard let url = await api.resolveVideoURL(postUrl: picked.safePostUrl) else { return nil }
        guard token == randomToken else { return nil }
        var out = picked
        out.url = url
        return out
    }

    /// 清掉错误提示（例如用户已经看到过）
    public func clearError() {
        errorMessage = nil
    }
}
