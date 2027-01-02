import Foundation

// 播放器手势的**纯逻辑状态机**（只依赖 Foundation，可以在 Linux 上 `swift test`）。
//
// 为什么要把这些逻辑从 SwiftUI 视图里搬出来（安卓 1.1.1 踩过、iOS 这版一并修）：
//
//  1. 拖动进度（横滑 / 拖进度条）**只显示预览目标**，松手才真正 seek 一次；
//     手势被系统打断（取消）时**不能** seek。
//     SwiftUI 的 `.onEnded` 在取消时不一定回调，所以"是否已提交"由状态机记住。
//  2. 亮度 / 音量必须从**拖动开始那一刻的真实值**累计（起始值只取一次）。
//     旧实现每帧拿当前值当新的基准 → 越拖越灵敏；还写过 `startBrightness < 0 ? 0.5 : ...`
//     这种写死的 50% 起点。
//  3. 长按临时倍速读用户设置（`AppSettings.holdSpeed`，默认 2.0，范围 1...4），
//     提示显示**真实倍速**（"2×" / "1.5×"）；松手 / 取消 / 暂停 / 播放结束 / 进后台 / 退页
//     都必须恢复用户自己选的倍速。
//  4. 锁定播放页后，一次点击只把解锁按钮显示出来（防误触），再点解锁按钮才解锁。

// MARK: - 基础枚举

/// 拖动模式：不拖、快进/快退、亮度、音量。
public enum PlayerDragMode: String, Equatable, Sendable {
    case none
    case seek
    case brightness
    case volume
}

/// 双击分区：左边缘快退、中间播放/暂停、右边缘快进。
public enum PlayerTapZone: Equatable, Sendable {
    case seekBack
    case playPause
    case seekForward
}

// MARK: - 纯函数（无任何 UI 依赖）

public enum PlayerGestureMath {

