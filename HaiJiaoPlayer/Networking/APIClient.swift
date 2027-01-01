import Foundation
// Linux（SwiftPM 单测）上 URLSession 在 FoundationNetworking 里；iOS 上不需要
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 默认服务器地址（与安卓版 `BuildConfig.DEFAULT_SERVER` 一致）
public let DefaultServerURL = "http://192.168.8.210:18765/"

/// 远端数据源。
///
/// 直译自安卓版 `com.haijiao.player.data.remote.RemoteDataSource` + `HomeHtmlParser`。
///
/// 策略：**优先用 `/api/posts` JSON；没有就降级解析首页 HTML。**
/// 这样服务端加不加 API，App 都能跑。
public final class APIClient {

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - 配置

    /// 补全协议和尾部斜杠，避免用户填错（照搬安卓版 `SettingsStore.normalizeUrl`）
    public static func normalizeServerURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return DefaultServerURL }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") { s = "http://\(s)" }
        if !s.hasSuffix("/") { s += "/" }
        return s
    }

    // MARK: - 探测

    /// 探测服务器是否可达（超时 3 秒）
    public func ping(baseUrl: String) async -> Bool {
        let base = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        cfg.timeoutIntervalForResource = 3
        let probe = URLSession(configuration: cfg)

        if let ok = await probeGet(probe, url: base + "api/posts"), ok { return true }
        // /api/posts 可能还没上线，退而求其次探根路径
        if let ok = await probeGet(probe, url: base), ok { return true }
        return false
    }

    private func probeGet(_ session: URLSession, url: String) -> Bool? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = 3
        let sem = DispatchSemaphore(value: 0)
        var result: Bool? = nil
        session.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse {
                result = (200..<400).contains(http.statusCode)
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 4)
        return result
    }

    // MARK: - 拉数据

    /// 拉取首页数据。返回 nil 表示 JSON API 不可用（调用方走 HTML 降级）。
    public func fetchPostsJSON(baseUrl: String) async -> PostsResponse? {
        let base = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        guard let body = await getString(base + "api/posts") else { return nil }
        let decoder = JSONDecoder()
        return try? decoder.decode(PostsResponse.self, from: Data(body.utf8))
    }

    /// 降级：解析首页 HTML。
    public func fetchHomeHTML(baseUrl: String) async -> HomeHtmlParser.ParsedHome? {
        let base = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        guard let body = await getString(base) else { return nil }
        return HomeHtmlParser.parseHome(body, baseUrl: base)
    }

    /// "换一个"：调服务端洗牌（302 → `/`），再从首页解析新的 daily。
    public func shuffleDaily(baseUrl: String) async -> Post? {
        let base = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        guard let body = await getString(base + "random-video") else { return nil }
        return HomeHtmlParser.parseHome(body, baseUrl: base).daily
    }

    /// 随机视频（服务端有 /api/random 就用，没有则本地随机）
    public func fetchRandomVideo(baseUrl: String, pool: [Post]) async -> Post? {
        let base = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        if let body = await getString(base + "api/random?type=video"),
           let remote = try? JSONDecoder().decode(RandomVideoResponse.self, from: Data(body.utf8)),
           !remote.url.isEmpty {
            var p = remote.toPost()
            p.url = UrlSanitizer.fix(p.url)
            return p
        }
        // 本地随机：只从有视频的池子里挑
        let playable = pool.filter { $0.playable }
        return playable.randomElement()
    }

    /// 打开帖子页，取出视频直链。
    public func resolveVideoURL(postUrl: String) async -> String? {
        guard let html = await getString(postUrl) else { return nil }
        return HomeHtmlParser.parseVideoURL(postHtml: html, postUrl: postUrl)
    }

    /// 打开帖子页，解析完整内容（正文 / 插图 / 视频）。
    public func fetchPostContent(postUrl: String) async -> PostContent? {
        guard let html = await getString(postUrl) else { return nil }
        return PostContentParser.parse(postHtml: html, postUrl: postUrl)
    }

    private func getString(_ url: String) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        // 用 dataTask + continuation（而不是 `session.data(for:)`），
        // 这样 Linux（SwiftPM 单测用的 corelibs-foundation）也能编译。
        let result: (Data, URLResponse)? = await withCheckedContinuation { cont in
            let task = session.dataTask(with: req) { data, resp, _ in
                if let data, let resp { cont.resume(returning: (data, resp)) }
                else { cont.resume(returning: nil) }
            }
            task.resume()
        }
        guard let (data, resp) = result else { return nil }
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}


/// 首页 HTML 解析（降级路径）。
///
/// 直译自安卓版 `HomeHtmlParser.parseHome`。
/// 首页结构（实测）：
///  - 每日一篇：`<a class="daily" href="...">标题</a>`
///  - 近三天新帖：`<details class="upd">` 里的 `<li>`
///  - 作者胶囊：`<a class="achip" data-a="作者名">作者名 154</a>`
///  - 全站列表：`<div id="plist">` 里的 `<li data-author="...">`
///
/// **实现要点**：全部走 `HTMLScanner`（带偏移量），
/// 避免 `range(of:)` 从文档开头搜导致"第二个标签读到第一个的结束标签"这种串位 bug。
public enum HomeHtmlParser {

    public struct ParsedHome {
        public var daily: Post?
        public var recent: [Post]
        public var authors: [Author]
        public var posts: [Post]
        public var videos: [Post]
    }

