import Foundation
import XCTest

@testable import YuanyuanTV

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private final class BiliFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ key: String) -> String? { params.first { $0.name == key }?.value }
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        if url.host == "api.bilibili.com" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://www.bilibili.com/")
        }
        let json: String
        switch (url.host, url.path) {
        case ("feed.example", "/classes.txt"):
            json = """
                {"class":[{"type_id":"peizhi","type_name":"登陆配置"},
                          {"type_id":"纪录片超清","type_name":"纪录片"}],"filters":{}}
                """
        case ("feed.example", "/bili.json"):
            XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
            json = """
                {"cookie":"unused","classes":[{"type_id":"A+B 海","type_name":"海洋"},
                    {"type_id":"A+B 海","type_name":"重复"},{"type_name":""}]}
                """
        case ("api.bilibili.com", "/x/web-interface/popular"):
            XCTAssertEqual(param("pn"), "1")
            XCTAssertEqual(param("ps"), "20")
            json = """
                {"code":0,"data":{"no_more":false,"list":[
                    {"bvid":"BV1zz411x7zZ","title":"潮汐","owner":{"name":"海岸"},"pic":"//i.example/p.jpg"},
                    {"bvid":"BV1zz411x7zZ","title":"重复"},{"bvid":"../../路径","title":"无效"}]}}
                """
        case ("api.bilibili.com", "/x/web-interface/search/type"):
            XCTAssertEqual(param("search_type"), "video")
            XCTAssertEqual(param("keyword"), "A+B 海")
            XCTAssertTrue(url.absoluteString.contains("%2B"))
            json = """
                {"code":0,"data":{"numPages":2,"result":[
                    {"bvid":"BV1zz411x7zZ","title":"<em class=\\"keyword\\">海</em>浪","author":"海岸"}]}}
                """
        case ("api.bilibili.com", "/x/web-interface/view"):
            XCTAssertEqual(param("bvid"), "BV1zz411x7zZ")
            json = """
                {"code":0,"data":{"bvid":"BV1zz411x7zZ","title":"海浪","desc":"潮声","pages":[
                    {"cid":31,"page":1,"part":"潮涨"},{"cid":0},{"cid":32,"page":2,"part":"潮落"}]}}
                """
        case ("api.bilibili.com", "/x/player/playurl"):
            XCTAssertEqual(param("bvid"), "BV1zz411x7zZ")
            switch param("cid") {
            case "32":
                json = #"{"code":0,"data":{"durl":[{"url":"https://video.example/view.mp4?s=%2B"}]}}"#
            case "33":
                json = #"{"code":0,"data":{"is_preview":true,"durl":[{"url":"https://video.example/view.mp4"}]}}"#
            case "34":
                json = #"{"code":0,"data":{"is_drm":1,"durl":[{"url":"https://video.example/view.mp4"}]}}"#
            case "35":
                json = #"{"code":0,"data":{"dash":{"video":{},"audio":{}}}}"#
            case "36":
                json = #"{"code":0,"data":{"durl":[{"url":"https://video.example/page.html"}]}}"#
            case "37":
                json = #"{"code":-412,"message":"unavailable"}"#
            default:
                json = #"{"code":0,"data":{"durl":[{"url":"https://cdn.example/a"},{"url":"https://cdn.example/b"}]}}"#
            }
        default:
            XCTAssertEqual(url.host, "missing.example")
            json = ""
        }
        let response = HTTPURLResponse(
            url: url, statusCode: json.isEmpty ? 404 : 200,
            httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class BiliSourceTests: XCTestCase {
    private let site = Site(
        key: "Bili", name: "公开点播", api: URL(string: "https://api.bilibili.com")!,
        type: 3, ext: "https://feed.example/bili.json")

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BiliFixture.self]
        return URLSession(configuration: config)
    }

    func testHomeCategorySearchAndParts() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let home = try await BiliSource.page(site, .home, client: client)
        XCTAssertEqual(home.movies.map(\.id), ["BV1zz411x7zZ"])
        XCTAssertEqual(home.movies.first?.poster?.absoluteString, "https://i.example/p.jpg")
        XCTAssertTrue(home.hasMore)
        let groups = home.categories.filter { $0.name == "海洋" }
        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        let first = try await BiliSource.page(site, .category(group.id, 1), client: client)
        XCTAssertEqual(first.movies.first?.name, "海浪")
        XCTAssertTrue(first.hasMore)
        let last = try await BiliSource.page(site, .search("A+B 海", 2), client: client)
        XCTAssertFalse(last.hasMore)
        let id = try XCTUnwrap(last.movies.first?.id)
        let detail = try await BiliSource.page(site, .detail(id), client: client)
        let parts = try XCTUnwrap(detail.movies.first?.lines.first?.episodes)
        XCTAssertEqual(parts.count, 2)
        let lastPart = try XCTUnwrap(parts.last)
        XCTAssertTrue(lastPart.name.contains("潮落"))
        XCTAssertTrue(lastPart.value.hasPrefix("https://www.bilibili.com/video/\(id)/?p=2"))
        XCTAssertEqual(lastPart.webPage?.absoluteString, "https://www.bilibili.com/video/\(id)/?p=2")
        let url = try await BiliSource.stream(lastPart.value, client: client)
        XCTAssertEqual(url.absoluteString, "https://video.example/view.mp4?s=%2B")
        let firstPart = try XCTUnwrap(parts.first)
        do {
            _ = try await BiliSource.stream(firstPart.value, client: client)
            XCTFail("Do not truncate a multipart stream")
        } catch { XCTAssertTrue(error.localizedDescription.contains("原站")) }
    }

    func testOptionalConfigurationFailureAndInvalidPart() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        var broken = site
        broken.ext = "https://missing.example/fail"
        let home = try await BiliSource.page(broken, .home, client: client)
        XCTAssertEqual(home.movies.first?.name, "潮汐")
        XCTAssertFalse(home.categories.isEmpty)
        do {
            _ = try await BiliSource.stream("https://other.example/video/BV1zz411x7zZ/?p=1&cid=32", client: client)
            XCTFail("Never request a foreign origin")
        } catch { XCTAssertFalse(error.localizedDescription.contains("other.example")) }
    }

    func testPublicCategoriesHidePluginLoginActions() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        var configured = site
        configured.ext = "https://feed.example/classes.txt"
        let home = try await BiliSource.page(configured, .home, client: MediaClient(session: session))
        XCTAssertEqual(home.categories, [Category(id: "纪录片超清", name: "纪录片")])
    }

    func testUnsupportedPlaybackOffersOriginalPage() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        for cid in 33...37 {
            do {
                _ = try await BiliSource.stream(
                    "https://www.bilibili.com/video/BV1zz411x7zZ/?p=1&cid=\(cid)",
                    client: client)
                XCTFail("Unsupported video \(cid) should open the original page")
            } catch { XCTAssertTrue(error.localizedDescription.contains("原站")) }
        }
    }
}
