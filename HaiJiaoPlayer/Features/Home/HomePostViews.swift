import SwiftUI

/// 筛选条：内容类型（全部 / 仅视频 / 纯图文）+ 阅读状态 + 日期排序。
@MainActor
struct HomeFilterBar: View {

    @Binding var filter: HomeCatalog.Filter
    /// 无痕模式不显示阅读状态筛选（历史为空）
    var showRead: Bool = true

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("类型", selection: $filter.media) {
                ForEach(HomeCatalog.MediaFilter.allCases) { item in
                    Text(item.label).tag(item)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 8) {
                if showRead {
                    Menu {
                        Picker("阅读状态", selection: $filter.read) {
                            ForEach(HomeCatalog.ReadFilter.allCases) { item in
                                Text(item.label).tag(item)
                            }
                        }
                    } label: {
                        chip(icon: "book", text: filter.read.label)
                    }
                }
                Menu {
                    Picker("排序", selection: $filter.order) {
                        ForEach(HomeCatalog.DateOrder.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                } label: {
                    chip(icon: "arrow.up.arrow.down", text: filter.order.label)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func chip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2.weight(.semibold))
            Text(text).font(.caption.weight(.semibold))
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(HomePalette.accent(scheme))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(HomePalette.accentSoft(scheme)))
    }
}

/// 帖子卡片网格（iPhone 单列 / iPad 两列），点击进详情并带上「上一篇/下一篇」顺序。
@MainActor
struct PostGrid: View {

    let posts: [Post]
    let columns: Int
    /// 详情页的上一篇/下一篇顺序
    let sequence: [Post]
    let toast: @MainActor (String) -> Void

    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var library = LibraryStore.shared

    var body: some View {
        LazyVGrid(columns: homeGridColumns(columns), alignment: .leading, spacing: 12) {
            ForEach(posts.indices, id: \.self) { index in
                let post = posts[index]
                PostCard(post: post,
                         readCount: readCount(post),
                         isRead: library.isRead(post),
                         saved: library.isPostSaved(post),
                         route: HomeRoute.post(post, sequence)) {
                    let now = library.togglePost(post)
                    toast(now ? "已收藏" : "已取消收藏")
                }
            }
        }
    }

    /// 已读次数：只有真正读过（有记录）才显示，缺键返回 nil，避免「已读 1 次」误导；无痕模式不显示
    private func readCount(_ post: Post) -> Int? {
        if settings.incognito { return nil }
        return library.readCounts()[post.historyKey]
    }
}

/// 单条帖子卡片
@MainActor
struct PostCard: View {

    let post: Post
    let readCount: Int?
    let isRead: Bool
    let saved: Bool
    let route: HomeRoute
    let onToggleSave: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            NavigationLink(value: route) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(HomeCatalog.displayTitle(post))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        if post.showsVideoBadge {
                            HomeBadge(text: "视频", icon: "play.circle.fill")
                        }
                        if isRead {
                            HomeBadge(text: "已读", icon: "checkmark.circle.fill")
                        }
                        if !post.date.isEmpty {
                            Text(HomeCatalog.shortDate(post.date))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 6) {
                        if !post.author.isEmpty {
                            Text(post.author)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let count = readCount {
                            Text("已读 \(count) 次")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(HomePalette.accent(scheme))
                        }
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleSave) {
                Image(systemName: saved ? "bookmark.fill" : "bookmark")
                    .font(.footnote)
                    .foregroundStyle(saved ? HomePalette.accent(scheme) : Color.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(saved ? "取消收藏" : "收藏")
        }
        .homeCard(scheme, radius: 14)
    }
}

/// 作者帖子页：展示该作者的帖子，支持搜索 / 筛选 / 排序。
@MainActor
struct AuthorPostsView: View {

    let author: String
    @ObservedObject var model: HomeViewModel

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var library = LibraryStore.shared

    @State private var query = ""
    @State private var filter = HomeCatalog.Filter()
    @State private var toastText: String?

    var body: some View {
        GeometryReader { geo in
            let columns = HomeCatalog.columnCount(forWidth: Double(geo.size.width))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if model.showsOfflineBanner {
                        HomeOfflineBanner(fromCache: model.fromCache,
                                          savedAtMs: model.snapshotSavedAtMs,
                                          refreshing: model.loading) {
                            Task { await model.load(settings.serverURL) }
                        }
                    }
                    authorHeader
                    HomeSearchField(placeholder: "搜索 \(author) 的帖子（空格分隔多个词）", text: $query)
                    HomeFilterBar(filter: $filter, showRead: !settings.incognito)
                    resultSection(columns: columns)
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .background(HomePalette.screen(scheme).ignoresSafeArea())
        .navigationTitle(author)
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) { toastLayer }
    }

    private var effectiveFilter: HomeCatalog.Filter {
        var f = filter
        if settings.incognito { f.read = .all }
        return f
    }

    private var results: [Post] {
        HomeCatalog.select(posts: model.posts,
                           author: author,
                           query: query,
                           filter: effectiveFilter,
                           isRead: { library.isRead($0) })
    }

    private var authorHeader: some View {
        let saved = library.isAuthorSaved(author)
        let total = model.posts(for: author).count
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(HomePalette.accentSoft(scheme))
                Text(String(author.prefix(1)))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(HomePalette.accent(scheme))
            }
            .frame(width: 46, height: 46)

            VStack(alignment: .leading, spacing: 2) {
                Text(author).font(.headline).lineLimit(1)
                Text(total > 0 ? "\(total) 篇帖子" : "暂无帖子")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)

            Button {
                let now = library.toggleAuthor(author)
                flash(now ? "已收藏作者" : "已取消收藏作者")
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: saved ? "star.fill" : "star").font(.footnote)
                    Text(saved ? "已收藏" : "收藏").font(.caption.weight(.semibold))
                }
                .foregroundStyle(saved ? Color.white : HomePalette.accent(scheme))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(saved ? HomePalette.accent(scheme) : HomePalette.accentSoft(scheme)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(saved ? "取消收藏作者" : "收藏作者")
        }
        .homeCard(scheme, radius: 18)
    }

    @ViewBuilder private func resultSection(columns: Int) -> some View {
        let list = results
        if list.isEmpty {
            HomeEmptyState(icon: "tray",
                           title: "这个作者没有符合条件的帖子",
                           detail: "换个筛选条件，或返回作者列表看看。",
                           actionLabel: "重置筛选",
                           action: {
                               query = ""
                               filter = HomeCatalog.Filter()
                           })
        } else {
            Text("\(list.count) 篇").font(.caption).foregroundStyle(.secondary)
            PostGrid(posts: list, columns: columns, sequence: list, toast: flash)
        }
    }

    @ViewBuilder private var toastLayer: some View {
        if let text = toastText {
            HomeToast(text: text)
                .padding(.bottom, 28)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    private func flash(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) { toastText = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastText == text { toastText = nil }
            }
        }
    }
}

// MARK: - 1.3.0：离线横幅 / 继续观看 / 继续阅读

/// 让 `PlayProgress` 满足 Core 的「继续观看」协议（属性名与协议完全一致，空扩展即可）。
extension PlayProgress: HomeContinueWatchingItem {}

/// 离线横幅：所有 Tab / 搜索 / 作者页顶部显示，带「刷新」按钮。
@MainActor
struct HomeOfflineBanner: View {

