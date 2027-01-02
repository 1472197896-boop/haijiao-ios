import Foundation

/// 解析帖子页 → 有序的内容块列表。
///
/// 直译自安卓版 `com.haijiao.player.data.remote.PostContentParser`（用 jsoup）。
///
/// 安卓版用 jsoup（`select("main")` + 遍历子节点）。iOS 端**不引 SwiftSoup**
/// （SPM 依赖在 CI / 离线环境里麻烦），改用 `HTMLScanner`（**带偏移量**的正则扫描），
/// 效果等价：帖子页是服务端自己生成的、结构规整的 HTML，
/// `p` / `h2` / `h3` / `img` / `video` 都是**直接子元素**，
/// 按出现顺序扫描天然还原页面混排顺序。
///
/// 帖子页结构（实测）：
/// ```
/// <body><main>
///   <h1>标题</h1>
///   <div class="meta">2026-12-31 · 作者</div>
///   <p>正文</p>
///   <img loading="lazy" src="../../照片/xxx.jpg">
///   <video controls src="../../视频/xxx.mp4"></video>
///   <h2>小标题</h2>
///   ...
/// ```
public enum PostContentParser {

    /// 匹配一个块级标签的开始标签（h1/h2/h3/p/img/video），带属性
    private static let blockTagRegex = try! NSRegularExpression(
        pattern: "<(h1|h2|h3|p|img|video)(\\s[^>]*)?>",
        options: [.caseInsensitive]
    )

    /// 取标签的某个属性值
    static func attribute(_ name: String, in tag: String) -> String {
        HTMLScanner.attribute(name, in: tag)
    }

    /// 取标签的文本内容（去掉内部标签，再解实体）
    ///
    /// 用 `HTMLScanner` 的**偏移量**版本，避免 `range(of:)` 从文档开头搜导致串位。
    static func text(of html: String, afterTagStart: Int, tagName: String) -> String {
        let scanner = HTMLScanner(html)
        // 找到最接近 afterTagStart 的那个标签
        guard let tag = scanner.allTags(tagName).first(where: { $0.offset >= afterTagStart }) else {
            return ""
        }
        return scanner.text(of: tag, tagName: tagName)
    }

    /// 去标签
    static func stripTags(_ s: String) -> String {
        stripTagsPublic(s)
    }

    /// 公开版去标签（给 HomeHtmlParser 用）
    static func stripTagsPublic(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "<[^>]*>", options: []) else { return s }
        return re.stringByReplacingMatches(in: s,
                                          range: NSRange(location: 0, length: (s as NSString).length),
                                          withTemplate: "")
    }

    /// 解常见 HTML 实体
    static func decodeEntities(_ s: String) -> String {
        var out = s
        let map: [String: String] = [
            "&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">",
            "&quot;": "\"", "&#39;": "'", "&apos;": "'",
        ]
        for (k, v) in map { out = out.replacingOccurrences(of: k, with: v) }
        // 数字实体 &#123; / &#x1F;
        if let re = try? NSRegularExpression(pattern: "&#(x?)([0-9A-Fa-f]+);") {
            let ns = out as NSString
            var result = ""
            var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let isHex = ns.substring(with: m.range(at: 1)).lowercased() == "x"
                let numStr = ns.substring(with: m.range(at: 2))
                if let code = UInt32(numStr, radix: isHex ? 16 : 10), let scalar = UnicodeScalar(code) {
                    result.append(Character(scalar))
                }
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last)
            out = result
        }
        return out
    }

    /// 解析帖子页
    public static func parse(postHtml: String, postUrl: String) -> PostContent {
        let ns = postHtml as NSString
        let scanner = HTMLScanner(postHtml)

        // ---- 标题：第一个 <h1> ----
        var title = ""
        if let h1 = scanner.firstTag("h1") {
            title = scanner.text(of: h1, tagName: "h1")
        }
        if title.isEmpty {
            // 兜底：<title> 标签
            if let t = scanner.firstTag("title") {
                title = scanner.text(of: t, tagName: "title")
            }
        }

        // ---- meta: "2026-12-31 · 作者名" ----
        var date = ""
        var author = ""
        if let metaTag = scanner.firstTag("div", requiringAttribute: "class", containingValue: "meta") {
            let metaText = scanner.text(of: metaTag, tagName: "div")
            let parts = metaText.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
            date = parts.first ?? ""
            author = parts.count > 1 ? parts[1] : ""
        }

        // ---- 按页面顺序扫描块级元素 ----
        var blocks: [ContentBlock] = []
        var videos: [String] = []
        var images: [String] = []

        let matches = blockTagRegex.matches(in: postHtml, range: NSRange(location: 0, length: ns.length))
        for m in matches {
            let tag = ns.substring(with: m.range(at: 1)).lowercased()
            let whole = ns.substring(with: m.range(at: 0))
            switch tag {
            case "h1":
                let t = scanner.text(of: HTMLScanner.Tag(raw: whole,
                                                          offset: m.range.location,
                                                          endOffset: m.range.location + m.range.length),
                                     tagName: "h1")
                // h1 就是标题，正文里不再重复
                if !t.isEmpty && t != title {
                    blocks.append(.heading(t, 1))
                }
            case "h2", "h3":
                let t = scanner.text(of: HTMLScanner.Tag(raw: whole,
                                                          offset: m.range.location,
                                                          endOffset: m.range.location + m.range.length),
                                     tagName: tag)
                if !t.isEmpty {
                    blocks.append(.heading(t, tag == "h2" ? 2 : 3))
                }
            case "p":
                let t = scanner.text(of: HTMLScanner.Tag(raw: whole,
                                                          offset: m.range.location,
                                                          endOffset: m.range.location + m.range.length),
                                     tagName: "p")
                if !t.isEmpty {
                    blocks.append(.paragraph(t))
                }
            case "img":
                let src = attribute("src", in: whole)
                if !src.isEmpty, let abs = MediaUrlResolver.resolveMediaUrl(src, baseUrl: postUrl) {
                    images.append(abs)
                    blocks.append(.image(abs, attribute("alt", in: whole)))
                }
            case "video":
                let src = attribute("src", in: whole)
                if !src.isEmpty, let abs = MediaUrlResolver.resolveMediaUrl(src, baseUrl: postUrl) {
                    videos.append(abs)
                    blocks.append(.video(abs, title))
                }
            default:
                break
            }
        }

        return PostContent(title: title, author: author, date: date,
                           blocks: blocks, videos: videos, images: images)
    }
}