    /// 整屏宽 = 90 秒（对齐安卓版 `SEEK_SECONDS_PER_SCREEN`；1.3.0 起可配 30/90/180）
    public static let seekSecondsPerScreen: Double = 90
    /// 快进灵敏度三档（1.3.0）：30 / 90 / 180 秒每整屏，默认 90
    public static let seekSecondsPerScreenOptions: [Double] = [30, 90, 180]
    /// 把设置里的三档秒数清洗成可用值：非有限 / 非正数回落 90
    public static func sanitizeSecondsPerScreen(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return seekSecondsPerScreen }
        return min(max(value, 1), 600)
    }
    /// 超过这个距离才算拖动（避免误判成点击）。和 `PlayerTapState.moveTolerance` 保持一致：
    /// 统一触摸流里"移动超过 12pt 就不再算点击"，同一刻开始拖动预览。
    public static let touchSlop: Double = 12
    /// 双击左右快进/快退的秒数
    public static let doubleTapSeekSeconds: Int = 10
    /// 亮度下限（全黑会让用户以为坏了）
    public static let brightnessFloor: Double = 0.01

    /// 由累计位移判断拖动方向。
    public static func resolveMode(totalDx: Double, totalDy: Double,
                                   startX: Double, screenWidth: Double) -> PlayerDragMode {
        guard totalDx.isFinite, totalDy.isFinite else { return .none }
        if abs(totalDx) <= touchSlop && abs(totalDy) <= touchSlop { return .none }
        if abs(totalDx) > abs(totalDy) { return .seek }
        return startX < screenWidth / 2 ? .brightness : .volume
    }

    /// 把毫秒夹到 `0...durationMs`；`durationMs <= 0`（时长未知）时只夹下限。
    public static func clampTimeMs(_ ms: Int64, durationMs: Int64) -> Int64 {
        let lower = max(ms, 0)
        guard durationMs > 0 else { return lower }
        return min(lower, durationMs)
    }

    /// 快进/快退的目标位置（用**累计位移**，不是每帧增量）。
    ///
    /// - Parameter secondsPerScreen: 整屏宽对应的秒数（1.3.0 三档：30 / 90 / 180，默认 90）
    public static func seekTarget(basePositionMs: Int64, totalDx: Double,
                                  screenWidth: Double, durationMs: Int64,
                                  secondsPerScreen: Double = PlayerGestureMath.seekSecondsPerScreen) -> Int64 {
        guard screenWidth > 0, totalDx.isFinite else {
            return clampTimeMs(basePositionMs, durationMs: durationMs)
        }
        let msPerPx = sanitizeSecondsPerScreen(secondsPerScreen) * 1000 / screenWidth
        let raw = Double(basePositionMs) + (totalDx * msPerPx).rounded()
        guard raw.isFinite else { return clampTimeMs(basePositionMs, durationMs: durationMs) }
        // Double -> Int64 之前先夹到安全范围，避免溢出陷阱
        let bounded = min(max(raw, 0), 9_007_199_254_740_992)
        return clampTimeMs(Int64(bounded), durationMs: durationMs)
    }

    /// 快进/快退的提示秒数（相对起始位置的偏移）。
    public static func seekFeedbackSeconds(totalDx: Double, screenWidth: Double,
                                           secondsPerScreen: Double = PlayerGestureMath.seekSecondsPerScreen) -> Int {
        guard screenWidth > 0, totalDx.isFinite else { return 0 }
        let msPerPx = sanitizeSecondsPerScreen(secondsPerScreen) * 1000 / screenWidth
        let seconds = (totalDx * msPerPx / 1000).rounded()
        guard seconds.isFinite else { return 0 }
        let bounded = min(max(seconds, -3600), 3600)
        return Int(bounded)
    }

    /// 亮度：起始值 - 累计纵向位移 / 屏高（向下拖变暗），夹到 0.01...1
    public static func brightness(startValue: Double, totalDy: Double, screenHeight: Double) -> Double {
        let base = clampBrightness(startValue)
        guard screenHeight > 0, totalDy.isFinite else { return base }
        return clampBrightness(base - totalDy / screenHeight)
    }

    /// 音量：起始值 - 累计纵向位移 / 屏高，夹到 0...1
    public static func volume(startValue: Double, totalDy: Double, screenHeight: Double) -> Double {
        let base = clampVolume(startValue)
        guard screenHeight > 0, totalDy.isFinite else { return base }
        return clampVolume(base - totalDy / screenHeight)
    }

    public static func clampBrightness(_ v: Double) -> Double {
        guard v.isFinite else { return 1.0 }
        return min(max(v, brightnessFloor), 1.0)
    }

    public static func clampVolume(_ v: Double) -> Double {
        guard v.isFinite else { return 0 }
        return min(max(v, 0), 1)
    }

    /// 双击分区：最左 1/4 快退、最右 1/4 快进、中间 1/2 播放/暂停。
    /// 边缘宽度最多 360pt（对齐安卓版的 dp 限制）。
    public static func tapZone(x: Double, screenWidth: Double) -> PlayerTapZone {
        guard screenWidth > 0 else { return .playPause }
        let edge = min(screenWidth / 4, 360)
        if x < edge { return .seekBack }
        if x > screenWidth - edge { return .seekForward }
        return .playPause
    }

    /// 时间文本：`mm:ss`，超过 1 小时用 `h:mm:ss`。
    public static func timeLabel(_ ms: Int64) -> String {
        guard ms > 0 else { return "00:00" }
        let total = Int(ms / 1000)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    /// 倍速文本：2.0 → "2×"、1.5 → "1.5×"、2.25 → "2.25×"（最多两位小数）。
    public static func speedLabel(_ speed: Double) -> String {
        guard speed.isFinite, speed > 0 else { return "1×" }
        let rounded = (speed * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.0001 {
            return "\(Int(rounded.rounded()))×"
        }
        var text = String(format: "%.2f", rounded)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return "\(text)×"
    }
}

// MARK: - 拖动状态（预览 → 松手提交一次 / 取消不提交）

/// 每一帧拖动要交给 UI 的**预览**结果（不含"真正 seek"的指令）。
public struct PlayerDragUpdate: Equatable, Sendable {

    public var mode: PlayerDragMode
    /// 预览中的目标位置（只有 `.seek` 才有）
    public var seekTargetMs: Int64?
    /// 预览的快进/快退秒数（只有 `.seek` 才有）
    public var seekFeedbackSeconds: Int?
    /// 预览亮度（只有 `.brightness` 才有；UI 可直接应用）
    public var brightness: Double?
    /// 预览音量（只有 `.volume` 才有；UI 可直接应用）
    public var volume: Double?
    /// "亮度" / "音量"
    public var indicatorLabel: String?
    public var indicatorValue: Double?

    public init(mode: PlayerDragMode = .none,
                seekTargetMs: Int64? = nil,
                seekFeedbackSeconds: Int? = nil,
                brightness: Double? = nil,
                volume: Double? = nil,
                indicatorLabel: String? = nil,
                indicatorValue: Double? = nil) {
        self.mode = mode
        self.seekTargetMs = seekTargetMs
        self.seekFeedbackSeconds = seekFeedbackSeconds
        self.brightness = brightness
        self.volume = volume
        self.indicatorLabel = indicatorLabel
        self.indicatorValue = indicatorValue
    }
}

/// 拖动结束时**真正要落到播放器上的动作**。
///
/// - 正常松手（`end()`）：`.seek` 模式产出一次 `seekTargetMs`；重复调用不会再产出。
/// - 取消（`cancel()`）：**没有** `seekTargetMs`；亮度/音量回滚到拖动开始前的真值。
public struct PlayerDragCommit: Equatable, Sendable {

    public var seekTargetMs: Int64?
    public var seekFeedbackSeconds: Int?
    /// 取消时用来回滚的起始亮度
    public var brightness: Double?
    /// 取消时用来回滚的起始音量
    public var volume: Double?

    public init(seekTargetMs: Int64? = nil,
                seekFeedbackSeconds: Int? = nil,
                brightness: Double? = nil,
                volume: Double? = nil) {
        self.seekTargetMs = seekTargetMs
        self.seekFeedbackSeconds = seekFeedbackSeconds
        self.brightness = brightness
        self.volume = volume
    }

    /// 没有任何要执行的动作
    public var isEmpty: Bool {
        seekTargetMs == nil && brightness == nil && volume == nil
    }
}

/// 一次拖动（手指按下 → 移动 → 松手 / 取消）的状态机。
public struct PlayerDragState: Equatable, Sendable {

    public private(set) var mode: PlayerDragMode = .none
    /// 拖动开始时的播放位置（只取一次）
    public private(set) var basePositionMs: Int64 = 0
    public private(set) var previewPositionMs: Int64 = 0
    public private(set) var previewFeedbackSeconds: Int = 0
    /// 拖动开始时的**真实**亮度 / 音量（只取一次，绝不每帧重设基准）
    public private(set) var baseBrightness: Double = 0
    public private(set) var previewBrightness: Double = 0
    public private(set) var baseVolume: Double = 0
    public private(set) var previewVolume: Double = 0
    /// 这次拖动是否已经提交过（保证 seek 只发生一次）
    public private(set) var isCommitted: Bool = false

    public init() {}

    /// 是否正在拖（已经有确定模式）
    public var isDragging: Bool { mode != .none }

    /// 手指移动。第一次超过 `touchSlop` 时决定模式，并记下**起始真值**；之后只更新预览。
    ///
    /// - Parameters:
    ///   - currentPositionMs / durationMs / currentBrightness / currentVolume：
    ///     拖动刚开始那一刻的真实值（调用方在 `mode == .none` 时读一次即可）。
    ///   - secondsPerScreen：整屏宽对应的快进秒数（1.3.0 三档 30 / 90 / 180，默认 90）
    @discardableResult
    public mutating func update(startX: Double, translationX: Double, translationY: Double,
                                screenWidth: Double, screenHeight: Double,
                                currentPositionMs: Int64, durationMs: Int64,
                                currentBrightness: Double, currentVolume: Double,
                                secondsPerScreen: Double = PlayerGestureMath.seekSecondsPerScreen) -> PlayerDragUpdate {
        if mode == .none {
            let resolved = PlayerGestureMath.resolveMode(totalDx: translationX, totalDy: translationY,
                                                         startX: startX, screenWidth: screenWidth)
            guard resolved != .none else { return PlayerDragUpdate(mode: .none) }
            mode = resolved
            isCommitted = false
            switch resolved {
            case .seek:
                basePositionMs = PlayerGestureMath.clampTimeMs(currentPositionMs, durationMs: durationMs)
                previewPositionMs = basePositionMs
                previewFeedbackSeconds = 0
            case .brightness:
                baseBrightness = PlayerGestureMath.clampBrightness(currentBrightness)
                previewBrightness = baseBrightness
            case .volume:
                baseVolume = PlayerGestureMath.clampVolume(currentVolume)
                previewVolume = baseVolume
            case .none:
                break
            }
        }

        switch mode {
        case .seek:
            let target = PlayerGestureMath.seekTarget(basePositionMs: basePositionMs,
                                                      totalDx: translationX,
                                                      screenWidth: screenWidth,
                                                      durationMs: durationMs,
                                                      secondsPerScreen: secondsPerScreen)
            previewPositionMs = target
            previewFeedbackSeconds = PlayerGestureMath.seekFeedbackSeconds(totalDx: translationX,
                                                                           screenWidth: screenWidth,
                                                                           secondsPerScreen: secondsPerScreen)
            return PlayerDragUpdate(mode: .seek,
                                    seekTargetMs: target,
                                    seekFeedbackSeconds: previewFeedbackSeconds)
        case .brightness:
            let v = PlayerGestureMath.brightness(startValue: baseBrightness,
                                                 totalDy: translationY,
                                                 screenHeight: screenHeight)
            previewBrightness = v
            return PlayerDragUpdate(mode: .brightness, brightness: v,
                                    indicatorLabel: "亮度", indicatorValue: v)
        case .volume:
            let v = PlayerGestureMath.volume(startValue: baseVolume,
                                             totalDy: translationY,
                                             screenHeight: screenHeight)
            previewVolume = v
            return PlayerDragUpdate(mode: .volume, volume: v,
                                    indicatorLabel: "音量", indicatorValue: v)
        case .none:
            return PlayerDragUpdate(mode: .none)
        }
    }

    /// 松手：`.seek` 模式产出**一次** seek；之后状态清空，重复调用不会再产出。
    @discardableResult
    public mutating func end() -> PlayerDragCommit {
        var commit = PlayerDragCommit()
        if mode == .seek && !isCommitted {
            commit.seekTargetMs = previewPositionMs
            commit.seekFeedbackSeconds = previewFeedbackSeconds
        }
        isCommitted = true
        mode = .none
        return commit
    }

    /// 手势被系统取消 / 页面退出 / 进后台：**不 seek**，亮度/音量回滚到起始真值。
    @discardableResult
    public mutating func cancel() -> PlayerDragCommit {
        var commit = PlayerDragCommit()
        switch mode {
        case .brightness:
            commit.brightness = baseBrightness
        case .volume:
            commit.volume = baseVolume
        case .seek, .none:
            break
        }
        isCommitted = true
        mode = .none
        return commit
    }

    /// 手指按下时是否还能接管手势（锁定 / 正在长按加速时不接管）。
    public func canBeginDrag(isLocked: Bool, isHoldingSpeed: Bool, isActive: Bool) -> Bool {
        isActive && !isLocked && !isHoldingSpeed
    }
}

// MARK: - 长按临时倍速

/// 长按临时倍速状态机。
///
/// 和旧的 `PlaybackSpeedMachine` 的区别：临时倍速来自用户设置（`AppSettings.holdSpeed`，
/// 默认 2.0，范围 1...4），提示文本也按真实倍速生成（"2×" / "1.5×"）。
/// **松手、手势取消、暂停、播放结束、进后台、退页一律 `end()` 恢复用户原倍速。**
public struct PlayerHoldSpeedState: Equatable, Sendable {

    public static let defaultHoldSpeed: Double = 2.0
    public static let minimumHoldSpeed: Double = 1.0
    public static let maximumHoldSpeed: Double = 4.0

    /// 用户自己选的倍速（松手后恢复成它）
    public private(set) var baseSpeed: Double
    /// 长按时用的倍速（来自设置，夹到 1...4）
    public private(set) var holdSpeed: Double
    /// 当前是否正在长按加速
    public private(set) var isHolding: Bool = false

    public init(baseSpeed: Double = 1.0,
                holdSpeed: Double = PlayerHoldSpeedState.defaultHoldSpeed) {
        self.baseSpeed = PlayerHoldSpeedState.sanitizeBaseSpeed(baseSpeed)
        self.holdSpeed = PlayerHoldSpeedState.clampHoldSpeed(holdSpeed)
    }

    /// 把设置里的长按倍速夹到 1...4；NaN / 非有限值退回默认 2.0。
    public static func clampHoldSpeed(_ value: Double) -> Double {
        guard value.isFinite else { return defaultHoldSpeed }
        return min(max(value, minimumHoldSpeed), maximumHoldSpeed)
    }

    /// 用户倍速：非有限 / <= 0 退回 1.0，并夹到 0.25...4。
    public static func sanitizeBaseSpeed(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 1.0 }
        return min(max(value, 0.25), 4.0)
    }

    /// 当前应该生效的播放倍速
    public var effectiveSpeed: Double { isHolding ? holdSpeed : baseSpeed }

    /// 是否显示长按提示
    public var showsIndicator: Bool { isHolding }

    /// 提示文本 = 真实倍速，如 "2×"
    public var indicatorLabel: String { PlayerGestureMath.speedLabel(holdSpeed) }

    /// 长按成立。`canAccelerate == false`（没在播放）时不开加速并返回 false；
    /// 已经在加速时重复调用返回 false（幂等）。
    @discardableResult
    public mutating func begin(canAccelerate: Bool = true) -> Bool {
        guard canAccelerate, !isHolding else { return false }
        isHolding = true
        return true
    }

    /// 松手 / 暂停 / 结束 / 进后台 / 退页 —— 恢复用户原倍速。返回是否真的发生了变化。
    @discardableResult
    public mutating func end() -> Bool {
        guard isHolding else { return false }
        isHolding = false
        return true
    }

    /// 手势被系统取消 —— 和 `end()` 完全等价，命名上强调"取消也必须恢复"。
    @discardableResult
    public mutating func cancel() -> Bool {
        end()
    }

    /// 用户用倍速菜单改了倍速
    public mutating func setBaseSpeed(_ speed: Double) {
        baseSpeed = PlayerHoldSpeedState.sanitizeBaseSpeed(speed)
    }

    /// 用户在设置里改了长按倍速（设置变化实时生效）
    public mutating func setHoldSpeed(_ speed: Double) {
        holdSpeed = PlayerHoldSpeedState.clampHoldSpeed(speed)
    }
}

