import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// 1.3.0 组 A：数据 / 网络 / 设置的纯逻辑单测。
///
/// 只覆盖「纯 Foundation」的部分（`Core/MediaPolicy.swift`、`Core/HomeSnapshot.swift`、
/// `Networking/APIClient.swift` 的校验与探测判定、`Networking/PostContentParser.swift`
/// 的 `MediaUrlResolver`）。
///
/// `PlayProgressStore` / `LibraryStore` 依赖 SwiftUI，不在 SwiftPM target 里，
/// 它们的规则（旧记录兼容、maxPositionMs 只升不降、百分比）通过
/// `PlayProgressRules` 在这里覆盖。
///
/// 全部虚构数据，域名统一 `example.invalid`。
final class Data130Tests: XCTestCase {

    private let lanBase = "http://192.168.8.210:18765/"
    private let postURL = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E6%B5%8B%E8%AF%95.html"

    // MARK: - MediaUrlResolver：绝对 / 协议相对

    func testResolveAbsoluteURLKeptAsIs() {
        let src = "https://cdn.example.invalid/a/b.mp4"
        XCTAssertEqual(MediaUrlResolver.resolveMediaUrl(src, baseUrl: postURL), src)
    }

    func testResolveAbsoluteURLWithBareChineseIsEncoded() {
        let out = MediaUrlResolver.resolveMediaUrl("http://192.168.8.210:18765/视频/一 二.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E8%A7%86%E9%A2%91/%E4%B8%80%20%E4%BA%8C.mp4")
    }

    func testResolveProtocolRelativeUsesBaseScheme() {
        let out = MediaUrlResolver.resolveMediaUrl("//cdn.example.invalid/a/b.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://cdn.example.invalid/a/b.mp4")
    }

    func testResolveProtocolRelativeWithHTTPSBase() {
        let out = MediaUrlResolver.resolveMediaUrl("//cdn.example.invalid/a.mp4",
                                                   baseUrl: "https://example.invalid/posts/x.html")
        XCTAssertEqual(out, "https://cdn.example.invalid/a.mp4")
    }

    func testResolveOtherSchemeReturnsNil() {
        XCTAssertNil(MediaUrlResolver.resolveMediaUrl("ftp://192.168.8.210/a.mp4", baseUrl: postURL))
        XCTAssertNil(MediaUrlResolver.resolveMediaUrl("data:image/png;base64,AAAA", baseUrl: postURL))
    }

    /// 1.3.0 回归（首轮 SwiftPM 失败）：**没有 `//` 的协议**也必须识别成 scheme。
    /// `data:` / `blob:` / `javascript:` / `mailto:` / `file:` 一律 nil，
    /// 不能被当成相对路径去拼 base。
    func testResolveSchemeWithoutSlashesReturnsNil() {
        let srcs = [
            "data:image/png;base64,AAAA",
            "data:text/plain;charset=utf-8,hi",
            "blob:https://example.invalid/1234",
            "javascript:alert(1)",
            "mailto:someone@example.invalid",
            "file:///tmp/a.mp4",
            "file:/tmp/a.mp4",
            "http:example.invalid/a.mp4",   // 缺 // 的 http 也不拼相对路径
            "https:/example.invalid/a.mp4", // 只有一个 /
        ]
        for src in srcs {
            XCTAssertNil(MediaUrlResolver.resolveMediaUrl(src, baseUrl: postURL), src)
        }
    }

    /// 相对路径里带冒号（不是 scheme）时仍然按相对路径解析
    func testResolveRelativeWithColonInNameStillResolves() {
        let out = MediaUrlResolver.resolveMediaUrl("01:23.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/01:23.mp4")
        let out2 = MediaUrlResolver.resolveMediaUrl("/a/b:c.jpg", baseUrl: postURL)
        XCTAssertEqual(out2, "http://192.168.8.210:18765/a/b:c.jpg")
    }

    // MARK: - MediaUrlResolver：根相对

