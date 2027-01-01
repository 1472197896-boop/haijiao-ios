import Foundation
import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

/// 播放器状态（对应安卓版 `PlayerUiState`）。
///
/// 1.1.0 新增：
///  - **观看记录**：`readyToPlay` 真正起播时调一次 `LibraryStore.recordVideoPlay`，
///    之后周期 / 暂停 / 结束 / 退页把本次**最大**进度百分比写进这次会话（只升不降由 LibraryStore 保证）；
///  - **无痕模式**：不读续播、不存进度、不记会话/次数（`AppSettings.incognito`，实时读取）；
///  - **长按临时倍速**读 `AppSettings.holdSpeed`（默认 2.0，范围 1...4），松手 / 取消 / 暂停 /
///    结束 / 进后台 / 退页一律恢复用户自己选的倍速；
///  - 播放进度按 URL 归一化（`UrlSanitizer.fix` + 去 `#`），和 `historyKey` 对齐。
@MainActor
public final class PlayerViewModel: ObservableObject {

    @Published public var isPlaying = false
    @Published public var isBuffering = false
    @Published public var positionMs: Int64 = 0
    @Published public var durationMs: Int64 = 0
    @Published public var speed: Double = 1.0
    /// 是否正在长按临时倍速（提示文案用 `holdSpeedLabel`，显示真实倍速）
    @Published public var longPress2x = false
    @Published public var seekFeedback: Int?
    @Published public var indicator: (label: String, value: Double)?
    @Published public var errorMessage: String?

    @Published public private(set) var player: AVPlayer?

    private var item: AVPlayerItem?
    private var playbackSession: UUID?
    private var didHandleReady = false
    private weak var settings: AppSettings?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var url: String
    private var store = PlayProgressStore.shared
    private var progressTimer: Timer?

    /// 归一化后的视频地址（`UrlSanitizer.fix` + 去 `#`）。
    /// 续播进度 / 观看会话 / 收藏都以它为准。
    public let normalizedURL: String

    /// 长按临时倍速状态机（纯逻辑，见 `Core/PlayerGestureState.swift`）。
    /// 和旧 `PlaybackSpeedMachine` 的区别：临时倍速来自用户设置（1...4，默认 2），
    /// 提示文案也按真实倍速生成。
    private var hold = PlayerHoldSpeedState()

    /// 本次观看会话在 `LibraryStore` 里的序号（无痕 / 未起播时为 nil）
    private var videoSessionSeq: Int?
    /// 已经上报过的最大百分比（避免重复写 UserDefaults）
    private var lastReportedPercent: Int?
    /// 本次播放是否已经记过一次观看（起播只记一次）
    private var didRecordPlay = false

    public init(url: String) {
        self.url = url
        self.normalizedURL = PlayerViewModel.normalizeURL(url)
    }

    // MARK: - 地址归一化

    /// `UrlSanitizer.fix` + 去掉 `#fragment`，和 Core 的 `historyKey` 规则一致。
    public static func normalizeURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        var s = trimmed
        if let hash = s.firstIndex(of: "#") { s = String(s[s.startIndex..<hash]) }
        return UrlSanitizer.fix(s).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 设置

    /// 通过 `attach(settings:)`（或环境里的 `AppSettings.shared`）读设置
    private var resolvedSettings: AppSettings { settings ?? AppSettings.shared }

    /// 当前是否无痕模式（实时读设置）
    public var isIncognitoMode: Bool { resolvedSettings.incognito }

    /// 设置里的长按倍速（1...4，默认 2.0）
    private var holdSpeedSetting: Double {
        PlayerHoldSpeedState.clampHoldSpeed(resolvedSettings.holdSpeed)
    }

    /// 长按提示文本 = 真实倍速（如 "2×"）
    public var holdSpeedLabel: String { PlayerGestureMath.speedLabel(holdSpeedSetting) }

    /// 当前生效的倍速（长按期间是 `holdSpeed`，否则是用户自己选的倍速）
    public var effectiveSpeed: Double { hold.effectiveSpeed }