// MARK: - 锁定（防误触）

/// 播放页锁定状态。
///
/// 锁定后：拖动手势 / 长按倍速 / 双击 / 控制栏全部不响应；
/// 点一下屏幕只把**解锁按钮**显示出来（不执行别的），再点解锁按钮才解锁。
public struct PlayerLockState: Equatable, Sendable {

    public private(set) var isLocked: Bool = false
    /// 解锁按钮是否可见（锁定后第一次点击才显示）
    public private(set) var showsUnlockButton: Bool = false

    public init() {}

    /// 上锁（解锁按钮先隐藏）
    public mutating func lock() {
        isLocked = true
        showsUnlockButton = false
    }

    public mutating func unlock() {
        isLocked = false
        showsUnlockButton = false
    }

    /// 锁定时点击屏幕：只显示解锁按钮 / 提示，返回 true 表示这次点击被"吃掉"了。
    @discardableResult
    public mutating func tapOnScreen() -> Bool {
        guard isLocked else { return false }
        showsUnlockButton = true
        return true
    }

    /// 点了解锁按钮
    public mutating func tapUnlockButton() {
        unlock()
    }
}

// MARK: - 组合状态

/// 播放页手势/覆盖层的组合状态（视图里 `@State private var gesture = PlayerGestureState()`）。
public struct PlayerGestureState: Equatable, Sendable {

