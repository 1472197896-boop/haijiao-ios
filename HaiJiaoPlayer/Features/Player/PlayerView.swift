import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import Combine

/// 倍速选项（对齐安卓版：0.5 / 0.75 / 1 / 1.25 / 1.5 / 2 / 3）
public let PlaybackSpeeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

/// 视频播放页。
///
/// **手势全部自绘**，不用 `AVPlayerViewController`：它自带的手势会和我们要的
/// "左右滑快进 + 双击分区 ±10s + 长按临时倍速" 冲突（两个识别器同时存在时系统的会先吞事件）。
/// 所以用 `AVPlayerLayer`（UIViewRepresentable）+ 自定义 overlay。
///
/// 手势的**纯逻辑**都在 `Core/PlayerGestureState.swift`（可 Linux 单测）：
///  - 拖动进度 / 拖进度条只显示预览，松手才真正 seek **一次**；取消（系统打断）不 seek
///  - 亮度 / 音量从拖动开始那一刻的**真实值**累计
///  - 长按临时倍速读 `AppSettings.holdSpeed`（默认 2×，1...4），松手 / 取消 / 暂停 / 结束 /
///    进后台 / 退页一律恢复用户原倍速
///  - 锁定后一次点击只显示解锁按钮，再点才解锁
///
/// 1.1.0 新增：观看记录（次数 / 每次最大进度）、无痕不记不续播、收藏视频、手动小窗（PiP）、
/// 手动横竖屏 + 自动旋转标志、画面适应/填充切换。
@MainActor
public struct PlayerView: View {

    // ---- 1.3.0：当前播放的视频与同帖 playlist（切段时在同一个 View 里重载，不重复入栈）----
    @State private var title: String
    @State private var author: String
    @State private var date: String
    @State private var postTitle: String
    @State private var postUrl: String
    @State private var playlist: [PlayerPlaylistEntry]
    /// 当前段在 playlist 里的下标（-1 = 不在 playlist 里）
    @State private var playlistIndex: Int
    /// 自动连播（默认关）
    @State private var autoAdvance = false
    @State private var autoAdvanceCountdown = PlayerAutoAdvanceCountdown()
    @State private var autoAdvanceTask: Task<Void, Never>?
    @State private var showBookmarks = false
    @State private var showDiagnostics = false

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var library = LibraryStore.shared
    @StateObject private var model: PlayerViewModel
    @StateObject private var pip = PlayerPiPController()

    // ---- 手势状态机（纯逻辑在 Core/PlayerGestureState.swift）----
    @State private var gesture = PlayerGestureState()
    /// 整条单指触摸流（按下 / 移动 / 抬起 + 单击 / 双击 / 长按判定）
    @State private var tap = PlayerTapState()
    @GestureState private var touchActive = false
    /// 拖动真正开始那一刻读到的真实起点（只读一次，之后按累计位移算）
    @State private var dragStartBrightness: Double = 0.5
    @State private var dragStartVolume: Double = 0.5
    @State private var dragStartPositionMs: Int64 = 0
    /// 拖动代号：每次新拖动 +1，用来防止"迟到的取消检查"误伤下一次拖动
    @State private var dragGeneration: Int = 0
    /// 触摸代号：每次新按下 +1（同理，防止迟到检查误伤下一次触摸）
    @State private var touchGeneration: Int = 0
    /// 触摸被取消（系统打断 / 进后台 / 上锁）时手指其实还按着：忽略到这次抬手为止，避免抬手被当成新的单击
    @State private var ignoreTouchUntilRelease = false

    // ---- UI 状态 ----
    @State private var showControls = true
    /// 拖动进度条时的本地预览值（松手才 seek 一次，避免每帧 seek）
    @State private var sliderValue: Double?
    /// 当前是否横屏（全屏按钮的图标与行为都看它）
    @State private var isLandscape = false
    /// 画面是否填充；1.1.1 起全屏按钮不再动它（始终 false → resizeAspect 自动适配）
    @State private var fillVideo = false
    @State private var toast: String?
    /// 自动旋转关闭时，用户手动指定的方向（尽量保持）
    @State private var manualOrientation: UIInterfaceOrientationMask?
    /// 进页面时记下的自动旋转开关（`onDisappear` 里不再去碰 EnvironmentObject）
    @State private var autoRotateEnabled = false
    @State private var longPressTask: Task<Void, Never>?
    @State private var singleTapTask: Task<Void, Never>?
    @State private var hideTask: Task<Void, Never>?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var toastTask: Task<Void, Never>?

    /// - Parameters:
    ///   - url: 当前要播的视频直链
    ///   - title / author / date: 展示用的元数据（1.1.1 起就有，保留）
    ///   - playlist: 同帖的视频列表（可选；为空 / 只有一条时「上一段 / 下一段 / 自动连播」不出现）
    ///   - postTitle: 帖子标题（进度元数据用）
    ///   - postUrl: 帖子页地址（可选，进度元数据用）
    public init(url: String, title: String, author: String = "", date: String = "",
                playlist: [(url: String, title: String)] = [],
                postTitle: String = "", postUrl: String = "") {
        let entries = PlayerPlaylistRules.normalized(
            playlist.map { PlayerPlaylistEntry(url: $0.url, title: $0.title) }
        )
        let found = PlayerPlaylistRules.index(of: url, in: entries)
        let index = found ?? -1
        let current = found.map { entries[$0].url } ?? url
        _title = State(initialValue: title)
        _author = State(initialValue: author)
        _date = State(initialValue: date)
        _postTitle = State(initialValue: postTitle)
        _postUrl = State(initialValue: postUrl)
        _playlist = State(initialValue: entries)
        _playlistIndex = State(initialValue: index)
        _model = StateObject(wrappedValue: PlayerViewModel(url: current))
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // ---- 视频画面（AVPlayerLayer；小窗也用同一个 layer）----
            // VoiceOver 交给上层手势层（带标签和动作），画面本身不重复播报
            PlayerLayerView(player: model.player, pip: pip, fill: fillVideo)
                .ignoresSafeArea()
                .accessibilityHidden(true)

            // ---- 手势层（单击 / 双击 / 拖动 / 长按）----
            gestureLayer

            // ---- 拖动预览 / 长按倍速 / 亮度音量 / 缓冲 / 错误 ----
            overlays

            // ---- 提示条 ----
            if let toast = toast {
                toastView(toast)
            }

            // ---- 控制栏（锁定后一律隐藏）----
            if showControls && !gesture.lock.isLocked {
                controlLayer
            }
        }
        // 锁定/解锁按钮用 overlay 只画一个按钮（不套全屏容器），
        // 这样它永远不会挡住底层 gestureLayer 的点击。
        .overlay(alignment: .bottomLeading) { unlockOverlay }
        .overlay(alignment: .leading) { lockOverlay }
        // 1.3.0：全屏播放器也自带一层屏幕保护遮罩（无痕 / 屏幕保护联动，见 PrivacyShieldOverlay）
        .overlay { PrivacyShieldOverlay() }
        .sheet(isPresented: $showBookmarks) { bookmarksSheet }
        .sheet(isPresented: $showDiagnostics) { diagnosticsSheet }
        .statusBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .background(Color.black)
        .onAppear {
            refreshOrientationState()
        }
        .task {
            model.attach(settings: settings)
            model.setMetadata(postUrl: postUrl, postTitle: postTitle.isEmpty ? title : postTitle,
                              author: author, date: date,
                              videoIndex: playlistMetadata.index, videoTotal: playlistMetadata.total)
            autoRotateEnabled = settings.autoRotate
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            applyOrientationOnEnter(autoRotate: autoRotateEnabled)
            await model.play()
        }
        .onChange(of: touchActive) { _, active in
            handleTouchActiveChange(active)
        }
        .onChange(of: scenePhase) { _, phase in
            handleScenePhaseChange(phase)
        }
        .onChange(of: pip.message) { _, message in
            guard message != nil else { return }
            if let message = message { showToast(message) }
            pip.clearMessage()
            // 小窗启动失败：如果不在前台，重新检查停声（不能残留声音）
            if scenePhase != .active, !pip.isActive {
                model.handlePiPStateChange(isActive: false, isForeground: false)
            }
        }
        .onChange(of: pip.isActive) { _, active in
            handlePiPStateChange(active)
        }
        .onChange(of: model.didFinishNaturally) { _, finished in
            if finished {
                handlePlaybackEnded()
            } else {
                cancelAutoAdvance()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            handleDeviceRotation()
        }
        .onDisappear {
            cleanupOnDisappear()
        }
    }

