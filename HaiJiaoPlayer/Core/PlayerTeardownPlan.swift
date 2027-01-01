import Foundation

/// 离开播放页时的清理步骤（纯逻辑，可以在 Linux 上单测）。
///
/// **顺序是硬要求**：
/// 1. 先拆观察者（周期时间观察者 / 通知观察者 / KVO）
/// 2. 再停播（`pause()`）
/// 3. 再摘掉 `currentItem`（`replaceCurrentItem(with: nil)`）
/// 4. 最后释放 `AVPlayerItem` / `AVPlayer`
///
/// 为什么：
///  - 观察者不先拆就释放 item，iOS 直接崩：
///    `An instance of AVPlayerItem was deallocated while there were observers`
///  - 不 `pause()` + `replaceCurrentItem(with: nil)`，返回上一页后视频**还在出声**
///    （用户报告的 bug 2）
///
/// `PlayerViewModel.teardown()` 按 [standardOrder] 逐条执行，
/// 本单测锁住这个顺序，防止以后被改乱。
public enum PlayerTeardownStep: Int, CaseIterable {

    /// 移除 AVPlayer 的周期时间观察者
    case removeTimeObserver = 0
    /// 移除 `AVPlayerItemDidPlayToEndTime` 通知观察者
    case removeNotificationObserver = 1
    /// 失效全部 KVO 观察（status / isPlaybackBufferEmpty / rate）
    case invalidateKeyValueObservations = 2
    /// 停掉进度保存定时器
    case invalidateProgressTimer = 3
    /// 暂停播放（否则返回后还有声音）
    case pausePlayer = 4
    /// 把 AVPlayer 的 currentItem 摘掉
    case detachPlayerItem = 5
    /// 释放 AVPlayerItem 引用
    case releasePlayerItem = 6
    /// 释放 AVPlayer 引用（AVPlayerLayer 随之断开）
    case releasePlayer = 7

    /// 标准执行顺序
    public static var standardOrder: [PlayerTeardownStep] {
        allCases.sorted { $0.rawValue < $1.rawValue }
    }

    /// 观察者相关的步骤
    public static var observerSteps: [PlayerTeardownStep] {
        [.removeTimeObserver, .removeNotificationObserver, .invalidateKeyValueObservations]
    }

    /// 释放 item / player 的步骤
    public static var releaseSteps: [PlayerTeardownStep] {
        [.releasePlayerItem, .releasePlayer]
    }
}
