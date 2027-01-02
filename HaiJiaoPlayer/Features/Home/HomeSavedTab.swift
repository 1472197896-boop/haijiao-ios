import SwiftUI

/// 收藏 tab：帖子 / 作者 / 视频 / 图片 四个分段。
/// 数据全部来自本地 `LibraryStore`，断网也能看；取消收藏立即刷新。
@MainActor
struct HomeSavedTab: View {

    @ObservedObject var model: HomeViewModel
    @Binding var tab: HomeTab
    let toast: @MainActor (String) -> Void

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var library = LibraryStore.shared

    @State private var segment: SavedSegment = .posts
    @State private var viewer: ImageViewerTarget?

    enum SavedSegment: String, CaseIterable, Identifiable, Hashable {
        case posts
        case authors
        case videos
        case images

        var id: String { rawValue }

        var label: String {
            switch self {
            case .posts: return "帖子"
            case .authors: return "作者"
            case .videos: return "视频"
            case .images: return "图片"
            }
        }
    }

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
                    Picker("分类", selection: $segment) {
                        ForEach(SavedSegment.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch segment {
                    case .posts:
                        postsSection(columns: columns)
                    case .authors:
                        authorsSection(columns: columns)
                    case .videos:
                        videosSection(columns: columns)
                    case .images:
                        imagesSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
        }
        .background(HomePalette.screen(scheme).ignoresSafeArea())
        .navigationTitle("收藏")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $viewer) { target in
            ImageViewerView(images: target.images, startIndex: target.index, title: target.title)
                // 1.3.0：全屏图片查看器也要有后台遮罩（根视图的 overlay 盖不到 fullScreenCover）；
                // 组 D 若在 `ImageViewerView` 内部也加了 `PrivacyShieldOverlay`，这里多一层也无害。
                .environmentObject(settings)
                .overlay { PrivacyShieldOverlay() }
        }
    }

    // MARK: - 帖子

    @ViewBuilder private func postsSection(columns: Int) -> some View {
        let saved = library.savedPosts().map { HomeCatalog.restore($0, in: model.posts) }
        if saved.isEmpty {
            HomeEmptyState(icon: "bookmark",
                           title: "还没有收藏帖子",
                           detail: "在帖子详情页点书签即可收藏；断网时也能在这里看到。",
                           actionLabel: "去首页看看",
                           action: { tab = .home })
        } else {
            Text("共 \(saved.count) 篇").font(.caption).foregroundStyle(.secondary)
            PostGrid(posts: saved, columns: columns, sequence: saved, toast: toast)
        }
    }

    // MARK: - 作者

