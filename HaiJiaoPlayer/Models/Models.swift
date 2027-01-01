import Foundation

/// 一个帖子。
///
/// 直译自安卓版 `com.haijiao.player.data.model.Post`。
///
/// [url] 是**视频文件直链**（不是帖子页），路径已百分号编码，可直接喂给 AVPlayer。
/// [postUrl] 是帖子页地址。
public struct Post: Codable, Identifiable, Hashable {
    public var id: String
    public var author: String
    public var title: String
    /// YYYY-MM-DD
    public var date: String
    public var hasVideo: Bool
    /// 视频直链；无视频时为空
    public var url: String
    public var postUrl: String

    public init(id: String = "", author: String = "", title: String = "", date: String = "",
                hasVideo: Bool = false, url: String = "", postUrl: String = "") {
        self.id = id
        self.author = author
        self.title = title
        self.date = date
        self.hasVideo = hasVideo
        self.url = url
        self.postUrl = postUrl
    }

    private enum CodingKeys: String, CodingKey {
        case id, author, title, date
        case hasVideo = "has_video"
        case url
        case postUrl = "post_url"
    }

    // videos[] 只带直链和部分元数据。仅对缺失或 null 补默认值，类型错误仍抛出。
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id) ?? ""
        author = try fields.decodeIfPresent(String.self, forKey: .author) ?? ""
        title = try fields.decodeIfPresent(String.self, forKey: .title) ?? ""
        date = try fields.decodeIfPresent(String.self, forKey: .date) ?? ""
        let directURL = try fields.decodeIfPresent(String.self, forKey: .url) ?? ""
        url = directURL
        postUrl = try fields.decodeIfPresent(String.self, forKey: .postUrl) ?? ""
        hasVideo = try fields.decodeIfPresent(Bool.self, forKey: .hasVideo) ?? !directURL.isEmpty
    }

    /// 用于展示的日期，如 "12-31"
    public var shortDate: String {
        date.count >= 10 ? String(date.dropFirst(5).prefix(5)) : date
    }

    /// 能否直接播放。
    ///
    /// 注意：**不能只看 `hasVideo`**。
    /// 服务端 `/api/posts` 的 `videos[]` 数组里没有 `has_video` 字段（实测），
    /// 若用 `hasVideo && !url.isEmpty`，这个数组会被整体判定为"不可播"，
    /// 导致"随便看"的随机池为空。
    ///
    /// 所以：**有直链就一定能播**（直链非空本身就是最强证据）；
    /// `has_video` 只用于列表上的"有/无视频"标记，缺失时按 url 推断。
    public var playable: Bool { !url.isEmpty }

    /// 列表上的视频标记：服务端没给 has_video 时，用直链推断
    public var showsVideoBadge: Bool { hasVideo || !url.isEmpty }

    /// 视频直链（已清洗：去双前缀 / 解一层双重编码 / 编码裸中文）
    public var safeUrl: String { UrlSanitizer.fix(url) }

    /// 帖子页 URL（已清洗）
    public var safePostUrl: String { UrlSanitizer.fix(postUrl) }
}

/// 作者（含帖子数）
public struct Author: Codable, Identifiable, Hashable {
    public var name: String
    public var count: Int

    public var id: String { name }

    public init(name: String = "", count: Int = 0) {
        self.name = name
        self.count = count
    }

    private enum CodingKeys: String, CodingKey {
        case name, count
    }
}

/// GET /api/posts 的响应
public struct PostsResponse: Codable {
    public var authors: [Author]
    public var daily: Post?
    public var recent: [Post]
    public var posts: [Post]
    public var videos: [Post]
    public var videoCount: Int
    public var postCount: Int

    public init(authors: [Author] = [], daily: Post? = nil, recent: [Post] = [],
                posts: [Post] = [], videos: [Post] = [], videoCount: Int = 0, postCount: Int = 0) {
        self.authors = authors
        self.daily = daily
        self.recent = recent
        self.posts = posts
        self.videos = videos
        self.videoCount = videoCount
        self.postCount = postCount
    }

    private enum CodingKeys: String, CodingKey {
        case authors, daily, recent, posts, videos
        case videoCount = "video_count"
        case postCount = "post_count"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        // posts 必须是数组；错误响应仍交由调用方走 HTML 降级。
        let posts = try fields.decode([Post].self, forKey: .posts)
        let videos = try fields.decodeIfPresent([Post].self, forKey: .videos) ?? []
        self.init(
            authors: try fields.decodeIfPresent([Author].self, forKey: .authors) ?? [],
            daily: try fields.decodeIfPresent(Post.self, forKey: .daily),
            recent: try fields.decodeIfPresent([Post].self, forKey: .recent) ?? [],
            posts: posts,
            videos: videos,
            videoCount: try fields.decodeIfPresent(Int.self, forKey: .videoCount) ?? videos.count,
            postCount: try fields.decodeIfPresent(Int.self, forKey: .postCount) ?? posts.count
        )
    }
}

/// GET /api/random 的响应（可选端点；没有则本地随机）
public struct RandomVideoResponse: Codable {
    public var id: String
    public var author: String
    public var title: String
    public var date: String
    public var url: String
    public var postUrl: String

    public init(id: String = "", author: String = "", title: String = "", date: String = "",
                url: String = "", postUrl: String = "") {
        self.id = id
        self.author = author
        self.title = title
        self.date = date
        self.url = url
        self.postUrl = postUrl
    }

    private enum CodingKeys: String, CodingKey {
        case id, author, title, date, url
        case postUrl = "post_url"
    }

    public func toPost() -> Post {
        Post(id: id, author: author, title: title, date: date,
             hasVideo: !url.isEmpty, url: url, postUrl: postUrl)
    }
}

/// 帖子里的一段内容（正文 / 标题 / 图片 / 视频），按页面出现顺序排列
///
/// 直译自安卓版 `com.haijiao.player.data.model.ContentBlock`（sealed interface）。
public enum ContentBlock: Hashable {
    /// 正文段落
    case paragraph(String)
    /// 小标题（text, level）
    case heading(String, Int)
    /// 图片（url, alt）
    case image(String, String)
    /// 视频（url, title）
    case video(String, String)
}

/// 一篇帖子的完整内容。
public struct PostContent: Hashable {
    public var title: String
    public var author: String
    public var date: String
    /// 正文内容块，按页面顺序
    public var blocks: [ContentBlock]
    /// 所有视频直链（可能一个帖子有多个）
    public var videos: [String]
    /// 所有图片直链
    public var images: [String]

    public init(title: String = "", author: String = "", date: String = "",
                blocks: [ContentBlock] = [], videos: [String] = [], images: [String] = []) {
        self.title = title
        self.author = author
        self.date = date
        self.blocks = blocks
        self.videos = videos
        self.images = images
    }

    public var hasVideo: Bool { !videos.isEmpty }
}
