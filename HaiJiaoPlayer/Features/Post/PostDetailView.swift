import SwiftUI

/// 帖子详情页：标题 / 日期作者 / 图片视频数量 / 按 `blocks` 顺序混排的正文 +
/// 阅读排版（字号·行距·纸张）/ 阅读位置记忆 / 收藏 / 视频目录 / 上一篇·下一篇。
///
/// 对应安卓版 `ui/post/PostDetailScreen.kt`（1.1.1 阅读模式）。
///
/// 关键点：
///  - **必须按 `blocks` 的顺序渲染**：网页里 `p` / `h2` / `img` / `video` 是混排的，
///    顺序本身就是内容；图片和视频都夹在正文里原位显示。
///  - 排版三件套直接读 `AppSettings.readerSize / readerSpacing / readerPaper`，
///    在设置弹窗里拖动立刻生效（不需要重建视图）。
///  - 阅读位置：每块挂 `.id(index)` + `GeometryReader` 上报在滚动视口里的 frame，
///    用 `ReaderMath.visibleReadingBlock` 选出"屏幕中心所在块"，
///    防抖 0.65s 写进 `LibraryStore.saveReadingPosition`；再次进入时用
///    `ScrollViewReader.scrollTo(block, anchor: .center)` 还原。无痕模式下 LibraryStore 自己不落盘。
///  - `sequence` 是"当前列表顺序"（首页筛选 / 作者页 / 收藏 / 历史都传入），
///    底部据此显示上一篇 / 下一篇；传空数组就不显示切换（旧调用 `PostDetailView(post:)` 兼容）。
@MainActor
public struct PostDetailView: View {

    /// 上一篇 / 下一篇的顺序来源；空数组 = 不显示切换
    let sequence: [Post]

    @State private var currentPost: Post
    @StateObject private var model = PostDetailViewModel()
    @ObservedObject private var library = LibraryStore.shared

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    @State private var viewerIndex: Int? = nil
    @State private var showReaderSettings = false

    /// 屏幕中心所在块（阅读位置）
    @State private var visibleBlock: Int = 0
    @State private var visibleOffset: Double = 0
    /// 滚动视口高度（ScrollView 的实际高度，用来算屏幕中心）
    @State private var viewportHeight: CGFloat = 0
    /// 最近一次布局上报的块 frame（普通引用盒子：改它不触发视图刷新）
    @State private var frameStore = BlockFrameStore()
    /// 内容已加载并完成"位置还原"后才允许写阅读位置，避免刚进来把旧位置覆盖成 0
    @State private var positionReady: Bool = false
    /// 正在处理哪一篇（用于识别"切篇"还是"从查看器/播放器返回"）
    @State private var activeKey: String = ""
    /// 还原滚动后短暂忽略布局回调，避免 ScrollView 的中间帧把位置写成 0
    @State private var restoreGuardUntil: Date = .distantPast
    /// 防抖保存任务
    @State private var saveTask: Task<Void, Never>? = nil

    public init(post: Post, sequence: [Post] = []) {
        _currentPost = State(initialValue: post)
        self.sequence = sequence
    }

    // MARK: - 派生值

    private var paper: ReaderPaperMode { ReaderPaperMode.resolve(settings.readerPaper) }
    private var primaryText: Color { paper.primaryText(for: colorScheme) }
    private var secondaryText: Color { paper.secondaryText(for: colorScheme) }
    private var readerSize: CGFloat { CGFloat(ReaderMath.clampFontSize(settings.readerSize)) }
    private var readerLineSpacing: CGFloat {
        CGFloat(ReaderMath.readerLineSpacing(multiplier: settings.readerSpacing, fontSize: settings.readerSize))
    }

    private var isPostSaved: Bool { library.isPostSaved(currentPost) }

    /// 当前帖子在 `sequence` 里的下标（找不到就 nil → 不显示切换）
    private var sequenceIndex: Int? {
        guard sequence.count > 1 else { return nil }
        let key = currentPost.safePostUrl
        if !key.isEmpty, let i = sequence.firstIndex(where: { $0.safePostUrl == key }) { return i }
        let rid = currentPost.id
        if !rid.isEmpty, let i = sequence.firstIndex(where: { $0.id == rid }) { return i }
        return nil
    }

    private var displayTitle: String {
        if let t = model.content?.title, !t.isEmpty { return t }
        return currentPost.title.isEmpty ? "帖子" : currentPost.title
    }

