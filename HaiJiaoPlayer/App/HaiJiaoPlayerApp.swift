import SwiftUI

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
                // 强制竖屏（对齐安卓版"目标手机竖屏优先"；播放页内部全屏）
                .statusBarHidden(false)
        }
    }
}

/// 根视图：启动探测 + NavigationStack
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

/// 设置页（对应安卓版 `ui/settings/SettingsScreen.kt`）
public struct SettingsView: View {

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var status: String?
    @State private var probing = false

    public init() {}

    public var body: some View {
        Form {
            Section("服务器地址") {
                TextField("http://192.168.8.210:18765/", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("保存并测试") {
                    settings.setServerURL(draft)
                    Task {
                        probing = true
                        let ok = await APIClient().ping(baseUrl: settings.serverURL)
                        status = ok ? "✅ 连接成功" : "❌ 连不上，请检查地址和 WiFi"
                        probing = false
                    }
                }
                if probing { ProgressView() }
                if let s = status {
                    Text(s).font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section("播放进度") {
                Button("清空全部播放进度", role: .destructive) {
                    PlayProgressStore.shared.clearAll()
                    status = "已清空"
                }
            }

            Section("关于") {
                Text("海角播放器 · iOS 版").font(.footnote)
                Text("纯局域网访问，不联公网、无广告 SDK、无统计 SDK。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft = settings.serverURL }
    }
}