    /// 长按临时倍速是否处于激活状态（给 UI 层判断用）
    public var isLongPressAccelerating: Bool { hold.isHolding }

    /// 视频是否已经就绪（可以进入小窗 / 拖动进度）
    public var isReady: Bool { didHandleReady }

    public func attach(settings: AppSettings) {
        self.settings = settings
        hold.setBaseSpeed(settings.playSpeed)
        hold.setHoldSpeed(settings.holdSpeed)
        speed = hold.baseSpeed
    }

    // MARK: - 播放

    public func play() async {
        guard !Task.isCancelled, player == nil else { return }
        let cleanUrl = normalizedURL
        guard !cleanUrl.isEmpty, let u = URL(string: cleanUrl) else {
            errorMessage = "视频地址无效：\(UrlSanitizer.fix(url))"
            return
        }

        // 每次（重新）起播都重置本次会话的观看记录状态
        didRecordPlay = false
        videoSessionSeq = nil
        lastReportedPercent = nil
        hold.end()
        longPress2x = false
        if let s = settings {
            hold.setBaseSpeed(s.playSpeed)
            hold.setHoldSpeed(s.holdSpeed)
            speed = hold.baseSpeed
        }

        // 配置音频会话：不配的话静音键打开时没声音，也无法后台/画中画播放
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let asset = AVURLAsset(url: u)
        let newItem = AVPlayerItem(asset: asset)
        // 音调不变（倍速时人声不跑调）
        newItem.audioTimePitchAlgorithm = .timeDomain

        let p = AVPlayer(playerItem: newItem)
        p.automaticallyWaitsToMinimizeStalling = true
        let session = UUID()
        playbackSession = session
        didHandleReady = false
        player = p
        item = newItem

        // 已排队的 Task 不随 KVO 解绑而取消；只在主线程取当前会话的播放器。
        statusObservation = newItem.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session,
                      let item = self.item, let player = self.player else { return }
                switch item.status {
                case .readyToPlay:
                    guard !self.didHandleReady else { return }
                    self.didHandleReady = true
                    self.isBuffering = false
                    let secs = item.duration.seconds
                    if secs.isFinite && secs > 0 {
                        self.durationMs = Int64(secs * 1000)
                    } else {
                        self.durationMs = 0
                    }
                    // 恢复上次进度（看完则从头）。无痕模式不读续播。
                    let incognito = self.isIncognitoMode
                    let old: PlayProgress? = incognito ? nil : self.store.progress(for: cleanUrl)
                    if let old, old.resumePosition > 0 {
                        self.seek(toMs: old.resumePosition)
                    }
                    self.startPlayback(player)
                    // 真正起播之后才记一次观看（旧进度用于补「旧记录」）
                    self.recordPlayStart(legacy: old)
                case .failed:
                    self.isPlaying = false
                    self.setLongPress2x(false)
                    self.errorMessage = item.error?.localizedDescription ?? "加载失败"
                    self.isBuffering = false
                default:
                    break
                }
            }
        }

        bufferObservation = newItem.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session, let item = self.item else { return }
                self.isBuffering = item.isPlaybackBufferEmpty
            }
        }

        // 系统音频中断也会令播放器暂停，此时只清提示，不写入正速率。
        rateObservation = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session, let player = self.player else { return }
                let playing = player.timeControlStatus != .paused
                if self.isPlaying != playing { self.isPlaying = playing }
                if !playing { self.setLongPress2x(false) }
            }
        }

        // 进度轮询（0.5s）
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session, seconds.isFinite else { return }
                self.positionMs = Int64(seconds * 1000)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: newItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session else { return }
                self.isPlaying = false
                self.setLongPress2x(false)
                self.persistNow()
            }
        }

        startAutoSave(session: session)
    }

    // 仅首次就绪或用户明确请求播放时起播。play() 使用 defaultRate。
    private func startPlayback(_ player: AVPlayer) {
        player.defaultRate = Float(hold.baseSpeed)
        player.play()
        isPlaying = true
    }

    private func applySpeedIfPlaying() {
        guard isPlaying, let player, player.timeControlStatus != .paused else { return }
        player.rate = Float(hold.effectiveSpeed)
    }

    private func startAutoSave(session: UUID) {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session else { return }
                self.persistNow()
            }
        }
    }

    // MARK: - 观看记录（LibraryStore）

    /// 真正起播时记一次：观看次数 +1、追加一条新会话，并保存返回的 seq。
    /// 无痕模式 / 空地址：不写任何东西。
    private func recordPlayStart(legacy: PlayProgress?) {
        guard !didRecordPlay else { return }
        didRecordPlay = true
        guard !isIncognitoMode else { return }
        guard !normalizedURL.isEmpty else { return }

        // 旧续播进度换算出的百分比（时长未知 → nil，UI 显示「时长未知」）
        let legacyPercent = legacy.flatMap {
            sessionPercent(positionMs: $0.positionMs, durationMs: $0.durationMs)
        }
        let seq = LibraryStore.shared.recordVideoPlay(
            url: normalizedURL,
            hadProgress: legacy != nil,
            legacyPercent: legacyPercent
        )
        videoSessionSeq = seq > 0 ? seq : nil
        lastReportedPercent = nil
    }

    /// 把本次最大进度百分比写进本次会话（只升不降由 LibraryStore 保证；时长未知不写）。
    private func reportSessionProgress() {
        guard !isIncognitoMode else { return }
        guard let seq = videoSessionSeq, seq > 0 else { return }
        guard durationMs > 0 else { return }
        guard let percent = sessionPercent(positionMs: positionMs, durationMs: durationMs) else { return }
        if let last = lastReportedPercent, percent <= last { return }
        lastReportedPercent = percent
        LibraryStore.shared.updateVideoSession(url: normalizedURL, seq: seq, percent: percent)
    }

    /// 落盘：续播进度（PlayProgressStore）+ 本次会话百分比（LibraryStore）。
    public func persistNow() {
        reportSessionProgress()
        guard !isIncognitoMode else { return }
        guard durationMs > 0, positionMs > 0 else { return }
        store.save(url: normalizedURL, positionMs: positionMs, durationMs: durationMs)
    }

    // MARK: - 播放控制

    public func togglePlayPause() {
        guard didHandleReady, let p = player, item?.status == .readyToPlay else { return }
        if isPlaying {
            p.pause()
            isPlaying = false
            setLongPress2x(false)
            // 暂停时也落一次进度 / 最大百分比
            persistNow()
        } else {
            startPlayback(p)
        }
    }

    /// 进后台 / 退到非活跃：停声（除非用户主动开了小窗，由 UI 层判断）+ 落进度。
    public func pauseForBackground() {
        setLongPress2x(false)
        if isPlaying {
            player?.pause()
            isPlaying = false
        }
        persistNow()
    }

    public func seek(toMs ms: Int64) {
        guard let p = player else { return }
        let clamped = PlayerGestureMath.clampTimeMs(ms, durationMs: durationMs)
        p.seek(to: CMTime(value: clamped, timescale: 1000),
               toleranceBefore: .zero, toleranceAfter: .zero)
        positionMs = clamped
    }

    public func seekBy(_ seconds: Int) {
        seek(toMs: positionMs + Int64(seconds) * 1000)
    }

    public func setSpeed(_ s: Double) {
        speed = s
        hold.setBaseSpeed(s)
        settings?.playSpeed = s
        player?.defaultRate = Float(hold.baseSpeed)
        applySpeedIfPlaying()
    }

    /// 临时加速不改用户的默认速率，松手 / 取消 / 暂停后一定恢复。
    /// 临时倍速读 `AppSettings.holdSpeed`（1...4，默认 2.0）。
    public func setLongPress2x(_ on: Bool) {
        if on {
            guard isPlaying, let player, player.timeControlStatus != .paused else { return }
            // 实时读用户设置：设置页改了长按倍速立刻生效
            hold.setHoldSpeed(holdSpeedSetting)
            guard hold.begin(canAccelerate: true) else { return }
        } else {
            guard hold.end() else { return }
        }
        longPress2x = hold.showsIndicator
        applySpeedIfPlaying()
    }

    public func setSeekFeedback(_ v: Int?) { seekFeedback = v }
    public func setIndicator(label: String, value: Double) { indicator = (label, value) }
    public func setIndicator(_ v: (label: String, value: Double)?) { indicator = v }

    // MARK: - 音量

    /// 当前系统音量（0...1）
    public func currentVolume() -> Double {
        let session = AVAudioSession.sharedInstance()
        let d = session.outputVolume
        return Double(d)
    }

    /// 设置系统音量（用 MPVolumeView 的隐藏滑块，见 SystemVolumeHelper）
    public func setVolume(_ v: Double) {
        SystemVolumeHelper.shared.setVolume(Float(PlayerGestureMath.clampVolume(v)))
    }

    // MARK: - 清理

    /// 离开播放页时显式清理。
    ///
    /// 不用 deinit：`@MainActor` 类的 `deinit` 是非隔离的，
    /// 在里面碰 MainActor 隔离状态在严格并发下会报错。
    public func teardown() {
        // 首先让已经入队的 KVO、进度、结束和定时回调全部失效。
        playbackSession = nil
        didHandleReady = false
        // ---- 1) 先拆观察者（顺序是硬要求）----
        //
        // 观察者不先拆就释放 AVPlayerItem，iOS 直接崩：
        // "An instance of AVPlayerItem was deallocated while there were observers"
        if let timeObserver, let p = player {
            p.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        statusObservation = nil
        bufferObservation = nil
        rateObservation = nil
        progressTimer?.invalidate()
        progressTimer = nil

        // ---- 2) 停播（Bug 2 的根因）----
        //
        // 旧代码只拆了观察者，**没有 pause、没有摘 currentItem**，
        // 于是从播放页返回后视频还在继续播（用户报告："返回这个视频还会继续播放，
        // 也就是说它还有音频"）。
        player?.pause()
        item?.cancelPendingSeeks()
        isPlaying = false
        isBuffering = false

        // ---- 2.5) 停播之后再落一次进度（观察者已拆，写入不会被回调打断）----
        persistNow()
        videoSessionSeq = nil
        lastReportedPercent = nil
        didRecordPlay = false

        // ---- 3) 摘掉 currentItem 并释放（AVPlayerLayer 会随之断开）----
        player?.replaceCurrentItem(with: nil)
        item = nil
        player = nil

        // ---- 4) 长按状态复位（避免下次进来还是加速倍数）----
        hold.end()
        longPress2x = false
    }
}