    // MARK: - Body

    public var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Color.clear
                            .frame(height: 1)
                            .id(ReaderAnchor.top)
                        contentColumn(proxy: proxy)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .coordinateSpace(.named(ReaderAnchor.space))
                .background(
                    GeometryReader { scrollGeo in
                        let height = scrollGeo.size.height
                        Color.clear
                            .onAppear { updateViewportHeight(height) }
                            .onChange(of: height) { _, newHeight in
                                updateViewportHeight(newHeight)
                            }
                    }
                )
                .onPreferenceChange(BlockFramesKey.self) { frames in
                    // SwiftUI 新 SDK 把这里标成 @Sendable：显式声明在主线程上处理
                    MainActor.assumeIsolated {
                        frameStore.frames = frames
                        recomputeVisibleBlock(frames)
                    }
                }

                bottomBar(proxy: proxy)
            }
            .background(paper.background(for: colorScheme).ignoresSafeArea())
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    toolbarItems(proxy: proxy)
                }
            }
            .toolbarBackground(paper.background(for: colorScheme), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(paper.isDark(for: colorScheme) ? .dark : .light, for: .navigationBar)
            .navigationTitle(displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .task(id: currentPost.safePostUrl) {
                await loadAndRestore(proxy: proxy)
            }
            .onDisappear {
                flushReadingPosition()
            }
            .sheet(isPresented: $showReaderSettings) {
                ReaderSettingsSheet()
                    .environmentObject(settings)
            }
            .fullScreenCover(item: Binding(
                get: { viewerIndex.map { ImageViewerItem(index: $0) } },
                set: { viewerIndex = $0?.index }
            )) { item in
                if let content = model.content, content.images.indices.contains(item.index) {
                    ImageViewerView(images: content.images,
                                    startIndex: item.index,
                                    title: displayTitle)
                        .environmentObject(settings)
                }
            }
        }
    }

    // MARK: - 工具栏 / 底部栏

    @ViewBuilder
    private func toolbarItems(proxy: ScrollViewProxy) -> some View {
        if let content = model.content, videoEntries(content).count > 1 {
            Menu {
                ForEach(videoEntries(content)) { entry in
                    Button {
                        scrollToBlock(entry.id, proxy: proxy)
                    } label: {
                        Text("视频 \(entry.ordinal) · \(entry.label)")
                    }
                }
            } label: {
                Image(systemName: "list.bullet")
            }
            .accessibilityLabel("视频目录")
        }

        Button {
            library.togglePost(currentPost)
        } label: {
            Image(systemName: isPostSaved ? "bookmark.fill" : "bookmark")
        }
        .accessibilityLabel(isPostSaved ? "取消收藏帖子" : "收藏帖子")

        Button {
            showReaderSettings = true
        } label: {
            Image(systemName: "textformat.size")
        }
        .accessibilityLabel("阅读设置")
    }

    @ViewBuilder
    private func bottomBar(proxy: ScrollViewProxy) -> some View {
        let idx = sequenceIndex
        HStack(spacing: 10) {
            if let idx {
                Button {
                    go(-1, proxy: proxy)
                } label: {
                    Label("上一篇", systemImage: "chevron.left")
                        .labelStyle(.titleAndIcon)
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(ReaderMath.pagerStep(index: idx, delta: -1, count: sequence.count) == nil)
                .accessibilityLabel("上一篇")
            }

            Spacer(minLength: 0)

            Button {
                scrollToTop(proxy: proxy)
            } label: {
                VStack(spacing: 1) {
                    Image(systemName: "arrow.up.to.line")
                        .font(.footnote.weight(.semibold))
                    Text(sequenceIndex.map { "\($0 + 1) / \(sequence.count)" } ?? "回到顶部")
                        .font(.caption2.monospacedDigit())
                }
                .foregroundStyle(secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("回到顶部")

            Spacer(minLength: 0)

            if let idx {
                Button {
                    go(1, proxy: proxy)
                } label: {
                    Label("下一篇", systemImage: "chevron.right")
                        .labelStyle(.titleAndIcon)
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(ReaderMath.pagerStep(index: idx, delta: 1, count: sequence.count) == nil)
                .accessibilityLabel("下一篇")
            }
        }
        .tint(primaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(paper.background(for: colorScheme))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(paper.separator(for: colorScheme))
                .frame(height: 0.5)
        }
    }

    // MARK: - 内容列

    @ViewBuilder
    private func contentColumn(proxy: ScrollViewProxy) -> some View {
        if let content = model.content {
            headerView(content: content)

            if let err = model.errorMessage {
                errorBanner(err, proxy: proxy)
            }

            if content.blocks.isEmpty && content.images.isEmpty && content.videos.isEmpty {
                Text("这篇帖子没有可显示的正文内容。")
                    .font(.system(size: readerSize))
                    .foregroundStyle(secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
            }

            ForEach(content.blocks.indices, id: \.self) { idx in
                blockView(content.blocks[idx], content: content, index: idx)
                    .id(idx)
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: BlockFramesKey.self,
                                value: [idx: geo.frame(in: .named(ReaderAnchor.space))]
                            )
                        }
                    )
            }
        } else if model.loading {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载帖子内容…")
                    .font(.footnote)
                    .foregroundStyle(secondaryText)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 48)
        } else if let err = model.errorMessage {
            failureView(err, proxy: proxy)
        }
    }

    @ViewBuilder
    private func headerView(content: PostContent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(displayTitle)
                .font(.system(size: CGFloat(ReaderMath.titleFontSize(base: settings.readerSize)), weight: .bold))
                .foregroundStyle(primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            let dateText = content.date.isEmpty ? currentPost.date : content.date
            let authorText = content.author.isEmpty ? currentPost.author : content.author
            if !dateText.isEmpty || !authorText.isEmpty {
                HStack(spacing: 6) {
                    if !dateText.isEmpty {
                        Label(dateText, systemImage: "calendar")
                    }
                    if !authorText.isEmpty {
                        Label(authorText, systemImage: "person")
                    }
                }
                .font(.caption)
                .foregroundStyle(secondaryText)
                .lineLimit(1)
            }

            HStack(spacing: 8) {
                if !content.images.isEmpty {
                    statChip(icon: "photo.on.rectangle", text: "图片 \(content.images.count)")
                }
                if !content.videos.isEmpty {
                    statChip(icon: "play.rectangle", text: "视频 \(content.videos.count)")
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.top, 4)
    }

    private func statChip(icon: String, text: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption)
            .foregroundStyle(secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(paper.cardBackground(for: colorScheme))
            )
    }

    private func errorBanner(_ message: String, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
                .foregroundStyle(secondaryText)
            Spacer(minLength: 0)
            Button("重试") {
                Task { await loadAndRestore(proxy: proxy, force: true) }
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(paper.cardBackground(for: colorScheme)))
    }

    private func failureView(_ message: String, proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 30))
                .foregroundStyle(secondaryText)
            Text(message)
                .font(.footnote)
                .foregroundStyle(secondaryText)
                .multilineTextAlignment(.center)
            Button {
                Task { await loadAndRestore(proxy: proxy, force: true) }
            } label: {
                Label("重试", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
    }

    // MARK: - 内容块

    @ViewBuilder
    private func blockView(_ block: ContentBlock, content: PostContent, index: Int) -> some View {
        switch block {
        case .paragraph(let text):
            Text(text)
                .font(.system(size: readerSize))
                .lineSpacing(readerLineSpacing)
                .foregroundStyle(primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

        case .heading(let text, let level):
            Text(text)
                .font(.system(size: CGFloat(ReaderMath.headingFontSize(base: settings.readerSize, level: level)),
                              weight: level <= 2 ? .bold : .semibold))
                .lineSpacing(readerLineSpacing)
                .foregroundStyle(primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)

        case .image(let url, let alt):
            VStack(alignment: .leading, spacing: 6) {
                RemoteImage(url: url, contentMode: .fit, onTap: {
                    if let i = content.images.firstIndex(of: url) { viewerIndex = i }
                })
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel(alt.isEmpty ? "图片" : alt)

                if !alt.isEmpty {
                    Text(alt)
                        .font(.caption)
                        .foregroundStyle(secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

        case .video(let url, let title):
            NavigationLink {
                PlayerView(url: url,
                           title: title.isEmpty ? displayTitle : title,
                           author: content.author.isEmpty ? currentPost.author : content.author,
                           date: content.date.isEmpty ? currentPost.date : content.date)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("▶ 播放视频")
                            .font(.system(size: readerSize))
                        Text(Self.fileName(url))
                            .font(.caption)
                            .foregroundStyle(secondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(primaryText)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(paper.cardBackground(for: colorScheme))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 视频目录

    struct VideoEntry: Identifiable {
        let id: Int        // blocks 下标（也是滚动 id）
        let url: String
        let label: String
        let ordinal: Int
    }

    private func videoEntries(_ content: PostContent) -> [VideoEntry] {
        var out: [VideoEntry] = []
        for (idx, block) in content.blocks.enumerated() {
            if case .video(let url, let title) = block {
                let name = title.isEmpty ? Self.fileName(url) : title
                out.append(VideoEntry(id: idx, url: url, label: name, ordinal: out.count + 1))
            }
        }
        return out
    }

    static func fileName(_ url: String) -> String {
        let raw = url.split(separator: "?").first.map(String.init) ?? url
        let last = raw.split(separator: "/").last.map(String.init) ?? raw
        let decoded = last.removingPercentEncoding ?? last
        return decoded.isEmpty ? url : decoded
    }

    // MARK: - 滚动

    private func scrollToTop(proxy: ScrollViewProxy) {
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(ReaderAnchor.top, anchor: .top)
        }
    }

    private func scrollToBlock(_ index: Int, proxy: ScrollViewProxy) {
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(index, anchor: .top)
        }
    }

    /// 布局回调：算出屏幕中心所在块 → 更新状态 → 防抖保存
    private func recomputeVisibleBlock(_ frames: [Int: CGRect]) {
        guard viewportHeight > 0, !frames.isEmpty else { return }
        guard Date() >= restoreGuardUntil else { return }
        let samples = frames.map {
            ReaderMath.BlockSample(index: $0.key,
                                   minY: Double($0.value.minY),
                                   maxY: Double($0.value.maxY))
        }
        guard let anchor = ReaderMath.visibleReadingBlock(samples: samples,
                                                          viewportHeight: Double(viewportHeight)) else {
            return
        }
        let blockChanged = anchor.block != visibleBlock
        let offsetChanged = abs(anchor.offset - visibleOffset) > 0.005
        guard blockChanged || offsetChanged else { return }
        visibleBlock = anchor.block
        visibleOffset = anchor.offset
        schedulePositionSave()
    }

    /// ScrollView 高度变化（首次布局 / 旋转 / 分屏）：更新视口高度后重新判一次
    private func updateViewportHeight(_ height: CGFloat) {
        guard height > 0, abs(height - viewportHeight) > 0.5 else { return }
        viewportHeight = height
        if !frameStore.frames.isEmpty {
            recomputeVisibleBlock(frameStore.frames)
        }
    }

    private func schedulePositionSave() {
        guard positionReady,
              let content = model.content,
              content.blocks.indices.contains(visibleBlock) else { return }
        let post = currentPost
        let block = visibleBlock
        let offset = visibleOffset
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 650_000_000)
            if Task.isCancelled { return }
            LibraryStore.shared.saveReadingPosition(post, position: ReadingPosition(block: block, offset: offset))
        }
    }

    /// 立刻落盘当前位置（切篇 / 退出详情页 / 进查看器前）
    private func flushReadingPosition() {
        saveTask?.cancel()
        saveTask = nil
        guard positionReady,
              let content = model.content,
              content.blocks.indices.contains(visibleBlock) else { return }
        LibraryStore.shared.saveReadingPosition(currentPost,
                                                position: ReadingPosition(block: visibleBlock,
                                                                          offset: visibleOffset))
    }

    // MARK: - 加载 / 位置还原

    /// 加载当前篇（已加载过会直接复用内存内容，不重复请求），成功后 markRead，
    /// 首次进入 / 切篇时把滚动位置还原到保存的块。
    private func loadAndRestore(proxy: ScrollViewProxy, force: Bool = false) async {
        let key = currentPost.safePostUrl
        let switched = activeKey != key
        if switched {
            activeKey = key
            positionReady = false
            visibleBlock = 0
            visibleOffset = 0
            saveTask?.cancel()
            saveTask = nil
            proxy.scrollTo(ReaderAnchor.top, anchor: .top)
        }

        let fetched = await model.load(post: currentPost, baseUrl: settings.serverURL, force: force)
        if fetched, model.content != nil {
            LibraryStore.shared.markRead(currentPost)
        }

        guard let content = model.content, !content.blocks.isEmpty else {
            // 没有块（加载失败 / 真的没内容）：允许后续写位置，但无处可滚
            if model.content != nil { positionReady = true }
            return
        }

        guard !positionReady else { return }

        // 等一帧，让内容块完成布局再按保存的块滚动（否则 scrollTo 找不到 id）
        await Task.yield()
        try? await Task.sleep(nanoseconds: 120_000_000)
        if Task.isCancelled { return }

        if let saved = LibraryStore.shared.readingPosition(for: currentPost),
           ReaderMath.shouldRestoreReadingPosition(block: saved.block,
                                                   offset: saved.offset,
                                                   blockCount: content.blocks.count) {
            restoreGuardUntil = Date().addingTimeInterval(0.4)
            visibleBlock = saved.block
            visibleOffset = saved.offset
            proxy.scrollTo(saved.block, anchor: .center)
        }
        positionReady = true
    }

    // MARK: - 上一篇 / 下一篇

    private func go(_ delta: Int, proxy: ScrollViewProxy) {
        guard let idx = sequenceIndex,
              let next = ReaderMath.pagerStep(index: idx, delta: delta, count: sequence.count) else { return }
        flushReadingPosition()
        viewerIndex = nil
        activeKey = ""              // 下一次 `.task` 会当成"切篇"处理：重置状态 + 回到顶部
        positionReady = false
        currentPost = sequence[next]
    }
}

/// 底部"回到顶部"锚点 / 滚动坐标空间的名字
enum ReaderAnchor {
    static let top = "__reader_top__"
    static let space = "readerScrollSpace"
}

/// 各内容块在滚动视口里的 frame（key = blocks 下标）
struct BlockFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 普通引用盒子：保存最近一次上报的块 frame。
///
/// 用 `@State` 存这个类实例（而不是把字典本身放进 `@State`）是因为：
/// 每次滚动都会上报新 frame，如果直接写 `@State` 会多触发一次视图刷新；
/// 而这里只需要在"视口高度第一次算出来"时能拿到最近一次 frame 补算一遍。
final class BlockFrameStore {
    var frames: [Int: CGRect] = [:]
}

/// `fullScreenCover(item:)` 需要 Identifiable
struct ImageViewerItem: Identifiable {
    let index: Int
    var id: Int { index }
}

/// 帖子详情的数据模型
///
/// 保留原有 `load(post:baseUrl:)` 入口（新增的 `force` 默认 false，
/// 返回值标明这次是否真的发了请求，`@discardableResult` 所以老调用写法照样编译）。
@MainActor
public final class PostDetailViewModel: ObservableObject {

    @Published public var content: PostContent?
    @Published public var loading = false
    @Published public var errorMessage: String?
    /// 当前 `content` 属于哪个帖子页（用来判断"重复进入"）
    @Published public private(set) var loadedUrl: String = ""

    private let api = APIClient()

    /// 加载帖子内容。
    ///
    /// - 同一篇已经加载成功：直接复用内存里的内容，**不重复请求、不重复 markRead**
    ///   （从图片查看器 / 播放器 / 桌面返回时 `.task` 会重跑，这里挡住）
    /// - `force = true`：手动重试，忽略已加载内容
    /// - 返回 `true` 表示这次真的请求成功
    @discardableResult
    public func load(post: Post, baseUrl: String, force: Bool = false) async -> Bool {
        let postUrl = post.safePostUrl
        guard !postUrl.isEmpty else {
            content = nil
            errorMessage = "这条帖子没有页面地址"
            loading = false
            return false
        }

        // 已经加载过同一篇：复用
        if !force, loadedUrl == postUrl, content != nil {
            errorMessage = nil
            loading = false
            return false
        }

        // 换帖子 / 手动重试：先清掉旧内容，避免上一篇的内容串到这一篇
        if force || loadedUrl != postUrl {
            content = nil
            errorMessage = nil
        }
        loadedUrl = postUrl
        loading = true
        errorMessage = nil
        defer { loading = false }

        if let c = await api.fetchPostContent(postUrl: postUrl) {
            content = c
            errorMessage = nil
            return true
        } else {
            errorMessage = content == nil ? "帖子内容加载失败" : "刷新失败，下面显示的是之前加载的内容"
            return false
        }
    }
}
