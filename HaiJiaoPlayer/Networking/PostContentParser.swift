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

    public static func resolveMediaUrl(_ src: String, baseUrl: String) -> String? {
        guard let b = URLComponents(string: baseUrl),
              let scheme = b.scheme, let host = b.host else { return nil }
        let port = b.port.map { ":\($0)" } ?? ""

        // 用 percentEncodedPath（仍是编码态），不要用 .path（会解码）
        var rawPath = b.percentEncodedPath
        if rawPath.isEmpty { rawPath = "/" }

        // base 目录段（去掉最后一段文件名）
        var segments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if !segments.isEmpty { segments.removeLast() }

        var out: [String] = []
        for s in src.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if s == "." || s.isEmpty {
                continue
            } else if s == ".." {
                if !out.isEmpty { out.removeLast() }
            } else {
                out.append(encodePathSegment(s))
            }
        }

        let path = "/" + out.joined(separator: "/")
        var result = "\(scheme)://\(host)\(port)\(path)"
        if let q = b.percentEncodedQuery, !q.isEmpty {
            result += "?" + q
        }
        return result
    }

    /// 编码单个路径段。
    ///
    /// 注意：空格必须变 `%20`（`+` 在路径里是字面量，不是空格）。
    /// 这里手工按 UTF-8 字节处理，只放行 RFC 3986 的 pchar。
    public static func encodePathSegment(_ seg: String) -> String {
        // RFC 3986 pchar = unreserved / pct-encoded / sub-delims / ":" / "@"
        // sub-delims = "!" "$" "&" "'" "(" ")" "*" "+" "," ";" "="
        let unreservedExtra = "-._~!$&'()*+,;=:@"
        var out = ""
        for b in seg.utf8 {
            let v = Int(b)
            let c = Character(UnicodeScalar(v & 0x7F)!)
            if v < 0x80 && (c.isLetter || c.isNumber || unreservedExtra.contains(c)) {
                out.append(c)
            } else {
                let hex = "0123456789ABCDEF"
                out.append("%")
                out.append(hex[hex.index(hex.startIndex, offsetBy: (v >> 4) & 0xF)])
                out.append(hex[hex.index(hex.startIndex, offsetBy: v & 0xF)])
            }
        }
        return out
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