/// 相对路径 → 绝对可播 URL。
///
/// 直译自安卓版 `HomeHtmlParser.resolveMediaUrl`。
///
/// 关键点（安卓端踩过的坑）：
///  - base 的 path 已经是百分号编码的，**不能再解码**，否则会二次编码
///  - `../../` 要按目录回退，最后一段是文件名要丢掉
///  - src 里的中文/空格/`[]`/`（）` 必须百分号编码，否则服务端 404
///  - **不能**用 `URLComponents` 收尾：它会把已编码的 `%` 再编成 `%25`（双重编码 → 404）。
///    这里直接拼字符串。
public enum MediaUrlResolver {

    /// 解析媒体地址（1.3.0 修正）。
    ///
    /// 规则（按优先级）：
    ///  1. **绝对地址**（`http://…` / `https://…`）：原样返回，只用 `UrlSanitizer.fix`
    ///     清理/编码裸字符（裸中文、空格、双前缀、一层双重编码）；
    ///  2. **协议相对**（`//host/path`）：补 base 的 scheme，再按 1 处理；
    ///  3. **根相对**（`/path`）：从 origin 根开始拼，**不带 base 的目录**；
    ///  4. **普通相对**（`../a.mp4` / `a.mp4`）：从**帖子所在目录**（base 去掉最后一段）
    ///     开始，`../` 逐级回退；
    ///  5. 路径段逐个用 `encodePathSegment` 编码（**保留合法 `%XX`**，裸中文/空格编码）；
    ///  6. 查询串 / 片段只保留 **src 自己的**（原样），**绝不把 base 的查询串带给媒体**。
    ///
    /// 注意：这里**不用 `URLComponents`** —— 它会把已编码的 `%` 再编成 `%25`
    /// （双重编码 → 404），也会把含裸中文的 base 直接判成 nil。全部按字符串解析。
    public static func resolveMediaUrl(_ src: String, baseUrl: String) -> String? {
        let raw = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        // ---- 1. 绝对 URL：原样，仅清理/编码裸字符 ----
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return UrlSanitizer.fix(raw)
        }
        // 其它协议（ftp: / file: / data: / blob: / javascript: / mailto: …）不是可播媒体地址。
        //
        // 注意 `MediaUrlPolicy.scheme(of:)` 按 RFC 3986 识别，**不要求 `//`**，
        // 所以 `data:image/png;base64,…` 这类也会被拦住（返回 nil），
        // 不会被当成相对路径去拼 base。绝对 http/https 已在上面返回，
        // 剩下的任何「带协议」的写法（含缺 `//` 的 `http:xxx`）一律 nil。
        if MediaUrlPolicy.scheme(of: raw) != nil { return nil }

        guard let base = parseBase(baseUrl) else { return nil }

        // ---- 2. 协议相对 ----
        if raw.hasPrefix("//") {
            return UrlSanitizer.fix(base.scheme + ":" + raw)
        }

