import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

/// 播放器手势的**纯逻辑**（无 UI 依赖，可单测）。
///
/// 直译自安卓版 `ui/player/GestureMath.kt`。
/// 关键（安卓端踩过的坑）：
///  - 快进/快退必须用**累计位移**，不是每帧增量
///  - 亮度/音量必须用**起始值 + 累计位移/屏高**
public enum GestureMath {

    /// 整屏宽 = 90 秒（对齐安卓版 SEEK_SECONDS_PER_SCREEN）
    public static let seekSecondsPerScreen: Double = 90

    /// 超过这个距离才算拖动（避免误判成点击）
    public static let touchSlop: Double = 18

    public enum DragMode { case none, seek, brightness, volume }

    /// 由位移判断拖动方向
    public static func resolveMode(totalDx: Double, totalDy: Double,
                                   startX: Double, screenWidth: Double) -> DragMode {
        if abs(totalDx) <= touchSlop && abs(totalDy) <= touchSlop { return .none }
        if abs(totalDx) > abs(totalDy) { return .seek }
        return startX < screenWidth / 2 ? .brightness : .volume
    }

    /// 快进/快退的目标位置（用累计位移）
    public static func seekTargetMs(basePositionMs: Int64, totalDx: Double,
                                    screenWidth: Double) -> Int64 {
        guard screenWidth > 0 else { return basePositionMs }
        let msPerPx = seekSecondsPerScreen * 1000 / screenWidth
        let offsetMs = Int64((totalDx * msPerPx).rounded())
        return max(0, basePositionMs + offsetMs)
    }

    /// 快进/快退的提示秒数
    public static func seekFeedbackSeconds(totalDx: Double, screenWidth: Double) -> Int {
        guard screenWidth > 0 else { return 0 }
        let msPerPx = seekSecondsPerScreen * 1000 / screenWidth
        return Int((totalDx * msPerPx / 1000).rounded())
    }

    /// 亮度：起始值 + 累计纵向位移/屏高（向下拖变暗）
    public static func brightness(startValue: Double, totalDy: Double, screenHeight: Double) -> Double {
        guard screenHeight > 0 else { return startValue }
        return min(max(startValue - totalDy / screenHeight, 0.01), 1)
    }

    /// 音量：起始值 + 累计纵向位移/屏高
    public static func volume(startValue: Double, totalDy: Double, screenHeight: Double) -> Double {
        guard screenHeight > 0 else { return startValue }
        return min(max(startValue - totalDy / screenHeight, 0), 1)
    }

    /// 双击分区：最左 1/4 快退、最右 1/4 快进、中间 1/2 播放/暂停
    /// 边缘宽度最多 360pt（对齐安卓版的 dp 限制）
    public enum TapAction { case seekBack, seekForward, playPause }

    public static func tapAction(x: Double, screenWidth: Double) -> TapAction {
        let edge = min(screenWidth / 4, 360)
        if x < edge { return .seekBack }
        if x > screenWidth - edge { return .seekForward }
        return .playPause
    }
}

/// 倍速选项（对齐安卓版：0.5 / 0.75 / 1 / 1.25 / 1.5 / 2 / 3）
public let PlaybackSpeeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

/// 视频播放页。
///
/// **手势全部自绘**，不用 `AVPlayerViewController`：
/// `AVPlayerViewController` 自带单击/双击/上下滑(亮度/音量)手势，会和我们要的
/// "左右滑快进 + 双击分区 ±10s + 长按 2x" **直接冲突**（两个手势识别器同时存在时，
/// 系统的会先吞掉事件）。所以用 `AVPlayerLayer`（UIViewRepresentable）+ 自定义 overlay。
@MainActor
public struct PlayerView: View {

    let url: String
    let title: String
    let author: String
    let date: String

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var model: PlayerViewModel

    // ---- 手势状态 ----
    @State private var dragMode: GestureMath.DragMode = .none
    @State private var startBrightness: Double = -1
    @State private var startVolume: Double = -1
    @State private var basePositionMs: Int64 = 0
    @State private var lastTapTime: Date = .distantPast
    @State private var lastTapAction: GestureMath.TapAction = .playPause
    @State private var pendingSingleTap: Task<Void, Never>?
    @State private var showControls = true
    @State private var showSpeedMenu = false
    @State private var longPressFired = false
    @State private var hideTask: Task<Void, Never>?

