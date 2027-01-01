import Foundation

/// URL 清洗：修掉服务端 `/api/posts` 的两类数据缺陷。
///
/// 直译自安卓版 `com.haijiao.player.data.model.UrlSanitizer`（Kotlin），
/// 行为必须**逐字节一致**，否则 iOS 与 Android 表现会分叉。
///
/// 实测（服务端上线首版）发现：
///
/// **缺陷 1：双前缀**
/// ```
/// http://192.168.8.210:18765http://192.168.8.210:18765/帖子/...
/// ```
/// 服务器把基址拼了两次。注意第二个 `http://` **不在开头**（夹在 `:18765` 后），
/// 所以不能只从头剥 —— 要找到第一个 `://`，把它之前的丢掉，再继续找下一个。
///
/// **缺陷 2：双重编码**
/// ```
/// http://192.168.8.210:18765/%25E8%25A7%2586%25E9%25A2%2591/...
/// ```
/// 路径被编码了两次（`%25E8` 应该是 `%E8`）。
///
/// 另有 **裸中文**（`/帖子/...` 未编码），部分 HTTP 客户端会拒绝这种 URL。
public enum UrlSanitizer {

    /// 修好一个 URL：去双前缀 + 解一层多余编码 + 编码裸中文
    public static func fix(_ url: String) -> String {
        if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return url }

        // ---- 1. 去双前缀 ----
        var s = stripDuplicatePrefix(url)

        // ---- 2. 解一层多余的双重编码 ----
        // 只解一层：%25XX -> %XX。连续两次才是真正的双重编码。
        if s.contains("%25") {
            s = decodeOnce(s)
        }

        // ---- 3. 编码路径里的裸中文/空格等 ----
        s = encodeRawPath(s)

        return s
    }

    /// 去掉重复的 scheme 前缀
    public static func stripDuplicatePrefix(_ url: String) -> String {
        if url.isEmpty { return url }
        guard let first = url.range(of: "://") else { return url }

        let scheme = String(url[url.startIndex..<first.lowerBound])
        var rest = String(url[first.upperBound...])

        while let next = rest.range(of: "://") {
            rest = String(rest[next.upperBound...])
        }
        return "\(scheme)://\(rest)"
    }

    /// 解一层百分号编码。
    ///
    /// 只把 `%25` 这类"编码过的百分号"解开一层：
    /// `%25E8` → `%E8`。不能整体解码，否则 `%E8` 里的 `%` 会被误解。
    ///
    /// 关键（真机图片一直转圈的根因）：
    /// `%25XX` 一共是 **5** 个字符（`%` `2` `5` `X` `X`）。
    /// 老代码每轮 `i += 6`，多走一格会把下一段的首字符一起吃掉：
    /// ```
    /// %25E6%2584%258F  ->  (错) %E62584%258F  ->  (对) %E6%84%8F
    /// ```
    /// 解出来是乱的 -> 拼出的 URL 全错 -> 请求 404 -> 图片永远转圈。
    /// 边界也要用 `<=`：末尾**恰好剩 5 个字符**时也要能解。
    static func decodeOnce(_ s: String) -> String {
        let chars = Array(s)
        var out = String()
        out.reserveCapacity(s.count)
        var i = 0
        while i < chars.count {
            if i + 5 <= chars.count
                && chars[i] == "%" && chars[i + 1] == "2" && chars[i + 2] == "5" {
                // %25XX -> %XX（把编码过的字节原样保留）
                out.append("%")
                out.append(chars[i + 3])
                out.append(chars[i + 4])
                i += 5
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// 把路径里未编码的非法字符编码掉（裸中文、空格、`[`、`]`、`（）` 等）。
    ///
    /// 做法：**按 UTF-8 字节**扫整条路径，
    ///  - 已经是合法 `%XX` 三元组的**原样保留**（含多字节 UTF-8 的续字节，
    ///    例如 `%E6%84%8F` 是一个汉字"意"，整体就是合法的百分号编码）；
    ///  - 裸中文按 UTF-8 多字节逐字节编码成 `%XX`；
    ///  - 其余 ASCII 特殊字符按 RFC 3986 的 unreserved/sub-delims 规则处理。
    ///
    /// 注意：这里**不能**先把 `%XX` 全解码再整体重编码 ——
    /// 那会把 `%2F`（路径里的字面斜杠）变成真正的 `/`，改变路径语义。
    static func encodeRawPath(_ s: String) -> String {
        guard let schemeEnd = s.range(of: "://") else { return s }
        let afterScheme = schemeEnd.upperBound
        guard let pathStart = s.range(of: "/", range: afterScheme..<s.endIndex)?.lowerBound else { return s }

        let head = String(s[s.startIndex..<pathStart])
        let tail = String(s[pathStart...])

        // 只处理 path（到 ? 或 # 为止）
        let queryIdx = tail.firstIndex(where: { $0 == "?" || $0 == "#" })
        let path: String
        let suffix: String
        if let q = queryIdx {
            path = String(tail[tail.startIndex..<q])
            suffix = String(tail[q...])
        } else {
            path = tail
            suffix = ""
        }

        let bytes = Array(path.utf8)
        var out = String()
        out.reserveCapacity(path.count * 2)

        var i = 0
        while i < bytes.count {
            let v = Int(bytes[i])
            if v == 0x25 /* % */ && i + 2 < bytes.count
                && isHex(bytes[i + 1]) && isHex(bytes[i + 2]) {
                // 已编码的三元组，原样保留
                out.append("%")
                out.append(Character(UnicodeScalar(bytes[i + 1])))
                out.append(Character(UnicodeScalar(bytes[i + 2])))
                i += 3
            } else if v < 0x80 {
                let c = asciiChar(v)
                if isUnreserved(v) || "-._~!$&'()*+,;=:@/".contains(c) {
                    out.append(c)
                } else {
                    out.append("%")
                    out.append(hexString(v))
                }
                i += 1
            } else {
                // 多字节 UTF-8：整段按字节编码
                var end = i
                while end < bytes.count && (Int(bytes[end]) & 0xFF) >= 0x80 { end += 1 }
                for k in i..<end {
                    out.append("%")
                    out.append(hexString(Int(bytes[k]) & 0xFF))
                }
                i = end
            }
        }
        return head + out + suffix
    }

    /// unreserved 字符（RFC 3986 §2.3）：字母、数字、`-`、`.`、`_`、`~`
    private static func isUnreserved(_ v: Int) -> Bool {
        let c = asciiChar(v)
        return c.isLetter || c.isNumber
    }

    /// ASCII 字符（0...127 一定合法）
    static func asciiChar(_ v: Int) -> Character {
        Character(UnicodeScalar(v & 0x7F)!)
    }

    private static func hexString(_ v: Int) -> String {
        let hex = "0123456789ABCDEF"
        let hi = hex[hex.index(hex.startIndex, offsetBy: (v >> 4) & 0xF)]
        let lo = hex[hex.index(hex.startIndex, offsetBy: v & 0xF)]
        return "\(hi)\(lo)"
    }

    private static func isHex(_ b: UInt8) -> Bool {
        let c = Character(UnicodeScalar(b))
        return ("0"..."9").contains(c) || ("a"..."f").contains(c) || ("A"..."F").contains(c)
    }
}