    public var drag: PlayerDragState
    public var hold: PlayerHoldSpeedState
    public var lock: PlayerLockState

    public init(baseSpeed: Double = 1.0,
                holdSpeed: Double = PlayerHoldSpeedState.defaultHoldSpeed) {
        self.drag = PlayerDragState()
        self.hold = PlayerHoldSpeedState(baseSpeed: baseSpeed, holdSpeed: holdSpeed)
        self.lock = PlayerLockState()
    }

    /// 锁定后所有播放器手势都不应生效
    public var acceptsGestures: Bool { !lock.isLocked }

    /// 长按加速被强制复位（暂停 / 结束 / 进后台 / 退页）时统一走这里
    public mutating func resetHoldSpeed() {
        hold.end()
    }
}


// MARK: - 单指触摸流（点击 / 双击 / 长按 / 拖动的统一判定）

/// 单指触摸的纯逻辑状态机。
///
/// 真机反馈（1.1.0）：播放中点屏幕唤不出 / 藏不掉控制栏。
/// 根因是视图里同时挂了 `.gesture(DragGesture)` + `.simultaneousGesture(LongPressGesture)`
/// + `.onTapGesture(count: 2)` + `.onTapGesture`，多个识别器互相抢事件，单击非常不可靠。
///
/// 1.1.1 改成**只有一个** `DragGesture(minimumDistance: 0)`，把整条触摸流交给本状态机：
///  - 按下：记起点 / 时间，并启动 0.35s 长按看门狗
///  - 移动超过 `moveTolerance`（12pt）：不再是点击、取消长按，进入拖动预览
///  - 长按到点且没移动：`longPressDidFire()` → 临时倍速；松手 / 取消一律复位
///  - 松手且没移动：按点击处理 —— 0.28s 内同位置再来一次算双击（取消待执行的单击），
///    否则返回一个单击令牌，调用方延迟 `singleTapDelay`（0.32s，大于双击间隔 0.28s）后凭令牌执行单击
public struct PlayerTapState: Equatable, Sendable {

