import Foundation

/// 本地「阅读历史 / 观看历史」的**纯逻辑**（只依赖 Foundation，可在 Linux 上 `swift test`）。
///
/// 对应安卓 1.1.1 的 `ViewHistoryMath.kt`，行为逐条对齐：
///  - key 归一化：trim → 去掉 `#` 片段 → `UrlSanitizer.fix`（去双前缀 / 解一层双重编码 / 编码裸中文）
///  - 阅读次数、观看次数：缺失或 <= 0 一律显示 1；旧版本留下的「null 次数」再打开一次算第 2 次
///  - 视频会话（`VideoSession`）：真正起播一次追加一条，`seq` 递增且**不覆盖**旧会话；
///    只保留最近 50 条（保留原始 seq）；旧版本只有续播进度时补一条 `seq = 0` 的「旧记录」
///  - 会话百分比：只升不降，时长未知（duration <= 0）用 `nil` 表示
///
/// 这里**不放任何 SwiftUI / UIKit / UserDefaults** 代码：
/// 数据落地在 `Storage/LibraryStore.swift`（App target only），本文件进 SwiftPM 供 Linux 单测。
public enum ViewHistoryLimits {

    /// 阅读历史最多保留的条数（最近优先）
    public static let maxHistoryPosts = 200
    /// 单个视频最多保留的会话条数
    public static let maxVideoSessions = 50
}

/// 帖子正文的阅读位置（滚动记忆）。
///
/// `block` 是内容块索引（`PostContent.blocks`），`offset` 是该块内的像素偏移。
public struct ReadingPosition: Codable, Hashable {

    public var block: Int
    public var offset: Double

    public init(block: Int = 0, offset: Double = 0) {
        self.block = block
        self.offset = offset
    }

    private enum CodingKeys: String, CodingKey {
        case block, offset
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        block = try fields.decodeIfPresent(Int.self, forKey: .block) ?? 0
        offset = try fields.decodeIfPresent(Double.self, forKey: .offset) ?? 0
    }
}

/// 一次观看会话（某个视频的「第 N 次」播放）。
///
/// `seq` 从 1 开始递增；`seq == 0` 是旧版本（安卓 1.1.0 / iOS 1.0.x 只有续播进度、
/// 没有会话记录）补出来的「旧记录」。`percent` 为 `nil` 表示时长未知。
public struct VideoSession: Codable, Identifiable, Hashable {

    public let seq: Int
    /// 会话开始时间（毫秒时间戳）；旧记录为 0
    public let at: Int64
    public var percent: Int?

    /// 列表里用 `seq` 当稳定 id（每次播放唯一）
    public var id: Int { seq }

    public init(seq: Int, at: Int64 = 0, percent: Int? = nil) {
        self.seq = seq
        self.at = at
        self.percent = percent
    }

    private enum CodingKeys: String, CodingKey {
        case seq, at, percent
    }

    /// 手写解码：缺字段（老数据 / 安卓迁移数据）不抛错，用默认值兜底。
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        seq = try fields.decodeIfPresent(Int.self, forKey: .seq) ?? 0
        at = try fields.decodeIfPresent(Int64.self, forKey: .at) ?? 0
        percent = try fields.decodeIfPresent(Int.self, forKey: .percent)
    }
}

// MARK: - key 归一化

