import Foundation

// iOS 1.3.0 播放器（组 B）的**纯逻辑**（只依赖 Foundation，Linux 上可以 `swift test`）。
//
// 这里只放不碰 AVFoundation / UIKit / SwiftUI 的判定逻辑，视图（`PlayerViewModel` /
// `PlayerView`）只做「读真实状态 → 问规则 → 执行动作」，方便单测锁住这些坑：
//
//  1. **后台起播（P0）**：用户意图 `wantsToPlay` 与"允许播放"`allowsPlayback`（前台或小窗）
//     必须分开。`.readyToPlay` / 重试回调只在 `wantsToPlay && allowsPlayback` 时起播；
//     `pauseForBackground()` 一定要把 `wantsToPlay` 置 false，回前台也不自动起播。
//  2. **计次**：真正进入 `.playing` **且时间推进**之后才 `recordVideoPlay` 一次（不能就绪就记）。
//  3. **错误分类 / 重试**：网络类首次自动重试 1 次；重试失败给「重试 / 返回」。
//  4. **书签 / 睡眠定时 / 倍速 / 快进三档 / 播放列表 / 自动连播 / 诊断 / 进度字段**。
//
// 所有数据都是纯值，测试用虚构 URL（`example.invalid`）。

// MARK: - 1. 播放意图（P0 后台起播）

/// 播放意图状态机：把「用户想播」和「现在允许播」拆成两个独立状态。
///
/// - `wantsToPlay`：用户（或进页面的自动起播）的意图。`pauseForBackground()` 一定置 false。
/// - `allowsPlayback`：前台或小窗（PiP）时为 true；进后台且没开小窗时为 false。
/// - `canStartPlayback`：只有两者同时为 true 才允许 `startPlayback`。
///
/// 这样"加载中就退到后台"的条目即使随后 `readyToPlay`，也不会在后台突然出声。
public struct PlayerPlaybackIntent: Equatable, Sendable {

    public private(set) var wantsToPlay: Bool
    public private(set) var allowsPlayback: Bool

    public init(wantsToPlay: Bool = false, allowsPlayback: Bool = true) {
        self.wantsToPlay = wantsToPlay
        self.allowsPlayback = allowsPlayback
    }

    /// 现在能不能真正起播
    public var canStartPlayback: Bool { wantsToPlay && allowsPlayback }

    /// 用户点播放 / 进页面自动起播
    public mutating func requestPlay() { wantsToPlay = true }

    /// 用户点暂停（意图也要撤销，否则切回来会自动续播）
    public mutating func userPause() { wantsToPlay = false }

    /// 进后台 / 退到非活跃：撤销起播意图并暂停。
    ///
    /// - Parameter pipActive: 小窗（PiP）正在播时 `allowsPlayback` 保持 true（小窗自己继续），
    ///   但 `wantsToPlay` 仍然要置 false —— 回前台后必须由用户再点播放。
    public mutating func pauseForBackground(pipActive: Bool = false) {
        wantsToPlay = false
        allowsPlayback = pipActive
    }

    /// 回到前台：允许播放，但**不**恢复用户意图（不自动起播）
    public mutating func enterForeground() {
        allowsPlayback = true
    }

    /// 前后台 / 小窗状态变化（小窗关闭或失败后要重新判断能不能出声）
    public mutating func setPiPActive(_ active: Bool, isForeground: Bool) {
        allowsPlayback = isForeground || active
        if !allowsPlayback { wantsToPlay = false }
    }

    /// 退页清理：恢复成"什么都没发生"的初始状态
    public mutating func reset() {
        wantsToPlay = false
        allowsPlayback = true
    }
}

// MARK: - 2. 观看计次闸门

/// 「真正播起来了」的判定：**进入 playing 且播放位置真的推进**才允许记一次观看。
///
/// 1.1.1 是在 `readyToPlay` 就 `recordVideoPlay`，结果加载中退后台 / 直接失败也会被算一次。
public struct PlayerPlayCountGate: Equatable, Sendable {

    /// 位置推进超过这个毫秒数才算"真的在播"
    public static let defaultAdvanceThresholdMs: Int64 = 1

    public private(set) var hasCounted: Bool = false
    /// 第一次观察到"在播"时的位置（时间推进的基准）
    public private(set) var baselineMs: Int64?

