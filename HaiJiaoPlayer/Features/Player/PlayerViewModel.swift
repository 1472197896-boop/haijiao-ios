import Foundation
import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

/// 播放器状态（对应安卓版 `PlayerUiState`）。
///
/// 1.1.0：
///  - **观看记录**：真正起播时调一次 `LibraryStore.recordVideoPlay`，
///    之后周期 / 暂停 / 结束 / 退页把本次**最大**进度百分比写进这次会话（只升不降由 LibraryStore 保证）；
///  - **无痕模式**：不读续播、不存进度、不记会话/次数（`AppSettings.incognito`，实时读取）；
///  - **长按临时倍速**读 `AppSettings.holdSpeed`（默认 2.0，范围 1...4），松手 / 取消 / 暂停 /
///    结束 / 进后台 / 退页一律恢复用户自己选的倍速；
///  - 播放进度按 URL 归一化（`UrlSanitizer.fix` + 去 `#`），和 `historyKey` 对齐。
///
/// 1.3.0（本版，纯逻辑见 `Core/Player130Rules.swift`）：
///  - **P0 后台起播**：`wantsToPlay`（用户意图）与 `allowsPlayback`（前台或小窗）分开；
///    `.readyToPlay` / 重试回调只在 `wantsToPlay && allowsPlayback` 时起播；`pauseForBackground()`
///    一定撤销意图；回前台不自动起播；小窗关闭 / 失败后重新检查停声；
///  - **计次**：真正进入 `.playing` **且时间推进**之后才 `recordVideoPlay` 一次（不再就绪就记）；
///  - **错误分类 + 重试**：中文分类（网络 / 文件不存在 / 格式 / 未知），网络类首次自动原位重试 1 次
///    （保留位置、倍速、同次会话、不重置计次），失败后给「重试 / 返回」；`retry()` 原位重试；
///    播完显示「重播」（先 seek 0 再播）；续播后给「从头播放」几秒提示；
///  - 预缓冲 `preferredForwardBufferDuration = 1.5`、`automaticallyWaitsToMinimizeStalling`；
///    播放时 `UIApplication.isIdleTimerDisabled`（暂停 / 退出清零）；
///  - **书签**（`LibraryStore`，无痕不读写）、**睡眠定时**（15/30/60 分钟，到点只暂停不反手播放）、
///    **播放诊断**（仅本机展示）、**每视频倍速**（优先 `LibraryStore.videoSpeed`，否则全局设置）；
///  - **同帖 playlist**：切段先落进度再换地址（同一视图内重载，不重复入栈、不残留声音），
///    进度带 `videoIndex / videoTotal` 元数据。
@MainActor
public final class PlayerViewModel: ObservableObject {

    /// 预缓冲秒数（1.3.0：减少起播 / 拖动后的卡顿）
    public static let preferredForwardBufferSeconds: Double = 1.5

    // MARK: - 发布状态

    /// 真实在播（`timeControlStatus != .paused`）。1.1.1 的 `isPlaying` 见下方计算属性。
    @Published public private(set) var isActuallyPlaying = false
    @Published public private(set) var isBuffering = false
    @Published public private(set) var positionMs: Int64 = 0
    @Published public private(set) var durationMs: Int64 = 0
    @Published public private(set) var speed: Double = 1.0
    /// 是否正在长按临时倍速（提示文案用 `holdSpeedLabel`，显示真实倍速）
    @Published public var longPress2x = false
    @Published public var seekFeedback: Int?
    @Published public var indicator: (label: String, value: Double)?
    /// 错误分类（nil = 没出错）；`errorMessage` 为 nil 而 `errorKind` 非 nil 表示正在自动重试
    @Published public private(set) var errorKind: PlayerErrorKind?
    @Published public private(set) var errorMessage: String?
    /// 正在自动重试（第一次网络错误）
    @Published public private(set) var isAutoRetrying = false
    /// 本次会话是否自然播完（播完显示「重播」，`isPlaying = false`，不自动重启）
    @Published public private(set) var didFinishNaturally = false
    /// 续播后「从头播放」提示的续播位置（nil = 不显示）
    @Published public private(set) var resumePromptMs: Int64?
    /// 当前视频的书签（毫秒，升序）
    @Published public private(set) var bookmarks: [Int64] = []
    /// 睡眠定时剩余秒数（nil = 没开）
    @Published public private(set) var sleepRemainingSeconds: Int?
    /// 播放诊断（仅本机展示，不上传）
    @Published public private(set) var diagnostics = PlayerDiagnostics()
    /// 本次会话累计重试次数（诊断用）
    @Published public private(set) var retryCount = 0
    @Published public private(set) var player: AVPlayer?
    /// 播放意图状态机（`wantsToPlay` / `allowsPlayback` 的唯一真源）
    @Published public private(set) var intent = PlayerPlaybackIntent()