    /// 判定"移动过"的阈值（pt）。超过它就不算点击，也不再触发长按。
    public static let moveTolerance: Double = PlayerGestureMath.touchSlop
    /// 两次点击间隔小于它就当双击（秒）
    public static let doubleTapInterval: Double = 0.28
    /// 单击延迟执行的等待时间（秒）：期间来了双击就把待执行的单击取消。
    /// **必须大于 `doubleTapInterval`（0.28）**，否则第二下点击还没到，单击就已经执行了（会闪一下控制栏）。
    public static let singleTapDelay: Double = 0.32
    /// 双击要求"同一位置"的容差（pt）
    public static let doubleTapPositionTolerance: Double = 60
    /// 长按判定时长（秒），和 `PlaybackSpeedMachine.longPressMinimumDuration` 一致
    public static let longPressDuration: Double = 0.35

    public enum Phase: Equatable, Sendable {
        /// 没有手指按着
        case idle
        /// 按着且还没移动（可能是点击 / 长按）
        case pressing
        /// 移动超过阈值（拖动，或者什么都不做）
        case moved
    }

    public private(set) var phase: Phase = .idle
    public private(set) var startX: Double = 0
    public private(set) var startY: Double = 0
    public private(set) var startTime: Double = 0
    /// 本次触摸是否已经触发过长按（触发后移动不再进入拖动）
    public private(set) var longPressFired: Bool = false
    /// 上一次点击（松手）的时间与位置
    public private(set) var lastTapTime: Double = -.infinity
    public private(set) var lastTapX: Double = 0
    public private(set) var lastTapY: Double = 0
    /// 待执行的单击令牌；0 表示没有待执行单击
    public private(set) var pendingSingleTapToken: Int = 0

