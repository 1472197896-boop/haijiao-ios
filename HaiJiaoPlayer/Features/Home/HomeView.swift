import SwiftUI

/// 底部三个主区（对应安卓版 `HomeScreen.kt` 的 destinations）
enum HomeTab: Int, Hashable, CaseIterable {
    case home = 0
    case saved = 1
    case history = 2

    var title: String {
        switch self {
        case .home: return "首页"
        case .saved: return "收藏"
        case .history: return "历史"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house"
        case .saved: return "bookmark"
        case .history: return "clock.arrow.circlepath"
        }
    }
}

/// 首页内的导航目的地（值驱动，交给外层 `NavigationStack` 的 `navigationDestination` 处理）
enum HomeRoute: Hashable {
    /// 帖子详情 + 上一篇/下一篇顺序
    case post(Post, [Post])
    /// 播放页（1.3.0：带同帖 playlist、帖子标题与帖子页地址，供播放器
    /// 「上一段/下一段/自动连播」与进度元数据用）
    case player(url: String, title: String, author: String, date: String,
                playlist: [PlayerVideo], postTitle: String, postUrl: String)
    /// 作者帖子页
    case author(String)
}

/// 统一的播放页入口。
///
/// 组 B 的 `PlayerView.init(url:title:author:date:playlist:postTitle:postUrl:)`：
/// `playlist` 元素是 `(url: String, title: String)`，默认空；这里把路由里的
/// `[PlayerVideo]` 映射成元组。首页所有播放入口都走这一个函数，签名变化只改这一处。
@MainActor
func homePlayer(url: String, title: String, author: String, date: String,
                playlist: [PlayerVideo] = [], postTitle: String = "",
                postUrl: String = "") -> some View {
    PlayerView(url: url, title: title, author: author, date: date,
               playlist: playlist.map { (url: $0.url, title: $0.title) },
               postTitle: postTitle, postUrl: postUrl)
}

/// 首页：首页 / 收藏 / 历史 三个主区。
///
/// 默认只给「每日一篇 + 随便看 + 作者列表」，只有选了作者或主动搜索才展示帖子列表；
/// 断网时收藏与历史仍然可用（都来自本地 LibraryStore / PlayProgressStore）。
@MainActor
public struct HomeView: View {

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @StateObject private var model = HomeViewModel()
    @State private var tab: HomeTab = .home
    @State private var toastText: String?
    @State private var toastTask: Task<Void, Never>?

    public init() {}

    public var body: some View {
        TabView(selection: $tab) {
            HomeFeedTab(model: model, toast: showToast)
                .tabItem { Label(HomeTab.home.title, systemImage: HomeTab.home.icon) }
                .tag(HomeTab.home)

            HomeSavedTab(model: model, tab: $tab, toast: showToast)
                .tabItem { Label(HomeTab.saved.title, systemImage: HomeTab.saved.icon) }
                .tag(HomeTab.saved)

            HomeHistoryTab(model: model, tab: $tab, toast: showToast)
                .tabItem { Label(HomeTab.history.title, systemImage: HomeTab.history.icon) }
                .tag(HomeTab.history)
        }
        .tint(HomePalette.accent(scheme))
        .navigationDestination(for: HomeRoute.self) { route in
            switch route {
            case .post(let post, let sequence):
                PostDetailView(post: post, sequence: sequence)
            case .player(let url, let title, let author, let date, let playlist, let postTitle, let postUrl):
                homePlayer(url: url, title: title, author: author, date: date,
                           playlist: playlist, postTitle: postTitle, postUrl: postUrl)
            case .author(let name):
                AuthorPostsView(author: name, model: model)
            }
        }
        .overlay(alignment: .bottom) { toastLayer }
        // 设置入口放在根层：任何 tab 都能进设置（Tab 子页的 toolbar 真机上可能不显示）
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
        }
        .task {
            // 首页数据只加载一次；断网时保留已有数据，可下拉刷新或在错误横幅点「重试」。
            if !model.hasData && !model.loading {
                await model.load(settings.serverURL)
            }
        }
        .onChange(of: settings.serverURL) { _, newValue in
            // 换服务器后「随便看」的去重记忆作废（旧服务器的 key 没有意义）
            model.resetRandomMemory()
            Task { await model.load(newValue) }
        }
    }

    @ViewBuilder private var toastLayer: some View {
        if let text = toastText {
            HomeToast(text: text)
                .padding(.bottom, 72)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) { toastText = text }
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if Task.isCancelled { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastText == text { toastText = nil }
            }
        }
    }
}