/// 把任意 URL（帖子页 / 视频直链 / 图片直链）归一化成稳定的本地 key。
///
/// 规则：trim 空白 → 去掉 `#` 片段 → `UrlSanitizer.fix`
/// （去重复 scheme 前缀、解一层 `%25XX` 双重编码、编码裸中文/空格）。
///
/// 空串返回空串（调用方据此决定跳过写入）。
public func historyKey(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    var s = trimmed
    if let hash = s.firstIndex(of: "#") {
        s = String(s[s.startIndex..<hash])
    }
    s = UrlSanitizer.fix(s)
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// `historyKey` 的别名。
///
/// 专门给 `Post` 扩展用：扩展里如果再写 `historyKey(self.postUrl)` 容易让人怀疑
/// 递归调用了属性 `historyKey`，用另一个名字彻底避开歧义。
public func normalizedHistoryKey(_ raw: String) -> String {
    historyKey(raw)
}

public extension Post {

    /// 阅读历史 / 阅读次数用的 key（归一化后的帖子页地址）
    var historyKey: String { normalizedHistoryKey(self.postUrl) }

    /// 观看次数 / 视频会话用的 key（归一化后的视频直链）
    var videoHistoryKey: String { normalizedHistoryKey(self.url) }
}

// MARK: - 次数

/// 列表上显示的阅读 / 观看次数：缺失或 <= 0 一律显示 1（老记录没有次数时不能显示「0 次」）。
public func displayViewCount(_ stored: Int?) -> Int {
    guard let stored, stored > 0 else { return 1 }
    return stored
}

/// 再打开一次之后的新次数。
///
/// - 以前没见过这个条目（`existedBefore == false`）→ 1
/// - 老版本留下「null 次数」（`stored == nil` 或 <= 0）但条目存在 → 2（旧记录这次算第 2 次）
/// - 已有次数 → +1，`Int.max` 饱和（不溢出崩溃）
public func nextViewCount(stored: Int?, existedBefore: Bool) -> Int {
    if !existedBefore { return 1 }
    guard let stored, stored > 0 else { return 2 }
    return stored >= Int.max ? Int.max : stored + 1
}

// MARK: - 视频会话

/// 本次观看的进度百分比。
///
/// - 时长未知（`durationMs <= 0`）→ `nil`（UI 显示「时长未知」，不要瞎猜 0% / 100%）
/// - 否则四舍五入并夹到 `0...100`；`positionMs` 为负按 0 算
public func sessionPercent(positionMs: Int64, durationMs: Int64) -> Int? {
    guard durationMs > 0 else { return nil }
    let pos = max(positionMs, 0)
    let ratio = Double(pos) / Double(durationMs)
    guard ratio.isFinite else { return nil }
    let rounded = (ratio * 100.0).rounded()
    guard rounded.isFinite else { return nil }
    return Int(min(max(rounded, 0), 100))
}

/// 追加一条新的观看会话。
///
/// - `seq = 旧会话最大 seq + 1`（旧记录 `seq = 0` 时新会话是 1），**绝不覆盖旧会话**
/// - 只保留最近 `ViewHistoryLimits.maxVideoSessions`（50）条，且保留各自的原始 `seq`
/// - `percent == nil` 表示时长未知
public func appendVideoSession(_ old: [VideoSession], at: Int64, percent: Int? = nil) -> [VideoSession] {
    var list = old.sorted { $0.seq < $1.seq }
    let maxSeq = list.last?.seq ?? 0
    let seq = maxSeq >= Int.max ? Int.max : maxSeq + 1
    // seq 饱和到 Int.max 时已经没有可用的新序号了：不覆盖旧会话，原样返回。
    if list.contains(where: { $0.seq == seq }) { return list }

    list.append(VideoSession(seq: seq, at: at, percent: clampedPercent(percent)))

    let limit = ViewHistoryLimits.maxVideoSessions
    if list.count > limit {
        list.removeFirst(list.count - limit)
    }
    return list
}

/// 把某个会话的进度百分比**只升不降**地合并进去。
///
/// - 只改 `seq` 匹配的那一条，其它会话不动
/// - `percent == nil`（时长未知）直接忽略，保留原值
/// - 新值不高于原值时不改（进度不能倒退）
/// - 找不到该 `seq` 时原样返回
public func mergeVideoSessionPercent(_ old: [VideoSession], seq: Int, percent: Int?) -> [VideoSession] {
    guard let incoming = clampedPercent(percent) else { return old }
    guard let idx = old.firstIndex(where: { $0.seq == seq }) else { return old }
    if let current = old[idx].percent, current >= incoming { return old }
    var out = old
    out[idx].percent = incoming
    return out
}

/// 列表要显示的会话列表。
///
/// - 有存储会话：按 `seq` 升序返回（最新的在最后）
/// - 没有存储会话、但有旧版本续播进度（`hasProgress`）：补一条 `seq = 0` 的旧记录
/// - 两者都没有：空数组
public func displayVideoSessions(stored: [VideoSession], legacyPercent: Int?, hasProgress: Bool) -> [VideoSession] {
    if !stored.isEmpty {
        return stored.sorted { $0.seq < $1.seq }
    }
    guard hasProgress else { return [] }
    return [VideoSession(seq: 0, at: 0, percent: clampedPercent(legacyPercent))]
}

/// 会话的短标签：`seq <= 0` 是「旧记录」，否则「第 N 次」。
public func videoSessionLabel(_ session: VideoSession) -> String {
    session.seq <= 0 ? "旧记录" : "第\(session.seq)次"
}

/// 会话 chip 文案："旧记录 50%" / "第2次 5%" / "第3次 时长未知"。
public func videoSessionChip(_ session: VideoSession) -> String {
    if let p = clampedPercent(session.percent) {
        return "\(videoSessionLabel(session)) \(p)%"
    }
    return "\(videoSessionLabel(session)) 时长未知"
}

// MARK: - 内部

/// 百分比一律夹到 `0...100`；`nil` 透传（时长未知）。
private func clampedPercent(_ value: Int?) -> Int? {
    guard let value else { return nil }
    return min(max(value, 0), 100)
}