    // MARK: - playlist 元数据

    /// 存进进度的视频序号元数据（只有 playlist 多于 1 条才写）
    private var playlistMetadata: (index: Int?, total: Int?) {
        PlayerPlaylistRules.progressMetadata(currentIndex: playlistIndex, count: playlist.count)
    }

    /// 有没有下一段 / 上一段（没有 playlist 时全部 nil）
    private var nextIndex: Int? {
        PlayerPlaylistRules.nextIndex(current: playlistIndex, count: playlist.count)
    }

    private var previousIndex: Int? {
        PlayerPlaylistRules.previousIndex(current: playlistIndex, count: playlist.count)
    }

    private var hasPlaylistNavigation: Bool {
        playlist.count > 1
    }

    /// 切到 playlist 的某一段：先落进度 / 停旧播放器，再换地址（同一视图内重载）
    private func switchToPlaylistItem(at index: Int) {
        guard playlist.indices.contains(index) else { return }
        cancelAutoAdvance()
        cancelTouch()
        let entry = playlist[index]
        playlistIndex = index
        title = entry.title.isEmpty ? (postTitle.isEmpty ? "播放" : postTitle) : entry.title
        let meta = playlistMetadata
        model.switchVideo(url: entry.url, title: title, author: author, date: date,
                          postUrl: postUrl, postTitle: postTitle.isEmpty ? title : postTitle,
                          videoIndex: meta.index, videoTotal: meta.total)
        withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
        showToast("第 \(index + 1)/\(playlist.count) 段")
        scheduleHideControls()
    }

    private func playNextItem() {
        guard let next = nextIndex else { return }
        switchToPlaylistItem(at: next)
    }

    private func playPreviousItem() {
        guard let previous = previousIndex else { return }
        switchToPlaylistItem(at: previous)
    }

    // MARK: - 播放结束（重播 / 自动连播倒计时）

