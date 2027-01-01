import SwiftUI
import UIKit

/// 远端图片的内存缓存（**只在内存里**，进程退出即消失）。
///
/// `NSCache` 本身线程安全，所以这个类型不加 @MainActor ——
/// 预取（prefetch）可以在后台任务里直接塞缓存，回主线程时图片已经就绪。
///
/// 无痕模式下**完全不读不写**这个缓存（见 `RemoteImageLoader.load`）。
public final class RemoteImageCache {

    public static let shared = RemoteImageCache()

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 60
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    public func image(for url: String) -> UIImage? {
        guard !url.isEmpty else { return nil }
        return cache.object(forKey: url as NSString)
    }

    public func store(_ image: UIImage, for url: String, cost: Int) {
        guard !url.isEmpty else { return }
        cache.setObject(image, forKey: url as NSString, cost: max(0, cost))
    }

    public func removeAll() {
        cache.removeAllObjects()
    }
}

/// URLSession 配置。
///
/// - 正常模式：`URLSession.shared`（走系统 URLCache，设置页"清除图片缓存"能清掉它）
/// - 无痕模式：单独的 ephemeral 会话，**`urlCache = nil` + 禁用请求缓存**，不往磁盘写任何东西
enum RemoteImageSession {

    static let incognito: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        return URLSession(configuration: cfg)
    }()

    static let timeout: TimeInterval = 20
}

/// 单张远程图片的加载器（视图用 `@StateObject` 持有）。
///
/// 所有状态都在主线程更新；网络等待用 async/await，不阻塞主线程。
@MainActor
public final class RemoteImageLoader: ObservableObject {

    @Published public private(set) var image: UIImage?
    @Published public private(set) var failed: Bool = false
    @Published public private(set) var loading: Bool = false

    /// 最近一次请求的 URL（用来判断"换图了"）
    private var loadedURL: String = ""
    /// 当前请求的标识，切图时丢弃过期响应
    private var generation: Int = 0

    public init() {}

    /// 是否正在无痕模式（读一次 `AppSettings.shared.incognito`）
    public static var incognito: Bool {
        AppSettings.shared.incognito
    }

    /// 加载图片。
    ///
    /// - 同一 URL 已经加载成功 → 直接返回（不重复请求）
    /// - 换成别的 URL → 先清掉旧图，避免串图
    /// - 无痕模式：不读内存缓存、不写缓存、请求也不走缓存
    public func load(_ urlString: String, incognito hidden: Bool? = nil) async {
        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)

        if loadedURL != raw {
            loadedURL = raw
            image = nil
            failed = false
        }
        guard !raw.isEmpty, let url = URL(string: raw) else {
            failed = true
            loading = false
            return
        }
        if image != nil { return }

        let secret = hidden ?? RemoteImageLoader.incognito

        // 内存缓存（无痕不读）
        if !secret, let cached = RemoteImageCache.shared.image(for: raw) {
            image = cached
            failed = false
            loading = false
            return
        }

        generation += 1
        let myGeneration = generation
        loading = true
        failed = false

        var request = URLRequest(url: url)
        request.timeoutInterval = RemoteImageSession.timeout
        if secret {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        let session = secret ? RemoteImageSession.incognito : URLSession.shared

        do {
            let (data, response) = try await session.data(for: request)
            // 期间切了图 / 视图消失 → 丢弃这次结果
            guard myGeneration == generation, loadedURL == raw else { return }
            if Task.isCancelled { return }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                loading = false
                failed = (image == nil)
                return
            }
            guard let decoded = UIImage(data: data) else {
                loading = false
                failed = true
                return
            }
            image = decoded
            failed = false
            loading = false
            if !secret {
                RemoteImageCache.shared.store(decoded, for: raw, cost: data.count)
            }
        } catch {
            if Task.isCancelled { return }
            if let urlError = error as? URLError, urlError.code == .cancelled { return }
            guard myGeneration == generation, loadedURL == raw else { return }
            loading = false
            if image == nil { failed = true }
        }
    }

    /// 清空当前图片（切页 / 关闭查看器时调用）
    public func reset() {
        generation += 1
        loadedURL = ""
        image = nil
        failed = false
        loading = false
    }

    /// 相邻页顺序预取（无痕模式跳过；`Task` 被取消就停）。
    ///
    /// 只按顺序加载 1~2 张，不并发轰炸服务器；失败静默忽略。
    public nonisolated static func prefetch(_ urlStrings: [String], incognito: Bool) async {
        guard !incognito else { return }
        for raw in urlStrings {
            if Task.isCancelled { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = URL(string: trimmed) else { continue }
            if RemoteImageCache.shared.image(for: trimmed) != nil { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = RemoteImageSession.timeout
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if Task.isCancelled { return }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    continue
                }
                guard let decoded = UIImage(data: data) else { continue }
                RemoteImageCache.shared.store(decoded, for: trimmed, cost: data.count)
            } catch {
                // 预取失败无所谓，真正显示时还会再试
                continue
            }
        }
    }
}

/// 统一的远程图片视图：加载中占位 / 失败可重试 / 无痕不落缓存。
///
/// 帖子里所有图片（正文插图、查看器）都走它，保证行为一致：
///  - 成功：按 `contentMode` 铺满/适应
///  - 加载中：灰底 + ProgressView
///  - 失败：灰底 + "图片加载失败" + 重试按钮（`showsRetry` 可关）
@MainActor
public struct RemoteImage: View {

    let url: String
    let contentMode: ContentMode
    let showsRetry: Bool
    let placeholderHeight: CGFloat
    /// 图片加载成功后点整张图的回调（帖子正文里用来打开查看器）。
    /// 只挂在"已经显示出来的图"上，这样失败态的"重试"按钮不会被抢手势。
    let onTap: (() -> Void)?

    @StateObject private var loader = RemoteImageLoader()
    @State private var retryToken = 0

    public init(url: String,
                contentMode: ContentMode = .fit,
                showsRetry: Bool = true,
                placeholderHeight: CGFloat = 180,
                onTap: (() -> Void)? = nil) {
        self.url = url
        self.contentMode = contentMode
        self.showsRetry = showsRetry
        self.placeholderHeight = placeholderHeight
        self.onTap = onTap
    }

    public var body: some View {
        ZStack {
            if let image = loader.image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .contentShape(Rectangle())
                    .onTapGesture { onTap?() }
            } else if loader.failed {
                failureView
            } else {
                loadingView
            }
        }
        .task(id: "\(url)#\(retryToken)") {
            await loader.load(url)
        }
    }

    private var loadingView: some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.12))
            ProgressView()
        }
        .frame(maxWidth: .infinity)
        .frame(height: placeholderHeight)
        .accessibilityLabel("图片加载中")
    }

    private var failureView: some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.12))
            VStack(spacing: 8) {
                Text("图片加载失败")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if showsRetry {
                    Button {
                        retryToken += 1
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: placeholderHeight)
    }
}