    public init(url: String, title: String, author: String = "", date: String = "") {
        self.url = url
        self.title = title
        self.author = author
        self.date = date
        _model = StateObject(wrappedValue: PlayerViewModel(url: url))
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // ---- 视频画面 ----
            PlayerLayerView(player: model.player)
                .ignoresSafeArea()

            // ---- 手势层 ----
            Color.clear
                .contentShape(Rectangle())
                .gesture(dragGesture)
                .simultaneousGesture(magnifyGesture)
                .onTapGesture(count: 2, coordinateSpace: .local) { location in
                    lastTapX = Double(location.x)
                    handleDoubleTap()
                }
                .onTapGesture { handleSingleTap() }

            // ---- 快进/快退反馈 ----
            if let fb = model.seekFeedback {
                Text(fb >= 0 ? "+\(fb)s" : "\(fb)s")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.55)))
            }

            // ---- 长按 2x 提示 ----
            if model.longPress2x {
                Text("2x").font(.system(size: 28, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.5)))
            }

            // ---- 亮度 / 音量 指示 ----
            if let ind = model.indicator {
                VStack(spacing: 6) {
                    Text(ind.label).font(.caption).foregroundStyle(.white)
                    GeometryReader { geo in
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.25))
                            RoundedRectangle(cornerRadius: 3).fill(Color.white)
                                .frame(height: geo.size.height * ind.value)
                        }
                        .frame(width: 6)
                    }
                    .frame(height: 120)
                    Text("\(Int(ind.value * 100))%").font(.caption).foregroundStyle(.white)
                }
                .padding(.horizontal, 10).padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.55)))
                .frame(maxWidth: .infinity, alignment: ind.label == "亮度" ? .leading : .trailing)
                .padding(.horizontal, 44)
            }

            // ---- 缓冲 ----
            if model.isBuffering {
                ProgressView().tint(.white)
            }

            // ---- 错误 ----
            if let err = model.errorMessage {
                VStack(spacing: 8) {
                    Text("播放失败").font(.headline).foregroundStyle(.white)
                    Text(err).font(.caption).foregroundStyle(.gray)
                }
                .padding(24)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.8)))
            }

            // ---- 控制栏 ----
            if showControls {
                VStack {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .task {
            model.attach(settings: settings)
            await model.play()
        }
        .onDisappear {
            // 离开播放页：先复位长按 2x，再停播 + 释放播放器（Bug 2 / Bug 3）
            longPressFired = false
            model.setLongPress2x(false)
            model.persistNow()
            model.teardown()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.persistNow() }
        }
    }

    // MARK: - 控制栏

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.title3).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title.isEmpty ? "播放" : title)
                    .font(.subheadline).foregroundStyle(.white).lineLimit(1)
                if !author.isEmpty {
                    Text("\(author) · \(date)").font(.caption).foregroundStyle(.gray).lineLimit(1)
                }
            }
            Spacer()
            Menu {
                ForEach(PlaybackSpeeds, id: \.self) { s in
                    Button {
                        model.setSpeed(s)
                    } label: {
                        if abs(s - model.speed) < 0.001 {
                            Label("\(s)x", systemImage: "checkmark")
                        } else {
                            Text("\(s)x")
                        }
                    }
                }
            } label: {
                Text("\(model.speed)x")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.15)))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.black.opacity(0.45))
    }

    private var bottomBar: some View {
        VStack(spacing: 4) {
            if model.durationMs > 0 {
                Slider(value: Binding(
                    get: { Double(model.positionMs) },
                    set: { model.seek(toMs: Int64($0)) }
                ), in: 0...Double(model.durationMs))
            }
            HStack {
                Text(formatTime(model.positionMs)).font(.caption).foregroundStyle(.white)
                Spacer()
                Button {
                    model.togglePlayPause()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title).foregroundStyle(.white)
                }
                Spacer()
                Text(formatTime(model.durationMs)).font(.caption).foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.black.opacity(0.45))
    }

    // MARK: - 手势

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                // 长按 2x 生效时不要再触发快进/亮度/音量（对齐安卓版 GestureLayer）
                if dragMode == .none && !longPressFired {
                    let w = UIScreen.main.bounds.width
                    let h = UIScreen.main.bounds.height
                    dragMode = GestureMath.resolveMode(totalDx: value.translation.width,
                                                      totalDy: value.translation.height,
                                                      startX: value.startLocation.x,
                                                      screenWidth: w)
                    switch dragMode {
                    case .seek:
                        // 用**实时**位置做基准，否则基准是陈旧的
                        basePositionMs = model.positionMs
                        model.setSeekFeedback(0)
                    case .brightness:
                        startBrightness = currentBrightness()
                    case .volume:
                        startVolume = model.currentVolume()
                    case .none:
                        break
                    }
                }
                let w = UIScreen.main.bounds.width
                let h = UIScreen.main.bounds.height
                switch dragMode {
                case .seek:
                    let target = GestureMath.seekTargetMs(basePositionMs: basePositionMs,
                                                         totalDx: value.translation.width,
                                                         screenWidth: w)
                    model.seek(toMs: target)
                    model.setSeekFeedback(GestureMath.seekFeedbackSeconds(
                        totalDx: value.translation.width, screenWidth: w))
                case .brightness:
                    let v = GestureMath.brightness(startValue: startBrightness < 0 ? 0.5 : startBrightness,
                                                   totalDy: value.translation.height, screenHeight: h)
                    startBrightness = v
                    setBrightness(v)
                    model.setIndicator(label: "亮度", value: v)
                case .volume:
                    let v = GestureMath.volume(startValue: startVolume < 0 ? 0.5 : startVolume,
                                               totalDy: value.translation.height, screenHeight: h)
                    startVolume = v
                    model.setVolume(v)
                    model.setIndicator(label: "音量", value: v)
                case .none:
                    break
                }
            }
            .onEnded { value in
                switch dragMode {
                case .seek:
                    model.setSeekFeedback(nil)
                case .brightness, .volume:
                    model.setIndicator(nil)
                case .none:
                    break
                }
                dragMode = .none
            }
    }

    /// 长按 2x：**按住时 2x，松手立刻恢复 1x 并隐藏提示**。
    ///
    /// ## 旧实现为什么坏
    ///
    /// ```swift
    /// LongPressGesture(minimumDuration: 0.35).onEnded { ... setLongPress2x(true) }
    /// ```
    ///
    /// `LongPressGesture.onEnded` 是在"长按判定成立"那一刻（0.35 秒后**手指还没松开**）
    /// 触发的，**它感知不到松手**。于是 2x 一开就永远关不掉，
    /// "2x" 提示也一直挂在那儿 —— 用户报告的 bug 3。
    ///
    /// ## 现在怎么做
    ///
    /// 用 `LongPressGesture.sequenced(before: DragGesture(minimumDistance: 0))`：
    ///  - `.first(true)`  = 长按判定成立（此时开始 2x）
    ///  - `.second(true, _)` = 手指还按着（持续 2x）
    ///  - `.onEnded` = **手指抬起**（整个序列结束）→ 恢复 1x + 隐藏提示
    ///
    /// 整个序列在手指抬起时结束，所以 `onEnded` 拿到的就是"松手"信号。
    private var magnifyGesture: some Gesture {
        LongPressGesture(minimumDuration: PlaybackSpeedMachine.longPressMinimumDuration)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                switch value {
                case .first(true):
                    // 长按成立
                    if !longPressFired {
                        longPressFired = true
                        model.setLongPress2x(true)
                    }
                case .second(true, _):
                    // 手指仍按着（保持 2x）
                    if !longPressFired {
                        longPressFired = true
                        model.setLongPress2x(true)
                    }
                default:
                    break
                }
            }
            .onEnded { _ in
                // 手指抬起 / 手势被打断 → 恢复 1x + 隐藏 "2x" 提示
                longPressFired = false
                model.setLongPress2x(false)
            }
    }

    private func handleDoubleTap() {
        pendingSingleTap?.cancel()
        pendingSingleTap = nil
        let action = GestureMath.tapAction(x: lastTapX, screenWidth: UIScreen.main.bounds.width)
        switch action {
        case .seekBack:
            model.seekBy(-10)
            model.setSeekFeedback(-10)
            scheduleClearFeedback()
        case .seekForward:
            model.seekBy(10)
            model.setSeekFeedback(10)
            scheduleClearFeedback()
        case .playPause:
            model.togglePlayPause()
        }
    }

    private func handleSingleTap() {
        // 双击判定靠"两次 tap 的时间间隔 + 区域"；这里单击延迟 280ms 确认
        pendingSingleTap?.cancel()
        pendingSingleTap = Task {
            try? await Task.sleep(nanoseconds: 280_000_000)
            if !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                scheduleHideControls()
            }
        }
    }

    private func scheduleHideControls() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && model.isPlaying {
                withAnimation(.easeInOut(duration: 0.2)) { showControls = false }
            }
        }
    }

    private func scheduleClearFeedback() {
        Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            model.setSeekFeedback(nil)
        }
    }

    // MARK: - 亮度 / 音量

    private func currentBrightness() -> Double {
        Double(UIScreen.main.brightness)
    }

    private func setBrightness(_ v: Double) {
        UIScreen.main.brightness = CGFloat(min(max(v, 0.01), 1))
    }

    private func formatTime(_ ms: Int64) -> String {
        if ms <= 0 { return "00:00" }
        let total = Int(ms / 1000)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    /// 最近一次点击的横坐标（双击分区用）
    @State private var lastTapX: Double = 0
}

/// `AVPlayerLayer` 的 SwiftUI 包装（自绘，不用 AVPlayerViewController）
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer?

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.backgroundColor = .black
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.player = player
    }
}

/// 承载 AVPlayerLayer 的 UIView
final class PlayerContainerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    var player: AVPlayer? {
        get { playerLayer.player }
        set {
            playerLayer.player = newValue
            playerLayer.videoGravity = .resizeAspect
        }
    }
}