    private func handlePlaybackEnded() {
        withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
        hideTask?.cancel()
        // 自动连播默认关；开了并且还有下一段才倒计时 3 秒（可取消）
        guard PlayerPlaylistRules.shouldAutoAdvance(autoAdvanceEnabled: autoAdvance,
                                                   finishedNaturally: true,
                                                   hasNext: nextIndex != nil) else {
            cancelAutoAdvance()
            return
        }
        autoAdvanceCountdown.start(seconds: PlayerAutoAdvanceCountdown.defaultSeconds)
        autoAdvanceTask?.cancel()
        autoAdvanceTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                if autoAdvanceCountdown.tick() {
                    if let next = nextIndex { switchToPlaylistItem(at: next) }
                    return
                }
            }
        }
    }

    private func cancelAutoAdvance() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        autoAdvanceCountdown.cancel()
    }

    // MARK: - 覆盖层

    @ViewBuilder private var overlays: some View {
        // 快进/快退：拖动中只显示预览目标（不 seek），松手才真正 seek 一次
        if gesture.drag.mode == .seek {
            seekPill(targetMs: gesture.drag.previewPositionMs,
                     deltaSeconds: gesture.drag.previewFeedbackSeconds,
                     compact: false)
                .allowsHitTesting(false)
        } else if let feedback = model.seekFeedback {
            seekPill(targetMs: nil, deltaSeconds: feedback, compact: true)
                .allowsHitTesting(false)
        }

        // 长按临时倍速：显示**真实倍速**（如 "2×"）
        if model.longPress2x {
            HStack(spacing: 6) {
                Image(systemName: "forward.fill")
                Text(model.holdSpeedLabel)
            }
            .font(.system(size: 24, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.5)))
            .allowsHitTesting(false)
        }

        // 亮度 / 音量指示
        if let indicator = model.indicator {
            indicatorOverlay(label: indicator.label, value: indicator.value)
                .allowsHitTesting(false)
        }

        // 缓冲（不拦手势）
        if model.isBuffering {
            ProgressView().tint(.white).allowsHitTesting(false)
        }

        // 网络类错误第一次自动重试中（不打扰用户）
        if model.isAutoRetrying {
            VStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("网络不稳定，正在重试…")
                    .font(.footnote)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.72)))
            .allowsHitTesting(false)
        }

        // 错误：中文分类 + 「重试 / 返回」（按钮要能点，所以这里不能 allowsHitTesting(false)）
        if let error = model.errorMessage, !model.isAutoRetrying {
            errorPanel(error)
        }

        // 播放结束：「重播」+（开了自动连播时的）3 秒倒计时
        if model.didFinishNaturally {
            playbackEndedPanel
        }

        // 续播提示：几秒内可以点「从头播放」
        if let resumeMs = model.resumePromptMs {
            resumePromptPanel(resumeMs)
        }
    }

    /// 错误面板：中文分类标题 + 原因 + 「重试 / 返回」
    private func errorPanel(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(Color.orange)
            Text(model.errorKind?.title ?? "播放失败")
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                if model.canRetry {
                    Button {
                        model.retry()
                        scheduleHideControls()
                    } label: {
                        Text("重试")
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 22).padding(.vertical, 10)
                            .background(Capsule().fill(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重试播放")
                }
                Button {
                    dismiss()
                } label: {
                    Text("返回")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 22).padding(.vertical, 10)
                        .background(Capsule().fill(Color.white.opacity(0.2)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回上一页")
            }
        }
        .padding(24)
        .frame(maxWidth: 320)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.85)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("播放失败：\(model.errorKind?.title ?? "未知错误")")
    }

    /// 播放结束面板：重播（先 seek 0 再播）+ 自动连播倒计时
    private var playbackEndedPanel: some View {
        VStack(spacing: 12) {
            Button {
                cancelAutoAdvance()
                model.replay()
                scheduleHideControls()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.counterclockwise")
                    Text("重播")
                }
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Capsule().fill(Color.white.opacity(0.22)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("重播")
            .accessibilityHint("从头重新播放这个视频")

            if let remaining = autoAdvanceCountdown.remainingSeconds {
                VStack(spacing: 8) {
                    Text("\(remaining) 秒后播放下一段")
                        .font(.footnote)
                        .foregroundStyle(.white)
                    HStack(spacing: 10) {
                        Button {
                            playNextItem()
                        } label: {
                            Text("立即播放")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(Capsule().fill(Color.accentColor))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("立即播放下一段")

                        Button {
                            cancelAutoAdvance()
                            showToast("已取消自动连播")
                        } label: {
                            Text("取消")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(Capsule().fill(Color.white.opacity(0.2)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("取消自动连播")
                    }
                }
            }
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.8)))
    }

    /// 续播提示：「已从 mm:ss 继续」+「从头播放」（几秒后自动消失）
    private func resumePromptPanel(_ resumeMs: Int64) -> some View {
        VStack {
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Text("已从 \(PlayerGestureMath.timeLabel(resumeMs)) 继续播放")
                    .font(.footnote)
                    .foregroundStyle(.white)
                Button {
                    model.restartFromBeginning()
                    scheduleHideControls()
                } label: {
                    Text("从头播放")
                        .font(.footnote.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("从头播放")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Capsule().fill(Color.black.opacity(0.75)))
            .padding(.bottom, 140)
        }
        .accessibilityElement(children: .contain)
    }

    private func seekPill(targetMs: Int64?, deltaSeconds: Int, compact: Bool) -> some View {
        VStack(spacing: 2) {
            if let targetMs = targetMs {
                Text(PlayerGestureMath.timeLabel(targetMs))
                    .font(.system(size: 26, weight: .bold, design: .rounded))
            }
            Text(deltaSeconds >= 0 ? "+\(deltaSeconds)s" : "\(deltaSeconds)s")
                .font(.system(size: compact ? 30 : 15, weight: .bold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.55)))
        // 1.3.0 无障碍：快进/快退反馈要有可读的标签和数值
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("快进快退提示")
        .accessibilityValue(seekAccessibilityValue(deltaSeconds: deltaSeconds, targetMs: targetMs))
    }

    /// 快进反馈的无障碍数值
    private func seekAccessibilityValue(deltaSeconds: Int, targetMs: Int64?) -> String {
        var parts: [String] = []
        if deltaSeconds == 0 {
            parts.append("位置不变")
        } else if deltaSeconds > 0 {
            parts.append("前进 \(deltaSeconds) 秒")
        } else {
            parts.append("后退 \(-deltaSeconds) 秒")
        }
        if let targetMs {
            parts.append("目标 " + PlayerGestureMath.timeLabel(targetMs))
        }
        return parts.joined(separator: "，")
    }

    private func indicatorOverlay(label: String, value: Double) -> some View {
        VStack(spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.white)
            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.25))
                    RoundedRectangle(cornerRadius: 3).fill(Color.white)
                        .frame(height: geo.size.height * CGFloat(min(max(value, 0), 1)))
                }
                .frame(width: 6)
            }
            .frame(height: 120)
            Text("\(Int((value * 100).rounded()))%").font(.caption).foregroundStyle(.white)
        }
        .padding(.horizontal, 10).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.55)))
        .frame(maxWidth: .infinity, alignment: label == "亮度" ? .leading : .trailing)
        .padding(.horizontal, 44)
    }

    private func toastView(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 130)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    // MARK: - 手势层

    /// 整屏手势层：**只有一个** `DragGesture(minimumDistance: 0)`。
    ///
    /// 1.1.0 同时挂了 drag + longPress + 两个 onTapGesture，多个识别器互相抢事件，
    /// 真机上"点屏幕唤不出 / 藏不掉控制栏"。现在整条触摸流都进 `PlayerTapState`：
    /// 按下 → 移动超过 12pt 变拖动（取消长按）→ 松手时按"未移动 = 点击"判定单击/双击。
    private var gestureLayer: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .gesture(touchGesture(size: geo.size))
        }
        .ignoresSafeArea()
        // 1.3.0 无障碍：画面本身对 VoiceOver 可读，并给出「显示控制栏」等动作（不改触摸行为）
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(videoAccessibilityLabel)
        .accessibilityValue(videoAccessibilityValue)
        .accessibilityHint("上下滑动可调整播放位置，双击显示控制栏")
        .accessibilityAction(named: Text("显示控制栏")) {
            revealControlsForAccessibility()
        }
        .accessibilityAction(named: Text("播放或暂停")) {
            model.togglePlayPause()
        }
        .accessibilityAction(named: Text("快进十秒")) {
            model.seekBy(PlayerGestureMath.doubleTapSeekSeconds)
            model.setSeekFeedback(PlayerGestureMath.doubleTapSeekSeconds)
            scheduleClearFeedback()
        }
        .accessibilityAction(named: Text("快退十秒")) {
            model.seekBy(-PlayerGestureMath.doubleTapSeekSeconds)
            model.setSeekFeedback(-PlayerGestureMath.doubleTapSeekSeconds)
            scheduleClearFeedback()
        }
    }

    /// 画面标签（VoiceOver）
    private var videoAccessibilityLabel: String {
        let name = title.isEmpty ? "视频" : title
        return "视频画面：\(name)"
    }

    /// 画面数值：播放状态 + 位置 / 时长
    private var videoAccessibilityValue: String {
        var parts: [String] = []
        if model.isBuffering {
            parts.append("缓冲中")
        } else if model.didFinishNaturally {
            parts.append("播放结束")
        } else if model.isPlaying {
            parts.append("播放中")
        } else {
            parts.append("已暂停")
        }
        if model.durationMs > 0 {
            parts.append(PlayerGestureMath.timeLabel(model.positionMs) + " / " + PlayerGestureMath.timeLabel(model.durationMs))
        }
        return parts.joined(separator: "，")
    }

    /// VoiceOver 的「显示控制栏」动作：显示控制栏并重置自动隐藏计时
    private func revealControlsForAccessibility() {
        guard !gesture.lock.isLocked else {
            revealUnlockButton()
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
        scheduleHideControls()
    }

    // MARK: - 控制栏

    private var controlLayer: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 0)
            bottomBar
        }
        .transition(.opacity)
    }

    private var subtitleText: String {
        var parts: [String] = []
        if !author.isEmpty { parts.append(author) }
        if !date.isEmpty { parts.append(date) }
        if playlist.count > 1, playlist.indices.contains(playlistIndex) {
            parts.append("第 \(playlistIndex + 1)/\(playlist.count) 段")
        }
        return parts.joined(separator: " · ")
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
            }
            .accessibilityLabel("返回")

            VStack(alignment: .leading, spacing: 2) {
                Text(title.isEmpty ? "播放" : title)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let remaining = model.sleepRemainingSeconds {
                // 1.3.0：睡眠定时剩余时间（顶栏显示）
                HStack(spacing: 3) {
                    Image(systemName: "moon.zzz.fill")
                    Text(PlayerGestureMath.timeLabel(Int64(remaining) * 1000))
                        .monospacedDigit()
                }
                .font(.caption2.bold())
                .foregroundStyle(Color.yellow)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Capsule().fill(Color.black.opacity(0.45)))
                .accessibilityLabel("睡眠定时剩余 \(remaining) 秒")
            }

            saveButton
            pipButton
            rotateButton
            moreMenu
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        // 背景只画不拦触摸：点在标题空白处也能切换控制栏（按钮本身照常可点）
        .background(Color.black.opacity(0.45).allowsHitTesting(false))
    }

    /// 更多菜单：书签 / 睡眠定时 / 上一段下一段 / 自动连播 / 播放诊断
    private var moreMenu: some View {
        Menu {
            Button {
                let ok = model.addBookmark()
                showToast(ok ? "已添加书签 \(PlayerGestureMath.timeLabel(model.positionMs))" : "无痕模式下不保存书签")
                scheduleHideControls()
            } label: {
                Label("添加书签", systemImage: "bookmark")
            }

            Button {
                showBookmarks = true
            } label: {
                Label("书签列表（\(model.bookmarks.count)）", systemImage: "list.bullet")
            }

            Divider()

            Menu {
                ForEach(PlayerSleepTimerState.optionsMinutes, id: \.self) { minutes in
                    Button("\(minutes) 分钟") {
                        if model.setSleepTimer(minutes: minutes) {
                            showToast("睡眠定时：\(minutes) 分钟后暂停")
                        }
                        scheduleHideControls()
                    }
                }
                if model.sleepRemainingSeconds != nil {
                    Divider()
                    Button(role: .destructive) {
                        model.cancelSleepTimer()
                        showToast("已取消睡眠定时")
                    } label: {
                        Label("关闭睡眠定时", systemImage: "moon.zzz")
                    }
                }
            } label: {
                Label("睡眠定时", systemImage: "moon.zzz")
            }

            if hasPlaylistNavigation {
                Divider()
                Button {
                    playPreviousItem()
                } label: {
                    Label("上一个", systemImage: "backward.end.fill")
                }
                .disabled(previousIndex == nil)

                Button {
                    playNextItem()
                } label: {
                    Label("下一个", systemImage: "forward.end.fill")
                }
                .disabled(nextIndex == nil)

                Button {
                    autoAdvance.toggle()
                    if !autoAdvance { cancelAutoAdvance() }
                    showToast(autoAdvance ? "已开启自动连播" : "已关闭自动连播")
                    scheduleHideControls()
                } label: {
                    Label(autoAdvance ? "自动连播：开" : "自动连播：关",
                          systemImage: autoAdvance ? "checkmark.circle.fill" : "circle")
                }
            }

            Divider()

            Button {
                showDiagnostics = true
            } label: {
                Label("播放诊断", systemImage: "waveform.path.ecg")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel("更多")
    }

    /// 书签列表：点击跳转、可删除（无痕模式只提示，不写）
    private var bookmarksSheet: some View {
        NavigationStack {
            List {
                if model.bookmarks.isEmpty {
                    Text(model.isIncognitoMode ? "无痕模式下不保存书签" : "还没有书签，播放时可以在菜单里添加")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.bookmarks, id: \.self) { ms in
                        HStack(spacing: 12) {
                            Button {
                                model.seekToBookmark(ms)
                                showBookmarks = false
                                showToast("跳到 \(PlayerGestureMath.timeLabel(ms))")
                                scheduleHideControls()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "bookmark.fill")
                                        .foregroundStyle(Color.accentColor)
                                    Text(PlayerGestureMath.timeLabel(ms))
                                        .monospacedDigit()
                                    Spacer(minLength: 0)
                                    Text("跳转")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("跳到书签 \(PlayerGestureMath.timeLabel(ms))")

                            Button(role: .destructive) {
                                model.removeBookmark(ms)
                                showToast("已删除书签")
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("删除书签 \(PlayerGestureMath.timeLabel(ms))")
                        }
                    }
                    .onDelete { offsets in
                        let targets = offsets.compactMap { model.bookmarks.indices.contains($0) ? model.bookmarks[$0] : nil }
                        for ms in targets { model.removeBookmark(ms) }
                    }
                }
            }
            .navigationTitle("书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showBookmarks = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// 播放诊断（仅本机展示，不上传）
    private var diagnosticsSheet: some View {
        NavigationStack {
            List {
                ForEach(Array(PlayerDiagnosticsRules.summaryLines(model.diagnostics).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.footnote.monospacedDigit())
                }
            }
            .navigationTitle("播放诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showDiagnostics = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// 收藏视频（LibraryStore 实时读写；无痕模式收藏也照常可用）
    private var saveButton: some View {
        let saved = library.isMediaSaved(model.normalizedURL)
        return Button {
            let nowSaved = library.toggleMedia(url: model.normalizedURL,
                                               title: title.isEmpty ? "视频" : title,
                                               isVideo: true)
            showToast(nowSaved ? "已收藏视频" : "已取消收藏")
            scheduleHideControls()
        } label: {
            Image(systemName: saved ? "bookmark.fill" : "bookmark")
                .font(.title3)
                .foregroundStyle(saved ? Color.accentColor : Color.white)
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel(saved ? "取消收藏视频" : "收藏视频")
    }

    /// 小窗按钮：仅在支持 PiP 且未开启无痕 / 屏幕保护时可用，否则给简短提示
    private var pipButton: some View {
        Button {
            togglePiP()
        } label: {
            Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                .font(.title3)
                .foregroundStyle(pipAllowed ? Color.white : Color.white.opacity(0.35))
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel(pip.isActive ? "退出小窗" : "小窗播放")
    }

    private var pipAllowed: Bool {
        pip.isSupported && !settings.incognito && !settings.protectScreen
    }

    /// 顶栏的全屏按钮（和底部对角双箭头是同一套逻辑）
    private var rotateButton: some View {
        Button {
            toggleFullscreen()
        } label: {
            Image(systemName: fullscreenSymbol)
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel(isLandscape ? "退出全屏" : "全屏")
    }

    private var fullscreenSymbol: String {
        isLandscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
    }

    private var bottomBar: some View {
        VStack(spacing: 4) {
            if model.durationMs > 0 {
                Slider(value: sliderBinding,
                       in: 0...Double(model.durationMs),
                       onEditingChanged: { editing in sliderEditingChanged(editing) })
                    .tint(.white)
            }
            HStack(spacing: 10) {
                Text(PlayerGestureMath.timeLabel(displayPositionMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 44, alignment: .leading)
                Spacer(minLength: 0)
                Button {
                    model.togglePlayPause()
                    scheduleHideControls()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                }
                .accessibilityLabel(model.isPlaying ? "暂停" : "播放")
                Spacer(minLength: 0)
                Text(PlayerGestureMath.timeLabel(model.durationMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 44, alignment: .trailing)
                speedMenu
                fullscreenButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // 背景只画不拦触摸：点在底栏空白处也能切换控制栏（滑块 / 按钮照常可点）
        .background(Color.black.opacity(0.45).allowsHitTesting(false))
    }

    /// 进度条：拖动时只更新 `sliderValue`（预览），松手（onEditingChanged(false)）才 seek 一次
    private var sliderBinding: Binding<Double> {
        Binding(
            get: { sliderValue ?? Double(model.positionMs) },
            set: { newValue in sliderValue = newValue }
        )
    }

    private var displayPositionMs: Int64 {
        if let value = sliderValue { return Int64(value) }
        return model.positionMs
    }

    private func sliderEditingChanged(_ editing: Bool) {
        if editing {
            hideTask?.cancel()
            return
        }
        guard let value = sliderValue else { return }
        sliderValue = nil
        model.seek(toMs: Int64(value))
        scheduleHideControls()
    }

    private var speedMenu: some View {
        Menu {
            ForEach(PlaybackSpeeds, id: \.self) { value in
                Button {
                    model.setSpeed(value)
                    scheduleHideControls()
                } label: {
                    if abs(value - model.speed) < 0.001 {
                        Label(PlayerGestureMath.speedLabel(value), systemImage: "checkmark")
                    } else {
                        Text(PlayerGestureMath.speedLabel(value))
                    }
                }
            }
            Divider()
            Button("长按临时 \(model.holdSpeedLabel)") {}.disabled(true)
        } label: {
            Text(PlayerGestureMath.speedLabel(model.speed))
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.15)))
        }
        .accessibilityLabel("倍速")
    }

    /// 底部对角双箭头 = **真正的全屏切换**（竖屏 → 横屏；横屏 → 竖屏）。
    /// 1.1.0 这里只切 resizeAspectFill 裁剪，用户反馈"点了不旋转"，所以改成全屏按钮。
    private var fullscreenButton: some View {
        Button {
            toggleFullscreen()
        } label: {
            Image(systemName: fullscreenSymbol)
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isLandscape ? "退出全屏" : "全屏")
    }

    // MARK: - 锁定 / 解锁

    /// 锁定后的"解锁"悬浮按钮：**只画按钮本身，不套全屏容器**，
    /// 这样它永远不会挡住底层 gestureLayer 的点击（1.1.0 的 lockLayer 全屏 VStack 会把点击吃掉）。
    /// 只有 `showsUnlockButton == true`（锁定后点过屏幕）才出现；点它才解锁。
    @ViewBuilder private var unlockOverlay: some View {
        if gesture.lock.isLocked, gesture.lock.showsUnlockButton {
            Button {
                unlockScreen()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "lock.open.fill").font(.headline)
                    Text("解锁").font(.headline.bold())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .background(Capsule().fill(Color.black.opacity(0.62)))
                .overlay(Capsule().stroke(Color.white.opacity(0.55), lineWidth: 1.5))
                .frame(minWidth: 132, minHeight: 52)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("解锁屏幕")
            .padding(.leading, 24)
            .padding(.bottom, 56)
            .transition(.opacity)
        }
    }

    /// 未锁定时（控制栏可见）左边缘中间的锁定按钮
    @ViewBuilder private var lockOverlay: some View {
        if !gesture.lock.isLocked, showControls {
            Button {
                lockScreen()
            } label: {
                Image(systemName: "lock.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.black.opacity(0.45)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("锁定屏幕")
            .padding(.leading, 10)
        }
    }

    /// 上锁：藏控制栏、复位长按、取消拖动与待执行的点击
    private func lockScreen() {
        longPressTask?.cancel()
        longPressTask = nil
        singleTapTask?.cancel()
        singleTapTask = nil
        tap.cancelPendingSingleTap()
        model.setLongPress2x(false)
        gesture.hold.end()
        cancelDrag()
        withAnimation(.easeInOut(duration: 0.15)) {
            gesture.lock.lock()
            showControls = false
        }
        showToast("已锁定 · 点屏幕显示解锁按钮")
    }

    /// 锁定状态下单击屏幕：只显示解锁按钮（不自动解锁）
    private func revealUnlockButton() {
        gesture.lock.tapOnScreen()
        showToast("已锁定 · 点下方解锁按钮")
    }

    /// 点"解锁"按钮：解锁并恢复控制栏
    private func unlockScreen() {
        withAnimation(.easeInOut(duration: 0.15)) {
            gesture.lock.tapUnlockButton()
            showControls = true
        }
        scheduleHideControls()
        showToast("已解锁")
    }

    // MARK: - 手势（单一触摸流）

    /// 唯一的触摸手势：`minimumDistance: 0` → 按下就回调 onChanged，抬起回调 onEnded。
    ///
    /// - 按下：记起点/时间，启动 0.35s 长按看门狗
    /// - 移动 > 12pt：取消长按，进入拖动预览（横滑 seek / 左半屏亮度 / 右半屏音量）
    /// - 长按到点且没移动：临时倍速（`setLongPress2x(true)`），松手 / 取消 / 拖动 / 上锁 / 退页都复位
    /// - 松手且没移动：点击（0.28s 内同位置再点一次 = 双击 ±10s / 播放暂停；否则 0.32s 后单击切换控制栏）
    private func touchGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($touchActive) { _, active, _ in active = true }
            .onChanged { value in
                handleTouchChanged(value, size: size)
            }
            .onEnded { value in
                handleTouchEnded(value, size: size)
            }
    }

    private func handleTouchChanged(_ value: DragGesture.Value, size: CGSize) {
        // 上一次触摸被取消了但手指还没松：这一段触摸不再产生任何状态（抬手也不当单击）
        if ignoreTouchUntilRelease { return }
        let x = Double(value.location.x)
        let y = Double(value.location.y)
        let now = Date().timeIntervalSinceReferenceDate

        if !tap.isTouching {
            // 手指按下（minimumDistance: 0 → 触摸一开始就会回调）
            tap.touchDown(x: x, y: y, time: now)
            touchGeneration &+= 1
            if !gesture.lock.isLocked, scenePhase == .active {
                scheduleLongPressWatchdog()
            }
        }

        // 长按已经成立：这次触摸只用来加速，移动不再进入拖动
        if tap.longPressFired { return }

        if !gesture.lock.isLocked, tap.touchMoved(x: x, y: y) {
            // 触摸变成拖动：取消长按
            longPressTask?.cancel()
            longPressTask = nil
        }

        guard tap.phase == .moved, scenePhase == .active, !gesture.lock.isLocked else { return }

        // 拖动真正开始这一刻读真实起点（亮度 / 音量 / 播放位置），只读这一次
        var baseBrightness = dragStartBrightness
        var baseVolume = dragStartVolume
        var basePosition = dragStartPositionMs
        if !gesture.drag.isDragging {
            dragGeneration &+= 1
            baseBrightness = Double(UIScreen.main.brightness)
            baseVolume = model.currentVolume()
            basePosition = model.positionMs
            dragStartBrightness = baseBrightness
            dragStartVolume = baseVolume
            dragStartPositionMs = basePosition
        }
        let update = gesture.drag.update(
            startX: tap.startX,
            translationX: Double(value.translation.width),
            translationY: Double(value.translation.height),
            screenWidth: Double(size.width),
            screenHeight: Double(size.height),
            currentPositionMs: basePosition,
            durationMs: model.durationMs,
            currentBrightness: baseBrightness,
            currentVolume: baseVolume,
            secondsPerScreen: seekSecondsPerScreen
        )
        applyDragUpdate(update)
    }

    /// 快进灵敏度：整屏宽对应的秒数（1.3.0 三档 30 / 90 / 180，默认 90，来自设置）
    private var seekSecondsPerScreen: Double {
        PlayerSeekTierRules.seconds(forPerScreen: Double(settings.seekSecondsPerScreen))
    }

    private func handleTouchEnded(_ value: DragGesture.Value, size: CGSize) {
        if ignoreTouchUntilRelease {
            // 被取消的那次触摸终于松手了：只收尾，不产生点击
            ignoreTouchUntilRelease = false
            tap.cancelTouch()
            tap.cancelPendingSingleTap()
            return
        }
        let x = Double(value.location.x)
        let y = Double(value.location.y)
        let now = Date().timeIntervalSinceReferenceDate
        let result = tap.touchUp(x: x, y: y, time: now)

        switch result {
        case .none:
            break
        case .longPress:
            // 松手：一定恢复用户自己选的倍速
            model.setLongPress2x(false)
            if showControls { scheduleHideControls() }
        case .drag:
            // 松手才真正 seek 一次（状态机保证只提交一次）；取消路径不会走到这里
            commitDrag()
        case .singleTap(let token):
            if gesture.lock.isLocked {
                // 锁定后不做双击等待：立刻把解锁按钮显示出来
                tap.cancelPendingSingleTap()
                revealUnlockButton()
            } else {
                scheduleSingleTap(token: token)
            }
        case .doubleTap(let tapX):
            if gesture.lock.isLocked {
                revealUnlockButton()
            } else {
                handleDoubleTap(x: tapX, screenWidth: Double(size.width))
            }
        }
    }

    /// 0.35s 长按看门狗：到点时还按着、没移动、没锁定、正在播放才进入临时倍速
    private func scheduleLongPressWatchdog() {
        longPressTask?.cancel()
        // 进后台时 `handleScenePhaseChange` 会取消这个 Task，所以这里用按下时的相位快照就够了
        let activeWhenPressed = (scenePhase == .active)
        longPressTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(PlayerTapState.longPressDuration * 1_000_000_000))
            guard !Task.isCancelled, activeWhenPressed else { return }
            guard tap.phase == .pressing, !tap.longPressFired else { return }
            guard !gesture.lock.isLocked else { return }
            guard model.isPlaying else { return }
            guard tap.longPressDidFire() else { return }
            // 长按加速期间控制栏不要自动消失（否则松手瞬间画面/进度突然被藏掉）
            hideTask?.cancel()
            model.setLongPress2x(true)
        }
    }

    /// 单击：延迟 0.32s（> 双击间隔 0.28s）后凭令牌执行（期间来了双击会把令牌清掉）
    private func scheduleSingleTap(token: Int) {
        singleTapTask?.cancel()
        singleTapTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(PlayerTapState.singleTapDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard tap.takePendingSingleTap(token: token) else { return }
            performSingleTap()
        }
    }

    /// 单击（未锁定）：切换控制栏显示 / 隐藏。任何位置的单击都能切换。
    private func performSingleTap() {
        guard !gesture.lock.isLocked else { return }
        withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        if showControls {
            scheduleHideControls()
        } else {
            hideTask?.cancel()
        }
    }

    private func applyDragUpdate(_ update: PlayerDragUpdate) {
        switch update.mode {
        case .seek:
            // 只画预览（overlay 直接读 gesture.drag 的预览值），**这里绝不 seek**
            break
        case .brightness:
            if let value = update.brightness {
                UIScreen.main.brightness = CGFloat(value)
                model.setIndicator(label: "亮度", value: value)
            }
        case .volume:
            if let value = update.volume {
                model.setVolume(value)
                model.setIndicator(label: "音量", value: value)
            }
        case .none:
            break
        }
    }

    /// 松手：状态机保证 `seekTargetMs` 只会产出一次（重复收尾不会再 seek）
    private func commitDrag() {
        let commit = gesture.drag.end()
        if let target = commit.seekTargetMs {
            model.seek(toMs: target)
        }
        if let delta = commit.seekFeedbackSeconds {
            model.setSeekFeedback(delta)
            scheduleClearFeedback()
        }
        if let brightness = commit.brightness {
            UIScreen.main.brightness = CGFloat(brightness)
        }
        if let volume = commit.volume {
            model.setVolume(volume)
        }
        model.setIndicator(nil)
        if showControls {
            scheduleHideControls()
        }
    }

    /// 手势被系统取消（来电 / 控制中心 / 后台…）：**不 seek**，亮度音量回滚到起始真值
    private func cancelDrag() {
        guard gesture.drag.isDragging else { return }
        let commit = gesture.drag.cancel()
        if let brightness = commit.brightness {
            UIScreen.main.brightness = CGFloat(brightness)
        }
        if let volume = commit.volume {
            model.setVolume(volume)
        }
        model.setIndicator(nil)
    }

    /// 取消当前触摸（系统打断 / 进后台 / 退页 / 上锁）：不产生点击，长按复位，拖动不 seek
    private func cancelTouch() {
        longPressTask?.cancel()
        longPressTask = nil
        singleTapTask?.cancel()
        singleTapTask = nil
        tap.cancelPendingSingleTap()
        // 手指还按着就被取消（进后台 / 上锁 / 系统打断）：忽略到这次抬手为止，
        // 否则抬手会被当成一次新的单击（例如刚锁屏就被"解锁"又打开控制栏）
        if tap.isTouching { ignoreTouchUntilRelease = true }
        tap.cancelTouch()
        model.setLongPress2x(false)
        cancelDrag()
    }

    private func handleTouchActiveChange(_ active: Bool) {
        if active {
            // 新的触摸已经真正开始 → 上一次手势一定已经结束（系统取消时 `.onEnded` 可能不会回调）。
            // 清掉"忽略到抬手"标记，免得把这一次新的点击吞掉。
            if ignoreTouchUntilRelease { ignoreTouchUntilRelease = false }
            return
        }
        // SwiftUI 没有"触摸被取消"的专门回调：`@GestureState` 在松手和取消时都会复位，
        // 而 `.onEnded` 与复位的先后顺序没有文档保证。所以这里不立即下结论，稍等一小会儿：
        //  - 正常松手：`onEnded` 已经把 tap.phase 清成 .idle，这里就是空操作
        //  - 被系统取消：`.onEnded` 不会来，tap 还停在触摸中 → 走取消路径（不 seek、复位长按）
        // `touchGeneration` 保证迟到的检查不会误伤紧接着开始的下一次触摸。
        let generation = touchGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard self.touchGeneration == generation else { return }
            if self.tap.isTouching {
                self.cancelTouch()
            }
        }
    }

    private func handleDoubleTap(x: Double, screenWidth: Double) {
        guard !gesture.lock.isLocked else { return }
        // 双击：待执行的单击已经被状态机取消
        singleTapTask?.cancel()
        singleTapTask = nil
        switch PlayerGestureMath.tapZone(x: x, screenWidth: screenWidth) {
        case .seekBack:
            model.seekBy(-PlayerGestureMath.doubleTapSeekSeconds)
            model.setSeekFeedback(-PlayerGestureMath.doubleTapSeekSeconds)
            scheduleClearFeedback()
        case .seekForward:
            model.seekBy(PlayerGestureMath.doubleTapSeekSeconds)
            model.setSeekFeedback(PlayerGestureMath.doubleTapSeekSeconds)
            scheduleClearFeedback()
        case .playPause:
            model.togglePlayPause()
        }
        scheduleHideControls()
    }

    // MARK: - 定时任务

    private func scheduleHideControls() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            guard model.isPlaying, !gesture.drag.isDragging, !gesture.lock.isLocked else { return }
            withAnimation(.easeInOut(duration: 0.2)) { showControls = false }
        }
    }

    private func scheduleClearFeedback() {
        feedbackTask?.cancel()
        feedbackTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, !gesture.drag.isDragging else { return }
            model.setSeekFeedback(nil)
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = text }
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) { toast = nil }
        }
    }

    // MARK: - 小窗（PiP）

    private func togglePiP() {
        if pip.isActive {
            pip.stop()
            showToast("已退出小窗")
            scheduleHideControls()
            return
        }
        guard !settings.incognito else {
            showToast("无痕模式下不进入小窗")
            return
        }
        guard !settings.protectScreen else {
            showToast("已开启屏幕保护，不能进入小窗")
            return
        }
        guard pip.isSupported else {
            showToast("此设备不支持小窗播放")
            return
        }
        guard model.isReady else {
            showToast("视频还在加载，稍后再试")
            return
        }
        if let reason = pip.start() {
            showToast(reason)
        } else {
            showToast("已进入小窗")
        }
        scheduleHideControls()
    }

    // MARK: - 横竖屏

    private func applyOrientationOnEnter(autoRotate: Bool) {
        guard !autoRotate else {
            // 自动旋转开启：不主动锁方向，完全交给系统
            manualOrientation = nil
            return
        }
        let mask = manualOrientation ?? .portrait
        manualOrientation = mask
        PlayerOrientation.enforce(mask)
    }

    /// 全屏切换：竖屏点 → 请求横屏（优先 landscapeRight，设备已横握就按设备方向）；
    /// 横屏点 → 请求竖屏。同时切回 `resizeAspect` 自动适配屏幕（不裁剪），并显示控制栏。
    private func toggleFullscreen() {
        let actual = PlayerOrientation.currentOrientation()
        let currentlyLandscape: Bool
        if let actual = actual {
            currentlyLandscape = PlayerOrientation.isLandscape(actual)
        } else {
            currentlyLandscape = isLandscape
        }
        let wantsLandscape = !currentlyLandscape
        let mask: UIInterfaceOrientationMask
        if wantsLandscape {
            // 注意：UIKit 里 `UIDeviceOrientation` 和 `UIInterfaceOrientation` 的横向是**相反**的 ——
            // 设备向左转（.landscapeLeft）对应界面 .landscapeRight，反之亦然。
            // 其它情况（竖着拿 / faceUp / faceDown / unknown）一律默认 .landscapeRight。
            switch UIDevice.current.orientation {
            case .landscapeLeft:
                mask = .landscapeRight
            case .landscapeRight:
                mask = .landscapeLeft
            default:
                mask = .landscapeRight
            }
        } else {
            mask = .portrait
        }
        // 手动方向要同步更新：否则 autoRotate 关闭时 rotation handler 会按旧的竖屏把人拉回去
        manualOrientation = mask
        // 全屏用 resizeAspect 自动适配屏幕（不再 resizeAspectFill 裁剪）
        fillVideo = false
        PlayerOrientation.request(mask)
        withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
        isLandscape = wantsLandscape
        scheduleHideControls()
        showToast(wantsLandscape ? "全屏横屏播放" : "退出全屏")
        // 请求可能被系统拒绝（例如系统旋转锁定）：稍后按真实界面方向把图标校正回来
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            refreshOrientationState()
        }
    }

    /// 按真实界面方向刷新 `isLandscape`
    private func refreshOrientationState() {
        guard let current = PlayerOrientation.currentOrientation() else { return }
        let landscape = PlayerOrientation.isLandscape(current)
        if isLandscape != landscape { isLandscape = landscape }
    }

    private func handleDeviceRotation() {
        let autoRotate = settings.autoRotate
        let phaseActive = (scenePhase == .active)
        // 等系统先完成它自己的旋转，再更新状态 / 纠正方向
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            refreshOrientationState()
            // 自动旋转开启：不主动锁方向，只更新图标
            guard !autoRotate, phaseActive else { return }
            // sleep 之后**重新读** manualOrientation：这 0.25s 里用户可能刚点了全屏（改成横屏），
            // 不能拿旧快照（竖屏）把刚切好的横屏又拉回去。
            guard let mask = self.manualOrientation else { return }
            guard let scene = PlayerOrientation.activeScene,
                  scene.activationState == .foregroundActive else { return }
            PlayerOrientation.enforce(mask)
            // 手动方向（例如全屏横屏）要盖过系统刚做的旋转，图标也跟着手动方向走
            if mask.contains(.portrait) {
                if isLandscape { isLandscape = false }
            } else if mask.contains(.landscape) {
                if !isLandscape { isLandscape = true }
            }
        }
    }

    // MARK: - 生命周期

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        let isActive = (phase == .active)
        if !isActive {
            longPressTask?.cancel()
            longPressTask = nil
            model.setLongPress2x(false)
            if tap.isTouching { cancelTouch() }
            if gesture.drag.isDragging { cancelDrag() }
            cancelAutoAdvance()
        }
        // P0 后台起播：进后台一律撤销起播意图并停声（小窗活跃时允许继续）；
        // 回前台只恢复「允许播放」，**不**自动起播（必须用户自己点播放）。
        model.handleScenePhaseChange(isActive: isActive, pipActive: pip.isActive)
    }

    /// 小窗状态变化：关闭 / 失败后重新检查停声（不残留声音）
    private func handlePiPStateChange(_ active: Bool) {
        model.handlePiPStateChange(isActive: active, isForeground: scenePhase == .active)
        if !active { scheduleHideControls() }
    }

    private func cleanupOnDisappear() {
        longPressTask?.cancel()
        singleTapTask?.cancel()
        hideTask?.cancel()
        feedbackTask?.cancel()
        toastTask?.cancel()
        autoAdvanceTask?.cancel()
        longPressTask = nil
        singleTapTask = nil
        autoAdvanceTask = nil
        autoAdvanceCountdown.cancel()
        showBookmarks = false
        showDiagnostics = false
        tap.cancelPendingSingleTap()
        tap.cancelTouch()
        ignoreTouchUntilRelease = false
        model.setLongPress2x(false)
        cancelDrag()
        // 退页一定停声：先停小窗，再拆播放器（拆卸顺序见 PlayerTeardownPlan）
        pip.teardown()
        model.persistNow()
        model.teardown()
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        if !autoRotateEnabled {
            // 退出播放页把方向还给 App 默认的竖屏
            PlayerOrientation.request(.portrait)
        }
    }
}

// MARK: - 手动横竖屏

/// 用 iOS 16+ 的 `UIWindowScene.requestGeometryUpdate(.iOS(interfaceOrientations:))` 请求方向。
///
/// 不改 AppDelegate、不做全局强制旋转 hack：只请求当前 window scene 的几何更新；
/// 失败（系统暂时不允许 / scene 正在转场）就静默放弃，绝不崩。
/// `Info.plist` 已声明 portrait + landscapeLeft/Right，所以两个方向都在"支持范围"内，
/// 请求才会被系统接受。
@MainActor
enum PlayerOrientation {

    static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    static func currentOrientation() -> UIInterfaceOrientation? {
        activeScene?.interfaceOrientation
    }

    static func isLandscape(_ orientation: UIInterfaceOrientation) -> Bool {
        orientation == .landscapeLeft || orientation == .landscapeRight
    }

    /// 无条件请求一个方向（用户点了旋转按钮时用）
    static func request(_ mask: UIInterfaceOrientationMask) {
        guard let scene = activeScene else { return }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in
            // 请求失败时什么都不做：下次点击再试
        }
    }

    /// 只在当前界面方向不符合要求时才请求（避免重复触发几何更新）
    static func enforce(_ mask: UIInterfaceOrientationMask) {
        guard let current = currentOrientation() else { return }
        let satisfied: Bool
        switch current {
        case .portrait, .portraitUpsideDown:
            satisfied = mask.contains(.portrait)
        case .landscapeLeft, .landscapeRight:
            satisfied = mask.contains(.landscape)
        default:
            satisfied = true
        }
        if !satisfied { request(mask) }
    }
}