    func testResolveRootRelativeFromOriginRoot() {
        let out = MediaUrlResolver.resolveMediaUrl("/%E5%AA%92%E4%BD%93/a.jpg", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E5%AA%92%E4%BD%93/a.jpg")
    }

    func testResolveRootRelativeWithRawChineseAndSpace() {
        let out = MediaUrlResolver.resolveMediaUrl("/媒体/a b.jpg", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E5%AA%92%E4%BD%93/a%20b.jpg")
    }

    // MARK: - MediaUrlResolver：普通相对 / 多级目录

    func testResolveRelativeFromPostDirectory() {
        let out = MediaUrlResolver.resolveMediaUrl("a.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a.mp4")
    }

    func testResolveRelativeMultiLevelDirectory() {
        let base = "http://192.168.8.210:18765/a/b/c/post.html"
        let out = MediaUrlResolver.resolveMediaUrl("img/x.png", baseUrl: base)
        XCTAssertEqual(out, "http://192.168.8.210:18765/a/b/c/img/x.png")
    }

    func testResolveParentTraversal() {
        let base = "http://192.168.8.210:18765/a/b/c/post.html"
        XCTAssertEqual(MediaUrlResolver.resolveMediaUrl("../img/x.png", baseUrl: base),
                       "http://192.168.8.210:18765/a/b/img/x.png")
        XCTAssertEqual(MediaUrlResolver.resolveMediaUrl("../../img/x.png", baseUrl: base),
                       "http://192.168.8.210:18765/a/img/x.png")
    }

    func testResolveParentTraversalStopsAtRoot() {
        let base = "http://192.168.8.210:18765/a/post.html"
        let out = MediaUrlResolver.resolveMediaUrl("../../../../x.png", baseUrl: base)
        XCTAssertEqual(out, "http://192.168.8.210:18765/x.png")
    }

    func testResolveBaseWithTrailingSlashIsDirectory() {
        let out = MediaUrlResolver.resolveMediaUrl("x.png", baseUrl: "http://192.168.8.210:18765/dir/")
        XCTAssertEqual(out, "http://192.168.8.210:18765/dir/x.png")
    }

    func testResolveDotSegmentIgnored() {
        let out = MediaUrlResolver.resolveMediaUrl("././a.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/a.mp4")
    }

    // MARK: - MediaUrlResolver：编码 / 查询串 / 片段

    func testResolvePreservesValidPercentEncoding() {
        let out = MediaUrlResolver.resolveMediaUrl("%E8%A7%86%E9%A2%91/a.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/%E8%A7%86%E9%A2%91/a.mp4")
    }

    func testResolveEncodesRawPercentNotFollowedByHex() {
        let out = MediaUrlResolver.resolveMediaUrl("100%off/a.mp4", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/100%25off/a.mp4")
    }

    func testResolveKeepsSrcQueryAndDropsBaseQuery() {
        let base = "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/x.html?from=list"
        let out = MediaUrlResolver.resolveMediaUrl("/v/a.mp4?t=1&s=2", baseUrl: base)
        XCTAssertEqual(out, "http://192.168.8.210:18765/v/a.mp4?t=1&s=2")
        XCTAssertFalse(out?.contains("from=list") ?? true)
    }

    func testResolveKeepsSrcFragment() {
        let out = MediaUrlResolver.resolveMediaUrl("/v/a.mp4#t=10", baseUrl: postURL)
        XCTAssertEqual(out, "http://192.168.8.210:18765/v/a.mp4#t=10")
    }

    func testResolveKeepsPortAndHost() {
        let out = MediaUrlResolver.resolveMediaUrl("/v/a.mp4", baseUrl: "http://192.168.8.210:18765/x/y.html")
        XCTAssertEqual(out, "http://192.168.8.210:18765/v/a.mp4")
    }

    func testResolveEmptySrcReturnsNil() {
        XCTAssertNil(MediaUrlResolver.resolveMediaUrl("", baseUrl: postURL))
        XCTAssertNil(MediaUrlResolver.resolveMediaUrl("   ", baseUrl: postURL))
    }

    func testEncodePathSegmentPreservesEncodedTriples() {
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("%E8%A7%86%E9%A2%91"), "%E8%A7%86%E9%A2%91")
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("a%20b"), "a%20b")
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("100%"), "100%25")
        XCTAssertEqual(MediaUrlResolver.encodePathSegment("中文"), "%E4%B8%AD%E6%96%87")
    }

    // MARK: - MediaUrlPolicy.scheme(of:)（RFC 3986）