    private let advanceThresholdMs: Int64

    public init(advanceThresholdMs: Int64 = PlayerPlayCountGate.defaultAdvanceThresholdMs) {
        self.advanceThresholdMs = max(advanceThresholdMs, 1)
    }

    public mutating func reset() {
        hasCounted = false
        baselineMs = nil
    }

    /// 每次观察（周期时间回调 / 播放状态变化）都调一次。
    /// 返回 true 表示**这一次**应该记一次观看（整个会话只会返回一次 true）。
    public mutating func shouldRecordPlay(isActuallyPlaying: Bool, positionMs: Int64) -> Bool {
        guard !hasCounted else { return false }
        guard isActuallyPlaying else { return false }
        guard let baseline = baselineMs else {
            baselineMs = positionMs
            return false
        }
        // 用户往回拖了：基准跟着退回去，避免要播到旧位置才计次
        if positionMs < baseline {
            baselineMs = positionMs
            return false
        }
        if positionMs >= baseline + advanceThresholdMs {
            hasCounted = true
            return true
        }
        return false
    }
}

// MARK: - 3. 错误分类 / 重试

/// 播放错误分类（给用户看中文原因 + 决定要不要自动重试）。
public enum PlayerErrorKind: String, Equatable, Sendable, CaseIterable {
    case network
    case fileNotFound
    case format
    case unknown

    /// 只有网络类错误允许自动重试
    public var isAutoRetryable: Bool { self == .network }

    /// 中文分类标题
    public var title: String {
        switch self {
        case .network: return "网络错误"
        case .fileNotFound: return "文件不存在"
        case .format: return "格式不支持"
        case .unknown: return "播放失败"
        }
    }

    /// 给用户看的一句话原因
    public var detail: String {
        switch self {
        case .network: return "网络不稳定或无法连接服务器，请检查网络后重试。"
        case .fileNotFound: return "视频文件不存在或已被删除，可以返回换一个视频。"
        case .format: return "这个视频的格式不受支持，无法在本机播放。"
        case .unknown: return "播放时发生未知错误，可以重试或返回。"
        }
    }
}

/// 一条错误的「域名 + 错误码」（`NSError.domain` / `NSError.code`）。
/// 用纯值传递，避免 Linux 上 `import FoundationNetworking` 才能拿到 `URLError`。
public struct PlayerErrorSignature: Equatable, Sendable {

    public var domain: String
    public var code: Int

    public init(domain: String, code: Int) {
        self.domain = domain
        self.code = code
    }
}

/// 错误分类器：先看域名 + 错误码（权威），再退到文案关键词（兜底）。
public enum PlayerErrorClassifier {

    public static let urlErrorDomain = "NSURLErrorDomain"
    public static let avFoundationErrorDomain = "AVFoundationErrorDomain"

    /// NSURLErrorDomain：网络类错误码
    public static let networkURLCodes: Set<Int> = [
        -1001, // timed out
        -1003, // cannot find host
        -1004, // cannot connect to host
        -1005, // network connection lost
        -1006, // DNS lookup failed
        -1008, // resource unavailable
        -1009, // not connected to the internet
        -1011, // bad server response
        -1018, // international roaming off
        -1019, // data not allowed
        -1020  // data not allowed
    ]

    /// NSURLErrorDomain：文件不存在类错误码
    public static let fileNotFoundURLCodes: Set<Int> = [
        -1100, // file does not exist
        -1101, // file is a directory
        -1102  // no permission to read file
    ]

    /// AVFoundationErrorDomain：格式 / 解码类错误码
    public static let formatAVCodes: Set<Int> = [
        -11814, // decoderNotFound
        -11815, // decoderTemporarilyUnavailable
        -11816, // encoderNotFound
        -11828, // fileFormatNotRecognized
        -11829  // fileFailedToParse
    ]

    /// 单个（域名, 错误码）的分类；看不出来返回 nil
    public static func classify(signature: PlayerErrorSignature) -> PlayerErrorKind? {
        let code = signature.code
        switch signature.domain {
        case urlErrorDomain:
            if networkURLCodes.contains(code) { return .network }
            if fileNotFoundURLCodes.contains(code) { return .fileNotFound }
            if code == -1002 { return .format } // unsupported URL
            return nil
        case avFoundationErrorDomain:
            if formatAVCodes.contains(code) { return .format }
            // -11800 是通用包装错误：不在这里下结论，交给底层错误 / 文案
            return nil
        default:
            return nil
        }
    }

