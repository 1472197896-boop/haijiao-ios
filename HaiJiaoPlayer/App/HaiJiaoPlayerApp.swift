import SwiftUI
import Foundation

/// 青蓝色强调色（1.1.0 起全 App 统一，深浅色下都清晰可见）
private let haijiaoAccent = Color(red: 0.05, green: 0.55, blue: 0.55)

/// 设置页里需要二次确认的破坏性操作（都只清本机数据，不碰服务器）
private enum ClearTarget {
    case imageCache
    case reading
    case videoProgress
    case favorites

    var confirmTitle: String {
        switch self {
        case .imageCache: return "清除图片缓存？"
        case .reading: return "清除阅读记录？"
        case .videoProgress: return "清除观看进度？"
        case .favorites: return "清除全部收藏？"
        }
    }

    var confirmMessage: String {
        switch self {
        case .imageCache:
            return "会清空已缓存的图片，下次打开帖子时重新下载。"
        case .reading:
            return "会删除全部阅读历史、阅读次数和阅读位置，收藏不受影响。"
        case .videoProgress:
            return "会删除全部续播进度、观看次数和每次观看进度，收藏不受影响。"
        case .favorites:
            return "会删除收藏的全部帖子、作者、视频和图片，此操作不可恢复。"
        }
    }
}

/// App 入口。
///
/// 导航层级（对应安卓版 `ui/nav/BackNavigation.kt`）：
/// ```
/// 图片查看器(fullScreenCover) → 帖子详情 → 作者帖子列表 → 首页(作者列表) → 退出 App
///                    ↘ 设置页(NavigationLink) ↗
/// ```
/// iOS 上用 `NavigationStack` + `fullScreenCover` 天然实现这套分层：
///  - `NavigationStack` 负责 详情 → 作者列表 → 首页 的 push/pop
///  - `fullScreenCover` 负责图片查看器（盖在最上层，dismiss 回到详情）
///  - 系统的**右滑返回手势**天然可用（安卓版要自己写 `BackNavigation`）
@main
public struct HaiJiaoPlayerApp: App {

    @StateObject private var settings = AppSettings.shared

    public init() {}

    public var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(PlayProgressStore.shared)
                // 本地收藏 / 历史数据层（单例，视图也可以直接用 LibraryStore.shared）
                .environmentObject(LibraryStore.shared)
                .tint(haijiaoAccent)
                // 保持系统状态栏；不强制竖屏（iPad / 播放器横屏都要能用）
                .statusBarHidden(false)
        }
    }
}

/// 根视图：启动探测 + NavigationStack + 屏幕保护遮罩
public struct RootView: View {

    @EnvironmentObject private var settings: AppSettings
    @State private var probing = true
    @State private var reachable: Bool?

    public init() {}

    public var body: some View {
        NavigationStack {
            if probing {
                VStack(spacing: 14) {
                    ProgressView()
                    Text("正在连接服务器…").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HomeView()
            }
        }
        // 屏幕保护：App 不在前台时盖住整个界面（不泄露内容）
        .overlay {
            PrivacyShieldOverlay()
        }
        .task {
            // 启动探测 3 秒超时（对应安卓版 probeClient）
            // 先在 @MainActor 上取出地址，再进异步探测：避免 @Sendable 闭包
            // 跨隔离去读 @MainActor 状态的并发告警。
            let base = settings.serverURL
            let ok = await APIClient().ping(baseUrl: base)
            reachable = ok
            probing = false
        }
    }
}

/// 屏幕保护遮罩（iOS 版的「最近任务保护」）。
///
/// 监听 `AppSettings.protectScreen` 与 `scenePhase`：
/// 当「屏幕保护」开启且 App **不在前台**（切到后台 / 多任务切换器 / 控制中心拉下）时，
/// 用**不透明**遮罩盖住界面内容，避免系统在应用切换器里截图泄露。
///
/// 注意：iOS **不允许** App 阻止用户按系统截图键，截图仍然能截到内容 ——
/// 这里只做后台 / 应用切换时的遮罩，不做（也做不到）系统截图拦截。
///
/// 用法：在需要的界面叠一层 `.overlay { PrivacyShieldOverlay() }`
/// （根视图已自动叠加；`fullScreenCover` 里的播放器 / 图片查看器也可以自己加一层）。
public struct PrivacyShieldOverlay: View {

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.scenePhase) private var scenePhase