/// 用 `MPVolumeView` 里的隐藏 `UISlider` 改系统音量。
///
/// iOS 从 iOS 7 起就不再允许 `AVAudioSession.setActive` + `outputVolume` 直接设系统音量，
/// 官方唯一支持的做法是通过 `MPVolumeView` 内部那个 `UISlider`。
/// 这里把一个 1×1 像素的 `MPVolumeView` 塞进当前 key window 的层级里，
/// 然后改它内部滑块的值。
@MainActor
final class SystemVolumeHelper {
    static let shared = SystemVolumeHelper()
    private var mpVolumeView: MPVolumeView?
    private weak var hostWindow: UIWindow?

    private init() {}

    func setVolume(_ value: Float) {
        // 本类是 @MainActor，调用方（PlayerViewModel）也保证在主线程，直接同步执行。
        // 原来用 DispatchQueue.main.async 包了一层：@MainActor 类在非隔离闭包里
        // 访问自身隔离状态，Swift 6 / 严格并发下是错误，这里去掉。
        ensureView()
        guard let slider = mpVolumeView?.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.setValue(value, animated: false)
        slider.sendActions(for: .valueChanged)
    }

    private func ensureView() {
        if mpVolumeView != nil { return }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow })
            .first ?? UIApplication.shared.windows.first else { return }
        hostWindow = window
        let v = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        v.alpha = 0.0001
        window.addSubview(v)
        mpVolumeView = v
    }
}