// MARK: - AVPlayerLayer

/// `AVPlayerLayer` 的 SwiftUI 包装（自绘，不用 AVPlayerViewController）
@MainActor
struct PlayerLayerView: UIViewRepresentable {

    let player: AVPlayer?
    let pip: PlayerPiPController
    /// true = 填充（resizeAspectFill），false = 适应（resizeAspect）
    let fill: Bool

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.backgroundColor = .black
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.setPlayer(player, videoGravity: fill ? .resizeAspectFill : .resizeAspect)
        // 小窗要拿这个 AVPlayerLayer 建 AVPictureInPictureController
        pip.attach(layer: uiView.playerLayer)
    }
}

/// 承载 AVPlayerLayer 的 UIView
final class PlayerContainerView: UIView {

    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    var player: AVPlayer? {
        get { playerLayer.player }
        set { setPlayer(newValue, videoGravity: playerLayer.videoGravity) }
    }

    func setPlayer(_ player: AVPlayer?, videoGravity: AVLayerVideoGravity) {
        if playerLayer.player !== player {
            playerLayer.player = player
        }
        // 赋值同一个值是幂等的，不做等值比较，避免不同 SDK 上 AVLayerVideoGravity 的可比较性差异
        playerLayer.videoGravity = videoGravity
    }
}