    /// 综合分类：按顺序看每一层错误（最外层 → 底层），第一个能确定的分类胜出；
    /// 都看不出来再按文案关键词兜底；最后 `.unknown`。
    public static func classify(signatures: [PlayerErrorSignature], message: String? = nil) -> PlayerErrorKind {
        for signature in signatures {
            if let kind = classify(signature: signature) { return kind }
        }
        if let kind = classify(message: message) { return kind }
        return .unknown
    }

    /// 只按错误码分类
    public static func classify(domain: String, code: Int, message: String? = nil) -> PlayerErrorKind {
        classify(signatures: [PlayerErrorSignature(domain: domain, code: code)], message: message)
    }

    /// 文案关键词兜底（英文 / 中文都认）
    public static func classify(message: String?) -> PlayerErrorKind? {
        guard let raw = message else { return nil }
        let text = raw.lowercased()
        guard !text.isEmpty else { return nil }

        // 404 / 文件不存在（先判，避免 "connection ... 404" 被算成网络）
        let notFoundKeywords = ["404", "410", "not found", "no such file", "file does not exist",
                                "does not exist", "不存在", "找不到", "已删除", "已被删除"]
        if notFoundKeywords.contains(where: { text.contains($0) }) { return .fileNotFound }

        let formatKeywords = ["format", "格式", "解码", "decode", "decoder", "codec",
                              "not supported", "unsupported", "不支持", "无法解析", "parse"]
        if formatKeywords.contains(where: { text.contains($0) }) { return .format }

        let networkKeywords = ["network", "internet", "offline", "timed out", "timeout", "time out",
                               "cannot connect", "could not connect", "can't connect", "connection",
                               "dns", "host", "server", "网络", "连接", "超时", "服务器", "离线"]
        if networkKeywords.contains(where: { text.contains($0) }) { return .network }

        return nil
    }
}

/// 拿到一个错误之后该做什么
public enum PlayerErrorAction: Equatable, Sendable {
    /// 自动原位重试（网络类第一次）
    case autoRetry
    /// 给用户「重试 / 返回」
    case manual(kind: PlayerErrorKind)
}

/// 重试策略：网络类错误**首次**自动重试 1 次，之后一律交给用户。
public struct PlayerRetryPolicy: Equatable, Sendable {

    public static let defaultMaxAutoRetries: Int = 1

    public let maxAutoRetries: Int
    public private(set) var autoRetryCount: Int = 0

    public init(maxAutoRetries: Int = PlayerRetryPolicy.defaultMaxAutoRetries) {
        self.maxAutoRetries = max(maxAutoRetries, 0)
    }

    public var canAutoRetry: Bool { autoRetryCount < maxAutoRetries }

    /// 重新开始一段播放（换视频）时复位
    public mutating func reset() {
        autoRetryCount = 0
    }

    /// 决定怎么处理这次错误（`.autoRetry` 会消耗掉这一次自动重试名额）
    public mutating func action(for kind: PlayerErrorKind) -> PlayerErrorAction {
        if kind.isAutoRetryable && canAutoRetry {
            autoRetryCount += 1
            return .autoRetry
        }
        return .manual(kind: kind)
    }
}

// MARK: - 4. 播放结束 / 续播提示 / 自动连播倒计时

/// 续播后「从头播放」提示：位置足够靠后（≥ 3 秒）才提示，几秒后自动消失。
public struct PlayerResumePromptState: Equatable, Sendable {

    /// 提示自动消失的秒数
    public static let visibleSeconds: Double = 6
    /// 小于这个续播位置就不提示（几乎从头开始没意义）
    public static let minimumResumeMs: Int64 = 3_000

    public private(set) var resumeMs: Int64 = 0
    public private(set) var isVisible: Bool = false

    public init() {}

    /// 返回是否显示提示
    @discardableResult
    public mutating func show(resumePositionMs: Int64) -> Bool {
        guard resumePositionMs >= PlayerResumePromptState.minimumResumeMs else {
            dismiss()
            return false
        }
        resumeMs = resumePositionMs
        isVisible = true
        return true
    }