    public init() {}

    public var body: some View {
        if settings.protectScreen && scenePhase != .active {
            ZStack {
                // 完全不透明：应用切换器里不会透出任何内容
                Color(red: 0.05, green: 0.08, blue: 0.10)
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color(red: 0.10, green: 0.72, blue: 0.70))
                    Text("内容已隐藏")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("已开启屏幕保护，回到 App 后自动显示")
                        .font(.footnote)
                        .foregroundStyle(Color.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
            .transition(.opacity)
            .zIndex(999)
        }
    }
}

/// 设置页（对应安卓版 `ui/settings/SettingsScreen.kt`）
///
/// 分区：服务器地址 / 播放 / 隐私 / 阅读 / 本地数据 / 关于。
/// 所有破坏性操作都只清本机数据，不碰服务器，且都有二次确认。
@MainActor
public struct SettingsView: View {

    @EnvironmentObject private var settings: AppSettings
    @State private var draft = ""
    @State private var status: String?
    @State private var probing = false
    @State private var pendingClear: ClearTarget?
    @State private var toast: String?

    public init() {}

    public var body: some View {
        Form {
            serverSection
            playbackSection
            privacySection
            readingSection
            localDataSection
            aboutSection
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft = settings.serverURL }
        .confirmationDialog(
            LocalizedStringKey(pendingClear?.confirmTitle ?? "确认清除"),
            isPresented: Binding(
                get: { pendingClear != nil },
                set: { newValue in if !newValue { pendingClear = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("确认清除", role: .destructive) { runPendingClear() }
            Button("取消", role: .cancel) { pendingClear = nil }
        } message: {
            Text(pendingClear?.confirmMessage ?? "")
        }
    }

    // MARK: - 服务器地址

    private var serverSection: some View {
        Section("服务器地址") {
            TextField("http://192.168.8.210:18765/", text: $draft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("保存并测试") {
                settings.setServerURL(draft)
                let base = settings.serverURL
                draft = base
                status = nil
                Task { @MainActor in
                    probing = true
                    let ok = await APIClient().ping(baseUrl: base)
                    status = ok ? "✅ 连接成功" : "❌ 连不上，请检查地址和 WiFi"
                    probing = false
                }
            }
            if probing { ProgressView() }
            if let s = status {
                Text(s).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 播放

    private var playbackSection: some View {
        Section {
            Picker("长按倍速", selection: $settings.holdSpeed) {
                Text("1.5×").tag(1.5)
                Text("2×").tag(2.0)
                Text("2.5×").tag(2.5)
                Text("3×").tag(3.0)
            }
            Toggle("自动旋转", isOn: $settings.autoRotate)
        } header: {
            Text("播放")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("长按屏幕临时加速到所选倍速，松手后恢复你当前选择的倍速。")
                Text("App 会记住上次播放倍速（当前 \(speedText(settings.playSpeed))）。")
                Text("自动旋转关闭时，进入播放页会尽量保持竖屏；开启后不主动锁定方向。")
            }
        }
    }

    // MARK: - 隐私

    private var privacySection: some View {
        Section {
            Toggle("无痕模式", isOn: $settings.incognito)
            Toggle("屏幕保护", isOn: $settings.protectScreen)
        } header: {
            Text("隐私")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("无痕模式：不记录阅读历史、阅读次数、阅读位置、观看次数和每次观看进度，也不保存/恢复播放进度。收藏不受影响，仍可正常使用。")
                Text("屏幕保护：App 切到后台或打开应用切换器时用不透明遮罩盖住内容，避免最近任务预览泄露。iOS 不允许 App 阻止系统截图，截图仍可进行。")
            }
        }
    }

    // MARK: - 阅读

    private var readingSection: some View {
        Section {
            HStack(spacing: 10) {
                Text("字号")
                Slider(value: $settings.readerSize, in: 13...26, step: 0.5)
                Text("\(Int(settings.readerSize.rounded()))")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .trailing)
            }
            HStack(spacing: 10) {
                Text("行距")
                Slider(value: $settings.readerSpacing, in: 1.2...2.2, step: 0.1)
                Text(String(format: "%.1f", settings.readerSpacing))
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .trailing)
            }
            Picker("纸张", selection: $settings.readerPaper) {
                Text("跟随系统").tag(0)
                Text("暖纸").tag(1)
                Text("夜间").tag(2)
            }
            .pickerStyle(.segmented)

            Text("预览：海角播放器，阅读排版随设置实时变化。")
                .font(.system(size: CGFloat(settings.readerSize)))
                .lineSpacing(CGFloat(max(0, settings.readerSpacing - 1.0) * settings.readerSize))
                .foregroundStyle(paperPreviewForeground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(paperPreviewBackground, in: RoundedRectangle(cornerRadius: 8))
        } header: {
            Text("阅读")
        } footer: {
            Text("字号、行距、纸张用于帖子详情页正文，修改后立即生效。")
        }
    }

    private var paperPreviewBackground: Color {
        switch settings.readerPaper {
        case 1: return Color(red: 0.96, green: 0.925, blue: 0.843)
        case 2: return Color(red: 0.067, green: 0.075, blue: 0.086)
        default: return Color.accentColor.opacity(0.06)
        }
    }

    private var paperPreviewForeground: Color {
        switch settings.readerPaper {
        case 1: return Color(red: 0.16, green: 0.13, blue: 0.09)
        case 2: return Color(white: 0.88)
        default: return Color.primary
        }
    }

    // MARK: - 本地数据

    private var localDataSection: some View {
        Section {
            Button {
                pendingClear = .imageCache
                toast = nil
            } label: {
                Label("清除图片缓存", systemImage: "photo.on.rectangle.angled")
            }
            Button {
                pendingClear = .reading
                toast = nil
            } label: {
                Label("清除阅读记录", systemImage: "book.closed")
            }
            Button {
                pendingClear = .videoProgress
                toast = nil
            } label: {
                Label("清除观看进度", systemImage: "clock.arrow.circlepath")
            }
            Button(role: .destructive) {
                pendingClear = .favorites
                toast = nil
            } label: {
                Label("清除全部收藏", systemImage: "heart.slash")
            }
            if let toast {
                Text(toast).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("本地数据")
        } footer: {
            Text("只清理本机数据，不会改动服务器上的任何内容。无痕模式下历史本来就不会保存。")
        }
    }

    // MARK: - 关于

    private var aboutSection: some View {
        Section("关于") {
            HStack {
                Text("版本")
                Spacer()
                Text("1.1.1 (4)").foregroundStyle(.secondary)
            }
            Text("海角播放器 · iOS 版").font(.footnote)
            Text("纯局域网访问，不联公网、无广告 SDK、无统计 SDK。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - 工具

    private func speedText(_ value: Double) -> String {
        String(format: "%g×", value)
    }

    private func runPendingClear() {
        guard let target = pendingClear else { return }
        pendingClear = nil
        switch target {
        case .imageCache:
            URLCache.shared.removeAllCachedResponses()
            RemoteImageCache.shared.removeAll()
            toast = "已清除图片缓存"
        case .reading:
            LibraryStore.shared.clearReading()
            toast = "已清除阅读记录（收藏不受影响）"
        case .videoProgress:
            PlayProgressStore.shared.clearAll()
            LibraryStore.shared.clearVideoHistory()
            toast = "已清除观看进度和观看次数"
        case .favorites:
            LibraryStore.shared.clearFavorites()
            toast = "已清除全部收藏"
        }
    }
}