    public init() {}

    /// 手指是否还按着
    public var isTouching: Bool { phase != .idle }
    /// 是否有一个等着执行的单击
    public var hasPendingSingleTap: Bool { pendingSingleTapToken != 0 }

    /// 手指按下（`onChanged` 的第一次回调）
    public mutating func touchDown(x: Double, y: Double, time: Double) {
        phase = .pressing
        startX = x
        startY = y
        startTime = time
        longPressFired = false
    }

    /// 手指移动。返回 true 表示**这次移动让触摸变成了拖动**（调用方据此取消长按、开始拖动预览）。
    @discardableResult
    public mutating func touchMoved(x: Double, y: Double) -> Bool {
        guard phase == .pressing else { return false }
        let dx = x - startX
        let dy = y - startY
        let limit = PlayerTapState.moveTolerance
        guard dx * dx + dy * dy > limit * limit else { return false }
        phase = .moved
        return true
    }

    /// 长按到点：只有"还按着、没移动、这次触摸还没触发过"时才成立。
    @discardableResult
    public mutating func longPressDidFire() -> Bool {
        guard phase == .pressing, !longPressFired else { return false }
        longPressFired = true
        return true
    }

    /// 松手的结果
    public enum ReleaseResult: Equatable, Sendable {
        /// 没有进行中的触摸（已经处理过 / 被取消）
        case none
        /// 长按结束（调用方复位临时倍速）
        case longPress
        /// 拖动结束（调用方提交一次 seek / 收尾亮度音量）
        case drag
        /// 单击：`singleTapDelay` 后凭 token 调用 `takePendingSingleTap(token:)` 执行
        case singleTap(token: Int)
        /// 双击：调用方按 x 的位置分区执行 ±10s / 播放暂停
        case doubleTap(x: Double)
    }