    public mutating func dismiss() {
        isVisible = false
        resumeMs = 0
    }
}

/// 自动连播倒计时（默认 3 秒，可取消）
public struct PlayerAutoAdvanceCountdown: Equatable, Sendable {

    public static let defaultSeconds: Int = 3

    public private(set) var remainingSeconds: Int?

    public init() {}

    public var isActive: Bool { remainingSeconds != nil }

    /// 开始倒计时；`seconds <= 0` 时取消并返回 false
    @discardableResult
    public mutating func start(seconds: Int = PlayerAutoAdvanceCountdown.defaultSeconds) -> Bool {
        guard seconds > 0 else {
            cancel()
            return false
        }
        remainingSeconds = seconds
        return true
    }

    /// 每秒一次。倒计时走到 0 时返回 true（并清空状态），调用方据此切下一段。
    @discardableResult
    public mutating func tick() -> Bool {
        guard let remaining = remainingSeconds else { return false }
        if remaining <= 1 {
            remainingSeconds = nil
            return true
        }
        remainingSeconds = remaining - 1
        return false
    }

    public mutating func cancel() {
        remainingSeconds = nil
    }
}

// MARK: - 5. 睡眠定时

/// 睡眠定时的到期结论
public enum PlayerSleepExpiry: Equatable, Sendable {
    /// 还没到点（或没开）
    case notDue
    /// 到点且当时在播：暂停并撤销起播意图
    case paused
    /// 到点但当时本来就没播：只撤销意图，**绝不反手播放**
    case alreadyStopped
}

/// 睡眠定时状态机（15 / 30 / 60 分钟）。
///
/// 只保存一个到期时刻（秒，单调或墙钟都行，只要调用方给的 `now` 一致）。
public struct PlayerSleepTimerState: Equatable, Sendable {

    public static let optionsMinutes: [Int] = [15, 30, 60]
    public static let defaultMinutes: Int = 30

    public private(set) var endsAt: Double?
    public private(set) var totalSeconds: Int = 0

    public init() {}

    public var isActive: Bool { endsAt != nil }

    public static func isValidMinutes(_ minutes: Int) -> Bool {
        optionsMinutes.contains(minutes)
    }

    /// 开定时。只接受 15 / 30 / 60，其它值返回 false 且不改状态。
    @discardableResult
    public mutating func start(minutes: Int, now: Double) -> Bool {
        guard PlayerSleepTimerState.isValidMinutes(minutes), now.isFinite else { return false }
        let seconds = minutes * 60
        totalSeconds = seconds
        endsAt = now + Double(seconds)
        return true
    }

    public mutating func cancel() {
        endsAt = nil
        totalSeconds = 0
    }

    /// 剩余秒数（向上取整；没开或参数异常返回 0）
    public func remainingSeconds(now: Double) -> Int {
        guard let endsAt, now.isFinite else { return 0 }
        let diff = endsAt - now
        guard diff.isFinite else { return 0 }
        return max(0, Int(diff.rounded(.up)))
    }

    /// 轮询：到点就清掉定时器并给出结论（只触发一次）
    public mutating func expire(now: Double, isPlaying: Bool, playWhenReady: Bool) -> PlayerSleepExpiry {
        guard let endsAt, now.isFinite else { return .notDue }
        guard now >= endsAt else { return .notDue }
        cancel()
        return (isPlaying || playWhenReady) ? .paused : .alreadyStopped
    }

    /// 每秒轮询一次（不判断是否在播）
    @discardableResult
    public mutating func poll(now: Double) -> Bool {
        guard let endsAt, now.isFinite else { return false }
        guard now >= endsAt else { return false }
        cancel()
        return true
    }
}

// MARK: - 6. 书签

/// 书签的纯逻辑：去重、升序、夹取（存储由 `LibraryStore` 负责）。
public enum PlayerBookmarkRules {

    /// 去掉负数、去重、升序
    public static func normalized(_ bookmarks: [Int64]) -> [Int64] {
        var seen = Set<Int64>()
        var out: [Int64] = []
        for b in bookmarks where b >= 0 {
            if seen.insert(b).inserted { out.append(b) }
        }
        return out.sorted()
    }