    @ViewBuilder private func authorsSection(columns: Int) -> some View {
        let names = library.savedAuthors()
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted()
        if names.isEmpty {
            HomeEmptyState(icon: "star",
                           title: "还没有收藏作者",
                           detail: "在作者页或作者列表点星标即可收藏。",
                           actionLabel: "去首页看看",
                           action: { tab = .home })
        } else {
            Text("共 \(names.count) 位").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: homeGridColumns(columns), alignment: .leading, spacing: 12) {
                ForEach(names, id: \.self) { name in
                    HStack(spacing: 8) {
                        NavigationLink(value: HomeRoute.author(name)) {
                            HStack(spacing: 10) {
                                ZStack {
                                    Circle().fill(HomePalette.accentSoft(scheme))
                                    Text(String(name.prefix(1)))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(HomePalette.accent(scheme))
                                }
                                .frame(width: 34, height: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text("查看帖子").font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            let now = library.toggleAuthor(name)
                            toast(now ? "已收藏作者" : "已取消收藏作者")
                        } label: {
                            Image(systemName: "star.fill")
                                .font(.footnote)
                                .foregroundStyle(HomePalette.accent(scheme))
                                .frame(width: 30, height: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("取消收藏作者")
                    }
                    .homeCard(scheme, radius: 14)
                }
            }
        }
    }

    // MARK: - 视频

    @ViewBuilder private func videosSection(columns: Int) -> some View {
        let items = library.savedMedia().filter { $0.isVideo && !$0.url.isEmpty }
        if items.isEmpty {
            HomeEmptyState(icon: "play.rectangle",
                           title: "还没有收藏视频",
                           detail: "播放页点收藏，视频会出现在这里。",
                           actionLabel: "去首页看看",
                           action: { tab = .home })
        } else {
            Text("共 \(items.count) 个").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: homeGridColumns(columns), alignment: .leading, spacing: 12) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    let title = resolvedTitle(item)
                    let post = HomeCatalog.videoPost(for: item.url,
                                                     in: model.posts,
                                                     videos: model.videos,
                                                     daily: model.dailyPost)
                    HStack(spacing: 8) {
                        NavigationLink(value: HomeRoute.player(url: item.url,
                                                               title: title,
                                                               author: post?.author ?? "",
                                                               date: post?.date ?? "",
                                                               playlist: [],
                                                               postTitle: HomeCatalog.parentTitle(for: item.url,
                                                                                                  in: model.posts,
                                                                                                  videos: model.videos,
                                                                                                  daily: model.dailyPost),
                                                               postUrl: post?.postUrl ?? "")) {
                            HStack(spacing: 10) {
                                SavedMediaThumb(url: item.url, isVideo: true, side: 52)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(title)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(post?.author ?? "视频")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            let now = library.toggleMedia(url: item.url, title: title, isVideo: true)
                            toast(now ? "已收藏" : "已取消收藏")
                        } label: {
                            Image(systemName: "bookmark.fill")
                                .font(.footnote)
                                .foregroundStyle(HomePalette.accent(scheme))
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("取消收藏")
                    }
                    .homeCard(scheme, radius: 14)
                }
            }
        }
    }

    // MARK: - 图片

    @ViewBuilder private var imagesSection: some View {
        let items = library.savedMedia().filter { !$0.isVideo && !$0.url.isEmpty }
        if items.isEmpty {
            HomeEmptyState(icon: "photo.on.rectangle",
                           title: "还没有收藏图片",
                           detail: "看图时点收藏，图片会出现在这里。",
                           actionLabel: "去首页看看",
                           action: { tab = .home })
        } else {
            let gallery = items.map { $0.url }
            Text("共 \(items.count) 张").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10, alignment: .top)], spacing: 10) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    ZStack(alignment: .topTrailing) {
                        Button {
                            viewer = ImageViewerTarget(images: gallery,
                                                       index: index,
                                                       title: item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "图片" : item.title)
                        } label: {
                            SavedMediaThumb(url: item.url, isVideo: false, side: nil)
                        }
                        .buttonStyle(.plain)

                        Button {
                            let now = library.toggleMedia(url: item.url, title: item.title, isVideo: false)
                            toast(now ? "已收藏" : "已取消收藏")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.footnote)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(Color.white, Color.black.opacity(0.55))
                                .padding(5)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("取消收藏")
                    }
                }
            }
        }
    }

    // MARK: - 工具

    private func resolvedTitle(_ item: SavedMedia) -> String {
        let own = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        return HomeCatalog.playTitle(url: item.url,
                                     in: model.posts,
                                     videos: model.videos,
                                     daily: model.dailyPost)
    }
}

/// 全屏图片查看器的目标（收藏图片 / 画廊）
struct ImageViewerTarget: Identifiable, Hashable {
    let id = UUID()
    let images: [String]
    let index: Int
    let title: String
}

/// 收藏视频/图片的小缩略图；无痕模式不发任何网络请求。
@MainActor
struct SavedMediaThumb: View {

    let url: String
    let isVideo: Bool
    /// nil = 自适应宽度（正方形）；否则固定边长
    var side: CGFloat? = 56

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let side = side {
            thumb.frame(width: side, height: side)
        } else {
            thumb.aspectRatio(1, contentMode: .fit)
        }
    }

    private var thumb: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(HomePalette.accentSoft(scheme))

            if settings.incognito || isVideo || URL(string: url) == nil {
                Image(systemName: isVideo ? "play.rectangle.fill" : "photo")
                    .font(.title3)
                    .foregroundStyle(HomePalette.accent(scheme))
            } else {
                AsyncImage(url: URL(string: url)) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    case .failure:
                        Image(systemName: "photo")
                            .font(.title3)
                            .foregroundStyle(HomePalette.accent(scheme))
                    default:
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
