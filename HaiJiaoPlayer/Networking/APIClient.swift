import Foundation
// Linux（SwiftPM 单测）上 URLSession 在 FoundationNetworking 里；iOS 上不需要
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 默认服务器地址（与安卓版 `BuildConfig.DEFAULT_SERVER` 一致）
public let DefaultServerURL = "http://192.168.8.210:18765/"

/// 服务器地址校验结果（1.3.0 新增，供 `APIClient.normalizeServerURLStrict` / `urlError` 使用）
public enum ServerURLValidation: Equatable {
    /// 通过校验，附带归一化后的地址（带尾部斜杠）
    case valid(String)
    /// 不通过，附带中文错误文案
    case invalid(String)

    public var normalized: String? {
        if case .valid(let s) = self { return s }
        return nil
    }

    public var errorMessage: String? {
        if case .invalid(let m) = self { return m }
        return nil
    }
}

/// 「测试并保存」的结果（设置页展示 + 决定要不要落盘）
public enum ConnectionTestResult: Equatable {
    /// 校验通过 + 服务器确实是海角服务；附带归一化后的 base URL
    case success(String)
    /// 地址本身不合法（协议 / 主机 / 端口 / 公网明文 http …）
    case invalidURL(String)
    /// 连不上（超时 / 拒绝连接 / 断网）
    case unreachable(String)
    /// 能连上，但内容不像海角服务器（普通 200 页面不算成功）
    case notRecognized(String)

    public var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    /// 归一化后的地址（只有成功时才有）
    public var normalizedBaseURL: String? {
        if case .success(let u) = self { return u }
        return nil
    }

    public var message: String {
        switch self {
        case .success(let url):
            return "✅ 连接成功，已保存：\(url)"
        case .invalidURL(let m):
            return "⚠️ \(m)"
        case .unreachable(let m):
            return "❌ \(m)"
        case .notRecognized(let m):
            return "❌ \(m)"
        }
    }
}

/// 用来在取消回调里拿到正在跑的 `URLSessionDataTask`（线程安全）
private final class RequestBox: @unchecked Sendable {

    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func set(_ t: URLSessionDataTask) {
        lock.lock()
        if cancelled {
            lock.unlock()
            t.cancel()
            return
        }
        task = t
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        task = nil
        lock.unlock()
        t?.cancel()
    }
}

/// 远端数据源。
///
/// 直译自安卓版 `com.haijiao.player.data.remote.RemoteDataSource` + `HomeHtmlParser`。
///
/// 策略：**优先用 `/api/posts` JSON；没有就降级解析首页 HTML。**
/// 这样服务端加不加 API，App 都能跑。
///
/// 1.3.0 变更：
///  - 服务器地址**严格校验**（`normalizeServerURLStrict` / `urlError` / `isLanHost`）：
///    默认只允许内网明文 http，https 一律允许，`allowPublicHttp` 打开后放行公网 http；
///  - `ping` 变成**真实校验**（`/api/posts` 200 且 JSON 可解析，或首页能解析出
///    `data-author` / `daily`），普通 200 页面不再算成功；
///  - `getString` 请求**可取消**（`withTaskCancellationHandler` + `dataTask.cancel()`），
///    IO 类错误自动重试 1 次（400ms，可取消），HTTP 非 2xx 不重试，
///    任务取消时**原样抛 `CancellationError`**（不吞）；
///  - 无痕会话：`APIClient(incognito: true)` / `APIClient.session(incognito:)`。
public final class APIClient {

    private let session: URLSession
    /// 是否无痕会话（ephemeral：不落盘缓存、不存 cookie）。`init(session:)` 创建的为 false。
    public let isIncognito: Bool

    public init(session: URLSession = .shared) {
        self.session = session
        self.isIncognito = false
    }

    /// 按无痕开关创建（无痕时用 ephemeral 会话，不写磁盘缓存、不存 cookie）
    public init(incognito: Bool) {
        self.isIncognito = incognito
        self.session = APIClient.session(incognito: incognito)
    }