    /// 把位置夹到 `0...durationMs`（时长未知只夹下限）
    public static func clamped(_ positionMs: Int64, durationMs: Int64) -> Int64 {
        let lower = max(positionMs, 0)
        guard durationMs > 0 else { return lower }
        return min(lower, durationMs)
    }

    /// 添加一个书签：返回去重升序后的新列表
    public static func adding(_ bookmarks: [Int64], positionMs: Int64, durationMs: Int64 = 0) -> [Int64] {
        var list = normalized(bookmarks)
        let value = clamped(positionMs, durationMs: durationMs)
        if !list.contains(value) { list.append(value) }
        return list.sorted()
    }

    /// 删除一个书签（`toleranceMs` 内都算同一条）；返回去重升序后的新列表
    public static func removing(_ bookmarks: [Int64], positionMs: Int64, toleranceMs: Int64 = 0) -> [Int64] {
        let list = normalized(bookmarks)
        guard !list.isEmpty else { return [] }
        let tol = max(toleranceMs, 0)
        return list.filter { absDifference($0, positionMs) > tol }
    }

    /// 离给定位置最近的书签（并列取靠前的）；没有书签返回 nil
    public static func nearest(_ bookmarks: [Int64], toMs ms: Int64) -> Int64? {
        let list = normalized(bookmarks)
        guard var best = list.first else { return nil }
        var bestDiff = absDifference(best, ms)
        for b in list.dropFirst() {
            let d = absDifference(b, ms)
            if d < bestDiff {
                best = b
                bestDiff = d
            }
        }
        return best
    }

    /// 展示用的时间文本（`mm:ss`）
    public static func label(_ ms: Int64) -> String {
        PlayerGestureMath.timeLabel(ms)
    }

    /// 不会溢出的 |a - b|
    private static func absDifference(_ a: Int64, _ b: Int64) -> Int64 {
        let (diff, overflow) = a.subtractingReportingOverflow(b)
        if overflow { return Int64.max }
        return diff >= 0 ? diff : (diff == Int64.min ? Int64.max : -diff)
    }
}

// MARK: - 7. 倍速

/// 倍速规则：合法范围 0.25...4；非法 / NaN / 非正数回落 1.0。
public enum PlayerSpeedRules {

    public static let minimumSpeed: Double = 0.25
    public static let maximumSpeed: Double = 4.0
    public static let defaultSpeed: Double = 1.0

    /// 清洗一个倍速值
    public static func sanitize(_ value: Double?) -> Double {
        guard let value, value.isFinite, value > 0 else { return defaultSpeed }
        return min(max(value, minimumSpeed), maximumSpeed)
    }

    /// 选倍速：该视频有自己的倍速就用它（清洗后），否则用全局倍速
    public static func resolve(videoSpeed: Double?, globalSpeed: Double?) -> Double {
        if let videoSpeed, videoSpeed.isFinite, videoSpeed > 0 {
            return sanitize(videoSpeed)
        }
        return sanitize(globalSpeed)
    }
}

// MARK: - 8. 播放列表 / 同帖多视频

/// 播放列表里的一段视频（纯值，方便单测；`PlayerView` 的 `playlist` 元组会转成它）
public struct PlayerPlaylistEntry: Equatable, Hashable, Sendable {

    public var url: String
    public var title: String

    public init(url: String, title: String = "") {
        self.url = url
        self.title = title
    }
}

/// 同帖 playlist 的边界规则（上一段 / 下一段 / 自动连播 / 进度元数据）
public enum PlayerPlaylistRules {

