import SwiftUI

/// 首页：**只显示作者列表**（点谁看谁）。
///
/// 对应安卓版 `ui/home/HomeScreen.kt` 的作者胶囊区，
/// 但按需求"首页只显示作者列表"简化成一张列表。
@MainActor
public struct HomeView: View {

    @EnvironmentObject private var settings: AppSettings
    @StateObject private var model = HomeViewModel()

    public init() {}

    public var body: some View {
        List {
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
    @Published public var daily: Post?
    @Published public var loading = false
    @Published public var errorMessage: String?

    private let api = APIClient()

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

        if let json = await api.fetchPostsJSON(baseUrl: baseUrl),
           !(json.posts.isEmpty && json.daily == nil) {
            authors = json.authors
            posts = json.posts
            daily = json.daily
            // 注意：服务端 videos[] 里可能没有 has_video 字段（实测确实如此），
            // 所以过滤条件用 playable（有直链即可播），而不是 hasVideo。
            videos = json.videos.isEmpty ? json.posts.filter { $0.playable } : json.videos
            return
        }

        // ---- 降级：解析 HTML ----
        guard let parsed = await api.fetchHomeHTML(baseUrl: baseUrl) else {
            errorMessage = "无法读取首页"
            return
        }
        authors = parsed.authors
        posts = parsed.posts
        videos = parsed.videos
        daily = parsed.daily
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
