import SwiftUI
import UIKit

/// 图片查看器：全屏黑底 + 横向滑动翻页 + 双指缩放 / 单指拖动 / 双击 1x↔2.5x + 收藏当前图。
///
/// 对应安卓版 `ui/post/ImageViewer.kt` + `ImageZoomMath.kt` + `ImagePagerMath.kt`。
///
/// 手势规则（1.1.0 重做，避免 1.0.1 的"双击和单指抢手势"问题）：
///  - **未放大**（scale ≈ 1）：横向拖动 = 翻页预览，松手超过阈值才切图，到头/到尾不越界；
///  - **已放大**（scale > 1.02）：拖动只平移图片，绝不翻页；平移量被夹在"图片超出视口的一半"以内；
///  - 双击：1x ↔ 2.5x；单击：显隐顶部/底部栏；
///  - 捏合与拖动同时生效（可以边捏边拖）：捏合进行中的倍率用 `@GestureState` 承接，
///    手势被系统取消时自动回落，不会把状态卡在"缩放中"；
///  - 所有手势只挂在图片层上，**顶栏关闭/收藏、左右箭头按钮在它上层**，不会被手势吞掉。
///
/// 切页：立刻重置缩放/平移，并用 `RemoteImageLoader` 顺序预取相邻各一张
/// （无痕模式不预取、不写内存缓存，也不走系统 URL 缓存）。
///
/// 1.3.0（P0 坏图退出）：
///  - 关闭 / 页码·缩放 / 收藏 / 上一张 / 下一张 放进**独立于 `showChrome` 的常驻层**
///    （`persistentControls`）：加载中、加载失败（坏图）、加载成功三种状态下都能关闭 / 翻页；
///    单击只是把它的视觉淡下去，不会卸载 —— 1.1.1 里整条 chrome 跟着 `showChrome` 消失，
///    滑到坏图后既关不掉也翻不了页；
///  - 相邻图预取与当前图**并行**启动，不依赖当前图是否成功（坏图也能把下一张提前拉好）；
///  - 自带 `PrivacyShieldOverlay`（fullScreenCover 盖不到根视图的遮罩）；
///  - 解码用 ImageIO 按查看器上限降采样（2048px），不再整图解码。
@MainActor
public struct ImageViewerView: View {

    let images: [String]
    let title: String

    @State private var index: Int
    /// 停手后的缩放倍率（捏合结束 / 双击 / 切页时写入）
    @State private var committedScale: CGFloat = 1
    /// 停手后的平移量（放大后拖动）
    @State private var committedOffset: CGSize = .zero
    @State private var showChrome: Bool = true

    /// 捏合手势的实时倍率（手势结束/取消都会自动回到 1）
    @GestureState private var pinchMagnification: CGFloat = 1
    /// 拖动位移（手势结束/取消都会自动回到 .zero）
    @GestureState private var dragTranslation: CGSize = .zero

    @StateObject private var loader = RemoteImageLoader()
    @ObservedObject private var library = LibraryStore.shared
    @Environment(\.dismiss) private var dismiss

    /// - Parameters:
    ///   - images: 图片直链数组（已清洗成绝对 URL）
    ///   - startIndex: 从第几张开始（越界会被夹到合法范围）
    ///   - title: 收藏到"图片收藏"时用的标题
    public init(images: [String], startIndex: Int = 0, title: String = "图片") {
        self.images = images
        self.title = title
        let safe = images.isEmpty ? 0 : min(max(startIndex, 0), images.count - 1)
        _index = State(initialValue: safe)
    }

    // MARK: - 派生值

    private var currentURL: String {
        images.indices.contains(index) ? images[index] : ""
    }

    /// 当前显示用的倍率 = 停手倍率 × 捏合实时倍率（夹在 1...6）
    private var liveScale: CGFloat {
        let value = ReaderMath.magnifiedScale(committed: Double(committedScale),
                                              magnification: Double(pinchMagnification))
        return CGFloat(value)
    }

    private var isPinching: Bool {
        abs(pinchMagnification - 1) > 0.0001
    }

    private var zoomed: Bool {
        liveScale > CGFloat(ReaderMath.zoomedThreshold)
    }

