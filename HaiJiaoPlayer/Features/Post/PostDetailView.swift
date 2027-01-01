import SwiftUI

/// 帖子详情：标题 + 日期/作者 + 正文/小标题/图片/视频，**按页面顺序渲染**。
///
/// 对应安卓版 `ui/post/PostDetailScreen.kt`。
/// 关键：**必须按 `blocks` 的顺序渲染**，不能把图片/视频单独抽出来排 ——
///
/// 网页里 `p` / `h2` / `img` / `video` 是**混排**的，顺序本身就是内容。
@MainActor
public struct PostDetailView: View {

    let post: Post
    @EnvironmentObject private var settings: AppSettings

    @StateObject private var model = PostDetailViewModel()
    @State private var viewerIndex: Int? = nil

    public init(post: Post) {
        self.post = post
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let err = model.errorMessage {
                    Text(err).foregroundStyle(.red).font(.footnote)
                }

                if let content = model.content {
                    Text(content.title.isEmpty ? post.title : content.title)
                        .font(.title2.bold())
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !content.author.isEmpty || !content.date.isEmpty {
                        Text("\(content.date) · \(content.author)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    ForEach(content.blocks.indices, id: \.self) { idx in
                        blockView(content.blocks[idx], content: content, index: idx)
                    }
                } else if model.loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                }
            }
            .padding()
        }
        .navigationTitle(post.title.isEmpty ? "帖子" : post.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load(post: post, baseUrl: settings.serverURL) }
        .fullScreenCover(item: Binding(
            get: { viewerIndex.map { ImageViewerItem(index: $0) } },
            set: { viewerIndex = $0?.index }
        )) { item in
            if let content = model.content {
                ImageViewerView(images: content.images, startIndex: item.index)
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: ContentBlock, content: PostContent, index: Int) -> some View {
        switch block {
        case .paragraph(let text):
            Text(text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .heading(let text, let level):
            Text(text)
                .font(level <= 2 ? .headline : .subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)

        case .image(let url, let alt):
            // 图片：点开进查看器
            AsyncImage(url: URL(string: url)) { phase in
                switch phase {
                case .success(let img):
                    img.resizable().scaledToFit()
                case .failure:
                    placeholder(text: "图片加载失败")
                case .empty:
                    placeholder(text: "加载中…")
                @unknown default:
                    placeholder(text: "")
                }
            }
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
            .onTapGesture {
                if let i = content.images.firstIndex(of: url) { viewerIndex = i }
            }
            .accessibilityLabel(alt)

        case .video(let url, let title):
            // 视频：直接进播放器
            NavigationLink {
                PlayerView(url: url, title: title.isEmpty ? post.title : title,
                          author: content.author, date: content.date)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "play.circle.fill").font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("▶ 播放视频").font(.body)
                        Text((url as NSString).lastPathComponent)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.12)))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func placeholder(text: String) -> some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.12))
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .frame(height: 180)
    }
}

/// `fullScreenCover(item:)` 需要 Identifiable
struct ImageViewerItem: Identifiable {
    let index: Int
    var id: Int { index }
}

/// 帖子详情的数据模型
@MainActor
public final class PostDetailViewModel: ObservableObject {

    @Published public var content: PostContent?
    @Published public var loading = false
    @Published public var errorMessage: String?

    private let api = APIClient()

    public func load(post: Post, baseUrl: String) async {
        loading = true
        errorMessage = nil
        defer { loading = false }

        // 帖子页 URL（已清洗）
        let postUrl = post.safePostUrl
        guard !postUrl.isEmpty else {
            errorMessage = "这条帖子没有页面地址"
            return
        }
        if let c = await api.fetchPostContent(postUrl: postUrl) {
            content = c
        } else {
            errorMessage = "帖子内容加载失败"
        }
    }
}