    /// 手指抬起
    public mutating func touchUp(x: Double, y: Double, time: Double) -> ReleaseResult {
        let wasPhase = phase
        let fired = longPressFired
        phase = .idle
        longPressFired = false

        switch wasPhase {
        case .idle:
            return .none
        case .moved:
            return fired ? .longPress : .drag
        case .pressing:
            if fired { return .longPress }
        }

        // 没移动也没长按 → 点击
        let dt = time - lastTapTime
        let dx = x - lastTapX
        let dy = y - lastTapY
        let tol = PlayerTapState.doubleTapPositionTolerance
        let sameSpot = dx * dx + dy * dy <= tol * tol
        if dt >= 0, dt <= PlayerTapState.doubleTapInterval, sameSpot {
            // 双击：取消待执行的单击；清掉"上次点击"避免三击又被当成一次双击
            lastTapTime = -.infinity
            pendingSingleTapToken = 0
            return .doubleTap(x: x)
        }
        lastTapTime = time
        lastTapX = x
        lastTapY = y
        pendingSingleTapToken &+= 1
        if pendingSingleTapToken == 0 { pendingSingleTapToken = 1 }
        return .singleTap(token: pendingSingleTapToken)
    }

    /// 取消（系统打断 / 退页 / 上锁）：不产生点击，长按状态复位
    public mutating func cancelTouch() {
        phase = .idle
        longPressFired = false
    }

    /// 到点取走待执行的单击：令牌对得上才返回 true（双击会把它清掉）
    @discardableResult
    public mutating func takePendingSingleTap(token: Int) -> Bool {
        guard token != 0, pendingSingleTapToken == token else { return false }
        pendingSingleTapToken = 0
        return true
    }

    /// 丢弃待执行的单击（退页 / 上锁时）
    public mutating func cancelPendingSingleTap() {
        pendingSingleTapToken = 0
    }
}
