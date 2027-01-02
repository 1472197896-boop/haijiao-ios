import Foundation

/// 1.3.0 阅读页 / 图片的**纯逻辑**（只依赖 Foundation，可在 Linux 上跑 SwiftPM 单测）。
///
/// 主要解决 P0「快速切篇」：上一篇的慢响应回来时不能覆盖当前篇的 `content / error / loading`，
/// 也不能把"已读"记到错的帖子上。把请求身份的判断抽成纯类型 `PostDetailLoadGate`，
/// 视图模型只负责"按闸门结果写状态"，这样竞态边界能被单测覆盖。
public enum Reader130Rules {

    /// 顶栏/底部的阅读进度文案
    public static func progressText(percent: Int) -> String {
        let clamped = min(max(percent, 0), 100)
        return "已读 \(clamped)%"
    }

    /// 进度条比例（0...1），给 `ProgressView(value:)` 用
    public static func progressFraction(percent: Int) -> Double {
        Double(min(max(percent, 0), 100)) / 100.0
    }

    /// 图片占位比例（宽 ÷ 高）：已知就用已知的，未知先按 4:3 估算
    public static func placeholderRatio(_ stored: Double?) -> Double {
        guard let stored, stored.isFinite, stored > 0 else { return 4.0 / 3.0 }
        return min(max(stored, 0.2), 5.0)
    }
}

/// 一次加载的结果（视图模型据此决定写不写状态 / 记不记"已读"）。
public enum PostDetailLoadOutcome: Equatable {
    /// 本次请求成功，内容已写入
    case loaded
    /// 同一篇已经加载过，复用内存内容（没发请求）
    case reused
    /// 本次请求失败（已写入错误信息）
    case failed
    /// 过期响应：已经被更新的请求取代 / 被取消 —— **什么都没写**
    case stale
}

/// 帖子详情加载的请求身份闸门。
///
/// 用法：
/// ```swift
/// let token = gate.begin(key: postUrl)          // 每次加载（含重试）都换令牌
/// let content = await api.fetch(...)            // 期间可能又切了篇
/// guard gate.accepts(token: token, key: postUrl) else { return .stale }
/// ```
/// 关键点：`begin` 会让**之前所有**令牌失效，所以旧响应回来时 `accepts` 必为 false。
public struct PostDetailLoadGate: Equatable {

    /// 最新令牌（单调递增）
    public private(set) var token: Int = 0
    /// 当前在等的帖子键（`Post.safePostUrl`）
    public private(set) var activeKey: String = ""

    public init() {}

    /// 开始一次加载，返回本次令牌（同时作废之前所有令牌）
    @discardableResult
    public mutating func begin(key: String) -> Int {
        token += 1
        activeKey = key
        return token
    }

    /// 响应是否可以写入状态：令牌必须是最新的，且帖子键仍是当前这一篇
    public func accepts(token: Int, key: String) -> Bool {
        token == self.token && key == activeKey
    }

    /// 作废当前所有在途请求（切篇 / 退出 / 重置）
    public mutating func invalidate() {
        token += 1
        activeKey = ""
    }

    /// 同一篇、没强制刷新、且已经有内容 → 直接复用，不发请求
    public static func canReuse(loadedKey: String, requestedKey: String, hasContent: Bool, force: Bool) -> Bool {
        guard !force, hasContent else { return false }
        return !requestedKey.isEmpty && loadedKey == requestedKey
    }

    /// 是否需要先清空旧内容（换篇 / 强制刷新）—— 避免上一篇的内容串到这一篇
    public static func shouldClear(loadedKey: String, requestedKey: String, force: Bool) -> Bool {
        force || loadedKey != requestedKey
    }

    /// 成功后是否允许 `markRead`：本次确实写入了内容、且写的正是当前篇
    public static func shouldMarkRead(outcome: PostDetailLoadOutcome,
                                      loadedKey: String,
                                      requestedKey: String) -> Bool {
        outcome == .loaded && !requestedKey.isEmpty && loadedKey == requestedKey
    }
}