    /// 归一化 key：去空白、去 `#fragment`、走 `UrlSanitizer.fix`
    public static func key(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var s = trimmed
        if let hash = s.firstIndex(of: "#") { s = String(s[s.startIndex..<hash]) }
        return UrlSanitizer.fix(s).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 清理播放列表：丢掉空地址、按归一化 URL 去重（保留第一次出现的顺序）、标题去空白
    public static func normalized(_ items: [PlayerPlaylistEntry]) -> [PlayerPlaylistEntry] {
        var seen = Set<String>()
        var out: [PlayerPlaylistEntry] = []
        for item in items {
            let k = key(item.url)
            guard !k.isEmpty else { continue }
            if seen.contains(k) { continue }
            seen.insert(k)
            out.append(PlayerPlaylistEntry(url: k,
                                           title: item.title.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return out
    }

    /// 当前 URL 在播放列表里的下标（按归一化 URL 匹配）
    public static func index(of url: String, in items: [PlayerPlaylistEntry]) -> Int? {
        let k = key(url)
        guard !k.isEmpty else { return nil }
        return items.firstIndex { key($0.url) == k }
    }

    /// 下一段的下标（没有返回 nil）
    public static func nextIndex(current: Int, count: Int) -> Int? {
        guard count > 0, current >= 0, current + 1 < count else { return nil }
        return current + 1
    }

    /// 上一段的下标（没有返回 nil）
    public static func previousIndex(current: Int, count: Int) -> Int? {
        guard count > 0, current > 0, current - 1 < count else { return nil }
        return current - 1
    }

    /// 播完之后要不要自动切下一段（自动连播默认关）
    public static func shouldAutoAdvance(autoAdvanceEnabled: Bool, finishedNaturally: Bool, hasNext: Bool) -> Bool {
        autoAdvanceEnabled && finishedNaturally && hasNext
    }

    /// 存进进度里的视频序号元数据。
    ///
    /// 和 `PlayProgress.videoIndex / videoTotal` 对齐：**0-based**（0 = 第一段 / 未知），
    /// 只有一个视频或没有播放列表时返回 `(nil, nil)`（不写无意义的序号）。
    public static func progressMetadata(currentIndex: Int?, count: Int) -> (index: Int?, total: Int?) {
        guard count > 1 else { return (nil, nil) }
        guard let currentIndex, currentIndex >= 0, currentIndex < count else { return (nil, count) }
        return (currentIndex, count)
    }
}

// MARK: - 9. 播放诊断

/// 播放诊断快照（仅本机展示，不上传）
public struct PlayerDiagnostics: Equatable, Sendable {

    public var prepareMs: Int?
    public var firstFrameMs: Int?
    public var bufferCount: Int
    public var bufferedMs: Int
    public var width: Int
    public var height: Int
    public var bitrateKbps: Int?
    public var speed: Double
    public var positionMs: Int64
    public var durationMs: Int64
    /// 同帖多视频的序号（0-based，和 `PlayProgress.videoIndex` 一致；nil = 没有 playlist）
    public var videoIndex: Int?
    public var videoTotal: Int?
    public var retryCount: Int

    public init(prepareMs: Int? = nil, firstFrameMs: Int? = nil, bufferCount: Int = 0,
                bufferedMs: Int = 0, width: Int = 0, height: Int = 0, bitrateKbps: Int? = nil,
                speed: Double = 1.0, positionMs: Int64 = 0, durationMs: Int64 = 0,
                videoIndex: Int? = nil, videoTotal: Int? = nil, retryCount: Int = 0) {
        self.prepareMs = prepareMs
        self.firstFrameMs = firstFrameMs
        self.bufferCount = bufferCount
        self.bufferedMs = bufferedMs
        self.width = width
        self.height = height
        self.bitrateKbps = bitrateKbps
        self.speed = speed
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.videoIndex = videoIndex
        self.videoTotal = videoTotal
        self.retryCount = retryCount
    }
}

/// 诊断的计算 / 格式化（纯函数）
public enum PlayerDiagnosticsRules {

    /// 两个时刻（秒）之间的毫秒差；参数异常 / 倒退返回 nil
    public static func elapsedMs(from start: Double?, to end: Double?) -> Int? {
        guard let start, let end, start.isFinite, end.isFinite, end >= start else { return nil }
        return Int(((end - start) * 1000).rounded())
    }

    /// 码率（kbps）：字节数 * 8 / 时长；参数无效返回 nil
    public static func bitrateKbps(byteCount: Int64?, durationMs: Int64) -> Int? {
        guard let byteCount, byteCount > 0, durationMs > 0 else { return nil }
        let bitsPerSecond = Double(byteCount) * 8 / (Double(durationMs) / 1000)
        guard bitsPerSecond.isFinite, bitsPerSecond > 0 else { return nil }
        return Int((bitsPerSecond / 1000).rounded())
    }

    public static func resolutionLabel(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "未知" }
        return "\(width)×\(height)"
    }

    /// 毫秒时长 → 展示文本
    public static func durationLabel(_ ms: Int?) -> String {
        guard let ms, ms >= 0 else { return "—" }
        if ms >= 1000 { return String(format: "%.1fs", Double(ms) / 1000) }
        return "\(ms)ms"
    }

    /// 诊断面板的文本行（播放器菜单「播放诊断」直接显示这些行）
    public static func summaryLines(_ d: PlayerDiagnostics) -> [String] {
        var lines: [String] = []
        lines.append("准备耗时：" + durationLabel(d.prepareMs))
        lines.append("首帧耗时：" + durationLabel(d.firstFrameMs))
        lines.append("缓冲次数：\(d.bufferCount)")
        lines.append("累计缓冲：" + durationLabel(d.bufferedMs))
        lines.append("分辨率：" + resolutionLabel(width: d.width, height: d.height))
        if let kbps = d.bitrateKbps {
            lines.append("码率：\(kbps) kbps")
        } else {
            lines.append("码率：未知")
        }
        lines.append("倍速：" + PlayerGestureMath.speedLabel(d.speed))
        lines.append("位置：" + PlayerGestureMath.timeLabel(d.positionMs)
                     + " / " + PlayerGestureMath.timeLabel(d.durationMs))
        if let index = d.videoIndex, let total = d.videoTotal, total > 0 {
            // `videoIndex` 是 0-based（和 PlayProgress 一致），展示时 +1
            lines.append("视频：第 \(index + 1)/\(total) 段")
        }
        lines.append("重试次数：\(d.retryCount)")
        lines.append("（仅本机展示，不上传）")
        return lines
    }
}

// MARK: - 10. 进度字段

/// 进度字段的纯规则（对应 `PlayProgress` 的 `finishedNaturally` / `maxPositionMs` /
/// `resumePosition` / `videoIndex` / `videoTotal`）。
public enum PlayerProgressRules {

    /// 到结尾的容差（毫秒）
    public static let endToleranceMs: Int64 = 500

    /// 是否"自然播完"：收到 `AVPlayerItemDidPlayToEndTime`，或位置已到时长末尾
    public static func finishedNaturally(positionMs: Int64, durationMs: Int64, reachedEnd: Bool) -> Bool {
        if reachedEnd { return true }
        guard durationMs > 0, positionMs > 0 else { return false }
        return positionMs >= durationMs - endToleranceMs
    }

    /// 历史最大位置（只升不降，且不会是负数）
    public static func maxPosition(old: Int64, new: Int64) -> Int64 {
        max(max(old, 0), max(new, 0))
    }

    /// 下次应该恢复的位置：看完 → 0（从头播）；否则是夹到时长内的位置
    public static func resumePosition(positionMs: Int64, durationMs: Int64, finishedNaturally: Bool) -> Int64 {
        if finishedNaturally { return 0 }
        guard positionMs > 0 else { return 0 }
        return durationMs > 0 ? min(positionMs, durationMs) : positionMs
    }

    /// 进度百分比（0...100）；时长未知返回 nil
    public static func percent(positionMs: Int64, durationMs: Int64) -> Int? {
        guard durationMs > 0, positionMs >= 0 else { return nil }
        let raw = (Double(positionMs) / Double(durationMs) * 100).rounded()
        guard raw.isFinite else { return nil }
        return min(max(Int(raw), 0), 100)
    }

    /// 播放结束后是否允许自动重新开始（只有开了自动连播且还有下一段）
    public static func shouldAutoRestart(autoAdvanceEnabled: Bool, hasNext: Bool) -> Bool {
        autoAdvanceEnabled && hasNext
    }
}

// MARK: - 11. 快进三档

/// 快进灵敏度三档（整屏宽对应的秒数）：30 / 90 / 180，默认 90。
public enum PlayerSeekTierRules {

    public static let options: [Int] = [30, 90, 180]
    public static let defaultSeconds: Int = 90

    /// 只接受 30 / 90 / 180，其它值回落默认 90
    public static func sanitize(_ seconds: Int) -> Int {
        options.contains(seconds) ? seconds : defaultSeconds
    }

    /// 传给手势状态机的秒数（Double）；非有限 / 非正数回落 90
    public static func seconds(forPerScreen value: Double) -> Double {
        guard value.isFinite, value > 0 else { return Double(defaultSeconds) }
        return min(max(value, 1), 600)
    }
}