// MARK: - 手动小窗（画中画）

/// 手动进入 / 退出小窗的控制器。
///
/// 用系统公开 API `AVPictureInPictureController(playerLayer:)` + 我们自己的 `AVPlayerLayer`
/// （不是 `AVPlayerViewController`）手动进入 / 退出。iOS 的硬性前提：
///  - `AVAudioSession` 是 `.playback`（`PlayerViewModel.play()` 已设）；
///  - `Info.plist` 的 `UIBackgroundModes` 含 `audio`（工程已有）；
///  - `AVPictureInPictureController.isPictureInPictureSupported()` 为 true；
///  - `playerLayer.player` 有可播内容、`controller.isPictureInPicturePossible == true`。
///
/// 任何一条不满足都**不伪造**：`start()` 会返回一句给用户看的原因，UI 直接提示。
/// 模拟器 / 不支持 PiP 的设备上按钮会变灰，点了只提示。
@MainActor
final class PlayerPiPController: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {

    /// 小窗是否正在显示
    @Published private(set) var isActive = false
    /// 设备是否支持小窗
    @Published private(set) var isSupported = AVPictureInPictureController.isPictureInPictureSupported()
    /// 当前是否"可以立刻进入小窗"（由 `isPictureInPicturePossible` KVO 维护）
    @Published private(set) var isPossible = false
    /// 一次性的提示文案（启动失败等），UI 消费后调用 `clearMessage()`
    @Published private(set) var message: String?

