import SwiftUI

/// 历史 tab：继续观看 / 阅读历史。
/// 长按任意条目进入多选模式：顶栏变成「已选 N 项」+ 删除 + 取消，可一次删多条。
/// 删除只影响历史（和播放进度），**不动收藏**。
@MainActor
struct HomeHistoryTab: View {

    @ObservedObject var model: HomeViewModel
    @Binding var tab: HomeTab
    let toast: @MainActor (String) -> Void

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var progressStore: PlayProgressStore
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var library = LibraryStore.shared

    enum HistorySegment: String, CaseIterable, Identifiable, Hashable {
        case watching
        case reading

        var id: String { rawValue }

        var label: String {
            switch self {
            case .watching: return "继续观看"
            case .reading: return "阅读历史"
            }
        }
    }

    @State private var segment: HistorySegment = .watching
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var postTarget: PostTarget?
    @State private var playTarget: PlayTarget?
    /// 1.3.0：删除前的二次确认（不再点一下就删）
    @State private var confirmDelete = false
    /// 长按生效后短暂屏蔽点击，避免「长按松手」又触发打开（进入多选后点击只切换选中）
    @State private var suppressTapUntil: Date = .distantPast

    var body: some View {
        GeometryReader { geo in
            let columns = HomeCatalog.columnCount(forWidth: Double(geo.size.width))
            VStack(spacing: 0) {
                // 顶部分段 + 多选操作栏固定在列表外，滚动时也一直可见
                VStack(spacing: 8) {
                    Picker("历史", selection: $segment) {
                        ForEach(HistorySegment.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: segment) { _, _ in
                        confirmDelete = false
                        exitSelection()
                    }

                    if selecting {
                        selectionBar
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 8)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if model.showsOfflineBanner {
                            HomeOfflineBanner(fromCache: model.fromCache,
                                              savedAtMs: model.snapshotSavedAtMs,
                                              refreshing: model.loading) {
                                Task { await model.load(settings.serverURL) }
                            }
                        }
                        if settings.incognito {
                            incognitoState
                        } else {
                            switch segment {
                            case .watching:
                                watchingSection(columns: columns)
                            case .reading:
                                readingSection(columns: columns)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                }
            }
        }
        .background(HomePalette.screen(scheme).ignoresSafeArea())
        .navigationTitle(selecting ? "已选 \(selected.count) 项" : "历史")
        .navigationBarTitleDisplayMode(.inline)
        // 注意：删除/取消不依赖 navigation toolbar（Tab 子页 toolbar 真机上可能不显示），
        // 全部走内容顶部的内嵌选择栏。
        .onDisappear { exitSelection() }
        .navigationDestination(item: $postTarget) { target in
            PostDetailView(post: target.post, sequence: target.sequence)
        }
        .navigationDestination(item: $playTarget) { target in
            homePlayer(url: target.url, title: target.title, author: target.author, date: target.date,
                       playlist: target.playlist, postTitle: target.postTitle, postUrl: target.postUrl)
        }
        // 1.3.0：删除前二次确认（文案明确说「只删历史，不动收藏」）
        .alert(deleteConfirmTitle, isPresented: $confirmDelete) {
            Button("删除", role: .destructive) { performDelete() }
            Button("取消", role: .cancel) { }
        } message: {
            Text(deleteConfirmMessage)
        }
    }

    // MARK: - 内嵌多选操作栏

    /// 当前分段全部可选项的 id（全选用）
    private var currentSegmentIDs: [String] {
        switch segment {
        case .watching:
            return watchRows.map { $0.id }
        case .reading:
            return readRows.map { $0.id }
        }
    }

    /// 内嵌多选栏：「已选 N 项」+ 全选/取消全选 + 完成（退出多选）+ 删除（红，空选禁用）
    private var selectionBar: some View {
        let ids = currentSegmentIDs
        let allSelected = !ids.isEmpty && ids.allSatisfy { selected.contains($0) }
        return HStack(spacing: 6) {
            Text("已选 \(selected.count) 项")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HomePalette.accent(scheme))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 2)

            Button {
                if allSelected {
                    selected = []
                } else {
                    selected = Set(ids)
                }
            } label: {
                Text(allSelected ? "取消全选" : "全选")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HomePalette.accent(scheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(HomePalette.accentSoft(scheme)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(ids.isEmpty)

            Button {
                exitSelection()
            } label: {
                Text("完成")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(HomePalette.accentSoft(scheme)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            Button {
                // 1.3.0：先弹二次确认，确认后才真删（不再点一下就删）
                confirmDelete = true
            } label: {
                Text("删除")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(selected.isEmpty ? Color.gray.opacity(0.45) : Color.red))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(selected.isEmpty)
            .accessibilityLabel("删除已选条目")
        }
        .homeCard(scheme, radius: 14)
    }

    // MARK: - 无痕空态

    private var incognitoState: some View {
        HomeEmptyState(icon: "eye.slash",
                       title: "无痕模式已开启",
                       detail: "历史记录和观看进度已隐藏；你手动收藏的内容仍然保留。",
                       actionLabel: "查看收藏",
                       action: { tab = .saved })
    }

    // MARK: - 继续观看

    @ViewBuilder private func watchingSection(columns: Int) -> some View {
        let rows = watchRows
        if rows.isEmpty {
            HomeEmptyState(icon: "play.circle",
                           title: "还没有观看进度",
                           detail: "播放过的视频会出现在这里，可以从上次的位置继续。",
                           actionLabel: "去首页看看",
                           action: { tab = .home })
        } else {
            if !selecting {
                Text("共 \(rows.count) 条 · 长按可多选删除")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: homeGridColumns(columns), alignment: .leading, spacing: 12) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    WatchCard(row: row,
                              selecting: selecting,
                              isSelected: selected.contains(row.id),
                              onTap: { tapWatch(row) },
                              onLongPress: { longPress(row.id) })
                }
            }
        }
    }

    /// 继续观看列表：数据来自 `PlayProgressStore.recent(limit: 50)`，
    /// 标题从目录里找，次数/各次会话来自 `LibraryStore`。
    private var watchRows: [WatchRow] {
        let recent = progressStore.recent(limit: 50).filter { !$0.url.isEmpty }
        var seen = Set<String>()
        var rows: [WatchRow] = []
        for item in recent {
            // 极端情况下归一化结果为空（纯空白地址），退回原始地址，别让条目无法长按多选
            var key = Post(url: item.url).videoHistoryKey
            if key.isEmpty { key = item.url.trimmingCharacters(in: .whitespacesAndNewlines) }
            if key.isEmpty || seen.contains(key) { continue }
            seen.insert(key)
            let percent = sessionPercent(positionMs: item.positionMs, durationMs: item.durationMs)
            let sessions = displayVideoSessions(stored: library.videoSessions(for: item.url),
                                               legacyPercent: percent,
                                               hasProgress: true)
            let views = library.videoCounts()[key] ?? displayViewCount(nil)
            let post = HomeCatalog.videoPost(for: item.url,
                                             in: model.posts,
                                             videos: model.videos,
                                             daily: model.dailyPost)
            let title = HomeCatalog.playTitle(url: item.url,
                                              in: model.posts,
                                              videos: model.videos,
                                              daily: model.dailyPost)
            // 1.3.0：进度里带的帖子元数据优先（断网 / 目录里没有也能点进去看到正确标题）
            let progressAuthor = item.author.trimmingCharacters(in: .whitespacesAndNewlines)
            let progressDate = item.date.trimmingCharacters(in: .whitespacesAndNewlines)
            rows.append(WatchRow(id: key,
                                 url: item.url,
                                 title: title,
                                 author: progressAuthor.isEmpty ? (post?.author ?? "") : progressAuthor,
                                 date: progressDate.isEmpty ? (post?.date ?? "") : progressDate,
                                 postUrl: item.postUrl.isEmpty ? (post?.postUrl ?? "") : item.postUrl,
                                 percent: percent,
                                 finished: item.finished,
                                 views: views,
                                 sessions: sessions))
        }
        return rows
    }

    // MARK: - 阅读历史

    @ViewBuilder private func readingSection(columns: Int) -> some View {
        let rows = readRows
        if rows.isEmpty {
            HomeEmptyState(icon: "book",
                           title: "还没有阅读记录",
                           detail: "读过的帖子会记录在这里，方便回看。",
                           actionLabel: "去首页看看",
                           action: { tab = .home })
        } else {
            if !selecting {
                Text("共 \(rows.count) 篇 · 长按可多选删除")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: homeGridColumns(columns), alignment: .leading, spacing: 12) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    ReadCard(row: row,
                             selecting: selecting,
                             isSelected: selected.contains(row.id),
                             onTap: { tapRead(row) },
                             onLongPress: { longPress(row.id) })
                }
            }
        }
    }

    private var readRows: [ReadRow] {
        let counts = library.readCounts()
        return library.history().map { saved in
            let post = HomeCatalog.restore(saved, in: model.posts)
            let key = post.historyKey
            let views = counts[key] ?? displayViewCount(nil)
            // id 兜底链：帖子页 key → 视频直链 key → 原始地址，保证极端数据也能长按多选
            var rowID = key
            if rowID.isEmpty { rowID = post.videoHistoryKey }
            if rowID.isEmpty { rowID = post.postUrl }
            return ReadRow(id: rowID, post: post, views: views)
        }
    }

    // MARK: - 交互

    /// 点击是否落在「长按进入多选那一下」的短暂抑制窗口里
    private var tapSuppressed: Bool {
        Date() < suppressTapUntil
    }

    private func enterSelection(_ id: String) {
        guard !id.isEmpty else { return }
        selecting = true
        selected = [id]
    }

    private func toggle(_ id: String) {
        guard !id.isEmpty else { return }
        if selected.contains(id) {
            selected.remove(id)
            // 一条都不剩就退出多选，避免停在「已选 0 项」
            if selected.isEmpty { exitSelection() }
        } else {
            selected.insert(id)
        }
    }

    private func exitSelection() {
        selecting = false
        selected = []
        suppressTapUntil = .distantPast
    }

    /// 只吞掉「长按进入多选后紧接着同一次抬手」的那一下点击，并且只吞一次
    /// （命中后立刻清零抑制，用户随后点别的条目立即生效）。
    private func consumeSuppressedTap() -> Bool {
        if !tapSuppressed { return false }
        suppressTapUntil = .distantPast
        return true
    }

    private func tapWatch(_ row: WatchRow) {
        if consumeSuppressedTap() { return }
        if selecting {
            toggle(row.id)
        } else {
            playTarget = PlayTarget(url: row.url, title: row.title, author: row.author, date: row.date,
                                    playlist: [], postTitle: row.title, postUrl: row.postUrl)
        }
    }

    private func tapRead(_ row: ReadRow) {
        if consumeSuppressedTap() { return }
        if selecting {
            toggle(row.id)
        } else {
            postTarget = PostTarget(post: row.post, sequence: readRows.map { $0.post })
        }
    }

    /// 长按：立刻进入多选并选中该条。
    /// 只有「进入多选」那一下才设 0.25 秒点击抑制（已在多选里再长按只切换选中，不设抑制）。
    private func longPress(_ id: String) {
        guard !id.isEmpty else { return }
        if selecting {
            toggle(id)
        } else {
            suppressTapUntil = Date().addingTimeInterval(0.25)
            enterSelection(id)
        }
    }

    // MARK: - 1.3.0：二次确认 + 批量删除（返回实际删除数）

    /// 当前分段的记录类型（确认文案用）
    private var deleteKind: String {
        segment == .watching ? "观看记录" : "阅读记录"
    }

    private var deleteConfirmTitle: String {
        "删除所选 \(selected.count) 条\(deleteKind)？"
    }

    private var deleteConfirmMessage: String {
        "只删除\(deleteKind)，不动收藏。"
    }

    /// 二次确认里的「删除」：按**实际删除数**提示；一条都没删掉就保留选择并说明原因。
    private func performDelete() {
        let picked = selected
        guard !picked.isEmpty else {
            exitSelection()
            return
        }
        let removed: Int
        if segment == .watching {
            let rows = watchRows.filter { picked.contains($0.id) }
            removed = deleteWatchRows(rows)
        } else {
            let rows = readRows.filter { picked.contains($0.id) }
            removed = deleteReadRows(rows.map { $0.post })
        }
        if removed == 0 {
            // 没删掉任何东西（数据可能已经被别处删了）：保留选择，只提示
            toast(HomeCatalog.deleteMessage(kind: deleteKind, removed: 0))
            return
        }
        exitSelection()
        toast(HomeCatalog.deleteMessage(kind: deleteKind, removed: removed))
    }

    /// 批量删除观看记录：续播进度（`PlayProgressStore.clear(urls:)` 批量）+ 次数/会话
    /// （`LibraryStore.deleteVideoRecord`），返回**实际**删除的条数（原本就存在的才算）。
    private func deleteWatchRows(_ rows: [WatchRow]) -> Int {
        let urls = rows.map { $0.url }
        var existing = 0
        for url in urls where progressStore.progress(for: url) != nil || library.videoCount(for: url) > 0 {
            existing += 1
        }
        guard existing > 0 else { return 0 }
        progressStore.clear(urls: urls)
        for url in urls {
            library.deleteVideoRecord(url)
        }
        return existing
    }

    /// 批量删除阅读记录，返回**实际**删除的条数。
    ///
    /// 组 A 的 `LibraryStore.removeReads(_:)` 会按 key 去重并返回真实删除数；
    /// 先用 `HomeCatalog.uniqueReadPosts` 去重（纯逻辑，有单测）再交给它。
    private func deleteReadRows(_ posts: [Post]) -> Int {
        library.removeReads(HomeCatalog.uniqueReadPosts(posts))
    }
}

// MARK: - 行模型

struct WatchRow {
    let id: String
    let url: String
    let title: String
    let author: String
    let date: String
    /// 1.3.0：所属帖子页地址（进度里带的 / 目录里找的，可为空）
    let postUrl: String
    let percent: Int?
    let finished: Bool
    let views: Int
    let sessions: [VideoSession]
}

struct ReadRow {
    let id: String
    let post: Post
    let views: Int
}

/// 播放页目标（程序化跳转用）
struct PlayTarget: Identifiable, Hashable {
    let id = UUID()
    let url: String
    let title: String
    let author: String
    let date: String
    /// 1.3.0：同帖 playlist（历史里的单条没有同帖信息，默认空）
    var playlist: [PlayerVideo] = []
    /// 所属帖子标题（默认空）
    var postTitle: String = ""
    /// 所属帖子页地址（默认空）
    var postUrl: String = ""
}

/// 帖子详情目标（带上一篇/下一篇顺序）
struct PostTarget: Identifiable, Hashable {
    let id = UUID()
    let post: Post
    let sequence: [Post]
}

// MARK: - 卡片

/// 继续观看卡片：标题 + 最新进度 + 已看次数 + 每次观看进度 chips
@MainActor
struct WatchCard: View {

    let row: WatchRow
    let selecting: Bool
    let isSelected: Bool
    let onTap: () -> Void
    let onLongPress: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                if selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(isSelected ? HomePalette.accent(scheme) : Color.secondary)
                }
                Text(row.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Text(progressText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text("已看 \(row.views) 次")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(HomePalette.accent(scheme))
            }

            if let percent = row.percent {
                ProgressView(value: Double(percent), total: 100)
                    .tint(HomePalette.accent(scheme))
            }

            if !row.sessions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(row.sessions) { session in
                            Text(videoSessionChip(session))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(session.seq == latestSeq ? Color.white : Color.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(session.seq == latestSeq
                                                   ? HomePalette.accent(scheme)
                                                   : HomePalette.accentSoft(scheme))
                                )
                                .fixedSize()
                        }
                    }
                }
            }
        }
        .homeCard(scheme, radius: 16, selected: isSelected)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        // 长按必须用 highPriorityGesture：真机上 `.onTapGesture` 会抢走 `.onLongPressGesture`，
        // 导致长按没反应。maximumDistance 24 保证手指滑动时让位给外层 ScrollView。
        .highPriorityGesture(
            LongPressGesture(minimumDuration: 0.35, maximumDistance: 24)
                .onEnded { _ in onLongPress() }
        )
    }

    private var latestSeq: Int {
        row.sessions.map { $0.seq }.max() ?? 0
    }

    private var progressText: String {
        guard let percent = row.percent else { return "继续观看" }
        if row.finished { return "已看完" }
        return "已看 \(percent)%"
    }
}

/// 阅读历史卡片：标题 + 日期/作者 + 已读次数
@MainActor
struct ReadCard: View {

    let row: ReadRow
    let selecting: Bool
    let isSelected: Bool
    let onTap: () -> Void
    let onLongPress: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(isSelected ? HomePalette.accent(scheme) : Color.secondary)
                }
                Text(HomeCatalog.displayTitle(row.post))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                if row.post.showsVideoBadge {
                    HomeBadge(text: "视频", icon: "play.circle.fill")
                }
                if !row.post.date.isEmpty {
                    Text(HomeCatalog.shortDate(row.post.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text("已读 \(row.views) 次")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(HomePalette.accent(scheme))
            }

            if !row.post.author.isEmpty {
                Text(row.post.author)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .homeCard(scheme, radius: 16, selected: isSelected)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        // 长按必须用 highPriorityGesture：真机上 `.onTapGesture` 会抢走 `.onLongPressGesture`，
        // 导致长按没反应。maximumDistance 24 保证手指滑动时让位给外层 ScrollView。
        .highPriorityGesture(
            LongPressGesture(minimumDuration: 0.35, maximumDistance: 24)
                .onEnded { _ in onLongPress() }
        )
    }
}
