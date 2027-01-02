import Foundation

// 1.3.0 新增的纯逻辑（只 import Foundation，Linux / CI 上可测）：
//  - `LanHostPolicy`：内网主机判定（10/8、172.16/12、192.168/16、127/8、169.254/16、
//    100.64/10、localhost、*.local、::1、fc00::/7、fe80::/10）
//  - `MediaUrlPolicy`：媒体地址策略（只拦「公网明文 http」，相对地址放行）
//  - `PlayProgressRules`：播放进度的纯计算（旧记录兼容推断、最大进度只升不降）
//
// 放在 `Core/` 而不是 `Networking/`：这里没有任何网络 / SwiftUI 依赖，
// 方便 SwiftPM 单测直接覆盖；`APIClient.isLanHost` 与 `Storage/PlayProgress`
// 都转调这里的实现，保证只有一份判定逻辑。

// MARK: - 内网主机

public enum LanHostPolicy {

    /// 归一化主机名：去空白、转小写、去 IPv6 方括号、去尾部点。
    public static func normalizedHost(_ raw: String) -> String {
        var h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.hasPrefix("[") && h.hasSuffix("]") {
            h = String(h.dropFirst().dropLast())
        }
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }

    /// 是不是「内网 / 本机」主机。
    ///
    /// 覆盖：10.0.0.0/8、172.16.0.0/12、192.168.0.0/16、127.0.0.0/8、169.254.0.0/16、
    /// 100.64.0.0/10（CGNAT / Tailscale 常用）、`localhost`、`*.local`（Bonjour）、
    /// `::1`、`fc00::/7`、`fe80::/10`，以及 IPv4-mapped IPv6（`::ffff:192.168.1.1`）。
    ///
    /// 非 IP 的普通域名（如 `example.com`）一律**不**算内网。
    public static func isLanHost(_ raw: String) -> Bool {
        let h = normalizedHost(raw)
        guard !h.isEmpty else { return false }
        if h == "localhost" { return true }
        if h.hasSuffix(".local") { return h.count > ".local".count }
        if h.contains(":") { return isLanIPv6(h) }
        if let v4 = parseIPv4(h) { return isLanIPv4(v4) }
        return false
    }

    /// 解析点分十进制 IPv4；任何一段不是 0...255 的纯数字就返回 nil。
    public static func parseIPv4(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4 else { return nil }
        var out: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3 else { return nil }
            guard p.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
            guard let v = Int(p), (0...255).contains(v) else { return nil }
            out.append(v)
        }
        return out
    }

    public static func isLanIPv4(_ o: [Int]) -> Bool {
        guard o.count == 4 else { return false }
        if o[0] == 10 { return true }
        if o[0] == 172 && (16...31).contains(o[1]) { return true }
        if o[0] == 192 && o[1] == 168 { return true }
        if o[0] == 127 { return true }
        if o[0] == 169 && o[1] == 254 { return true }
        if o[0] == 100 && (64...127).contains(o[1]) { return true }
        return false
    }

    public static func isLanIPv6(_ raw: String) -> Bool {
        var h = normalizedHost(raw)
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        guard !h.isEmpty else { return false }
        if h == "::1" || h == "0:0:0:0:0:0:0:1" { return true }
        // IPv4-mapped：::ffff:192.168.1.1
        if h.hasPrefix("::ffff:") {
            let tail = String(h.dropFirst("::ffff:".count))
            if let v4 = parseIPv4(tail) { return isLanIPv4(v4) }
        }
        // 第一个 hextet
        var first = ""
        for c in h {
            if c == ":" { break }
            first.append(c)
        }
        guard !first.isEmpty else { return false }
        guard let v = UInt16(first, radix: 16) else { return false }
        // fc00::/7 → fc00 ... fdff
        if (v & 0xFE00) == 0xFC00 { return true }
        // fe80::/10 → fe80 ... febf
        if (v & 0xFFC0) == 0xFE80 { return true }
        return false
    }
}

// MARK: - 媒体地址策略

public enum MediaUrlPolicy {