    private var controller: AVPictureInPictureController?
    private weak var playerLayer: AVPlayerLayer?
    private var possibleObservation: NSKeyValueObservation?

    override init() {
        super.init()
    }

    /// `PlayerLayerView.updateUIView` 每次都会调这里（便宜、幂等）。
    func attach(layer: AVPlayerLayer) {
        let supported = AVPictureInPictureController.isPictureInPictureSupported()
        if isSupported != supported { isSupported = supported }
        guard supported else { return }
        // 小窗进行中不要重建 controller（会把系统的小窗打断）
        if isActive {
            if playerLayer !== layer { playerLayer = layer }
            return
        }
        if playerLayer === layer && controller != nil { return }
        if playerLayer !== layer {
            playerLayer = layer
            rebuildController()
        } else if controller == nil {
            // 上一次尝试时 player 还没就绪：现在再试一次
            rebuildController()
        }
    }

    private func rebuildController() {
        possibleObservation = nil
        controller?.delegate = nil
        controller = nil
        if isPossible { isPossible = false }
        guard let layer = playerLayer, layer.player != nil else { return }
        // NOTE: 在不同 SDK 上 `AVPictureInPictureController(playerLayer:)` 的可空性写法不完全一致，
        // 这里显式落到 Optional 再解包，两种签名都能编译；返回 nil 表示 layer 还没准备好。
        let created: AVPictureInPictureController? = AVPictureInPictureController(playerLayer: layer)
        guard let newController = created else { return }
        newController.delegate = self
        newController.canStartPictureInPictureAutomaticallyFromInline = false
        controller = newController
        possibleObservation = newController.observe(\.isPictureInPicturePossible, options: [.initial, .new]) {
            [weak self] observed, _ in
            let possible = observed.isPictureInPicturePossible
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isPossible != possible { self.isPossible = possible }
            }
        }
    }

    /// 请求进入小窗。返回 nil 表示请求已发出；否则返回给用户看的原因。
    func start() -> String? {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            return "此设备不支持小窗播放"
        }
        if isActive { return nil }
        guard let controller = controller else {
            return "小窗尚未就绪，请稍后再试"
        }
        guard controller.isPictureInPicturePossible else {
            return "当前无法进入小窗（视频还没就绪）"
        }
        controller.startPictureInPicture()
        return nil
    }

    /// 请求退出小窗（没有小窗时什么也不做）
    func stop() {
        guard let controller = controller, controller.isPictureInPictureActive else { return }
        controller.stopPictureInPicture()
    }

    /// 退出播放页：先停小窗，再断开 controller，避免它继续持有即将释放的 playerLayer
    func teardown() {
        stop()
        possibleObservation = nil
        controller?.delegate = nil
        controller = nil
        playerLayer = nil
        if isPossible { isPossible = false }
        if isActive { isActive = false }
    }

    func clearMessage() {
        if message != nil { message = nil }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        if !isActive { isActive = true }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        if !isActive { isActive = true }
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                   failedToStartPictureInPictureWithError error: Error) {
        if isActive { isActive = false }
        message = "小窗启动失败：\(error.localizedDescription)"
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        // 等 didStop 再把状态置回 false
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        if isActive { isActive = false }
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        // 播放页本身就是要恢复的界面（没有别的窗口），直接告诉系统恢复完成
        completionHandler(true)
    }
}