    /// 当前展示的是本机快照（而不是内存里上次拉到的数据）
    let fromCache: Bool
    /// 快照抓取时间（毫秒时间戳）
    let savedAtMs: Int64?
    let refreshing: Bool
    let onRefresh: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(headline)
                    .font(.caption.weight(.semibold))
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            Button(action: onRefresh) {
                Text(refreshing ? "刷新中…" : "刷新")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HomePalette.accent(scheme))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(HomePalette.accentSoft(scheme)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(refreshing)
            .accessibilityLabel("重新加载首页")
        }
        .homeCard(scheme, radius: 14)
    }

    private var headline: String {
        fromCache ? "离线：正在显示上次的缓存内容" : "离线：连不上服务器，显示的是已加载过的内容"
    }

    private var detail: String {
        if fromCache, let savedAtMs {
            return "缓存时间 " + HomeOfflineBanner.timeText(savedAtMs) + " · 点「刷新」重试"
        }
        return "点「刷新」重试；收藏和历史仍然可用"
    }

    /// 缓存时间显示（本地时区 `MM-dd HH:mm`）
    static func timeText(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

/// 「继续观看」卡片的数据：把 `PlayProgress` + 目录元数据揉成展示需要的东西。
struct ContinueWatchingModel: Hashable {
    let url: String
    let title: String
    let author: String
    let date: String
    /// 0...100，nil 不显示进度条（不知道时长就不猜）
    let percent: Int?
    /// 「看到 mm:ss」
    let trailing: String
    /// 所属帖子标题（传给播放器显示用，可为空）
    let postTitle: String
    /// 所属帖子页地址（传给播放器记进度元数据用，可为空）
    let postUrl: String
}

/// 首页顶部「继续观看 / 继续阅读」卡片（1.3.0）。
@MainActor
struct HomeContinueCard: View {

    let icon: String
    /// 小标题：「继续观看」/「继续阅读」
    let kicker: String
    let title: String
    /// 副标题：作者 · 日期
    let subtitle: String
    let percent: Int?
    /// 右侧短文案：「看到 12:34」/「继续阅读」
    let trailing: String

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle().fill(HomePalette.accentSoft(scheme))
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(HomePalette.accent(scheme))
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(kicker)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(HomePalette.accent(scheme))
                    Spacer(minLength: 0)
                    Text(trailing)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(HomePalette.accent(scheme))
                        .lineLimit(1)
                }
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let percent {
                    ProgressView(value: Double(percent), total: 100)
                        .tint(HomePalette.accent(scheme))
                }
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .homeCard(scheme, radius: 16)
        .contentShape(Rectangle())
    }
}
