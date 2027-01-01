import SwiftUI

/// 首页：每日一篇（有可用的帖子页时）和作者列表。
@MainActor
public struct HomeView: View {

    @EnvironmentObject private var settings: AppSettings
    @StateObject private var model = HomeViewModel()

    public init() {}

    public var body: some View {
        List {
            // ---- 每日一篇（对齐安卓版 HomeScreen.kt 的 DailyCard）----
            //
            // 旧版本把 daily 加载进 `model.daily` 就再也没用过，
            // 首页根本没有这个入口 —— 这就是用户说的"每日那个帖子"点不出来的原因。
            if let daily = model.dailyPost {
                Section {
                    DailyCard(post: daily, shuffling: model.shuffling) {
                        Task { await model.shuffleDaily(settings.serverURL) }
                    }
                }
            }

            if let err = model.errorMessage {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("连不上服务器").font(.headline).foregroundStyle(.red)
                        Text(err).font(.caption).foregroundStyle(.secondary)
                        Text("请确认已连接家里 WiFi，或到设置里改地址")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("重试") { Task { await model.load(settings.serverURL) } }
                    }
                    .padding(.vertical, 6)
                }
            }

            Section("作者（\(model.authors.count)）") {
                ForEach(model.authors) { author in
                    NavigationLink {
                        AuthorPostsView(author: author.name, model: model)
                    } label: {
                        HStack {
                            Text(author.name).font(.body)
                            Spacer()
                            if author.count > 0 {
                                Text("\(author.count)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }

            if model.postsByAuthor.isEmpty && model.errorMessage == nil && !model.loading {
                Section {
                    Text("没有读到作者列表").foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("海角")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
        .overlay {
            if model.loading && model.authors.isEmpty {
                ProgressView()
            }
        }
        .refreshable { await model.load(settings.serverURL) }
        .task {
            if model.authors.isEmpty {
                await model.load(settings.serverURL)
            }
        }
        .onChange(of: settings.serverURL) { _, newValue in
            Task { await model.load(newValue) }
        }
    }
}

/// 首页数据模型（对应安卓版 `HomeViewModel`）
@MainActor
public final class HomeViewModel: ObservableObject {

    @Published public var authors: [Author] = []
    @Published public var posts: [Post] = []
    @Published public var videos: [Post] = []
    @Published public private(set) var daily: Post?
    @Published public var loading = false
    @Published public var errorMessage: String?
    /// 「换一个」进行中
    @Published public var shuffling = false

    private let api = APIClient()

    /// 只在接收数据时归一化一次，视图重绘时不再处理 URL。
    public var dailyPost: Post? { daily }

    private func resolvedDaily(_ candidate: Post?, baseUrl: String) -> Post? {
        guard let candidate else { return nil }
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

    public func load(_ baseUrl: String) async {
        loading = true
        errorMessage = nil
        defer { loading = false }

        guard await api.ping(baseUrl: baseUrl) else {
            errorMessage = "无法连接 \(baseUrl)"
            return
        }

        if let json = await api.fetchPostsJSON(baseUrl: baseUrl) {
            let apiDaily = resolvedDaily(json.daily, baseUrl: baseUrl)
            if !json.posts.isEmpty || apiDaily != nil {
                authors = json.authors
                posts = json.posts
                // videos[] 可能没有 has_video，保留原有的直链筛选逻辑。
                videos = json.videos.isEmpty ? json.posts.filter { $0.playable } : json.videos
                daily = apiDaily
                // 列表可用时只补每日一篇，HTML 失败也不覆盖 API 列表。
                if apiDaily == nil, let home = await api.fetchHomeHTML(baseUrl: baseUrl) {
                    daily = resolvedDaily(home.daily, baseUrl: baseUrl)
                }
                return
            }
        }

        // ---- 降级：解析 HTML ----
        guard let parsed = await api.fetchHomeHTML(baseUrl: baseUrl) else {
            errorMessage = "无法读取首页"
            return
        }
        authors = parsed.authors
        posts = parsed.posts
        videos = parsed.videos
        daily = resolvedDaily(parsed.daily, baseUrl: baseUrl)
    }

    /// 「换一个」：服务端洗牌（`GET /random-video` → 302 → 首页 HTML），
    /// 跟安卓版 `HomeViewModel.shuffle()` 一致。
    public func shuffleDaily(_ baseUrl: String) async {
        guard !shuffling else { return }
        shuffling = true
        defer { shuffling = false }
        let candidate = await api.shuffleDaily(baseUrl: baseUrl)
        if let post = resolvedDaily(candidate, baseUrl: baseUrl) {
            daily = post
        }
    }

    /// 某作者的帖子（按日期倒序）
    public func posts(for author: String) -> [Post] {
        posts.filter { $0.author == author }
            .sorted { $0.date > $1.date }
    }

    /// "随便看"：随机给一个有视频的帖子直链。
    public func randomVideo(_ baseUrl: String) async -> Post? {
        if let p = await api.fetchRandomVideo(baseUrl: baseUrl, pool: videos), p.playable {
            return p
        }
        let candidates = posts.filter { $0.showsVideoBadge && !$0.safePostUrl.isEmpty }
        guard let picked = candidates.randomElement() else { return nil }
        guard let url = await api.resolveVideoURL(postUrl: picked.safePostUrl) else { return nil }
        var out = picked
        out.url = url
        return out
    }
}

/// 某个作者的帖子列表
@MainActor
public struct AuthorPostsView: View {

    let author: String
    @ObservedObject var model: HomeViewModel
    @EnvironmentObject private var settings: AppSettings

    public init(author: String, model: HomeViewModel) {
        self.author = author
        self.model = model
    }

    public var body: some View {
        List {
            ForEach(model.posts(for: author)) { post in
                NavigationLink {
                    PostDetailView(post: post)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(post.title.isEmpty ? "（无标题）" : post.title)
                            .font(.body)
                            .lineLimit(2)
                        if !post.date.isEmpty {
                            Text(post.shortDate)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .navigationTitle(author)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 「每日一篇」大卡片（对齐安卓版 `ui/home/HomeScreen.kt` 的 `DailyCard`）。
///
/// - 顶部：标题 + 「换一个」
/// - 主体：日期 + 标题
/// - 点标题 → 进帖子详情页（正文 / 插图 / 视频）
@MainActor
public struct DailyCard: View {

    let post: Post
    let shuffling: Bool
    let onShuffle: () -> Void

    public init(post: Post, shuffling: Bool = false, onShuffle: @escaping () -> Void) {
        self.post = post
        self.shuffling = shuffling
        self.onShuffle = onShuffle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("🎬 每日一篇")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Spacer()
                Button(action: onShuffle) {
                    Text(shuffling ? "换一换…" : "🔄 换一个")
                        .font(.subheadline)
                        .foregroundStyle(.blue)
                }
                .buttonStyle(.borderless)
                .disabled(shuffling)
            }

            NavigationLink {
                PostDetailView(post: post)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(post.title.isEmpty ? "（无标题）" : post.title)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)

                    HStack(spacing: 10) {
                        if !post.date.isEmpty {
                            Text(post.date)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Text("查看详情 ›")
                            .font(.caption)
                            .foregroundStyle(.blue)
                    }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 6)
    }
}
