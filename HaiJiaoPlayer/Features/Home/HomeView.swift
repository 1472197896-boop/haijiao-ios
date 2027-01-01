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
    /// 播放页
    case player(url: String, title: String, author: String, date: String)
    /// 作者帖子页
    case author(String)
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
            case .player(let url, let title, let author, let date):
                PlayerView(url: url, title: title, author: author, date: date)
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
