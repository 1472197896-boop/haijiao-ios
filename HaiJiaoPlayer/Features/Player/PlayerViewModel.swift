import Foundation
import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

/// 播放器状态（对应安卓版 `PlayerUiState`）
@MainActor
public final class PlayerViewModel: ObservableObject {

    @Published public var isPlaying = false
    @Published public var isBuffering = false
    @Published public var positionMs: Int64 = 0
    @Published public var durationMs: Int64 = 0
    @Published public var speed: Double = 1.0
    @Published public var longPress2x = false
    @Published public var seekFeedback: Int?
    @Published public var indicator: (label: String, value: Double)?
    @Published public var errorMessage: String?

    public private(set) var player: AVPlayer?
    private var item: AVPlayerItem?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var url: String
    private var store = PlayProgressStore.shared
    private var lastSpeed: Double = 1.0
    private var progressTimer: Timer?

    public init(url: String) {
        self.url = url
    }

    public func attach(settings: AppSettings) {
        speed = settings.playSpeed
        lastSpeed = settings.playSpeed
    }

    // MARK: - 播放

    public func play() async {
        let cleanUrl = UrlSanitizer.fix(url)
        guard let u = URL(string: cleanUrl) else {
            errorMessage = "视频地址无效：\(cleanUrl)"
            return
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
        player = p
        item = newItem

        // 状态
        statusObservation = newItem.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self else { return }
                switch item.status {
                case .readyToPlay:
                    self.isBuffering = false
                    let secs = item.duration.seconds
                    if secs.isFinite && secs > 0 {
                        self.durationMs = Int64(secs * 1000)
                    } else {
                        self.durationMs = 0
                    }
                    // 恢复上次进度（看完则从头）
                    let resume = self.store.resumePosition(for: cleanUrl)
                    if resume > 0 {
                        self.seek(toMs: resume)
                    }
                    self.playbackRate = Float(self.speed)
                    p.play()
                    self.isPlaying = true
                case .failed:
                    self.errorMessage = item.error?.localizedDescription ?? "加载失败"
                    self.isBuffering = false
                default:
                    break
                }
            }
        }

        bufferObservation = newItem.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                self?.isBuffering = item.isPlaybackBufferEmpty
            }
        }

        // 进度轮询（0.5s）
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.positionMs = Int64(time.seconds * 1000)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: newItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isPlaying = false
                self?.persistNow()
            }
        }

        startAutoSave()
    }

    private var playbackRate: Float = 1.0 {
        didSet { player?.rate = playbackRate }
    }

    private func startAutoSave() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.durationMs > 0, self.positionMs > 0 else { return }
                self.store.save(url: UrlSanitizer.fix(self.url),
                               positionMs: self.positionMs, durationMs: self.durationMs)
            }
        }
    }

    public func persistNow() {
        guard durationMs > 0, positionMs > 0 else { return }
        store.save(url: UrlSanitizer.fix(url), positionMs: positionMs, durationMs: durationMs)
    }

    public func togglePlayPause() {
        guard let p = player else { return }
        if isPlaying {
            p.pause()
            isPlaying = false
        } else {
            p.play()
            playbackRate = Float(speed)
            isPlaying = true
        }
    }

    public func seek(toMs ms: Int64) {
        guard let p = player else { return }
        let clamped = max(0, ms)
        p.seek(to: CMTime(value: clamped, timescale: 1000),
               toleranceBefore: .zero, toleranceAfter: .zero)
        positionMs = clamped
    }

    public func seekBy(_ seconds: Int) {
        seek(toMs: positionMs + Int64(seconds) * 1000)
    }

    public func setSpeed(_ s: Double) {
        speed = s
        lastSpeed = s
        playbackRate = Float(s)
        UserDefaults.standard.set(s, forKey: "haijiao.play_speed")
    }

    /// 长按 2x（松开恢复）
    public func setLongPress2x(_ on: Bool) {
        longPress2x = on
        if on {
            playbackRate = 2.0
        } else {
            playbackRate = Float(lastSpeed)
        }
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
        SystemVolumeHelper.shared.setVolume(Float(min(max(v, 0), 1)))
    }

    // MARK: - 清理

    /// 离开播放页时显式清理。
    ///
    /// 不用 deinit：`@MainActor` 类的 `deinit` 是非隔离的，
    /// 在里面碰 MainActor 隔离状态在严格并发下会报错。
    public func teardown() {
        if let timeObserver, let p = player {
            p.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        progressTimer?.invalidate()
        progressTimer = nil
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
