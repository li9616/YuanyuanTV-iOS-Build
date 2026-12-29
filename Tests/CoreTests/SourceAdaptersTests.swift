import Foundation
import XCTest

@testable import YuanyuanTV

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private final class AdapterFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let id = items.first { $0.name == "ids" }?.value
        let response: String
        switch url.host {
        case VideoSource.bili.api.host:
            if url.path == "/x/web-interface/view" {
                response = #"{"code":0,"data":{"bvid":"BV1234567890","title":"潮汐","pages":[{"page":1,"cid":7}]}}"#
            } else {
                response = #"{"code":0,"data":{"result":[{"bvid":"BV1234567890","title":"\#(UUID().uuidString)"}]}}"#
            }
        case "catalog.example":
            if items.contains(where: { $0.name == "wd" && $0.value == "缺失" }) {
                response = #"{"list":[]}"#
            } else if id == "43" {
                response =
                    #"{"list":[{"vod_id":"43","vod_name":"网页","vod_play_url":"正片$https://cdn.example/index.html"}]}"#
            } else if id == "44" {
                response =
                    #"{"list":[{"vod_id":"44","vod_name":"私有","header":{"Referer":"reference"},"vod_play_url":"正片$https://cdn.example/a.mp4"}]}"#
            } else {
                response = #"{"list":[{"vod_id":"42","vod_name":"潮汐","vod_play_url":"正片$https://cdn.example/a.m3u8"}]}"#
            }
        case "directory.example":
            if url.path == "/vodsearch/-------------.html", items.count == 1, items.first?.name == "wd",
                items.first?.value == "潮汐 +/A&b", url.absoluteString.contains("%2B")
            {
                let card =
                    #"<div class="vod-item"><a href="/voddetail/77.html" title="潮汐 &amp; 海"><div class="vod-pic"><img src="/cover.jpg"><span class="remarks">完结</span></div></a></div>"#
                response = "<title>搜索 潮汐</title>" + card + card
            } else {
                response = "<title>Just a moment...</title>"
            }
        default:
            response = #"<html>验证</html>"#
        }
        let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class SourceAdaptersTests: XCTestCase {
    private let origin = URL(string: "https://sample.example/subscribe")!

    private func fixtureSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdapterFixture.self]
        return URLSession(configuration: config)
    }

    func testPresetAdaptersRequireAnExactSourceAndKeepDrivePlaybackOnTheSpider() throws {
        for (feed, api) in [(FeedPreset.fan, "csp_WoGGGuard"), (.wang, "csp_AiNewWoggGuard"), (.fish, "csp_Wogg")] {
            let adapter = try XCTUnwrap(SourceAdapter(api: api, origin: feed.url))
            XCTAssertEqual(adapter, .wogg)
            XCTAssertFalse(adapter.directSearch)
            XCTAssertFalse(adapter.canPlay(Episode(name: "第一集", value: "https://cdn.example/a.mp4")))
            XCTAssertNil(SourceAdapter(api: api, origin: origin))
        }
        let options = ["json": "https://example.org/categories.json"]
        for feed in FeedPreset.allCases {
            let api = feed == .fish ? "csp_Bili" : "csp_BiliGuard"
            XCTAssertEqual(SourceAdapter(api: api, origin: feed.url, options: options), .bili)
            XCTAssertNil(SourceAdapter(api: api, origin: feed.url, options: ["cookie": "private"]))
            XCTAssertNil(SourceAdapter(api: api, origin: origin, options: options))
        }
        let web = URL(string: "https://www.bilibili.com/video/BV1234567890/?p=1")!
        var episode = Episode(name: "第一集", value: web.absoluteString + "&cid=12", webPage: web)
        XCTAssertTrue(SourceAdapter.bili.canPlay(episode))
        episode.pluginID = "0-1"
        XCTAssertFalse(SourceAdapter.bili.canPlay(episode))
        episode.pluginID = nil
        episode.webPage = URL(string: "https://www.bilibili.com.fake.example/watch")
        XCTAssertFalse(SourceAdapter.bili.canPlay(episode))
    }

    func testPublicCMSRejectsCustomRulesAndOnlyOpensDirectMedia() throws {
        let cms = try XCTUnwrap(SourceAdapter(api: "csp_AppleCms", origin: origin, address: "https://catalog.example"))
        XCTAssertEqual(cms, .cms(URL(string: "https://catalog.example/api.php/provide/vod/")!))
        XCTAssertNil(SourceAdapter(api: "csp_MacCMS", origin: origin, address: "https://catalog.example"))
        XCTAssertNil(SourceAdapter(api: "csp_AppleCms", origin: origin, address: "https://user@catalog.example"))
        XCTAssertNil(SourceAdapter(api: "csp_AppleCms", origin: origin, address: "https://catalog.example/config.json"))
        XCTAssertNil(SourceAdapter(api: "csp_XPathGuard", origin: origin, address: "https://catalog.example"))
        XCTAssertTrue(cms.canPlay(Episode(name: "短片", value: "https://cdn.example/v.m3u8?a=%2B")))
        XCTAssertFalse(cms.canPlay(Episode(name: "短片", value: "https://cdn.example/web.html")))
        XCTAssertFalse(cms.canPlay(Episode(name: "短片", value: "https://cdn.example/v.mp4", pluginID: "0")))
    }

    func testCMSSearchDoesNotRetainPlaybackAndCustomDetailsFallBackToSpider() async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let adapter = SourceAdapter.cms(URL(string: "https://catalog.example/api.php/provide/vod/")!)
        let search = try await adapter.page(.search("潮汐", 1), client: client)
        XCTAssertEqual(search?.movies.first?.id, "42")
        XCTAssertEqual(search?.movies.first?.lines, [])
        let details = try await adapter.page(.detail("42"), client: client)
        XCTAssertEqual(details?.movies.first?.lines.first?.episodes.first?.value, "https://cdn.example/a.m3u8")
        for action in [Catalog.Action.detail("43"), .detail("44"), .detail("share-token"), .search("缺失", 1)] {
            let rejected = try await adapter.page(action, client: client)
            XCTAssertNil(rejected)
        }
    }

    func testPublicBiliSearchSharesOneResultAndClearingDropsIt() async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let first = try await SourceAdapter.bili.page(.search("潮汐", 1), client: client)
        let repeated = try await SourceAdapter.bili.page(.search("潮汐", 1), client: client)
        XCTAssertEqual(first?.movies.first?.id, "BV1234567890")
        XCTAssertEqual(first, repeated)
        let detail = try await SourceAdapter.bili.page(.detail("BV1234567890"), client: client)
        let episode = try XCTUnwrap(detail?.movies.first?.lines.first?.episodes.first)
        XCTAssertTrue(SourceAdapter.bili.canPlay(episode))
        await client.clearMemory()
        let fresh = try await SourceAdapter.bili.page(.search("潮汐", 1), client: client)
        XCTAssertNotEqual(first, fresh)
    }

    func testDeclaredSearchEscapesKeywordsAndPreservesTheSpiderDetailLink() throws {
        var rules = [
            "搜索模式": "1", "搜索url": "https://film.example/index.php/ajax/suggest?mid=1&wd={wd}&limit=500",
            "搜索标题": #""name":"&&""#, "搜索图片": #""pic":"&&""#,
            "搜索链接": #"https://film.example/detail/+"id":&&,+.html"#,
        ]
        let adapter = try XCTUnwrap(SourceAdapter(api: "csp_XBPQ", origin: origin, options: rules))
        guard case .suggest(let request, let prefix, let suffix) = adapter else { return XCTFail("未识别建议接口") }
        let url = try XCTUnwrap(SourceAdapter.suggestURL(request, keyword: "潮汐 +/A&b"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first { $0.name == "wd" }?.value, "潮汐 +/A&b")
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        let json =
            #"{"list":[{"id":42,"name":"潮汐","pic":"/a.jpg"},{"id":"42","name":"重复"},{"id":"../other","name":"无效"}]}"#
        let page = try SourceAdapter.suggestions(Data(json.utf8), base: url, prefix: prefix, suffix: suffix)
        XCTAssertEqual(page.movies.map(\.id), ["https://film.example/detail/42.html"])
        XCTAssertEqual(page.movies.first?.poster?.absoluteString, "https://film.example/a.jpg")
        XCTAssertThrowsError(
            try SourceAdapter.suggestions(Data("<html>".utf8), base: url, prefix: prefix, suffix: suffix))
        rules["请求头"] = "Cookie"
        XCTAssertNil(SourceAdapter(api: "csp_XBPQ", origin: origin, options: rules))
        rules["请求头"] = nil
        rules["搜索方式"] = "POST"
        XCTAssertNil(SourceAdapter(api: "csp_XBPQ", origin: origin, options: rules))
        rules["搜索方式"] = nil
        rules["搜索url"] = "https://film.example/index.php/ajax/suggest?wd={wd}&token=private"
        XCTAssertNil(SourceAdapter(api: "csp_XBPQ", origin: origin, options: rules))
        rules["搜索url"] = "https://other.example/index.php/ajax/suggest?wd={wd}"
        XCTAssertNil(SourceAdapter(api: "csp_XBPQ", origin: origin, options: rules))
        rules["搜索url"] = "https://film.example/search?wd={wd};post"
        XCTAssertNil(SourceAdapter(api: "csp_XBPQ", origin: origin, options: rules))
    }

    func testDeclaredPanSouEndpointIsNotAppendedTwice() throws {
        let server = "https://share.example/v1/api/search"
        let adapter = try XCTUnwrap(SourceAdapter(api: "csp_S_zpsGuard", origin: origin, options: ["siteUrl": server]))
        guard case .pan(let base) = adapter else { return XCTFail("未识别盘搜") }
        XCTAssertEqual(try PanSearch.request("海", base: base).path, "/v1/api/search")
        XCTAssertNil(SourceAdapter(api: "csp_PanSou", origin: origin, options: ["siteUrl": "https://example.org"]))
        XCTAssertNil(
            SourceAdapter(api: "csp_S_zpsGuard", origin: origin, options: ["siteUrl": server, "token": "private"]))
        XCTAssertThrowsError(try PanSearch.folder(#"yy-pan:[{"url":"https://pan.quark.cn.fake.example/s/test"}]"#))
        XCTAssertThrowsError(try PanSearch.folder(#"yy-pan:[{"url":"https://pan.quark.cn/login"}]"#))
    }

    private func listed(_ id: String) -> Movie {
        Movie(id: id, name: "潮汐", remark: "", summary: "", lines: [])
    }

    func testDirectoryRequiresConsistentPublicSpiderDetailIDs() throws {
        let host = "https://directory.example"
        let first = listed(host + "/voddetail/1.html")
        let second = listed(host + "/voddetail/2.html")
        func learned(_ movies: [Movie], origin: URL = FeedPreset.wang.url) -> PublicCatalogSearch? {
            PublicCatalogSearch(
                api: "csp_AiNewPianKuGuard", key: "AiNewPianKu", origin: origin, declared: nil, movies: movies)
        }
        XCTAssertNotNil(learned([first, second]))
        XCTAssertNil(learned([first, second], origin: origin))
        XCTAssertNil(learned([first]))
        XCTAssertNil(learned([first, first]))
        for invalid in [
            "/voddetail/2.html", "https://other.example/voddetail/2.html", "http://directory.example/voddetail/2.html",
            host + "/voddetail/2.html?token=secret", host + "/voddetail/2.html#part", host + "/voddetail/2/",
            host + "/voddetail/%32.html", host + "/voddetail/../2.html", host + "/voddetail/0.html",
        ] {
            XCTAssertNil(learned([first, listed(invalid)]), invalid)
        }
        for badHost in ["https://user@directory.example", "https://directory.example:443", "https://127.0.0.1"] {
            XCTAssertNil(learned([listed(badHost + "/voddetail/1.html"), listed(badHost + "/voddetail/2.html")]))
        }
        var folder = second
        folder.folder = true
        XCTAssertNil(learned([first, folder]))
        var action = second
        action.action = "login"
        XCTAssertNil(learned([first, action]))
    }

    func testWoggProfilesNeedOriginalPublicDetailURLsBeforeDirectSearch() throws {
        let host = "https://directory.example"
        let ids = [1, 2].map { listed(host + "/index.php/vod/detail/id/\($0).html") }
        for (feed, api) in [(FeedPreset.fan, "csp_WoGGGuard"), (.wang, "csp_AiNewWoggGuard")] {
            func learn(_ rows: [Movie], key: String = "玩偶") -> PublicCatalogSearch? {
                PublicCatalogSearch(api: api, key: key, origin: feed.url, declared: nil, movies: rows)
            }
            let profile = try XCTUnwrap(learn(ids))
            XCTAssertEqual(profile.request("海")?.host, "directory.example")
            XCTAssertNil(learn(ids, key: "其他"))
            XCTAssertNil(learn([listed("1"), listed("2")]))
            XCTAssertNil(learn([ids[0], listed("https://pan.quark.cn/s/test")]))
            XCTAssertNil(profile.page(Data("<title>Just a moment...</title>".utf8)))
            XCTAssertFalse(SourceAdapter.directory(profile).canPlay(Episode(name: "正片", value: host + "/a.mp4")))
        }
    }

    func testAnimationDirectoryKeepsTheExactSpiderIDShapeAndRejectsUnrelatedResults() throws {
        let host = "https://dm84.net"
        let profile = try XCTUnwrap(
            PublicCatalogSearch(
                api: "csp_Dm84Guard", key: "Dm84", origin: FeedPreset.fan.url, declared: nil,
                movies: [listed(host + "/v/12.html"), listed(host + "/v/13.html")]))
        XCTAssertEqual(profile.request("A&B")?.absoluteString, host + "/s----------.html?wd=A%26B")
        let card =
            #"<a href="/v/28.html" class="cover lazy" data-bg="/p.jpg"></a><a class="title" href="/v/28.html">海</a><span class="desc">连载</span>"#
        let page = try XCTUnwrap(profile.page(Data(("<title>海搜索结果 - 动漫巴士</title>" + card).utf8)))
        XCTAssertEqual(page.movies.map(\.id), [host + "/v/28.html"])
        XCTAssertEqual(page.movies.first?.poster?.absoluteString, host + "/p.jpg")
        XCTAssertTrue(page.movies.first?.lines.isEmpty == true)
        XCTAssertNil(profile.page(Data(("<title>热门推荐</title>" + card).utf8)))
        XCTAssertNil(profile.page(Data(("<title>海搜索结果 - 动漫巴士</title>验证码" + card).utf8)))
        XCTAssertNil(
            PublicCatalogSearch(
                api: "csp_Dm84Guard", key: "Dm84", origin: FeedPreset.fan.url, declared: nil,
                movies: [listed("https://elsewhere.example/v/12.html"), listed("https://elsewhere.example/v/13.html")]))
    }

    func testDirectorySearchKeepsOriginalDetailIDsAndFallsBackOnUnexpectedPages() async throws {
        let host = "https://directory.example"
        let profile = try XCTUnwrap(
            PublicCatalogSearch(
                api: "csp_AiNewPianKuGuard", key: "AiNewPianKu", origin: FeedPreset.wang.url, declared: nil,
                movies: [listed(host + "/voddetail/1.html"), listed(host + "/voddetail/2.html")]))
        let adapter = SourceAdapter.directory(profile)
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let page = try await adapter.page(.search("潮汐 +/A&b", 1), client: client)
        XCTAssertEqual(page?.movies.map(\.id), [host + "/voddetail/77.html"])
        XCTAssertEqual(page?.movies.first?.name, "潮汐 & 海")
        XCTAssertEqual(page?.movies.first?.poster?.absoluteString, host + "/cover.jpg")
        XCTAssertEqual(page?.movies.first?.lines, [])
        XCTAssertFalse(adapter.canPlay(Episode(name: "第一集", value: host + "/a.mp4")))
        for action in [Catalog.Action.search("验证", 1), .search("潮汐", 2), .detail("77"), .home, .category("1", 1)] {
            let rejected = try await adapter.page(action, client: client)
            XCTAssertNil(rejected)
        }
    }

    func testDeclaredDriveDirectoriesRejectMirrorsAndKeepSearchReadOnly() throws {
        let host = "https://directory.example"
        let movies = [
            listed(host + "/index.php/vod/detail/id/1.html"), listed(host + "/index.php/vod/detail/id/2.html"),
        ]
        for (api, key) in [("csp_FishCloud", "FishDuoduo"), ("csp_Wogg", "Wogg")] {
            func learn(_ declared: [String]?) -> PublicCatalogSearch? {
                PublicCatalogSearch(api: api, key: key, origin: FeedPreset.fish.url, declared: declared, movies: movies)
            }
            XCTAssertNil(learn(nil))
            XCTAssertNil(learn(["https://other.example"]))
            XCTAssertNil(learn([host + "/?token=secret"]))
            let profile = try XCTUnwrap(learn([host + "/"]))
            let request = try XCTUnwrap(profile.request("海 /+"))
            XCTAssertEqual(request.absoluteString, host + "/index.php/vod/search/page/1/wd/%E6%B5%B7%20%2F%2B.html")
            let card =
                #"<title>搜索结果海</title><div class="module-search-item"><img data-src="/img.jpg"><div class="video-info-header"><a class="video-serial" href="/index.php/vod/detail/id/4.html" title="海">4K</a></div></div>"#
            let page = try XCTUnwrap(profile.page(Data(card.utf8)))
            XCTAssertEqual(page.movies.map(\.id), [host + "/index.php/vod/detail/id/4.html"])
            XCTAssertEqual(page.movies.first?.remark, "4K")
            XCTAssertNil(
                profile.page(
                    Data(card.replacingOccurrences(of: "href=\"/", with: "href=\"https://other.example/").utf8)))
            XCTAssertNil(profile.page(Data(("<title>Just a moment...</title>" + card).utf8)))
            XCTAssertNil(profile.page(Data(card.replacingOccurrences(of: "搜索结果海", with: "热门推荐").utf8)))
        }
        let snail = try XCTUnwrap(
            PublicCatalogSearch(
                api: "csp_WoNiu", key: "WoNiu", origin: FeedPreset.fish.url, declared: [host],
                movies: [listed(host + "/voddetail/1/"), listed(host + "/voddetail/2/")]))
        let html =
            #"<title>搜索海</title><a href="/voddetail/4/" class="video-card" title="海"><div class="video-poster"><img src="/c.jpg"><div class="video-episode">4K WEB</div></div></a>"#
        let page = try XCTUnwrap(snail.page(Data(html.utf8)))
        XCTAssertEqual(page.movies.first?.id, host + "/voddetail/4/")
        XCTAssertEqual(page.movies.first?.remark, "4K WEB")
        XCTAssertNil(snail.page(Data(repeating: 65, count: 1_048_577)))
    }

    func testASecondTitleDoesNotEvictThePreviousSearchAtTheSameStation() async {
        let cache = RecentSearch()
        let site = Site(key: "one", name: "玩偶", api: origin, type: 3, plugin: .jar)
        var station = Station(id: .site(UUID(), site.key), revision: UUID(), name: site.name, site: site, channels: [])
        station.plugins = .init(origin: origin, data: Data())
        let movie = Movie(id: "42", name: "潮汐", remark: "", summary: "", lines: [])
        let page = Page(movies: [movie], categories: [], hasMore: false)
        await cache.save(page, at: station, keyword: "潮汐")
        await cache.save(page, at: station, keyword: "海岸")
        let previous = await cache.page(at: station, keyword: "潮汐")
        XCTAssertEqual(previous, page)
        await cache.clear()
        let cleared = await cache.page(at: station, keyword: "潮汐")
        XCTAssertNil(cleared)
    }
}
