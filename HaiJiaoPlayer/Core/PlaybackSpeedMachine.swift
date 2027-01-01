import Foundation

/// 长按 2x 的**纯逻辑状态机**（不依赖 UIKit / AVFoundation，可以在 Linux 上单测）。
///
/// 对齐安卓版 `ui/player/GestureLayer.kt` 的长按逻辑：
///  - 按住超过 [longPressMinimumDuration] → 显示 "2x" 提示 + 切到 [fastSpeed]
///  - **松手 → 提示消失 + 恢复用户自己选的倍速**（默认 1x）
///
/// 旧版 iOS 的 bug（用户报告"2 倍速提示不会消失"）：
/// `LongPressGesture.onEnded` 是在"长按判定成立"那一刻（0.35 秒后**手指还没松开**）
/// 触发的，所以 2x 一开就永远关不掉。本状态机 + `onLongPressGesture(pressing:)`
/// 一起把"按住"和"松手"两个事件分开。
public struct PlaybackSpeedMachine: Equatable {

    /// 长按判定成立所需的最小时长（秒），对齐安卓版的 `delay(350)`
    public static let longPressMinimumDuration: Double = 0.35
    /// 长按时的加速倍速
    public static let fastSpeed: Double = 2.0
    /// 默认（正常）倍速
    public static let normalSpeed: Double = 1.0

    /// 用户自己选的倍速（松手后恢复成它）
    public private(set) var baseSpeed: Double
    /// 当前是否处于"长按加速"状态
    public private(set) var accelerating: Bool = false

    public init(baseSpeed: Double = PlaybackSpeedMachine.normalSpeed) {
        self.baseSpeed = baseSpeed
    }

    /// 当前应该生效的播放倍速
    public var effectiveSpeed: Double {
        accelerating ? PlaybackSpeedMachine.fastSpeed : baseSpeed
    }

    /// "2x" 提示是否应该显示
    public var showsSpeedIndicator: Bool { accelerating }

    /// 长按成立（按住超过最小时长）
    public mutating func beginAccelerating() {
        accelerating = true
    }

    /// 松手 / 手势被取消 / 页面退出 —— 一定要复位，否则 2x 永远消不掉
    public mutating func endAccelerating() {
        accelerating = false
    }

    /// 用户用倍速菜单改了倍速
    public mutating func setBaseSpeed(_ speed: Double) {
        baseSpeed = speed
    }
}