    private var canGoPrev: Bool { ReaderMath.pagerStep(index: index, delta: -1, count: images.count) != nil }
    private var canGoNext: Bool { ReaderMath.pagerStep(index: index, delta: 1, count: images.count) != nil }
    private var isCurrentSaved: Bool {
        let url = currentURL
        return url.isEmpty ? false : library.isMediaSaved(url)
    }

    // MARK: - Body

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if images.isEmpty {
                emptyState
            } else {
                GeometryReader { geo in
                    imageStage(container: geo.size)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            }

            // 1.3.0（P0 坏图退出）：控制层**独立于 `showChrome`**，永远挂载、永远可点。
            // 加载中 / 失败 / 成功都能关闭、翻页、收藏；单击只是把它的视觉"淡下去"，不卸载视图，
            // 所以滑到坏图后依然能关掉或跳到下一张（1.1.1 里整条 chrome 跟着 showChrome 一起没了）。
            persistentControls

            // 纯装饰（顶部渐变 + 底部提示文字）：随 showChrome 显隐，不接收点击
            if showChrome {
                infoChrome
            }
        }
        .statusBarHidden(true)
        .task(id: index) {
            await loadCurrent()
        }
        .onDisappear {
            loader.reset()
        }
        // 1.3.0：全屏图片查看器自带一层后台遮罩（根视图的 overlay 盖不到 fullScreenCover）
        .overlay { PrivacyShieldOverlay() }
    }

    // MARK: - 图片层

    @ViewBuilder
    private func imageStage(container: CGSize) -> some View {
        let fitted = fittedSize(for: loader.image, container: container)

        ZStack {
            if let image = loader.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: container.width, height: container.height)
                    .scaleEffect(liveScale)
                    .offset(displayedOffset(container: container, fitted: fitted))
                    .accessibilityLabel("第 \(index + 1) 张图片")
            } else if loader.failed {
                failureState
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            }
        }
        .frame(width: container.width, height: container.height)
        .overlay {
            // 手势层：只在图片已显示时挂载，这样失败重试按钮 / 加载态不会被手势抢走
            if loader.image != nil {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(tapGestures(container: container, fitted: fitted))
                    .simultaneousGesture(zoomGesture(container: container, fitted: fitted))
                    .simultaneousGesture(dragGesture(container: container, fitted: fitted))
            }
        }
    }

    private var failureState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo")
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(.white.opacity(0.6))
            Text("图片加载失败")
                .foregroundStyle(.white)
            Button {
                Task { await loadCurrent(force: true) }
            } label: {
                Label("重试", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle")
                .font(.system(size: 34))
                .foregroundStyle(.white.opacity(0.6))
            Text("没有可查看的图片")
                .foregroundStyle(.white)
        }
    }

    // MARK: - 常驻控制层 / 装饰层

    /// 控制层：**始终挂载**（不随 `showChrome` 卸载），只在视觉上淡一点。
    ///
    /// 关闭 / 页码·缩放 / 收藏 / 上一张 / 下一张 全在这里 ——
    /// 加载中、失败（坏图）、成功三种状态下都点得到。
    private var persistentControls: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 0)
            if images.count > 1 {
                arrowRow
            }
        }
        .padding(.bottom, 6)
    }

    /// 纯装饰：底部手势提示（`allowsHitTesting(false)`，不挡控制层和重试按钮）。
    /// 顶部渐变已经挂在常驻的 `topBar` 上，这里不再重复一层。
    private var infoChrome: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if !images.isEmpty {
                Text(hintText)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    // 有箭头时让开箭头那一行
                    .padding(.bottom, images.count > 1 ? 62 : 12)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 控制按钮的圆底：工具栏淡出时仍留半透明底，黑底/黑图上也能看清、点到
    private var controlFill: Color {
        Color.black.opacity(showChrome ? 0.45 : 0.3)
    }

    private var hintText: String {
        if images.count > 1 {
            return "左右滑动或点箭头切换 · 双指缩放 · 双击放大/还原 · 单击显隐工具栏"
        }
        return "双指缩放 · 双击放大/还原 · 单击显隐工具栏"
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(controlFill))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")

            Spacer(minLength: 0)

            VStack(spacing: 2) {
                Text(images.isEmpty ? "0 / 0" : "\(index + 1) / \(images.count)")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                Text("\(ReaderMath.zoomPercent(Double(liveScale)))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule().fill(controlFill))

            Spacer(minLength: 0)

            Button {
                toggleFavorite()
            } label: {
                Image(systemName: isCurrentSaved ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isCurrentSaved ? Color.accentColor : Color.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(controlFill))
            }
            .buttonStyle(.plain)
            .disabled(currentURL.isEmpty)
            .accessibilityLabel(isCurrentSaved ? "取消收藏图片" : "收藏图片")
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.6), Color.black.opacity(0.0)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    private var arrowRow: some View {
        HStack {
            arrowButton(systemName: "chevron.left", label: "上一张", enabled: canGoPrev) {
                step(-1)
            }
            Spacer(minLength: 0)
            arrowButton(systemName: "chevron.right", label: "下一张", enabled: canGoNext) {
                step(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    private func arrowButton(systemName: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Circle().fill(controlFill))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? (showChrome ? 1 : 0.85) : 0.3)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    // MARK: - 手势

    private func tapGestures(container: CGSize, fitted: ReaderMath.ReaderSize) -> some Gesture {
        let doubleTap = TapGesture(count: 2).onEnded { _ in
            toggleDoubleTapZoom(container: container, fitted: fitted)
        }
        let singleTap = TapGesture(count: 1).onEnded { _ in
            withAnimation(.easeInOut(duration: 0.18)) { showChrome.toggle() }
        }
        // 双击优先：单击会等双击判定失败后才触发，二者不会互相吞掉
        return doubleTap.exclusively(before: singleTap)
    }

    private func zoomGesture(container: CGSize, fitted: ReaderMath.ReaderSize) -> some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.01)
            .updating($pinchMagnification) { value, state, _ in
                state = value.magnification
            }
            .onEnded { value in
                let next = ReaderMath.magnifiedScale(committed: Double(committedScale),
                                                     magnification: Double(value.magnification))
                settleZoom(CGFloat(next), container: container, fitted: fitted)
            }
    }

    private func dragGesture(container: CGSize, fitted: ReaderMath.ReaderSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragTranslation) { value, state, _ in
                state = value.translation
            }
            .onEnded { value in
                handleDragEnd(value.translation, container: container, fitted: fitted)
            }
    }

    // MARK: - 手势逻辑

    /// 当前应该显示的平移量：放大 → 平移（夹取）；未放大 → 横向翻页预览
    private func displayedOffset(container: CGSize, fitted: ReaderMath.ReaderSize) -> CGSize {
        if zoomed {
            let raw = ReaderMath.clampedOffset(x: Double(committedOffset.width + dragTranslation.width),
                                               y: Double(committedOffset.height + dragTranslation.height),
                                               scale: Double(liveScale),
                                               contentWidth: fitted.width,
                                               contentHeight: fitted.height,
                                               viewportWidth: Double(container.width),
                                               viewportHeight: Double(container.height))
            return CGSize(width: CGFloat(raw.x), height: CGFloat(raw.y))
        }
        // 未放大：只有横向位移，且捏合过程中不跟手
        let preview = ReaderMath.pageDragPreview(translationX: Double(dragTranslation.width),
                                                 index: index,
                                                 count: images.count,
                                                 zoomed: isPinching)
        return CGSize(width: CGFloat(preview), height: 0)
    }

    private func handleDragEnd(_ translation: CGSize, container: CGSize, fitted: ReaderMath.ReaderSize) {
        if zoomed || isPinching {
            // 放大状态：只平移，不翻页
            let clamped = ReaderMath.clampedOffset(x: Double(committedOffset.width + translation.width),
                                                   y: Double(committedOffset.height + translation.height),
                                                   scale: Double(liveScale),
                                                   contentWidth: fitted.width,
                                                   contentHeight: fitted.height,
                                                   viewportWidth: Double(container.width),
                                                   viewportHeight: Double(container.height))
            committedOffset = CGSize(width: CGFloat(clamped.x), height: CGFloat(clamped.y))
            return
        }
        // 未放大：横向滑够距离才翻页（到头/到尾不越界）
        let delta = ReaderMath.pageFlipTarget(translationX: Double(translation.width),
                                              scale: Double(liveScale),
                                              index: index,
                                              count: images.count)
        if delta != 0 {
            step(delta)
        }
    }

    /// 捏合结束：落到停手倍率并夹取偏移
    private func settleZoom(_ next: CGFloat, container: CGSize, fitted: ReaderMath.ReaderSize) {
        let target = CGFloat(ReaderMath.clampScale(Double(next)))
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            if target <= CGFloat(ReaderMath.zoomedThreshold) {
                committedScale = 1
                committedOffset = .zero
            } else {
                committedScale = target
                let clamped = ReaderMath.clampedOffset(x: Double(committedOffset.width),
                                                       y: Double(committedOffset.height),
                                                       scale: Double(target),
                                                       contentWidth: fitted.width,
                                                       contentHeight: fitted.height,
                                                       viewportWidth: Double(container.width),
                                                       viewportHeight: Double(container.height))
                committedOffset = CGSize(width: CGFloat(clamped.x), height: CGFloat(clamped.y))
            }
        }
    }

    /// 双击：1x ↔ 2.5x
    private func toggleDoubleTapZoom(container: CGSize, fitted: ReaderMath.ReaderSize) {
        let target = CGFloat(ReaderMath.doubleTapScale(current: Double(committedScale)))
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            committedScale = target
            if target <= 1 {
                committedOffset = .zero
            } else {
                let clamped = ReaderMath.clampedOffset(x: Double(committedOffset.width),
                                                       y: Double(committedOffset.height),
                                                       scale: Double(target),
                                                       contentWidth: fitted.width,
                                                       contentHeight: fitted.height,
                                                       viewportWidth: Double(container.width),
                                                       viewportHeight: Double(container.height))
                committedOffset = CGSize(width: CGFloat(clamped.x), height: CGFloat(clamped.y))
            }
        }
    }

    // MARK: - 切页 / 加载 / 收藏

    private func step(_ delta: Int) {
        guard let next = ReaderMath.pagerStep(index: index, delta: delta, count: images.count) else { return }
        resetZoom()
        index = next
    }

    private func resetZoom() {
        committedScale = 1
        committedOffset = .zero
    }

    private func fittedSize(for image: UIImage?, container: CGSize) -> ReaderMath.ReaderSize {
        guard let image, image.size.width > 0, image.size.height > 0 else {
            return ReaderMath.ReaderSize(width: 0, height: 0)
        }
        return ReaderMath.fittedSize(imageWidth: Double(image.size.width),
                                     imageHeight: Double(image.size.height),
                                     containerWidth: Double(container.width),
                                     containerHeight: Double(container.height))
    }

    /// 加载当前图，然后**顺序**预取相邻各一张（无痕模式整段跳过）
    ///
    /// 1.3.0：预取与当前图**并行**启动（`async let`），不再等当前图加载成功 ——
    /// 坏图 / 超时图也能立刻把相邻图提前拉好，用户滑过去就是现成的。
    /// 两者都在 `.task(id: index)` 的子任务里，切页 / 关闭时一起取消。
    private func loadCurrent(force: Bool = false) async {
        guard images.indices.contains(index) else { return }
        if force {
            loader.reset()
        }
        resetZoom()
        let url = images[index]
        // 无痕：不预取相邻图（直接读单例，避免调用方忘记注入环境对象时崩溃）
        let hidden = AppSettings.shared.incognito
        var neighbors: [String] = []
        if !hidden {
            if images.indices.contains(index + 1) { neighbors.append(images[index + 1]) }
            if images.indices.contains(index - 1) { neighbors.append(images[index - 1]) }
        }
        let maxPixel = RemoteImageLoader.viewerMaxPixel
        if neighbors.isEmpty {
            await loader.load(url, maxPixel: maxPixel)
        } else {
            async let prefetched: Void = RemoteImageLoader.prefetch(neighbors,
                                                                   incognito: hidden,
                                                                   maxPixel: maxPixel)
            await loader.load(url, maxPixel: maxPixel)
            await prefetched
        }
    }

    private func toggleFavorite() {
        let url = currentURL
        guard !url.isEmpty else { return }
        library.toggleMedia(url: url, title: title, isVideo: false)
    }
}