    /// 这条媒体地址在当前设置下是否允许加载。
    ///
    /// 规则（1.3.0）：
    ///  - 只有**公网明文 http** 被拦（`allowPublicHttp == false` 时）；
    ///  - `https` 一律放行；
    ///  - 相对地址（`/a.jpg`、`../a.mp4`）、协议相对地址（`//host/a.jpg`）放行
    ///    —— 它们由 `MediaUrlResolver` 用 base 补全后再走策略；
    ///  - 其它协议（`file:` / `data:` / `content:`）不归这里管，放行；
    ///  - 空串放行（是否真的能播由调用方另行判断）。
    public static func isAllowedMediaUrl(_ raw: String, allowPublicHttp: Bool) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return true }
        guard let scheme = scheme(of: s) else { return true }   // 相对 / 协议相对
        if scheme == "https" { return true }
        guard scheme == "http" else { return true }
        if allowPublicHttp { return true }
        guard let host = host(of: s) else { return false }
        return LanHostPolicy.isLanHost(host)
    }

    /// 取 URL 的协议（小写）；相对地址 / 协议相对地址 / 根相对地址返回 nil。
    ///
    /// 1.3.0 修正：按 RFC 3986 §3.1 识别 scheme
    /// `scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"`，
    /// 也就是**不要求后面跟 `//`** —— `data:` / `blob:` / `javascript:` / `mailto:` /
    /// `file:` 这类"无 `//` 的协议"同样要能识别出来（之前只认 `"://"`，
    /// 导致 `data:image/png;base64,…` 被当成相对路径去拼 base）。
    ///
    /// 反例（都要返回 nil，按相对路径处理）：
    ///  - `//host/path`（协议相对，首字符是 `/` 不是字母）
    ///  - `/a/b:c.jpg`（冒号前有 `/`，不是 scheme）
    ///  - `a/b.mp4?t=1:2`（冒号前有 `?`）
    ///  - `01:23.mp4`（首字符不是字母）
    public static func scheme(of url: String) -> String? {
        guard let colon = url.firstIndex(of: ":") else { return nil }
        let head = String(url[url.startIndex..<colon])
        guard !head.isEmpty else { return nil }
        var isFirst = true
        for u in head.unicodeScalars {
            let v = u.value
            let isAlpha = (v >= 97 && v <= 122) || (v >= 65 && v <= 90)
            let isDigit = v >= 48 && v <= 57
            if isFirst {
                if !isAlpha { return nil }
                isFirst = false
                continue
            }
            if !(isAlpha || isDigit || v == 43 || v == 45 || v == 46) { return nil }
        }
        return head.lowercased()
    }

    /// 是不是「带 `//` 的分层地址」（`scheme://host…`）。
    ///
    /// `data:` / `mailto:` 这类**没有** `//` 的协议返回 false —— 它们没有 host 可解析。
    public static func isHierarchical(_ url: String) -> Bool {
        guard let scheme = Self.scheme(of: url), let colon = url.firstIndex(of: ":") else { return false }
        let after = url[url.index(after: colon)...]
        return after.hasPrefix("//") && !scheme.isEmpty
    }

    /// 取 URL 的主机部分（去掉凭据、端口、IPv6 方括号）。
    ///
    /// 只有「带 `//` 的分层地址」（`scheme://host…`）才有 host：
    /// 相对地址 / 协议相对地址 / 根相对地址，以及 `data:` / `mailto:` / `javascript:`
    /// 这类无 `//` 的协议都返回 nil。
    public static func host(of url: String) -> String? {
        guard isHierarchical(url), let r = url.range(of: "://") else { return nil }
        var rest = String(url[r.upperBound...])
        if let cut = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            rest = String(rest[rest.startIndex..<cut])
        }
        if let at = rest.lastIndex(of: "@") {
            rest = String(rest[rest.index(after: at)...])
        }
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            let inside = String(rest[rest.index(after: rest.startIndex)..<close])
            return inside.isEmpty ? nil : inside
        }
        if let colon = rest.firstIndex(of: ":") {
            rest = String(rest[rest.startIndex..<colon])
        }
        return rest.isEmpty ? nil : rest
    }
}

// MARK: - 播放进度纯规则

public enum PlayProgressRules {

    /// 旧记录（没有 `finishedNaturally` 字段）按 1.1.x 的语义推断：
    /// `durationMs > 0 && positionMs >= 95%` 视为看完。
    public static func inferredFinishedNaturally(positionMs: Int64, durationMs: Int64) -> Bool {
        guard durationMs > 0, positionMs > 0 else { return false }
        return positionMs >= Int64(Double(durationMs) * 0.95)
    }

    /// 保存时 `maxPositionMs` **只升不降**。
    public static func mergedMaxPosition(old: Int64, new: Int64) -> Int64 {
        var m = Swift.max(old, new)
        if m < 0 { m = 0 }
        return m
    }

    /// 位置夹到 0...duration（时长未知时只保证非负）。
    public static func clampPosition(_ positionMs: Int64, durationMs: Int64) -> Int64 {
        var p = Swift.max(positionMs, 0)
        if durationMs > 0 { p = Swift.min(p, durationMs) }
        return p
    }

    /// 观看百分比（0...100，向下取整）；时长未知返回 nil。
    public static func watchedPercent(positionMs: Int64, durationMs: Int64) -> Int? {
        guard durationMs > 0 else { return nil }
        let p = clampPosition(positionMs, durationMs: durationMs)
        return Int((Double(p) * 100.0 / Double(durationMs)).rounded(.down))
    }
}
