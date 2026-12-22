import Foundation
import XCTest

@testable import YuanyuanTV

final class WebVideoTests: XCTestCase {
    func testAnimationCardsAndEpisodeOrder() throws {
        let page = try WebVideo.animation(
            """
            <a href="/list-2.html" title="动画">连载</a>
            <div class="item"><a href="/v/12.html" class="cover lazy" data-bg="//img.example/1.jpg" title="潮汐在线观看"></a>
            <a class="title" href="/v/12.html" title="潮汐">潮汐</a><span class="desc">全 2 话</span></div>
            <a href="/list-2-2.html">下一页</a>
            """, action: .category("2", 1), base: VideoSource.dm84.api)
        XCTAssertEqual(page.movies.map(\.id), ["12"])
        XCTAssertEqual(page.movies.first?.name, "潮汐")
        XCTAssertEqual(page.movies.first?.poster?.absoluteString, "https://img.example/1.jpg")
        XCTAssertTrue(page.hasMore)
        let details = try WebVideo.animation(
            """
            <h1 class="v_title"><a href="/v/12.html" title="潮汐在线播放">潮汐</a></h1>
            <a href="/p/12-1-2.html">2</a><a href="/p/12-1-1.html">1</a>
            <a href="/p/12-1-1.html">1</a><a href="/p/12-2-1.html">第 1 集</a>
            <a href="/p/21-1-2.html">其他节目</a>
            """, action: .detail("12"), base: VideoSource.dm84.api)
        let movie = try XCTUnwrap(details.movies.first)
        XCTAssertEqual(movie.lines.count, 2)
        XCTAssertEqual(movie.lines.first?.episodes.map(\.name), ["1", "2"])
        XCTAssertEqual(movie.lines.first?.episodes.first?.webPage?.path, "/p/12-1-1.html")
        XCTAssertThrowsError(
            try WebVideo.animation("<html>not available</html>", action: .home, base: VideoSource.dm84.api))
    }

    func testRabbitSearchAndDirectMedia() throws {
        let page = try WebVideo.rabbit(
            """
            <div class="pic"><a href="/play/99"><mip-img src="https://img.example/p.jpg"></a></div>
            <div class="text"><a href="/play/99"><p class="title">潮汐 &amp; 朋友</p></a></div>
            """, action: .search("潮汐", 1), base: VideoSource.rabbit.api)
        XCTAssertEqual(page.movies.map(\.name), ["潮汐 & 朋友"])
        let movie = try XCTUnwrap(page.movies.first)
        XCTAssertEqual(movie.poster?.absoluteString, "https://img.example/p.jpg")
        let details = try WebVideo.rabbit(
            """
            <mip-search-video video-src="https://cdn.example/sea.mp4?a=1&amp;b=2"></mip-search-video>
            <h1>潮汐</h1>
            """, action: .detail(movie.id), base: VideoSource.rabbit.api)
        let episode = try XCTUnwrap(details.movies.first?.lines.first?.episodes.first)
        XCTAssertNil(episode.webPage)
        XCTAssertEqual(episode.value, "https://cdn.example/sea.mp4?a=1&b=2")
        XCTAssertThrowsError(
            try WebVideo.rabbit(
                #"<mip-search-video video-src="file:///bad"></mip-search-video><h1>外部</h1>"#,
                action: .detail("99"), base: VideoSource.rabbit.api))
    }
}
