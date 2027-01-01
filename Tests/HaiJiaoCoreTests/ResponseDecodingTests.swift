import Foundation
import XCTest
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

final class ResponseDecodingTests: XCTestCase {
    private func decode(_ json: String) throws -> PostsResponse {
        try JSONDecoder().decode(PostsResponse.self, from: Data(json.utf8))
    }

    func testCompactVideoDoesNotDiscardDaily() throws {
        let response = try decode("""
        {
          "posts": [{"id":"p1","title":"普通帖子"}],
          "daily": {"id":"d1","title":"每日一篇","post_url":"/posts/d1"},
          "videos": [{"id":"v1","author":"A","title":"视频","date":"2026-01-02","url":"/v1.mp4"}]
        }
        """)
        XCTAssertEqual(response.daily?.postUrl, "/posts/d1")
        XCTAssertEqual(response.daily?.title, "每日一篇")
        XCTAssertEqual(response.posts.first?.id, "p1")
        let video = try XCTUnwrap(response.videos.first)
        XCTAssertTrue(video.hasVideo)
        XCTAssertTrue(video.playable)
        XCTAssertEqual(video.postUrl, "")
        XCTAssertEqual(response.videoCount, 1)
        XCTAssertEqual(response.postCount, 1)
    }

    func testMissingAndNullFields() throws {
        let response = try decode("""
        {
          "posts": [
            {"title":"纯文字"},
            {"id":null,"author":null,"title":null,"date":null,"url":null,"post_url":null,"has_video":null},
            {"url":"/a.mp4","has_video":null}
          ],
          "videos":null,"recent":null,"post_count":null
        }
        """)
        XCTAssertEqual(response.posts, [Post(title: "纯文字"), Post(), Post(hasVideo: true, url: "/a.mp4")])
        XCTAssertNil(response.daily)
        XCTAssertTrue(response.authors.isEmpty)
        XCTAssertTrue(response.recent.isEmpty)
        XCTAssertTrue(response.videos.isEmpty)
        XCTAssertEqual(response.postCount, 3)
        XCTAssertEqual(response.videoCount, 0)
    }

    func testFullResponseRoundTripPreservesKeysAndExplicitValues() throws {
        let json = """
        {
          "authors":[{"name":"A","count":2}],
          "daily":{"id":"d","author":"A","title":"Daily","date":"2026-01-01","has_video":true,"url":"","post_url":"/d"},
          "posts":[{"id":"p","author":"A","title":"Post","date":"2026-01-02","has_video":false,"url":"/v.mp4","post_url":"/p"}],
          "recent":[],"videos":[],"video_count":1,"post_count":2
        }
        """
        let response = try decode(json)
        let post = try XCTUnwrap(response.posts.first)
        XCTAssertFalse(post.hasVideo)
        XCTAssertTrue(post.playable)
        let encoded = try JSONEncoder().encode(response)
        let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? NSDictionary)
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
        XCTAssertEqual(actual, expected)
    }

    func testInvalidResponseStillThrowsForFallback() {
        for json in [
            "[]", "{}", #"{"posts":null}"#, #"{"posts":{}}"#,
            #"{"posts":[{"has_video":"false"}]}"#, #"{"posts":[{"url":42}]}"#,
            #"{"posts":[],"videos":{}}"#, #"{"posts":[],"post_count":"1"}"#
        ] {
            XCTAssertThrowsError(try decode(json), json)
        }
    }
}