        // ---- 3/4. 相对地址：拆出 path 与 src 自己的 query / fragment ----
        var srcPath = raw
        var suffix = ""
        if let cut = raw.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            srcPath = String(raw[raw.startIndex..<cut])
            suffix = String(raw[cut...])
        }

        // 根相对从 origin 根开始；普通相对从 base 的目录开始
        var out: [String] = srcPath.hasPrefix("/") ? [] : base.dirSegments
        for s in srcPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if s == "." { continue }
            if s == ".." {
                if !out.isEmpty { out.removeLast() }
                continue
            }
            out.append(encodePathSegment(s))
        }

        let path = "/" + out.joined(separator: "/")
        return "\(base.scheme)://\(base.host)\(base.port)\(path)\(suffix)"
    }

    /// base URL 的组成部分（纯字符串解析）
    private struct BaseParts {
        let scheme: String
        /// 已含 IPv6 的方括号
        let host: String
        /// "" 或 ":1234"
        let port: String
        /// 已编码的目录段（base 去掉最后一段文件名；base 以 `/` 结尾时不丢）
        let dirSegments: [String]
    }

    private static func parseBase(_ baseUrl: String) -> BaseParts? {
        let raw = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeRange = raw.range(of: "://") else { return nil }
        let scheme = String(raw[raw.startIndex..<schemeRange.lowerBound])
        guard !scheme.isEmpty else { return nil }

        var rest = String(raw[schemeRange.upperBound...])
        // base 自己的 query / fragment 直接丢掉（不能带给媒体）
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            rest = String(rest[rest.startIndex..<cut])
        }

        let pathStart = rest.firstIndex(of: "/") ?? rest.endIndex
        let authority = String(rest[rest.startIndex..<pathStart])
        let path = pathStart < rest.endIndex ? String(rest[pathStart...]) : "/"
        guard !authority.isEmpty else { return nil }

        var host = authority
        var port = ""
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = String(authority[authority.startIndex...close])
            port = String(authority[authority.index(after: close)...])
        } else if let colon = authority.lastIndex(of: ":") {
            host = String(authority[authority.startIndex..<colon])
            port = String(authority[colon...])
        }
        // 凭据（user:pass@）不参与拼地址
        if let at = host.lastIndex(of: "@") {
            host = String(host[host.index(after: at)...])
        }
        guard !host.isEmpty else { return nil }

        var dirs = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // base 以 "/" 结尾 → 本身就是目录，不丢最后一段
        if !path.hasSuffix("/") && !dirs.isEmpty { dirs.removeLast() }
        return BaseParts(scheme: scheme, host: host, port: port, dirSegments: dirs)
    }

    /// 编码单个路径段。
    ///
    /// 注意：
    ///  - 空格必须变 `%20`（`+` 在路径里是字面量，不是空格）；
    ///  - **合法的 `%XX` 三元组原样保留**（1.3.0 修正：以前会把 `%` 编成 `%25`，
    ///    服务端已编码的地址会被二次编码 → 404）；
    ///  - 裸中文 / `[]` / `（）` 按 UTF-8 字节编码；
    ///  - 只放行 RFC 3986 的 pchar。
    public static func encodePathSegment(_ seg: String) -> String {
        // RFC 3986 pchar = unreserved / pct-encoded / sub-delims / ":" / "@"
        // sub-delims = "!" "$" "&" "'" "(" ")" "*" "+" "," ";" "="
        let unreservedExtra = "-._~!$&'()*+,;=:@"
        let bytes = Array(seg.utf8)
        var out = ""
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let v = Int(bytes[i])
            if v == 0x25 /* % */ && i + 2 < bytes.count
                && isHexByte(bytes[i + 1]) && isHexByte(bytes[i + 2]) {
                // 已编码三元组：原样保留
                out.append("%")
                out.append(Character(UnicodeScalar(bytes[i + 1])))
                out.append(Character(UnicodeScalar(bytes[i + 2])))
                i += 3
                continue
            }
            let c = Character(UnicodeScalar(v & 0x7F)!)
            if v < 0x80 && (c.isLetter || c.isNumber || unreservedExtra.contains(c)) {
                out.append(c)
            } else {
                let hex = "0123456789ABCDEF"
                out.append("%")
                out.append(hex[hex.index(hex.startIndex, offsetBy: (v >> 4) & 0xF)])
                out.append(hex[hex.index(hex.startIndex, offsetBy: v & 0xF)])
            }
            i += 1
        }
        return out
    }

    private static func isHexByte(_ b: UInt8) -> Bool {
        let c = Character(UnicodeScalar(b))
        return ("0"..."9").contains(c) || ("a"..."f").contains(c) || ("A"..."F").contains(c)
    }

    /// 从帖子 URL 里取文件名（去 .html），当唯一 id
    public static func fileId(of url: String) -> String {
        guard let u = URLComponents(string: url) else {
            return url.split(separator: "/").last.map(String.init) ?? url
        }
        let name = u.percentEncodedPath.split(separator: "/").last.map(String.init) ?? url
        let decoded = name.removingPercentEncoding ?? name
        return decoded.hasSuffix(".html") ? String(decoded.dropLast(5)) : decoded
    }

    /// 从 URL 里取作者：/帖子/{作者}/{标题}.html
    ///
    /// 注意：路径第一段是**目录名**（服务端固定叫「帖子」），作者在**第二段**。
    /// 和安卓版 `HomeHtmlParser.authorFromUrl` 的 `seg[1]`（0-based）行为保持一致。
    public static func author(from url: String) -> String {
        guard let u = URLComponents(string: url) else { return "" }
        let segs = u.percentEncodedPath.split(separator: "/").map(String.init)
        guard segs.count >= 2 else { return "" }
        return segs[1].removingPercentEncoding ?? segs[1]
    }
}