    /// 1.1.1 兼容：视图里的 `isPlaying` = 真实在播
    public var isPlaying: Bool { isActuallyPlaying }
    /// 用户想不想播（意图）
    public var wantsToPlay: Bool { intent.wantsToPlay }
    /// 现在是否允许出声（前台或小窗）
    public var allowsPlayback: Bool { intent.allowsPlayback }
    /// ready / 重试回调能不能真正起播
    public var canStartPlayback: Bool { intent.canStartPlayback }
    /// 出错了且可以手动重试（「重试 / 返回」）
    public var canRetry: Bool { errorKind != nil && !isAutoRetrying }

    // MARK: - 内部状态

    private var item: AVPlayerItem?
    private var playbackSession: UUID?
    private var didHandleReady = false
    private weak var settings: AppSettings?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedEndObserver: NSObjectProtocol?
    private var url: String
    private var store = PlayProgressStore.shared
    private var progressTimer: Timer?

    /// 归一化后的视频地址（`UrlSanitizer.fix` + 去 `#`）。
    /// 续播进度 / 观看会话 / 收藏都以它为准。1.3.0 起切段（同帖 playlist）会换它。
    public private(set) var normalizedURL: String

    /// 长按临时倍速状态机（纯逻辑，见 `Core/PlayerGestureState.swift`）。
    private var hold = PlayerHoldSpeedState()

    /// 本次观看会话在 `LibraryStore` 里的序号（无痕 / 未起播时为 nil）
    private var videoSessionSeq: Int?
    /// 已经上报过的最大百分比（避免重复写 UserDefaults）
    private var lastReportedPercent: Int?
    /// 本次播放是否已经记过一次观看（真正播起来只记一次）
    private var didRecordPlay = false
    /// 旧续播进度（用于 `recordVideoPlay` 补「旧记录」）
    private var pendingLegacyProgress: PlayProgress?

    /// 计次闸门：真正 playing 且时间推进才记一次
    private var countGate = PlayerPlayCountGate()
    /// 重试策略（网络类首次自动重试 1 次）
    private var retryPolicy = PlayerRetryPolicy()
    /// 睡眠定时
    private var sleepTimer = PlayerSleepTimerState()
    private var sleepTask: Task<Void, Never>?
    /// 续播提示
    private var resumePromptState = PlayerResumePromptState()
    private var resumePromptTask: Task<Void, Never>?

    /// 进度的附加元数据（写进 `PlayProgressStore`）
    private var postUrl: String = ""
    private var postTitle: String = ""
    private var author: String = ""
    private var date: String = ""
    private var videoIndex: Int?
    private var videoTotal: Int?
    /// 本次会话观察到的最大位置（只升不降）
    private var maxPositionMs: Int64 = 0

    /// 就绪时要恢复到的位置（重试用）与「强制从头播」
    private var pendingResumeMs: Int64?
    private var pendingFromStart = false

