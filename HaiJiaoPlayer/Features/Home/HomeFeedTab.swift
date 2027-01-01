import SwiftUI

/// 首页 tab：每日一篇 + 随便看 + 搜索框 + 作者列表。
/// 默认**不**铺开全部帖子：只有主动搜索才展示全站结果。
@MainActor
struct HomeFeedTab: View {

    @ObservedObject var model: HomeViewModel
    let toast: @MainActor (String) -> Void

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var library = LibraryStore.shared

    @State private var query = ""
    @State private var filter = HomeCatalog.Filter()
    @State private var randomPost: Post?

    var body: some View {
        GeometryReader { geo in
            let columns = HomeCatalog.columnCount(forWidth: Double(geo.size.width))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let message = model.errorMessage {
                        errorBanner(message)
                    }
                    dailySection
                    randomCard
                    HomeSearchField(placeholder: "搜索标题或作者", text: $query)
                    if trimmedQuery.isEmpty {
                        authorSection(columns: columns)
                    } else {
                        HomeFilterBar(filter: $filter, showRead: !settings.incognito)
                        resultSection(columns: columns)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
            .refreshable { await model.load(settings.serverURL) }
            .scrollDismissesKeyboard(.immediately)
        }
        .background(HomePalette.screen(scheme).ignoresSafeArea())
        .navigationTitle("海角")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.load(settings.serverURL) }
                } label: {
                    if model.loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(model.loading)
                .accessibilityLabel("刷新")
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
        }
        .navigationDestination(item: $randomPost) { post in
            PlayerView(url: post.safeUrl, title: post.title, author: post.author, date: post.date)
        }
    }

    // MARK: - 派生状态

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 无痕模式不按阅读状态筛选（历史读取为空）
    private var effectiveFilter: HomeCatalog.Filter {
        var f = filter
        if settings.incognito { f.read = .all }
        return f
    }

    private var results: [Post] {
        HomeCatalog.select(posts: model.posts,
                           query: trimmedQuery,
                           filter: effectiveFilter,
                           isRead: { library.isRead($0) })
    }

    // MARK: - 错误横幅

    private func errorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "wifi.exclamationmark")
                Text(model.hasData ? "连不上服务器，下面是已经加载过的内容" : "连不上服务器")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if !model.hasData {
                Text("请确认已连接家里 WiFi，并检查服务器地址设置。收藏和历史仍然可以在下面两个 tab 里查看。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                Button {
                    Task { await model.load(settings.serverURL) }
                } label: {
                    Text("重试").font(.footnote.weight(.semibold))
                }
                .buttonStyle(.borderless)
                NavigationLink {
                    SettingsView()
                } label: {
                    Text("改地址").font(.footnote.weight(.semibold))
                }
                .buttonStyle(.borderless)
            }
        }
        .homeCard(scheme, radius: 16)
    }

    // MARK: - 每日一篇

    @ViewBuilder private var dailySection: some View {
        if let daily = model.dailyPost {
            DailyCard(post: daily, shuffling: model.shuffling) {
                Task { await model.shuffleDaily(settings.serverURL) }
            }
        } else if model.loading && !model.hasData {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在读取每日一篇…").font(.footnote).foregroundStyle(.secondary)
            }
            .homeCard(scheme, radius: 18)
        } else {
            // 每日缺失时不随机冒充：给空态 + 换一篇
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("每日一篇", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(HomePalette.accent(scheme))
                    Spacer()
                    Button {
                        Task { await model.shuffleDaily(settings.serverURL) }
                    } label: {
                        Text(model.shuffling ? "换一篇中…" : "换一篇")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.shuffling)
                }
                Text("暂无推荐").font(.subheadline.weight(.medium))
                Text("服务端暂时没有给推荐，可以点「换一篇」试试。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .homeCard(scheme, radius: 18)
        }
    }

    // MARK: - 随便看

    private var randomCard: some View {
        Button {
            guard !model.randomLoading else { return }
            Task {
                if let post = await model.randomVideo(settings.serverURL) {
                    randomPost = post
                } else {
                    toast("没有可播放的视频")
                }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "shuffle").font(.title3.weight(.semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.randomLoading ? "找片中…" : "随便看").font(.headline)
                    Text("随机挑一个视频直接播放").font(.caption).opacity(0.85)
                }
                Spacer(minLength: 0)
                if model.randomLoading {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: "play.circle.fill").font(.title3)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [HomePalette.accent(scheme), HomePalette.accentDeep(scheme)],
                                         startPoint: .leading, endPoint: .trailing))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.randomLoading)
    }

    // MARK: - 作者列表

    @ViewBuilder private func authorSection(columns: Int) -> some View {
        let authors = model.authors
        HStack(spacing: 8) {
            Text("作者（\(authors.count)）").font(.subheadline.weight(.semibold))
            Spacer()
            if model.loading {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.top, 2)

        if authors.isEmpty {
            if model.loading && !model.hasData {
                Text("正在读取作者列表…").font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("服务器还没有返回作者列表，可以点右上角刷新，或到设置里检查服务器地址。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .homeCard(scheme, radius: 14)
            }
        } else {
            Text("选一个作者，或在上方搜索标题 / 作者来看帖子。")
                .font(.caption)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: homeGridColumns(columns), alignment: .leading, spacing: 12) {
                ForEach(authors) { author in
                    AuthorCard(author: author, toast: toast)
                }
            }
        }
    }

    // MARK: - 搜索结果

    @ViewBuilder private func resultSection(columns: Int) -> some View {
        let list = results
        HStack(spacing: 8) {
            Text("搜索结果（\(list.count)）").font(.subheadline.weight(.semibold))
            Spacer()
            if !effectiveFilter.isDefault || !trimmedQuery.isEmpty {
                Button {
                    query = ""
                    filter = HomeCatalog.Filter()
                } label: {
                    Text("重置").font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
            }
        }
        if list.isEmpty {
            HomeEmptyState(icon: "magnifyingglass",
                           title: "没有找到相关帖子",
                           detail: "试试更短的关键词，也可以用作者名搜索。",
                           actionLabel: "重置筛选",
                           action: {
                               query = ""
                               filter = HomeCatalog.Filter()
                           })
        } else {
            PostGrid(posts: list, columns: columns, sequence: list, toast: toast)
        }
    }
}

/// 「每日一篇」大卡片（对齐安卓版 `ui/home/HomeScreen.kt` 的 DailyCard）。
@MainActor
public struct DailyCard: View {

    let post: Post
    let shuffling: Bool
    let sequence: [Post]
    let onShuffle: () -> Void

    @Environment(\.colorScheme) private var scheme

    public init(post: Post, shuffling: Bool = false, sequence: [Post] = [], onShuffle: @escaping () -> Void) {
        self.post = post
        self.shuffling = shuffling
        self.sequence = sequence
        self.onShuffle = onShuffle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("每日一篇", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button(action: onShuffle) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                        Text(shuffling ? "换一篇中…" : "换一篇")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.22)))
                }
                .buttonStyle(.plain)
                .disabled(shuffling)
            }

            NavigationLink(value: HomeRoute.post(post, sequence)) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(HomeCatalog.displayTitle(post))
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 8) {
                        if !post.author.isEmpty {
                            Text(post.author)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.88))
                                .lineLimit(1)
                        }
                        if !post.date.isEmpty {
                            Text(post.date)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        Spacer(minLength: 0)
                        Text("阅读这篇")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.16))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(HomePalette.hero(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: HomePalette.accent(scheme).opacity(scheme == .dark ? 0.30 : 0.18),
                radius: 12, x: 0, y: 6)
    }
}

/// 作者卡片（可收藏作者 + 点进作者帖子页）
@MainActor
private struct AuthorCard: View {

    let author: Author
    let toast: @MainActor (String) -> Void

    @ObservedObject private var library = LibraryStore.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let saved = library.isAuthorSaved(author.name)
        HStack(spacing: 8) {
            NavigationLink(value: HomeRoute.author(author.name)) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle().fill(HomePalette.accentSoft(scheme))
                        Text(String(author.name.prefix(1)))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HomePalette.accent(scheme))
                    }
                    .frame(width: 34, height: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(author.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(author.count > 0 ? "\(author.count) 篇" : "查看帖子")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                let now = library.toggleAuthor(author.name)
                toast(now ? "已收藏作者" : "已取消收藏作者")
            } label: {
                Image(systemName: saved ? "star.fill" : "star")
                    .font(.footnote)
                    .foregroundStyle(saved ? HomePalette.accent(scheme) : Color.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(saved ? "取消收藏作者" : "收藏作者")
        }
        .homeCard(scheme, radius: 14)
    }
}
