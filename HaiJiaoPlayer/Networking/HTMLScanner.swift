import Foundation

/// 基于**偏移量**的极简 HTML 扫描器（零依赖）。
///
/// 为什么不直接用正则 + `html.range(of:)`：
///  `range(of:)` 是**从文档开头**开始找的，所以
///  "第二个 `<a>` 的文本" 会拿到 "第一个 `</a>` 之后的内容" —— 串位了。
///  安卓版用 jsoup（DOM 节点天然带位置）所以没这个问题；
///  iOS 端不引 SwiftSoup，就用**显式记录偏移**的方式把位置信息补回来。
///
/// 全文用 **NSString 的 UTF-16 偏移**做定位，和 `NSRegularExpression` 的 range 天然对齐。
public struct HTMLScanner {

    /// 一个标签的起始串 + 它在文档里的偏移
    public struct Tag {
        /// 起始串本身，例如 `<a class="achip" data-a="奶爸">`
        public let raw: String
        /// 起始串在原文档中的起始偏移（UTF-16）
        public let offset: Int
        /// 起始串结束位置（UTF-16，不含）
        public let endOffset: Int
    }

    public let html: String
    private let ns: NSString

    public init(_ html: String) {
        self.html = html
        self.ns = html as NSString
    }

    // MARK: - 找标签

    /// 找出所有 `<tag ...>` 起始串（可选要求带某个属性）
    public func allTags(_ tag: String, requiringAttribute attr: String? = nil) -> [Tag] {
        var pattern = "<\(tag)(\\s[^>]*)?>"
        if let attr = attr {
            pattern = "<\(tag)\\s[^>]*\\b\(attr)\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)[^>]*>"
        }
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let matches = re.matches(in: html, range: NSRange(location: 0, length: ns.length))
        return matches.map { m in
            Tag(raw: ns.substring(with: m.range),
                offset: m.range.location,
                endOffset: m.range.location + m.range.length)
        }
    }

    /// 找第一个 `<tag ...>` 起始串
    public func firstTag(_ tag: String, requiringAttribute attr: String? = nil,
                         containingValue value: String? = nil) -> Tag? {
        var pattern = "<\(tag)(\\s[^>]*)?>"
        if let attr = attr {
            if let value = value {
                pattern = "<\(tag)\\s[^>]*\\b\(attr)\\s*=\\s*[\"'][^\"']*\(value)[^\"']*[\"'][^>]*>"
            } else {
                pattern = "<\(tag)\\s[^>]*\\b\(attr)\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)[^>]*>"
            }
        }
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        guard let m = re.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return Tag(raw: ns.substring(with: m.range),
                   offset: m.range.location,
                   endOffset: m.range.location + m.range.length)
    }

    // MARK: - 取内容

    /// 取标签**自己的**内部文本（去标签 + 解实体），不会串到下一个同名标签。
    public func text(of tag: Tag, tagName: String) -> String {
        let start = tag.endOffset
        guard start <= ns.length else { return "" }
        let searchRange = NSRange(location: start, length: ns.length - start)
        let closeTag = "</\(tagName)>"
        let closeRange = ns.range(of: closeTag, options: [.caseInsensitive], range: searchRange)
        guard closeRange.location != NSNotFound else { return "" }
        let inner = ns.substring(with: NSRange(location: start, length: closeRange.location - start))
        return PostContentParser.decodeEntities(PostContentParser.stripTagsPublic(inner))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 取属性的值
    public static func attribute(_ name: String, in tag: String) -> String {
        let pattern = "\\b\(name)\\s*=\\s*(\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return "" }
        let ns = tag as NSString
        guard let m = re.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return "" }
        for idx in 2..<min(m.numberOfRanges, 5) {
            let r = m.range(at: idx)
            if r.location != NSNotFound { return ns.substring(with: r) }
        }
        return ""
    }

    /// 第一个正则匹配（返回匹配到的字符串）
    public static func firstMatch(_ s: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range)
    }
}