    // ---- 播放诊断 ----
    private var prepareStart: Double?
    private var readyAt: Double?
    private var firstFrameAt: Double?
    private var bufferStart: Double?
    private var bufferedAccumMs: Int = 0
    private var bufferCount: Int = 0
    private var videoWidth: Int = 0
    private var videoHeight: Int = 0
    private var bitrateKbps: Int?
    private var diagnosticsTick: Int = 0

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
        let resolved = resolveInitialSpeed()
        hold.setBaseSpeed(resolved)
        hold.setHoldSpeed(settings.holdSpeed)
        speed = resolved
    }

    /// 初始倍速：该视频自己的倍速（`LibraryStore.videoSpeed`）优先，没有就用全局 `settings.playSpeed`。
    /// 无痕模式不读也不写每视频倍速。
    private func resolveInitialSpeed() -> Double {
        let perVideo: Double? = isIncognitoMode ? nil : LibraryStore.shared.videoSpeed(url: normalizedURL)
        return PlayerSpeedRules.resolve(videoSpeed: perVideo, globalSpeed: resolvedSettings.playSpeed)
    }

    /// 进度的附加元数据（postTitle / author / date / videoIndex / videoTotal 等）
    public func setMetadata(postUrl: String = "", postTitle: String = "", author: String = "",
                            date: String = "", videoIndex: Int? = nil, videoTotal: Int? = nil) {
        if !postUrl.isEmpty { self.postUrl = postUrl }
        self.postTitle = postTitle
        if !author.isEmpty { self.author = author }
        if !date.isEmpty { self.date = date }
        self.videoIndex = videoIndex
        self.videoTotal = videoTotal
        refreshDiagnostics()
    }

    // MARK: - 播放

    /// 进页面 / 用户点播放：先记下「想播」，再真正准备播放器。
    public func play() async {
        guard !Task.isCancelled, player == nil else { return }
        intent.requestPlay()
        prepare(resumeAtMs: nil, keepSession: false)
    }

    /// 同帖 playlist 切段：先落进度、停旧播放器，再换地址重新准备。
    /// 同一视图内重载，不重复入栈、不残留声音。
    public func switchVideo(url newURL: String, title: String = "", author: String = "",
                            date: String = "", postUrl: String = "", postTitle: String = "",
                            videoIndex: Int? = nil, videoTotal: Int? = nil) {
        persistNow()
        cancelSleepTimer()
        clearResumePrompt()
        detachPlayer()
        self.url = newURL
        self.normalizedURL = PlayerViewModel.normalizeURL(newURL)
        // `title` 是这一段自己的展示标题；`postTitle` 是帖子标题（进度元数据用，空则保留旧值）
        if !postTitle.isEmpty { self.postTitle = postTitle }
        self.author = author
        self.date = date
        self.postUrl = postUrl
        self.videoIndex = videoIndex
        self.videoTotal = videoTotal
        intent.requestPlay()
        prepare(resumeAtMs: nil, keepSession: false)
    }

    /// 真正准备播放器（新建 AVPlayerItem / 观察者 / 定时器）。
    ///
    /// - Parameters:
    ///   - resumeAtMs: 显式续播位置（重试用）；nil 时按续播进度决定
    ///   - keepSession: true = 重试：保留计次 / 会话序号 / 计次闸门 / 重试策略（不重置计次）
    ///   - fromStart: true = 忽略续播进度，从头播
    private func prepare(resumeAtMs: Int64?, keepSession: Bool, fromStart: Bool = false) {
        let cleanUrl = normalizedURL
        guard !cleanUrl.isEmpty, let u = URL(string: cleanUrl) else {
            errorKind = .unknown
            errorMessage = "视频地址无效：\(UrlSanitizer.fix(url))"
            isAutoRetrying = false
            return
        }

        // 旧的 item / 观察者先拆干净（顺序见 PlayerTeardownPlan），但保留计次状态
        detachPlayer()

        if !keepSession {
            resetSessionState()
        }
        errorKind = nil
        errorMessage = nil
        isAutoRetrying = false
        didFinishNaturally = false

        // 每视频倍速：优先该视频自己的倍速，没有就用全局设置（无痕不读不写）
        let resolvedSpeed = resolveInitialSpeed()
        hold.end()
        longPress2x = false
        hold.setBaseSpeed(resolvedSpeed)
        hold.setHoldSpeed(holdSpeedSetting)
        speed = resolvedSpeed

        // 配置音频会话：不配的话静音键打开时没声音，也无法后台/画中画播放
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let asset = AVURLAsset(url: u)
        let newItem = AVPlayerItem(asset: asset)
        // 音调不变（倍速时人声不跑调）
        newItem.audioTimePitchAlgorithm = .timeDomain
        // 1.3.0：预缓冲 1.5s
        newItem.preferredForwardBufferDuration = PlayerViewModel.preferredForwardBufferSeconds

        let p = AVPlayer(playerItem: newItem)
        p.automaticallyWaitsToMinimizeStalling = true

        prepareStart = Date().timeIntervalSinceReferenceDate
        readyAt = nil
        firstFrameAt = nil
        pendingResumeMs = resumeAtMs
        pendingFromStart = fromStart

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
                    self.handleReady(item: item, player: player)
                case .failed:
                    self.handleFailure(item.error)
                default:
                    break
                }
            }
        }

        bufferObservation = newItem.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session, let item = self.item else { return }
                let buffering = item.isPlaybackBufferEmpty
                self.noteBufferChange(buffering)
                if self.isBuffering != buffering { self.isBuffering = buffering }
            }
        }

        // 系统音频中断也会令播放器暂停，此时只清提示，不写入正速率。
        rateObservation = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session, let player = self.player else { return }
                let playing = player.timeControlStatus != .paused
                if self.isActuallyPlaying != playing { self.isActuallyPlaying = playing }
                if !playing { self.setLongPress2x(false) }
                self.updateIdleTimer()
                self.tickPlayCountGate()
            }
        }

        // 进度轮询（0.5s）
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session, seconds.isFinite else { return }
                self.positionMs = Int64(seconds * 1000)
                self.maxPositionMs = PlayerProgressRules.maxPosition(old: self.maxPositionMs, new: self.positionMs)
                self.noteFirstFrameIfNeeded()
                self.tickPlayCountGate()
                self.refreshDiagnosticsPeriodically()
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: newItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session else { return }
                self.handlePlaybackEnded()
            }
        }

        // 1.3.0：播放到结尾失败（网络中断等）也要走统一错误处理
        failedEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: newItem, queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self, self.playbackSession == session else { return }
                self.handleFailure(err)
            }
        }

        startAutoSave(session: session)
    }

    /// 就绪：算时长 / 分辨率 / 续播位置；**只有 `wantsToPlay && allowsPlayback` 才起播**（P0）
    private func handleReady(item: AVPlayerItem, player: AVPlayer) {
        didHandleReady = true
        isBuffering = false
        readyAt = Date().timeIntervalSinceReferenceDate

        let secs = item.duration.seconds
        if secs.isFinite && secs > 0 {
            durationMs = Int64(secs * 1000)
        } else {
            durationMs = 0
        }
        let size = item.presentationSize
        if size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 {
            videoWidth = Int(size.width.rounded())
            videoHeight = Int(size.height.rounded())
        }

        // 旧续播进度（只用来补「旧记录」，以及最大位置）
        if pendingLegacyProgress == nil, pendingResumeMs == nil, !pendingFromStart, !isIncognitoMode {
            pendingLegacyProgress = store.progress(for: normalizedURL)
        }
        if let old = pendingLegacyProgress {
            maxPositionMs = PlayerProgressRules.maxPosition(old: maxPositionMs, new: old.maxPositionMs)
        }

        // 恢复上次进度（看完则从头）。无痕模式不读续播。
        let target = resumeTargetOnReady()
        if target > 0 {
            seek(toMs: target)
            showResumePromptIfNeeded(target)
        }
        refreshDiagnostics()

        if intent.canStartPlayback {
            startPlayback(player)
        } else {
            // 后台 / 用户已取消起播：就绪了也不自动播（P0）
            isActuallyPlaying = false
            updateIdleTimer()
        }
    }

    /// 就绪时要恢复到的位置（重试 / 从头播 / 续播进度）
    private func resumeTargetOnReady() -> Int64 {
        if pendingFromStart { return 0 }
        if let ms = pendingResumeMs, ms > 0 { return ms }
        if isIncognitoMode { return 0 }
        guard let old = store.progress(for: normalizedURL) else { return 0 }
        return max(old.resumePosition, 0)
    }

    /// 仅首次就绪或用户明确请求播放时起播。play() 使用 defaultRate。
    private func startPlayback(_ player: AVPlayer) {
        player.defaultRate = Float(hold.baseSpeed)
        player.play()
        isActuallyPlaying = true
        updateIdleTimer()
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

    // MARK: - 观看计次（真正 playing 且时间推进后才记一次）

    /// 周期 / 状态变化时都调：只有「真实在播 + 位置推进」才记一次观看
    private func tickPlayCountGate() {
        guard countGate.shouldRecordPlay(isActuallyPlaying: isActuallyPlaying, positionMs: positionMs) else {
            return
        }
        // 真的播起来了：记一次观看（整个会话只记一次），并给后续网络抖动再留一次自动重试
        recordPlayStart(legacy: pendingLegacyProgress)
        retryPolicy.reset()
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

    /// 落盘：续播进度（`PlayProgressStore`）+ 本次会话百分比（`LibraryStore`）。
    public func persistNow() {
        reportSessionProgress()
        guard !isIncognitoMode else { return }
        guard durationMs > 0, positionMs > 0 else { return }
        let finished = PlayerProgressRules.finishedNaturally(positionMs: positionMs,
                                                             durationMs: durationMs,
                                                             reachedEnd: didFinishNaturally)
        let maxPos = PlayerProgressRules.maxPosition(old: maxPositionMs, new: positionMs)
        maxPositionMs = maxPos
        store.save(
            url: normalizedURL,
            positionMs: positionMs,
            durationMs: durationMs,
            maxPositionMs: maxPos,
            finishedNaturally: finished,
            postUrl: postUrl,
            postTitle: postTitle,
            author: author,
            date: date,
            videoIndex: videoIndex ?? 0,
            videoTotal: videoTotal ?? 0
        )
    }

    // MARK: - 播放控制

    public func togglePlayPause() {
        guard didHandleReady, let p = player, item?.status == .readyToPlay else { return }
        if isActuallyPlaying {
            pauseByUser()
        } else {
            // 播完后再点播放 = 重播（先 seek 0 再播）
            if didFinishNaturally {
                replay()
                return
            }
            intent.requestPlay()
            startPlayback(p)
        }
    }

    /// 用户主动暂停（撤销意图、取消睡眠定时、落进度）
    private func pauseByUser() {
        intent.userPause()
        player?.pause()
        isActuallyPlaying = false
        setLongPress2x(false)
        updateIdleTimer()
        cancelSleepTimer()
        persistNow()
    }

    /// 进后台 / 退到非活跃：**撤销起播意图** + 停声 + 落进度（P0）。
    ///
    /// 加载中（还没就绪）的条目也不会随后在后台突然出声：`readyToPlay` 只看
    /// `intent.canStartPlayback`，而这里已经把 `wantsToPlay` 置 false。
    public func pauseForBackground(pipActive: Bool = false) {
        intent.pauseForBackground(pipActive: pipActive)
        setLongPress2x(false)
        if isActuallyPlaying || (player?.timeControlStatus != .paused) || ((player?.rate ?? 0) != 0) {
            player?.pause()
        }
        isActuallyPlaying = false
        updateIdleTimer()
        cancelSleepTimer()
        persistNow()
    }

    /// 前后台变化（由视图的 `scenePhase` 调用）
    public func handleScenePhaseChange(isActive: Bool, pipActive: Bool) {
        if isActive {
            // 回到前台：允许播放，但**不**恢复用户意图（不自动起播）
            intent.enterForeground()
            return
        }
        if pipActive {
            // 用户主动进了小窗：视频还在小窗里播，保留声音，只落进度
            intent.setPiPActive(true, isForeground: false)
            persistNow()
        } else {
            pauseForBackground()
        }
    }

    /// 小窗状态变化：关闭 / 失败且不在前台时重新检查停声（不残留声音）
    public func handlePiPStateChange(isActive: Bool, isForeground: Bool) {
        intent.setPiPActive(isActive, isForeground: isForeground)
        guard !intent.allowsPlayback else { return }
        setLongPress2x(false)
        if isActuallyPlaying || (player?.timeControlStatus != .paused) || ((player?.rate ?? 0) != 0) {
            player?.pause()
        }
        isActuallyPlaying = false
        updateIdleTimer()
        persistNow()
    }

    public func seek(toMs ms: Int64) {
        guard let p = player else { return }
        let clamped = PlayerGestureMath.clampTimeMs(ms, durationMs: durationMs)
        p.seek(to: CMTime(value: clamped, timescale: 1000),
               toleranceBefore: .zero, toleranceAfter: .zero)
        positionMs = clamped
        maxPositionMs = PlayerProgressRules.maxPosition(old: maxPositionMs, new: clamped)
        // 从结尾拖回来了：不再算「播完」
        if didFinishNaturally, clamped < max(durationMs - PlayerProgressRules.endToleranceMs, 0) {
            didFinishNaturally = false
        }
        clearResumePrompt()
    }

    public func seekBy(_ seconds: Int) {
        seek(toMs: positionMs + Int64(seconds) * 1000)
    }

    /// 播放结束后的「重播」：先 seek 0 再播
    public func replay() {
        didFinishNaturally = false
        clearResumePrompt()
        intent.requestPlay()
        guard let p = player, item?.status == .readyToPlay else {
            prepare(resumeAtMs: nil, keepSession: true, fromStart: true)
            return
        }
        positionMs = 0
        p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        startPlayback(p)
    }

    /// 续播后的「从头播放」提示：seek 0 并继续播
    public func restartFromBeginning() {
        clearResumePrompt()
        intent.requestPlay()
        guard let p = player, item?.status == .readyToPlay else {
            prepare(resumeAtMs: nil, keepSession: true, fromStart: true)
            return
        }
        positionMs = 0
        p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        if !isActuallyPlaying { startPlayback(p) }
    }

    /// 原位重试（保留位置、倍速、同次会话、不重置计次）
    public func retry() {
        guard errorKind != nil || player == nil else { return }
        retryCount += 1
        isAutoRetrying = false
        errorKind = nil
        errorMessage = nil
        didFinishNaturally = false
        let position = positionMs
        intent.requestPlay()
        prepare(resumeAtMs: position > 0 ? position : nil, keepSession: true)
        refreshDiagnostics()
    }

    public func setSpeed(_ s: Double) {
        let value = PlayerSpeedRules.sanitize(s)
        speed = value
        hold.setBaseSpeed(value)
        resolvedSettings.playSpeed = value
        // 每视频倍速（无痕不写）
        if !isIncognitoMode, !normalizedURL.isEmpty {
            LibraryStore.shared.setVideoSpeed(url: normalizedURL, speed: value)
        }
        player?.defaultRate = Float(hold.baseSpeed)
        applySpeedIfPlaying()
        refreshDiagnostics()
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

    // MARK: - 书签（无痕不读写）

    public func loadBookmarks() {
        guard !isIncognitoMode, !normalizedURL.isEmpty else {
            if !bookmarks.isEmpty { bookmarks = [] }
            return
        }
        let list = PlayerBookmarkRules.normalized(LibraryStore.shared.videoBookmarks(url: normalizedURL))
        if bookmarks != list { bookmarks = list }
    }

    /// 在当前位置加一个书签。返回 false 表示无痕模式（没有写入）。
    @discardableResult
    public func addBookmark() -> Bool {
        guard !isIncognitoMode, !normalizedURL.isEmpty else { return false }
        let ms = PlayerBookmarkRules.clamped(positionMs, durationMs: durationMs)
        let list = PlayerBookmarkRules.normalized(
            LibraryStore.shared.addVideoBookmark(url: normalizedURL, positionMs: ms)
        )
        if bookmarks != list { bookmarks = list }
        return true
    }

    /// 删除一个书签（无痕不写）
    public func removeBookmark(_ ms: Int64) {
        guard !isIncognitoMode, !normalizedURL.isEmpty else { return }
        let list = PlayerBookmarkRules.normalized(
            LibraryStore.shared.removeVideoBookmark(url: normalizedURL, positionMs: ms)
        )
        if bookmarks != list { bookmarks = list }
    }

    /// 跳到某个书签
    public func seekToBookmark(_ ms: Int64) {
        seek(toMs: ms)
    }

    // MARK: - 睡眠定时（15 / 30 / 60 分钟）

    /// 开睡眠定时。只接受 15 / 30 / 60；返回 false 表示参数不合法。
    @discardableResult
    public func setSleepTimer(minutes: Int) -> Bool {
        let now = Date().timeIntervalSinceReferenceDate
        guard sleepTimer.start(minutes: minutes, now: now) else { return false }
        sleepRemainingSeconds = sleepTimer.remainingSeconds(now: now)
        startSleepTicker()
        return true
    }

    /// 取消睡眠定时（暂停 / 退出 / 切视频都会调）
    public func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer.cancel()
        if sleepRemainingSeconds != nil { sleepRemainingSeconds = nil }
    }

    private func startSleepTicker() {
        sleepTask?.cancel()
        sleepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                self.tickSleepTimer()
            }
        }
    }

    private func tickSleepTimer() {
        guard sleepTimer.isActive else {
            cancelSleepTimer()
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        sleepRemainingSeconds = sleepTimer.remainingSeconds(now: now)
        let playWhenReady = (player?.timeControlStatus != .paused) || ((player?.rate ?? 0) != 0)
        switch sleepTimer.expire(now: now, isPlaying: isActuallyPlaying, playWhenReady: playWhenReady) {
        case .notDue:
            break
        case .paused, .alreadyStopped:
            // 到点：撤销意图 + 暂停（已经暂停的绝不反手播放）
            sleepTask?.cancel()
            sleepTask = nil
            sleepRemainingSeconds = nil
            intent.userPause()
            setLongPress2x(false)
            if isActuallyPlaying || playWhenReady {
                player?.pause()
            }
            isActuallyPlaying = false
            updateIdleTimer()
            persistNow()
        }
    }

    // MARK: - 续播提示（「从头播放」）

    private func showResumePromptIfNeeded(_ ms: Int64) {
        guard resumePromptState.show(resumePositionMs: ms) else {
            if resumePromptMs != nil { resumePromptMs = nil }
            return
        }
        resumePromptMs = ms
        resumePromptTask?.cancel()
        resumePromptTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(PlayerResumePromptState.visibleSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.clearResumePrompt()
        }
    }

    public func clearResumePrompt() {
        resumePromptTask?.cancel()
        resumePromptTask = nil
        resumePromptState.dismiss()
        if resumePromptMs != nil { resumePromptMs = nil }
    }

    // MARK: - 播放诊断

    private func noteFirstFrameIfNeeded() {
        guard firstFrameAt == nil, isActuallyPlaying, positionMs > 0 else { return }
        firstFrameAt = Date().timeIntervalSinceReferenceDate
        refreshDiagnostics()
    }

    private func noteBufferChange(_ buffering: Bool) {
        let now = Date().timeIntervalSinceReferenceDate
        if buffering {
            if bufferStart == nil {
                bufferStart = now
                bufferCount += 1
            }
        } else if let start = bufferStart {
            bufferedAccumMs += PlayerDiagnosticsRules.elapsedMs(from: start, to: now) ?? 0
            bufferStart = nil
        }
        refreshDiagnostics()
    }

    private func refreshDiagnosticsPeriodically() {
        diagnosticsTick &+= 1
        if bitrateKbps == nil || diagnosticsTick % 4 == 0 { refreshBitrate() }
        refreshDiagnostics()
    }

    private func refreshBitrate() {
        guard let event = item?.accessLog()?.events.last else { return }
        let observed = event.observedBitrate
        if observed.isFinite, observed > 0 {
            let kbps = Int((observed / 1000).rounded())
            if bitrateKbps != kbps { bitrateKbps = kbps }
        }
    }

    private func refreshDiagnostics() {
        let now = Date().timeIntervalSinceReferenceDate
        var d = diagnostics
        d.prepareMs = PlayerDiagnosticsRules.elapsedMs(from: prepareStart, to: readyAt)
        d.firstFrameMs = PlayerDiagnosticsRules.elapsedMs(from: prepareStart, to: firstFrameAt)
        d.bufferCount = bufferCount
        d.bufferedMs = bufferedAccumMs + (bufferStart.flatMap {
            PlayerDiagnosticsRules.elapsedMs(from: $0, to: now)
        } ?? 0)
        d.width = videoWidth
        d.height = videoHeight
        d.bitrateKbps = bitrateKbps
        d.speed = hold.effectiveSpeed
        d.positionMs = positionMs
        d.durationMs = durationMs
        d.videoIndex = videoIndex
        d.videoTotal = videoTotal
        d.retryCount = retryCount
        if d != diagnostics { diagnostics = d }
    }

    // MARK: - 错误处理

    /// 把 `Error` 分类成中文错误类型（先看域名 + 错误码，再看文案）
    public static func classify(_ error: Error?) -> PlayerErrorKind {
        guard let error else { return .unknown }
        let ns = error as NSError
        var signatures: [PlayerErrorSignature] = [PlayerErrorSignature(domain: ns.domain, code: ns.code)]
        // 逐层看底层错误（AVFoundation 常把真实原因包在 NSUnderlyingErrorKey 里）
        var current: NSError? = ns
        var depth = 0
        while depth < 4, let e = current {
            guard let underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            signatures.append(PlayerErrorSignature(domain: underlying.domain, code: underlying.code))
            current = underlying
            depth += 1
        }
        return PlayerErrorClassifier.classify(signatures: signatures, message: ns.localizedDescription)
    }

    private static func errorMessageText(kind: PlayerErrorKind, raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return kind.detail }
        return kind.detail + "\n（" + raw + "）"
    }

    /// 统一错误入口：分类 → 首次网络错误自动重试 1 次 → 否则给「重试 / 返回」
    private func handleFailure(_ error: Error?) {
        isBuffering = false
        setLongPress2x(false)
        isActuallyPlaying = false
        updateIdleTimer()
        let kind = PlayerViewModel.classify(error)
        errorKind = kind
        persistNow()
        switch retryPolicy.action(for: kind) {
        case .autoRetry:
            // 保留位置 / 倍速 / 同次会话（不重置计次），短暂延迟后原位重试
            errorMessage = nil
            scheduleAutoRetry(kind: kind)
        case .manual:
            isAutoRetrying = false
            errorMessage = PlayerViewModel.errorMessageText(kind: kind, raw: error?.localizedDescription)
        }
        refreshDiagnostics()
    }

    private func scheduleAutoRetry(kind: PlayerErrorKind) {
        isAutoRetrying = true
        let session = playbackSession
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.playbackSession == session, self.isAutoRetrying else { return }
            self.isAutoRetrying = false
            // 用户已经退到后台 / 明确不要播了：不偷偷重试，留「重试 / 返回」给用户
            guard self.intent.wantsToPlay, self.intent.allowsPlayback else {
                if self.errorMessage == nil {
                    self.errorMessage = PlayerViewModel.errorMessageText(kind: kind, raw: nil)
                }
                return
            }
            self.retry()
        }
    }

    /// 自然播完：`isPlaying = false`、落进度（`finishedNaturally`）、不自动重启
    private func handlePlaybackEnded() {
        isActuallyPlaying = false
        setLongPress2x(false)
        didFinishNaturally = true
        if durationMs > 0 { positionMs = durationMs }
        maxPositionMs = PlayerProgressRules.maxPosition(old: maxPositionMs, new: positionMs)
        intent.userPause()
        updateIdleTimer()
        clearResumePrompt()
        persistNow()
        refreshDiagnostics()
    }

    // MARK: - 屏幕常亮

    private func updateIdleTimer() {
        let disabled = isActuallyPlaying
        if UIApplication.shared.isIdleTimerDisabled != disabled {
            UIApplication.shared.isIdleTimerDisabled = disabled
        }
    }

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

    /// 复位「一次播放会话」相关的全部状态（换视频 / 首次准备时用；重试**不**走这里）
    private func resetSessionState() {
        didRecordPlay = false
        videoSessionSeq = nil
        lastReportedPercent = nil
        pendingLegacyProgress = nil
        maxPositionMs = 0
        positionMs = 0
        durationMs = 0
        countGate.reset()
        retryPolicy.reset()
        retryCount = 0
        didFinishNaturally = false
        errorKind = nil
        errorMessage = nil
        isAutoRetrying = false
        // 诊断
        bufferCount = 0
        bufferedAccumMs = 0
        bufferStart = nil
        videoWidth = 0
        videoHeight = 0
        bitrateKbps = nil
        diagnosticsTick = 0
        diagnostics = PlayerDiagnostics()
        // 书签（无痕不读）
        bookmarks = []
        loadBookmarks()
    }

    /// 拆掉播放器与全部观察者（顺序见 `PlayerTeardownPlan`），但保留进度 / 计次状态。
    private func detachPlayer() {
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
        if let failedEndObserver {
            NotificationCenter.default.removeObserver(failedEndObserver)
            self.failedEndObserver = nil
        }
        statusObservation = nil
        bufferObservation = nil
        rateObservation = nil
        progressTimer?.invalidate()
        progressTimer = nil

        // ---- 2) 停播（Bug 2 的根因：只拆观察者不停播，返回后还有声音）----
        player?.pause()
        item?.cancelPendingSeeks()
        isActuallyPlaying = false
        isBuffering = false
        updateIdleTimer()
        // 缓冲计时的尾巴结掉
        if let start = bufferStart {
            bufferedAccumMs += PlayerDiagnosticsRules.elapsedMs(
                from: start, to: Date().timeIntervalSinceReferenceDate
            ) ?? 0
            bufferStart = nil
        }

        // ---- 3) 摘掉 currentItem 并释放（AVPlayerLayer 会随之断开）----
        player?.replaceCurrentItem(with: nil)
        item = nil
        player = nil
    }

    /// 离开播放页时显式清理。
    ///
    /// 不用 deinit：`@MainActor` 类的 `deinit` 是非隔离的，
    /// 在里面碰 MainActor 隔离状态在严格并发下会报错。
    public func teardown() {
        detachPlayer()
        // 停播之后再落一次进度（观察者已拆，写入不会被回调打断）
        persistNow()
        videoSessionSeq = nil
        lastReportedPercent = nil
        didRecordPlay = false
        pendingLegacyProgress = nil
        pendingResumeMs = nil
        pendingFromStart = false
        // 退页后任何迟到的回调都不允许再起播
        intent = PlayerPlaybackIntent(wantsToPlay: false, allowsPlayback: false)
        cancelSleepTimer()
        clearResumePrompt()
        // 长按状态复位（避免下次进来还是加速倍数）
        hold.end()
        longPress2x = false
        isActuallyPlaying = false
        UIApplication.shared.isIdleTimerDisabled = false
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