    /// 会话工厂：无痕 → ephemeral（`urlCache = nil`、无 cookie 存储）；否则 → `.shared`。
    ///
    /// 供组 D 的 `RemoteImageSession` 等复用，保证「无痕不落盘」只有一份实现。
    public static func session(incognito: Bool) -> URLSession {
        incognito ? APIClient.incognitoSession : .shared
    }

    /// 无痕会话（全局唯一，避免每次 `APIClient(incognito: true)` 都新建一个 URLSession）
    private static let incognitoSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()

    // MARK: - 配置：旧版兼容

    /// 补全协议和尾部斜杠，避免用户填错（照搬安卓版 `SettingsStore.normalizeUrl`）
    ///
    /// 1.3.0 起**不做校验**（老行为保留，供旧调用方 / 旧测试兼容）；
    /// 新代码请用 `normalizeServerURLStrict(_:allowPublicHttp:)`。
    public static func normalizeServerURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return DefaultServerURL }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") { s = "http://\(s)" }
        if !s.hasSuffix("/") { s += "/" }
        return s
    }

    /// 补尾部斜杠（不动其它内容）
    public static func ensureTrailingSlash(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return s }
        return s.hasSuffix("/") ? s : s + "/"
    }

    // MARK: - 配置：1.3.0 严格校验

    /// 主机是否内网 / 本机（转调 `LanHostPolicy`，判定规则只维护一份）
    public static func isLanHost(_ host: String) -> Bool {
        LanHostPolicy.isLanHost(host)
    }

    /// 严格校验 + 归一化服务器地址。
    ///
    /// 规则：
    ///  - 不能为空、不能含空白 / 控制字符、不能带用户名密码（`user:pass@`）；
    ///  - 协议只允许 `http` / `https`（不写协议按 `http` 处理）；其它协议直接拒绝；
    ///  - 主机必须是合法 IPv4 / IPv6 / 英文域名（不能为空、不能是 `999.1.1.1` 这种）；
    ///  - 端口必须是 1...65535 的数字；
    ///  - 不能带查询串（`?`）或片段（`#`）；
    ///  - `http` + 公网主机 + `allowPublicHttp == false` → 拒绝（`https` 一律允许）；
    ///  - 结果统一成 `scheme://host[:port][/path]/`（路径按段编码、保留合法 `%XX`）。
    ///
    /// - Returns: 归一化后的地址；不合法返回 `nil`（原因用 `urlError` 取）
    public static func normalizeServerURLStrict(_ raw: String, allowPublicHttp: Bool = false) -> String? {
        validateServerURL(raw, allowPublicHttp: allowPublicHttp).normalized
    }

    /// 校验服务器地址，返回中文错误文案；通过返回 `nil`。
    public static func urlError(_ raw: String, allowPublicHttp: Bool = false) -> String? {
        validateServerURL(raw, allowPublicHttp: allowPublicHttp).errorMessage
    }

    /// 校验 + 归一化（`normalizeServerURLStrict` / `urlError` 的共同实现）
    public static func validateServerURL(_ raw: String, allowPublicHttp: Bool = false) -> ServerURLValidation {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalid("请填写服务器地址") }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return .invalid("地址里不能有空格或换行")
        }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .invalid("地址里有非法字符")
        }

        // ---- 协议 ----
        var scheme = "http"
        var rest = trimmed
        if let r = rest.range(of: "://") {
            let head = String(rest[rest.startIndex..<r.lowerBound]).lowercased()
            guard head == "http" || head == "https" else {
                return .invalid("只支持 http:// 或 https:// 开头的地址")
            }
            scheme = head
            rest = String(rest[r.upperBound...])
        } else if rest.contains(":") && !rest.hasPrefix("[") {
            // 形如 "ftp:host" / "mailto:x" 但没有 "://"：按协议非法处理（IPv6 字面量除外）
            let head = String(rest[rest.startIndex..<rest.firstIndex(of: ":")!]).lowercased()
            if ["http", "https", "ftp", "file", "ws", "wss", "data", "javascript"].contains(head) {
                return .invalid("只支持 http:// 或 https:// 开头的地址")
            }
        }

        // ---- authority / path ----
        var authority = rest
        var tail = ""
        if let cut = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            authority = String(rest[rest.startIndex..<cut])
            tail = String(rest[cut...])
        }
        if tail.contains("?") || tail.contains("#") {
            return .invalid("服务器地址不能带查询参数（?）或锚点（#）")
        }
        // 凭据：authority 里出现 "@" 一律拒绝
        if authority.contains("@") {
            return .invalid("地址里不要带用户名或密码")
        }
        guard !authority.isEmpty else { return .invalid("缺少主机地址") }

        // ---- host / port ----
        var host = authority
        var port: Int? = nil
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return .invalid("IPv6 地址缺少右方括号 ]") }
            host = String(authority[authority.index(after: authority.startIndex)..<close])
            let after = String(authority[authority.index(after: close)...])
            if !after.isEmpty {
                guard after.hasPrefix(":") else { return .invalid("IPv6 地址格式不正确") }
                let p = String(after.dropFirst())
                guard !p.isEmpty, let n = Int(p), (1...65535).contains(n) else {
                    return .invalid("端口号必须是 1–65535 的数字")
                }
                port = n
            }
        } else if let colon = authority.lastIndex(of: ":") {
            host = String(authority[authority.startIndex..<colon])
            let p = String(authority[authority.index(after: colon)...])
            guard !p.isEmpty, let n = Int(p), (1...65535).contains(n) else {
                return .invalid("端口号必须是 1–65535 的数字")
            }
            port = n
        }
        guard !host.isEmpty else { return .invalid("缺少主机地址") }
        guard isValidHost(host) else {
            return .invalid("主机名格式不正确（请填 IP 或英文域名，例如 192.168.8.210）")
        }

        // ---- 明文 http 策略 ----
        if scheme == "http" && !allowPublicHttp && !LanHostPolicy.isLanHost(host) {
            return .invalid("默认只允许局域网 http 地址；公网地址请用 https，或在设置里打开“允许非内网明文地址”")
        }

        // ---- 归一化 ----
        let hostOut = host.contains(":") ? "[\(host.lowercased())]" : host.lowercased()
        var pathSegments = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        pathSegments = pathSegments.map { MediaUrlResolver.encodePathSegment($0) }
        var outPath = "/" + pathSegments.joined(separator: "/")
        if !outPath.hasSuffix("/") { outPath += "/" }

        var out = "\(scheme)://\(hostOut)"
        if let port { out += ":\(port)" }
        out += outPath
        return .valid(out)
    }

    /// 主机名是否合法：IPv6 字面量 / IPv4 字面量 / 英文域名（字母数字 `-` `.`）
    public static func isValidHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty, host.count <= 253 else { return false }
        if host.contains(":") {
            // IPv6：只允许十六进制数字、":"、"."（v4-mapped）
            var hasColon = false
            for c in host {
                if c == ":" { hasColon = true; continue }
                if c == "." { continue }
                guard c.isHexDigit, c.isASCII else { return false }
            }
            return hasColon
        }
        let allIPv4Chars = host.allSatisfy { ($0.isNumber && $0.isASCII) || $0 == "." }
        if allIPv4Chars {
            return LanHostPolicy.parseIPv4(host) != nil
        }
        // 域名：按 "." 分段，每段 1...63 个 [a-z0-9-]，不能以 "-" 开头或结尾
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            for c in label {
                guard c.isASCII, c.isLetter || c.isNumber || c == "-" else { return false }
            }
        }
        return true
    }

    // MARK: - 探测（真实校验）

    private enum ProbeOutcome {
        case ok
        case notRecognized
        case unreachable
    }

    /// 探测服务器是否可达**且确实是海角服务**（超时 3 秒）。
    ///
    /// 判定顺序：
    ///  1. `/api/posts`：HTTP 200 且 JSON 可解析（`PostsResponse` 或含 `posts` / `daily` / `authors`）；
    ///  2. 根页面：HTML 里能解析出 `data-author` 或 `daily`。
    ///
    /// 普通 200 页面（例如路由器登录页、nginx 欢迎页）**不算成功**。
    public func ping(baseUrl: String) async -> Bool {
        let base = APIClient.ensureTrailingSlash(baseUrl)
        guard !base.isEmpty else { return false }
        let outcome = await probe(base: base)
        return outcome == .ok
    }

    /// 「测试并保存」：先校验地址，再真实探测。
    ///
    /// - Returns: `.success(归一化地址)` 才允许落盘；其它情况**保留原配置和草稿**
    public func testConnection(baseUrl: String, allowPublicHttp: Bool) async -> ConnectionTestResult {
        if let err = APIClient.urlError(baseUrl, allowPublicHttp: allowPublicHttp) {
            return .invalidURL(err)
        }
        guard let base = APIClient.normalizeServerURLStrict(baseUrl, allowPublicHttp: allowPublicHttp) else {
            return .invalidURL("地址格式不正确，请检查后重试")
        }
        switch await probe(base: base) {
        case .ok:
            return .success(base)
        case .notRecognized:
            return .notRecognized("能连上 \(base)，但返回的内容不像海角服务器（/api/posts 和首页都解析不出来）")
        case .unreachable:
            return .unreachable("连不上 \(base)，请检查地址、端口和 WiFi 是否在同一局域网")
        }
    }

    private func probe(base: String) async -> ProbeOutcome {
        var sawAnyBody = false
        if let body = (try? await getString(base + "api/posts", timeout: 3)) ?? nil {
            sawAnyBody = true
            if APIClient.isParsablePostsJSON(body) { return .ok }
        }
        if Task.isCancelled { return .unreachable }
        if let body = (try? await getString(base, timeout: 3)) ?? nil {
            sawAnyBody = true
            if APIClient.looksLikeHomeHTML(body) { return .ok }
        }
        return sawAnyBody ? .notRecognized : .unreachable
    }

    /// `/api/posts` 的响应是不是可解析的 JSON
    public static func isParsablePostsJSON(_ body: String) -> Bool {
        let data = Data(body.utf8)
        guard !data.isEmpty else { return false }
        if (try? JSONDecoder().decode(PostsResponse.self, from: data)) != nil { return true }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if obj["posts"] is [Any] { return true }
        if obj["daily"] != nil || obj["authors"] != nil { return true }
        return false
    }

    /// 根页面是不是海角首页（能解析出 `data-author` 或 `daily`）
    public static func looksLikeHomeHTML(_ html: String) -> Bool {
        if html.contains("data-author") { return true }
        let parsed = HomeHtmlParser.parseHome(html, baseUrl: DefaultServerURL)
        return parsed.daily != nil || !parsed.posts.isEmpty
    }

    // MARK: - 拉数据

    /// 拉取首页数据。返回 nil 表示 JSON API 不可用（调用方走 HTML 降级）。
    public func fetchPostsJSON(baseUrl: String) async -> PostsResponse? {
        let base = APIClient.ensureTrailingSlash(baseUrl)
        guard let text = await fetchText(base + "api/posts") else { return nil }
        let decoder = JSONDecoder()
        return try? decoder.decode(PostsResponse.self, from: Data(text.utf8))
    }

    /// 降级：解析首页 HTML。
    public func fetchHomeHTML(baseUrl: String) async -> HomeHtmlParser.ParsedHome? {
        let base = APIClient.ensureTrailingSlash(baseUrl)
        guard let text = await fetchText(base) else { return nil }
        return HomeHtmlParser.parseHome(text, baseUrl: base)
    }

    /// "换一个"：调服务端洗牌（302 → `/`），再从首页解析新的 daily。
    public func shuffleDaily(baseUrl: String) async -> Post? {
        let base = APIClient.ensureTrailingSlash(baseUrl)
        guard let text = await fetchText(base + "random-video") else { return nil }
        return HomeHtmlParser.parseHome(text, baseUrl: base).daily
    }

    /// 随机视频（服务端有 /api/random 就用，没有则本地随机）
    public func fetchRandomVideo(baseUrl: String, pool: [Post]) async -> Post? {
        let base = APIClient.ensureTrailingSlash(baseUrl)
        if let text = await fetchText(base + "api/random?type=video"),
           let remote = try? JSONDecoder().decode(RandomVideoResponse.self, from: Data(text.utf8)),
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
        guard let html = await fetchText(postUrl) else { return nil }
        return HomeHtmlParser.parseVideoURL(postHtml: html, postUrl: postUrl)
    }

    /// 打开帖子页，解析完整内容（正文 / 插图 / 视频）。
    ///
    /// 取消时返回 nil（不抛错，保持 1.1.x 的签名）；
    /// 需要区分「取消」和「失败」的调用方（组 D 的快速切篇）请用
    /// `fetchPostContentCancellable(postUrl:)`。
    public func fetchPostContent(postUrl: String) async -> PostContent? {
        guard let html = await fetchText(postUrl) else { return nil }
        return PostContentParser.parse(postHtml: html, postUrl: postUrl)
    }

    /// 同 `fetchPostContent(postUrl:)`，但**取消时原样抛 `CancellationError`**（不吞）。
    public func fetchPostContentCancellable(postUrl: String) async throws -> PostContent? {
        guard let html = try await getString(postUrl) else { return nil }
        return PostContentParser.parse(postHtml: html, postUrl: postUrl)
    }

    /// 取文本（不抛错版本）：取消 / 失败都返回 nil。
    public func fetchText(_ url: String, timeout: TimeInterval = 15) async -> String? {
        do {
            return try await getString(url, timeout: timeout)
        } catch {
            return nil
        }
    }

    // MARK: - 请求（可取消 + IO 重试一次）

    /// GET 文本。
    ///
    ///  - HTTP 非 2xx：返回 nil，**不重试**；
    ///  - IO 类错误（超时 / 连不上 / 断网 / DNS …）：等 400ms 重试 **1 次**（可取消），仍失败返回 nil；
    ///  - 任务被取消：立刻取消底层 `dataTask`，并**原样抛 `CancellationError`**。
    public func getString(_ url: String, timeout: TimeInterval = 15) async throws -> String? {
        guard let u = URL(string: url) else { return nil }
        var attempt = 0
        while true {
            if Task.isCancelled { throw CancellationError() }
            do {
                let (data, resp) = try await performGet(u, timeout: timeout)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    return nil
                }
                return String(data: data, encoding: .utf8)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let ns = error as NSError
                // 取消（NSURLErrorCancelled = -999）当成取消，不重试
                if ns.domain == NSURLErrorDomain && ns.code == -999 { throw CancellationError() }
                if attempt == 0 && APIClient.isRetryableIOError(error) {
                    attempt += 1
                    try await Task.sleep(nanoseconds: 400_000_000)
                    continue
                }
                return nil
            }
        }
    }

    /// 可取消的单次 GET：取消时 `dataTask.cancel()` 并抛 `CancellationError`。
    private func performGet(_ url: URL, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData

        let box = RequestBox()
        // 用 dataTask + continuation（而不是 `session.data(for:)`），
        // 这样 Linux（SwiftPM 单测用的 corelibs-foundation）也能编译；
        // 外层 `withTaskCancellationHandler` 负责把 Task 取消转成 dataTask 取消。
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, URLResponse), Error>) in
                let task = self.session.dataTask(with: req) { data, resp, err in
                    if let err {
                        cont.resume(throwing: err)
                        return
                    }
                    guard let data, let resp else {
                        cont.resume(throwing: NSError(domain: NSURLErrorDomain,
                                                      code: -1011,
                                                      userInfo: nil))
                        return
                    }
                    cont.resume(returning: (data, resp))
                }
                box.set(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// IO 类错误（值得重试一次）；HTTP 层错误不在此列
    static func isRetryableIOError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            // -1001 timedOut / -1003 cannotFindHost / -1004 cannotConnectToHost
            // -1005 networkConnectionLost / -1006 dnsLookupFailed / -1009 notConnectedToInternet
            // -1018 internationalRoamingOff / -1019 callIsActive / -1020 dataNotAllowed
            // -1200 secureConnectionFailed
            let retryable: Set<Int> = [-1001, -1003, -1004, -1005, -1006, -1009, -1018, -1019, -1020, -1200]
            return retryable.contains(ns.code)
        }
        if ns.domain == NSPOSIXErrorDomain { return true }
        return false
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