    public static func parseHome(_ html: String, baseUrl: String) -> ParsedHome {
        let scanner = HTMLScanner(html)

        // ---- 每日一篇 ----
        let daily: Post? = scanner.firstTag("a", requiringAttribute: "class", containingValue: "daily")
            .flatMap { tag -> Post? in
                let href = HTMLScanner.attribute("href", in: tag.raw)
                guard !href.isEmpty else { return nil }
                let abs = absolutize(href, baseUrl: baseUrl)
                return Post(id: MediaUrlResolver.fileId(of: abs),
                            author: MediaUrlResolver.author(from: abs),
                            title: scanner.text(of: tag, tagName: "a"),
                            date: "",
                            hasVideo: true,   // 每日一篇一定是视频帖
                            url: "",
                            postUrl: abs)
            }

        // ---- 作者胶囊 ----
        var authors: [Author] = []
        for tag in scanner.allTags("a", requiringAttribute: "data-a") {
            let name = HTMLScanner.attribute("data-a", in: tag.raw)
            if name.isEmpty { continue }
            let text = scanner.text(of: tag, tagName: "a")
            let parts = text.split(whereSeparator: { $0.isWhitespace })
            let count = parts.last.flatMap { Int($0) } ?? 0
            authors.append(Author(name: name, count: count))
        }

        // ---- 帖子列表：<li data-author="..."> ----
        var posts: [Post] = []
        for li in scanner.allTags("li", requiringAttribute: "data-author") {
            let author = HTMLScanner.attribute("data-author", in: li.raw)
            guard !author.isEmpty else { continue }

            // 在**这个 li 自己的范围内**找 <a href> 和 <b>
            let ns = html as NSString
            let liEnd = liEndOffset(html: html, from: li.offset)
            let liSlice = ns.substring(with: NSRange(location: li.offset, length: liEnd - li.offset))
            let liScanner = HTMLScanner(liSlice)

            guard let aTag = liScanner.firstTag("a", requiringAttribute: "href") else { continue }
            let href = HTMLScanner.attribute("href", in: aTag.raw)
            guard !href.isEmpty else { continue }
            let abs = absolutize(href, baseUrl: baseUrl)
            let title = liScanner.text(of: aTag, tagName: "a")

            // 日期：<b style="color:#e67e22">[2026-12-31]</b>
            var date = ""
            if let bTag = liScanner.firstTag("b") {
                let raw = liScanner.text(of: bTag, tagName: "b")
                let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                if let m = HTMLScanner.firstMatch(cleaned, pattern: "\\d{4}-\\d{2}-\\d{2}") {
                    date = m
                } else {
                    let short = cleaned.trimmingCharacters(in: CharacterSet.whitespaces)
                    if HTMLScanner.firstMatch(short, pattern: "^\\d{2}-\\d{2}$") != nil {
                        let year = Calendar(identifier: .gregorian)
                            .component(.year, from: Date())
                        date = "\(year)-\(short)"
                    }
                }
            }
            let hasVideo = li.raw.contains("vyes")
                || liSlice.contains("vyes")
            posts.append(Post(id: MediaUrlResolver.fileId(of: abs), author: author, title: title,
                              date: date, hasVideo: hasVideo, url: "", postUrl: abs))
        }

        // 近三天：首页已经排好序，取前面的
        let recent = Array(posts.prefix(20))

        return ParsedHome(daily: daily, recent: recent, authors: authors,
                          posts: posts, videos: [])
    }

    /// 打开帖子页，抽出 `<video src>`，转成绝对可播直链。
    public static func parseVideoURL(postHtml: String, postUrl: String) -> String? {
        let scanner = HTMLScanner(postHtml)
        guard let tag = scanner.firstTag("video", requiringAttribute: "src") else { return nil }
        let src = HTMLScanner.attribute("src", in: tag.raw)
        guard !src.isEmpty else { return nil }
        return MediaUrlResolver.resolveMediaUrl(src, baseUrl: postUrl)
    }

    // MARK: - 工具

    /// 找到 `<li ...>` 对应的 `</li>` 的偏移（找不到就取到文档末尾）
    private static func liEndOffset(html: String, from offset: Int) -> Int {
        let ns = html as NSString
        let r = ns.range(of: "</li>", options: [.caseInsensitive],
                         range: NSRange(location: offset, length: ns.length - offset))
        if r.location == NSNotFound { return ns.length }
        return r.location
    }

    /// 相对 href → 绝对 URL（保持编码态）
    static func absolutize(_ href: String, baseUrl: String) -> String {
        if href.hasPrefix("http://") || href.hasPrefix("https://") { return href }
        guard let b = URLComponents(string: baseUrl), let host = b.host else { return href }
        let scheme = b.scheme ?? "http"
        let port = b.port.map { ":\($0)" } ?? ""
        let path: String
        if href.hasPrefix("/") {
            path = href
        } else {
            var segs = b.percentEncodedPath.split(separator: "/").map(String.init)
            if !segs.isEmpty { segs.removeLast() }
            for s in href.split(separator: "/").map(String.init) {
                if s == "." || s.isEmpty { continue }
                if s == ".." { if !segs.isEmpty { segs.removeLast() } }
                else { segs.append(s) }
            }
            path = "/" + segs.joined(separator: "/")
        }
        return "\(scheme)://\(host)\(port)\(path)"
    }
}


