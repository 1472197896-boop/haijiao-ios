import Foundation

/// 「每日一篇」的归一化（纯逻辑，可在 Linux 上单测）。
///
/// ## 为什么需要它
///
/// 服务端的「每日一篇」有**两条来源**，字段格式不一致：
///
/// | 来源 | `post_url` | `id` | `url`（视频直链） |
/// |---|---|---|---|
/// | `GET /api/posts` 的 `daily` | **单前缀**，路径第一段是**裸中文** `/帖子/` | `"作者 序号 标题"` | 有 |
/// | 首页 HTML 降级解析 | 百分号编码、**单前缀** | 文件名 | **没有** |
/// | `GET /api/posts` 的 `posts[]` | **双前缀** `http://hosthttp://host/...` | `"作者 序号 标题"` | 有 |
///
/// iOS 版首页**只把 `daily` 存进 `model.daily`、从来没渲染过**，
/// 于是「每日一篇」这个入口在 iOS 上是缺的（安卓版 `HomeScreen.kt` 里有 `DailyCard`）。
///
/// 补上卡片之后，还要保证点进去的**详情页有内容**：
/// 详情页靠 `post.postUrl` 去抓帖子页 HTML，
/// 所以这里把 `daily` 的 `id` / `author` / `postUrl` 全部补齐，
/// 保证**即使服务端漏字段**，也能按安卓版的约定
/// `/帖子/{author}/{id}.html` 自己拼出帖子页地址。
public enum DailyPostResolver {

    /// 帖子页的**目录名**（服务端固定叫「帖子」）。
    public static let postDirectory = "帖子"

    /// 安卓版的帖子页路径格式：`/帖子/{作者}/{id}.html`
    ///
    /// `id` 的格式是 `"作者 序号 标题"`（例如
    /// `姐姐的温柔让我沉醉 114 视频 去找姐姐...`），
    /// 所以 `{author}` 会被写两遍 —— 这正是服务端的真实路径。
    public static func postPath(author: String, id: String) -> String {
        let dir = MediaUrlResolver.encodePathSegment(postDirectory)
        let a = MediaUrlResolver.encodePathSegment(author)
        let i = MediaUrlResolver.encodePathSegment(id)
        return "/\(dir)/\(a)/\(i).html"
    }

    /// 用 `author` + `id` 拼出帖子页 URL（纯绝对地址，已百分号编码）。
    public static func postUrl(author: String, id: String, baseUrl: String) -> String {
        var base = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = DefaultServerURL }
        if !base.hasSuffix("/") { base += "/" }
        let path = postPath(author: author, id: id)
        return base + String(path.dropFirst())
    }

    /// 归一化「每日一篇」。
    ///
    /// 依次补齐：
    ///  1. `postUrl` —— 没有就按 `/帖子/{author}/{id}.html` 拼
    ///  2. `author`  —— 没有就从帖子页地址的第 2 段取
    ///  3. `id`      —— 没有就从帖子页地址的文件名取
    ///  4. `title`   —— 没有就用 `id` 兜底（详情页标题不至于空）
    ///  5. 统一把 `postUrl` / `url` 过一遍 `UrlSanitizer.fix()`
    public static func normalize(_ post: Post, baseUrl: String) -> Post {
        var p = post

        // 1) 帖子页地址
        if p.postUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let author = p.author.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = p.id.isEmpty ? p.title : p.id
            if !author.isEmpty && !id.isEmpty {
                p.postUrl = postUrl(author: author, id: id, baseUrl: baseUrl)
            }
        }

        // 2) 作者（safePostUrl 已经把裸中文编码过了，MediaUrlResolver 才解得出）
        if p.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            p.author = MediaUrlResolver.author(from: p.safePostUrl)
        }

        // 3) id
        if p.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            p.id = MediaUrlResolver.fileId(of: p.safePostUrl)
        }

        // 4) 标题兜底
        if p.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            p.title = p.id
        }

        // 5) 清洗 URL
        p.postUrl = p.safePostUrl
        p.url = p.safeUrl

        return p
    }

    /// 归一化后**能不能点进详情页**。
    ///
    /// 详情页只认 `postUrl`：没有它 = 详情页空白（用户报告的 bug 1）。
    public static func isDetailOpenable(_ post: Post) -> Bool {
        !post.safePostUrl.isEmpty
    }
}
