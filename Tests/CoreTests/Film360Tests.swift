import Foundation
import XCTest

@testable import YuanyuanTV

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private final class FilmFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let payload: String
        switch url.path {
        case "/v1/rank":
            payload = """
                {"errno":0,"data":[{"cat":4,"id":0,"ent_id":"demo","title":"山海","comment":"简介",
                "cover":"https://media.example/poster","upinfo":"全3集"},{"cat":4,"ent_id":"demo","title":"重复"}]}
                """
        case "/v1/filter/list" where param("catid") == "4" && param("pageno") == "2":
            payload = """
                {"errno":"0","data":{"current_page":"2","total":"41","movies":[
                {"id":"demo","title":"山海","cdncover":"//img.example/img","pubdate":"2018-01-01"}]}}
                """
        case "/index" where param("kw") == "山海 + 演示":
            XCTAssertEqual(url.host, "api.so.360kan.com")
            payload = """
                {"code":0,"data":{"longData":{"rows":[{"cat_id":"4","id":"12","en_id":"demo",
                "title":"<b>山海</b>","titleTxt":"山海","coverInfo":{"txt":"全3集"}},{"cat_id":"2","en_id":"other",
                "title":"<b>山海</b>外传"}]}}}
                """
        case "/v1/detail" where param("cat") == "4" && param("id") == "demo":
            if param("site") == "qq" {
                payload = """
                    {"errno":0,"data":{"allepidetail":{"qq":[{"playlink_num":"1","url":"https://v.example/1"},
                    {"playlink_num":2,"url":"https://v.example/2"},{"playlink_num":"3","url":"https://v.example/3"}]}}}
                    """
            } else {
                payload = """
                    {"errno":0,"data":{"title":"山海","id":12,"ent_id":"demo","description":"城市与群山",
                    "allupinfo":{"qq":"3","imgo":"1"},"playlink_sites":["qq","imgo","bad"],
                    "playlinks":{"qq":"https://v.example/3","imgo":"https://v.example/movie.mp4?sig=A%2BB",
                    "bad":"javascript:alert(1)"},"allepidetail":{"qq":[{"playlink_num":1,"url":"https://v.example/1"},
                    {"playlink_num":"3","url":"https://v.example/3"}]}}}
                    """
            }
        case "/v1/detail" where param("id") == "film":
            payload = """
                {"errno":0,"data":{"title":"山海","playlink_sites":["qiyi","imgo"],
                "playlinksdetail":{"qiyi":{"default_url":"https://page.example/v"},
                "imgo":{"default_url":"https://cdn.example/film.M3U8?x=1"}}}}
                """
        case "/v1/detail" where param("id") == "variety":
            payload = """
                {"errno":0,"data":{"title":"山川","playlink_sites":["cntv"],"allupinfo":{"cntv":6050},
                "defaultepisode":[{"name":"第六期","period":"2026-02-03","url":"https://page.example/6"},
                {"period":"2026-02-02","url":"https://page.example/5"}]}}
                """
        default:
            payload = #"{"errno":1,"msg":"invalid","data":null}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class Film360Tests: XCTestCase {
    private let site = Site(key: "film", name: "360", api: VideoSource.film360.api, type: 3, source: .film360)

    private func page(_ action: Catalog.Action) async throws -> Page {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FilmFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try await Film360.page(site, action, client: MediaClient(session: session))
    }

    func testResultsLeadToSameSeriesFromRankFilterAndSearch() async throws {
        let home = try await page(.home)
        XCTAssertEqual(home.categories.map(\.id), ["1", "2", "3", "4"])
        XCTAssertEqual(home.movies.map(\.name), ["山海"])
        let result = try await page(.category("4", 2))
        XCTAssertTrue(result.hasMore)
        XCTAssertEqual(result.movies.first?.poster?.absoluteString, "https://img.example/img")
        let search = try await page(.search("山海 + 演示", 1))
        XCTAssertEqual(search.movies.map(\.name), ["山海", "山海外传"])
        let id = try XCTUnwrap(search.movies.first?.id)
        XCTAssertEqual(id, home.movies.first?.id)
        XCTAssertEqual(id, result.movies.first?.id)
        let detail = try await page(.detail(id))
        let movie = try XCTUnwrap(detail.movies.first)
        XCTAssertEqual(movie.id, id)
        XCTAssertEqual(movie.lines.count, 2)
        XCTAssertEqual(
            movie.lines.first?.episodes.compactMap(\.webPage).map(\.absoluteString),
            ["https://v.example/1", "https://v.example/2", "https://v.example/3"])
        XCTAssertEqual(movie.lines.last?.episodes.first?.value, "https://v.example/movie.mp4?sig=A%2BB")
        XCTAssertNil(movie.lines.last?.episodes.first?.webPage)
    }

    func testFilmSeparatesWebAndDirectLinks() async throws {
        let result = try await page(.detail("1:film"))
        let lines = try XCTUnwrap(result.movies.first?.lines)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.first?.episodes.first?.webPage?.absoluteString, "https://page.example/v")
        XCTAssertEqual(lines.last?.episodes.first?.value, "https://cdn.example/film.M3U8?x=1")
        XCTAssertNil(lines.last?.episodes.first?.webPage)
    }

    func testVarietyShowsDatedEpisodesInOfficialOrder() async throws {
        let result = try await page(.detail("3:variety"))
        let line = try XCTUnwrap(result.movies.first?.lines.first)
        XCTAssertEqual(line.episodes.map(\.name), ["第六期", "2026-02-02"])
        XCTAssertEqual(line.episodes.last?.webPage?.absoluteString, "https://page.example/5")
    }

    func testInvalidCategoryAndAPIFailureDoNotBecomeEmptyResults() async {
        for action: Catalog.Action in [.category("invalid", 1), .detail("empty"), .detail("1:missing")] {
            do {
                _ = try await page(action)
                XCTFail("Expected the API error to propagate")
            } catch {
                XCTAssertTrue(error is MediaError)
            }
        }
    }
}