    func testSchemeOfRecognizesRFC3986Schemes() {
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "http://192.168.8.210:18765/a.jpg"), "http")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "HTTPS://example.invalid/a.jpg"), "https")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "ftp://192.168.8.210/a.mp4"), "ftp")
        // 无 // 的协议
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "data:image/png;base64,AAAA"), "data")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "blob:https://example.invalid/1234"), "blob")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "javascript:alert(1)"), "javascript")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "mailto:someone@example.invalid"), "mailto")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "file:/tmp/a.mp4"), "file")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "web+app:thing"), "web+app")
        XCTAssertEqual(MediaUrlPolicy.scheme(of: "a-b.c:d"), "a-b.c")
    }

    func testSchemeOfRejectsNonSchemes() {
        // 相对 / 协议相对 / 根相对
        XCTAssertNil(MediaUrlPolicy.scheme(of: "a.mp4"))
        XCTAssertNil(MediaUrlPolicy.scheme(of: "../a.mp4"))
        XCTAssertNil(MediaUrlPolicy.scheme(of: "/a/b.jpg"))
        XCTAssertNil(MediaUrlPolicy.scheme(of: "//cdn.example.invalid/a.jpg"))
        // 冒号前不合法
        XCTAssertNil(MediaUrlPolicy.scheme(of: "01:23.mp4"))
        XCTAssertNil(MediaUrlPolicy.scheme(of: "a/b:c.jpg"))
        XCTAssertNil(MediaUrlPolicy.scheme(of: "a.mp4?t=1:2"))
        XCTAssertNil(MediaUrlPolicy.scheme(of: ":nope"))
        XCTAssertNil(MediaUrlPolicy.scheme(of: "中文:x"))
    }

    func testIsHierarchicalAndHostOf() {
        XCTAssertTrue(MediaUrlPolicy.isHierarchical("http://192.168.8.210:18765/a.jpg"))
        XCTAssertTrue(MediaUrlPolicy.isHierarchical("https://example.invalid/a.jpg"))
        XCTAssertFalse(MediaUrlPolicy.isHierarchical("data:image/png;base64,AAAA"))
        XCTAssertFalse(MediaUrlPolicy.isHierarchical("mailto:someone@example.invalid"))
        XCTAssertFalse(MediaUrlPolicy.isHierarchical("//cdn.example.invalid/a.jpg"))
        XCTAssertFalse(MediaUrlPolicy.isHierarchical("/a/b.jpg"))

        XCTAssertEqual(MediaUrlPolicy.host(of: "http://192.168.8.210:18765/a.jpg"), "192.168.8.210")
        XCTAssertEqual(MediaUrlPolicy.host(of: "https://example.invalid/a.jpg"), "example.invalid")
        XCTAssertEqual(MediaUrlPolicy.host(of: "http://[::1]:8080/a.jpg"), "::1")
        XCTAssertNil(MediaUrlPolicy.host(of: "data:image/png;base64,AAAA"))
        XCTAssertNil(MediaUrlPolicy.host(of: "mailto:someone@example.invalid"))
        XCTAssertNil(MediaUrlPolicy.host(of: "//cdn.example.invalid/a.jpg"))
        XCTAssertNil(MediaUrlPolicy.host(of: "/a/b.jpg"))
    }

    // MARK: - MediaUrlPolicy

    func testMediaPolicyBlocksPublicPlainHTTP() {
        XCTAssertFalse(MediaUrlPolicy.isAllowedMediaUrl("http://example.invalid/a.jpg", allowPublicHttp: false))
        XCTAssertFalse(MediaUrlPolicy.isAllowedMediaUrl("http://8.8.8.8/a.jpg", allowPublicHttp: false))
    }

    func testMediaPolicyAllowsLanPlainHTTP() {
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("http://192.168.8.210:18765/a.jpg", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("http://127.0.0.1:8080/a.jpg", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("http://nas.local/a.jpg", allowPublicHttp: false))
    }

    func testMediaPolicyAllowsHTTPSAlways() {
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("https://example.invalid/a.jpg", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("https://example.invalid/a.jpg", allowPublicHttp: true))
    }

    func testMediaPolicyAllowsRelativeAndProtocolRelative() {
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("/a.jpg", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("../a.mp4", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("//cdn.example.invalid/a.jpg", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("", allowPublicHttp: false))
    }

    func testMediaPolicyAllowPublicHttpFlag() {
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("http://example.invalid/a.jpg", allowPublicHttp: true))
    }

    /// 非 http/https 协议不归媒体策略管（由 `MediaUrlResolver` 拦成 nil），策略本身放行
    func testMediaPolicyAllowsNonHTTPSchemes() {
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("data:image/png;base64,AAAA", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("blob:https://example.invalid/1234", allowPublicHttp: false))
        XCTAssertTrue(MediaUrlPolicy.isAllowedMediaUrl("file:///tmp/a.mp4", allowPublicHttp: false))
    }

    /// 帖子页里 `src="data:…"` 的图片/视频不再被拼成假地址（会被跳过）
    func testParseSkipsDataURIBlocks() {
        let html = """
        <html><body><main>
          <h1>标题</h1>
          <p>正文</p>
          <img src="data:image/png;base64,AAAA" alt="内嵌">
          <video src="data:video/mp4;base64,AAAA"></video>
          <img src="../../照片/ok.jpg" alt="正常">
        </main></body></html>
        """
        let c = PostContentParser.parse(postHtml: html, postUrl: postURL)
        XCTAssertEqual(c.images.count, 1)
        XCTAssertEqual(c.videos.count, 0)
        XCTAssertTrue(c.images[0].hasPrefix("http://192.168.8.210:18765/"))
        XCTAssertTrue(c.images[0].contains("%E7%85%A7%E7%89%87"))
    }

    // MARK: - 内网主机判定

    func testIsLanHostIPv4Ranges() {
        XCTAssertTrue(APIClient.isLanHost("192.168.8.210"))
        XCTAssertTrue(APIClient.isLanHost("10.0.0.5"))
        XCTAssertTrue(APIClient.isLanHost("172.16.0.1"))
        XCTAssertTrue(APIClient.isLanHost("172.31.255.254"))
        XCTAssertTrue(APIClient.isLanHost("127.0.0.1"))
        XCTAssertTrue(APIClient.isLanHost("169.254.1.2"))
        XCTAssertTrue(APIClient.isLanHost("100.64.0.1"))
        XCTAssertTrue(APIClient.isLanHost("100.127.255.254"))
        XCTAssertFalse(APIClient.isLanHost("172.15.0.1"))
        XCTAssertFalse(APIClient.isLanHost("172.32.0.1"))
        XCTAssertFalse(APIClient.isLanHost("100.63.0.1"))
        XCTAssertFalse(APIClient.isLanHost("100.128.0.1"))
        XCTAssertFalse(APIClient.isLanHost("8.8.8.8"))
    }

    func testIsLanHostNames() {
        XCTAssertTrue(APIClient.isLanHost("localhost"))
        XCTAssertTrue(APIClient.isLanHost("LOCALHOST"))
        XCTAssertTrue(APIClient.isLanHost("nas.local"))
        XCTAssertTrue(APIClient.isLanHost("nas.local."))
        XCTAssertFalse(APIClient.isLanHost(".local"))
        XCTAssertFalse(APIClient.isLanHost("example.invalid"))
        XCTAssertFalse(APIClient.isLanHost(""))
    }

    func testIsLanHostIPv6() {
        XCTAssertTrue(APIClient.isLanHost("::1"))
        XCTAssertTrue(APIClient.isLanHost("[::1]"))
        XCTAssertTrue(APIClient.isLanHost("fd12:3456::1"))
        XCTAssertTrue(APIClient.isLanHost("fe80::1"))
        XCTAssertTrue(APIClient.isLanHost("febf::1"))
        XCTAssertTrue(APIClient.isLanHost("::ffff:192.168.1.1"))
        XCTAssertFalse(APIClient.isLanHost("2001:db8::1"))
        XCTAssertFalse(APIClient.isLanHost("fec0::1"))
    }

    // MARK: - 服务器地址严格校验

    func testStrictNormalizeAddsSchemeAndSlash() {
        XCTAssertEqual(APIClient.normalizeServerURLStrict("192.168.8.210:18765"), "http://192.168.8.210:18765/")
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://192.168.8.210:18765"), "http://192.168.8.210:18765/")
        XCTAssertEqual(APIClient.normalizeServerURLStrict("  http://192.168.8.210:18765/  "), "http://192.168.8.210:18765/")
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://localhost:18765"), "http://localhost:18765/")
    }

    func testStrictNormalizeAllowsHTTPSPublic() {
        XCTAssertEqual(APIClient.normalizeServerURLStrict("https://example.invalid"), "https://example.invalid/")
        XCTAssertEqual(APIClient.normalizeServerURLStrict("https://example.invalid:8443/app"),
                       "https://example.invalid:8443/app/")
        XCTAssertNil(APIClient.urlError("https://example.invalid/", allowPublicHttp: false))
    }

    func testStrictNormalizeBlocksPublicPlainHTTPByDefault() {
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://example.invalid/", allowPublicHttp: false))
        XCTAssertNotNil(APIClient.urlError("http://example.invalid/", allowPublicHttp: false))
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://example.invalid/", allowPublicHttp: true),
                       "http://example.invalid/")
        XCTAssertNil(APIClient.urlError("http://example.invalid/", allowPublicHttp: true))
    }

    func testStrictNormalizeRejectsBadScheme() {
        XCTAssertNil(APIClient.normalizeServerURLStrict("ftp://192.168.1.1/", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("ws://192.168.1.1/", allowPublicHttp: true))
        XCTAssertNotNil(APIClient.urlError("ftp://192.168.1.1/", allowPublicHttp: true))
    }

    func testStrictNormalizeRejectsCredentials() {
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://user:pass@192.168.1.1/", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://user@192.168.1.1/", allowPublicHttp: true))
    }

    func testStrictNormalizeRejectsBadPort() {
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1:0/", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1:70000/", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1:abc/", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1:/", allowPublicHttp: true))
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://192.168.1.1:65535/", allowPublicHttp: true),
                       "http://192.168.1.1:65535/")
    }

    func testStrictNormalizeRejectsWhitespaceAndQuery() {
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1/a b/", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1/a\nb", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1/?x=1", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://192.168.1.1/#frag", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("   ", allowPublicHttp: true))
    }

    func testStrictNormalizeRejectsBadHost() {
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://999.1.1.1/", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http:///path", allowPublicHttp: true))
        XCTAssertNil(APIClient.normalizeServerURLStrict("http://-bad.example.invalid/", allowPublicHttp: true))
    }

    func testStrictNormalizeKeepsIPv6() {
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://[::1]:8080", allowPublicHttp: false),
                       "http://[::1]:8080/")
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://[fd00::1]/", allowPublicHttp: false),
                       "http://[fd00::1]/")
    }

    func testStrictNormalizeEncodesPathAndCollapsesSlashes() {
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://192.168.8.210:18765//帖子//app", allowPublicHttp: false),
                       "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/app/")
        XCTAssertEqual(APIClient.normalizeServerURLStrict("http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/", allowPublicHttp: false),
                       "http://192.168.8.210:18765/%E5%B8%96%E5%AD%90/")
    }

    func testLegacyNormalizeServerURLStillWorks() {
        XCTAssertEqual(APIClient.normalizeServerURL(""), DefaultServerURL)
        XCTAssertEqual(APIClient.normalizeServerURL("192.168.1.1"), "http://192.168.1.1/")
        XCTAssertEqual(APIClient.normalizeServerURL("https://example.invalid"), "https://example.invalid/")
        XCTAssertEqual(APIClient.ensureTrailingSlash("http://192.168.1.1"), "http://192.168.1.1/")
        XCTAssertEqual(APIClient.ensureTrailingSlash("http://192.168.1.1/"), "http://192.168.1.1/")
    }

    // MARK: - ping / 探测判定（纯逻辑部分）

    func testParsablePostsJSON() {
        XCTAssertTrue(APIClient.isParsablePostsJSON("{\"posts\":[]}"))
        XCTAssertTrue(APIClient.isParsablePostsJSON("{\"daily\":null,\"posts\":[]}"))
        XCTAssertTrue(APIClient.isParsablePostsJSON("{\"authors\":[]}"))
        XCTAssertFalse(APIClient.isParsablePostsJSON("<html><body>hello</body></html>"))
        XCTAssertFalse(APIClient.isParsablePostsJSON(""))
        XCTAssertFalse(APIClient.isParsablePostsJSON("{\"error\":\"nope\"}"))
    }

    func testLooksLikeHomeHTML() {
        let home = "<html><body><li data-author=\"甲\"><a href=\"/x\">t</a></li></body></html>"
        XCTAssertTrue(APIClient.looksLikeHomeHTML(home))
        XCTAssertFalse(APIClient.looksLikeHomeHTML("<html><body>Welcome to nginx</body></html>"))
        XCTAssertFalse(APIClient.looksLikeHomeHTML(""))
    }

    func testConnectionTestResultShape() {
        let ok = ConnectionTestResult.success("http://192.168.8.210:18765/")
        XCTAssertTrue(ok.isSuccess)
        XCTAssertEqual(ok.normalizedBaseURL, "http://192.168.8.210:18765/")
        XCTAssertTrue(ok.message.contains("192.168.8.210"))

        let bad = ConnectionTestResult.invalidURL("只支持 http:// 或 https:// 开头的地址")
        XCTAssertFalse(bad.isSuccess)
        XCTAssertNil(bad.normalizedBaseURL)
        XCTAssertTrue(bad.message.contains("只支持"))

        XCTAssertFalse(ConnectionTestResult.unreachable("x").isSuccess)
        XCTAssertFalse(ConnectionTestResult.notRecognized("x").isSuccess)
    }

    func testRetryableIOErrorClassification() {
        let timeout = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: nil)
        let refused = NSError(domain: NSURLErrorDomain, code: -1004, userInfo: nil)
        let cancelled = NSError(domain: NSURLErrorDomain, code: -999, userInfo: nil)
        let httpError = NSError(domain: NSURLErrorDomain, code: -1011, userInfo: nil)
        XCTAssertTrue(APIClient.isRetryableIOError(timeout))
        XCTAssertTrue(APIClient.isRetryableIOError(refused))
        XCTAssertFalse(APIClient.isRetryableIOError(cancelled))
        XCTAssertFalse(APIClient.isRetryableIOError(httpError))
    }

    // MARK: - PlayProgressRules（1.3.0 新字段的纯规则）

    func testInferredFinishedNaturallyForLegacyRecords() {
        XCTAssertTrue(PlayProgressRules.inferredFinishedNaturally(positionMs: 96_000, durationMs: 100_000))
        XCTAssertTrue(PlayProgressRules.inferredFinishedNaturally(positionMs: 95_000, durationMs: 100_000))
        XCTAssertFalse(PlayProgressRules.inferredFinishedNaturally(positionMs: 94_999, durationMs: 100_000))
        XCTAssertFalse(PlayProgressRules.inferredFinishedNaturally(positionMs: 50_000, durationMs: 0))
        XCTAssertFalse(PlayProgressRules.inferredFinishedNaturally(positionMs: 0, durationMs: 100_000))
    }

    func testMergedMaxPositionNeverDecreases() {
        XCTAssertEqual(PlayProgressRules.mergedMaxPosition(old: 60_000, new: 20_000), 60_000)
        XCTAssertEqual(PlayProgressRules.mergedMaxPosition(old: 10_000, new: 30_000), 30_000)
        XCTAssertEqual(PlayProgressRules.mergedMaxPosition(old: -5, new: -1), 0)
    }

    func testClampPositionAndPercent() {
        XCTAssertEqual(PlayProgressRules.clampPosition(-10, durationMs: 1000), 0)
        XCTAssertEqual(PlayProgressRules.clampPosition(2000, durationMs: 1000), 1000)
        XCTAssertEqual(PlayProgressRules.clampPosition(500, durationMs: 0), 500)
        XCTAssertEqual(PlayProgressRules.watchedPercent(positionMs: 50_000, durationMs: 100_000), 50)
        XCTAssertEqual(PlayProgressRules.watchedPercent(positionMs: 99_999, durationMs: 100_000), 99)
        XCTAssertEqual(PlayProgressRules.watchedPercent(positionMs: 200_000, durationMs: 100_000), 100)
        XCTAssertNil(PlayProgressRules.watchedPercent(positionMs: 1, durationMs: 0))
    }

    // MARK: - HomeSnapshot

    private func sampleResponse() -> PostsResponse {
        PostsResponse(
            authors: [Author(name: "甲", count: 3)],
            daily: Post(id: "d1", author: "甲", title: "每日", date: "2027-01-02",
                        hasVideo: true, url: "http://192.168.8.210:18765/v/d.mp4",
                        postUrl: "http://192.168.8.210:18765/p/d.html"),
            recent: [Post(id: "r1", author: "乙", title: "最近", date: "2027-01-01",
                          hasVideo: false, url: "",
                          postUrl: "http://192.168.8.210:18765/p/r.html")],
            posts: [Post(id: "p1", author: "乙", title: "帖子", date: "2027-01-01",
                         hasVideo: false, url: "",
                         postUrl: "http://192.168.8.210:18765/p/p1.html")],
            videos: [],
            videoCount: 1,
            postCount: 2
        )
    }

    func testHomeSnapshotRoundTripCodable() throws {
        let snap = HomeSnapshot(baseUrl: "http://192.168.8.210:18765/",
                                response: sampleResponse(),
                                savedAtMs: 1_700_000_000_000)
        let data = try JSONEncoder().encode(snap)
        let back = try JSONDecoder().decode(HomeSnapshot.self, from: data)
        XCTAssertEqual(back.baseUrl, "http://192.168.8.210:18765/")
        XCTAssertEqual(back.savedAtMs, 1_700_000_000_000)
        XCTAssertEqual(back.posts.count, 1)
        XCTAssertEqual(back.authors.first?.name, "甲")
        XCTAssertEqual(back.daily?.id, "d1")
        XCTAssertFalse(back.isEmpty)
    }

    func testHomeSnapshotStoreSaveLoadAndClear() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("haijiao-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let base = "http://192.168.8.210:18765"
        XCTAssertNil(HomeSnapshotStore.load(baseUrl: base, directory: dir))

        XCTAssertTrue(HomeSnapshotStore.save(baseUrl: base,
                                            data: sampleResponse(),
                                            savedAt: 1_700_000_000_000,
                                            directory: dir))
        let loaded = HomeSnapshotStore.load(baseUrl: base + "/", directory: dir)
        XCTAssertEqual(loaded?.posts.count, 1)
        XCTAssertEqual(loaded?.baseUrl, "http://192.168.8.210:18765/")
        XCTAssertEqual(loaded?.savedAtMs, 1_700_000_000_000)
        XCTAssertEqual(loaded?.postCount, 2)

        // 换服务器 → 不命中
        XCTAssertNil(HomeSnapshotStore.load(baseUrl: "http://192.168.8.211:18765/", directory: dir))

        HomeSnapshotStore.clear(baseUrl: base, directory: dir)
        XCTAssertNil(HomeSnapshotStore.load(baseUrl: base, directory: dir))
    }

    func testHomeSnapshotStoreRejectsEmptySnapshot() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("haijiao-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let empty = PostsResponse()
        XCTAssertFalse(HomeSnapshotStore.save(baseUrl: "http://192.168.8.210:18765/",
                                             data: empty,
                                             directory: dir))
        XCTAssertNil(HomeSnapshotStore.load(baseUrl: "http://192.168.8.210:18765/", directory: dir))
    }

    func testHomeSnapshotNormalizedBaseAndStableHash() {
        XCTAssertEqual(HomeSnapshotStore.normalizedBase("http://192.168.8.210:18765"), "http://192.168.8.210:18765/")
        XCTAssertEqual(HomeSnapshotStore.normalizedBase("http://192.168.8.210:18765///"), "http://192.168.8.210:18765/")
        XCTAssertEqual(HomeSnapshotStore.normalizedBase("  "), "")
        let h1 = HomeSnapshotStore.stableHash("http://192.168.8.210:18765/")
        let h2 = HomeSnapshotStore.stableHash("http://192.168.8.210:18765/")
        let h3 = HomeSnapshotStore.stableHash("http://192.168.8.211:18765/")
        XCTAssertEqual(h1.count, 16)
        XCTAssertEqual(h1, h2)
        XCTAssertNotEqual(h1, h3)
    }

    func testHomeSnapshotAge() {
        let snap = HomeSnapshot(baseUrl: "http://192.168.8.210:18765/",
                                savedAtMs: 1_000_000)
        XCTAssertEqual(snap.ageSeconds(nowMs: 1_060_000), 60, accuracy: 0.001)
        XCTAssertEqual(snap.ageSeconds(nowMs: 900_000), 0, accuracy: 0.001)
    }
}
