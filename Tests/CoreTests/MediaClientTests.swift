import Foundation
import XCTest

@testable import YuanyuanTV

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private final class Fixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let poster = request.url?.path == "/catalog" && request.url?.query?.contains("ids=") == true
        // A blocked source stays pending until the search is cancelled.
        if request.url?.path == "/blocked" { return }
        if poster {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in respond() }
        } else {
            respond()
        }
    }

    private func respond() {
        let url = request.url!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String? { items.first(where: { $0.name == key })?.value }
        let payload: String
        switch url.path {
        case "/family":
            payload =
                #"{"sites":[{"type":3,"api":"csp_Dm84Guard","key":"d"},{"type":3,"api":"csp_TuXiaoBei","key":"t"}]}"#
        case "/v/42.html":
            payload = #"<h1><a href="/v/42.html">海岸</a></h1><a href="/p/42-1-1.html">一</a>"#
        case "/list/mip-data":
            payload =
                #"callback({"data":{"items":[{"video_id":17,"name":"潮汐","image":"https://img.example/t.jpg"}]}});"#
        case "/play/17":
            payload = #"<mip-search-video video-src="https://video.example/t.mp4"></mip-search-video><h1>潮汐</h1>"#
        case "/box":
            payload =
                request.value(forHTTPHeaderField: "User-Agent") == "okhttp/4.12.0"
                ? #"{"sites":[{"key":"vod","type":1,"api":"./api"}]}"#
                : "<html><body>网页</body></html>"
        case "/sub":
            payload = #"{"sites":[{"key":"media","type":4,"name":"家庭","api":"./api"}]}"#
        case "/live-only":
            payload = #"{"lives":[{"name":"家庭直播","url":"./tv/live.m3u"},{"url":"./unused"}]}"#
        case "/unused":
            XCTFail("Unselected playlists must not be requested")
            payload = ""
        case "/tv/live.m3u":
            payload = """
                #EXTM3U
                #EXTINF:-1 group-title="风光",海岸线
                ./sea.m3u8
                #EXTINF:-1 group-title="音乐",演奏会
                ./music.m3u8
                """
        case "/api" where value("wd") == "潮汐 A+B":
            payload = #"{"list":[{"vod_id":34,"vod_name":"潮汐"}]}"#
        case "/api" where value("ids") == "34":
            payload =
                #"{"list":[{"vod_id":34,"vod_name":"潮汐","vod_play_from":"蓝光","vod_play_url":"正片$opaque#附录$two+two"}]}"#
        case "/api" where value("play") == "two+two" && value("flag") == "蓝光":
            payload = #"{"parse":0,"url":"https://cdn.example/2.mp4?sig=%2B%2F"}"#
        case "/rotate" where value("play") != nil:
            let host = value("flag") == "代理" ? "127.0.0.1" : "cdn.example"
            payload = #"{"parse":0,"url":"https://\#(host)/\#(UUID()).mp4"}"#
        case "/categories" where value("t") == "movie" && value("pg") == "1":
            payload = #"{"pagecount":2,"list":[{"vod_id":"1","vod_name":"电影","vod_pic":"/cover.jpg"}]}"#
        case "/categories":
            payload = #"{"class":[{"type_id":"movie","type_name":"电影"}],"list":[]}"#
        case "/catalog" where value("ids") == nil:
            payload = """
                {"list":[{"vod_id":"2","vod_name":"海"},
                {"vod_id":"3","vod_name":"山","vod_pic":"/existing.jpg"},
                {"vod_id":"4","vod_name":"日"}]}
                """
        case "/catalog" where value("ids") == "2,4" && value("ac") == "detail":
            payload = """
                {"list":[{"vod_id":"4","vod_name":"日","vod_pic":"/sun.jpg"},
                {"vod_id":"2","vod_name":"海","vod_pic":"/sea.jpg","vod_play_from":"高清","vod_play_url":"正片$https://cdn.example/sea.mp4"}]}
                """
        case "/repeat":
            let id = UUID().uuidString
            payload = #"{"list":[{"vod_id":"\#(id)","vod_name":"潮汐"}]}"#
        case "/huge":
            payload = "too big"
        default:
            payload = ""
        }
        let headers = url.path == "/huge" ? ["Content-Length": "9000000"] : [:]
        let response = HTTPURLResponse(
            url: url, statusCode: payload.isEmpty ? 403 : 200,
            httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class MediaClientTests: XCTestCase {
    private let url = URL(string: "https://media.example/sub")!

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Fixture.self]
        return URLSession(configuration: configuration)
    }

    func testSubscriptionUsesTVBoxUserAgent() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let subscription = try await MediaClient(session: session).subscription(
            at: url.deletingLastPathComponent().appendingPathComponent("box"))
        XCTAssertEqual(subscription.sites.first?.key, "vod")
    }

    func testPluginEpisodesChooseNativeOrWebPlayerAndValidateStation() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let sub = try await client.subscription(at: url.deletingLastPathComponent().appendingPathComponent("family"))
        var library = Library()
        try library.install(sub, name: "家庭", url: url)
        let rabbit = try XCTUnwrap(library.stations.first { $0.site?.source == .rabbit })
        let animation = try XCTUnwrap(library.stations.first { $0.site?.source == .dm84 })
        let home = try await client.page(at: rabbit, for: .home)
        let item = Listing(origin: rabbit.id, movie: try XCTUnwrap(home.movies.first))
        let detail = try await client.details(for: item, at: rabbit)
        XCTAssertEqual(detail.movie.poster, item.movie.poster)
        let direct = try XCTUnwrap(detail.movie.lines.first)
        let media = try await client.playback(for: rabbit.id, at: rabbit, line: direct, index: 0)
        XCTAssertEqual(media, .media(URL(string: "https://video.example/t.mp4")!))
        let page = try await client.page(at: animation, for: .detail("42"))
        let web = try XCTUnwrap(page.movies.first?.lines.first)
        let target = try await client.playback(for: animation.id, at: animation, line: web, index: 0)
        XCTAssertEqual(target, .web(URL(string: "https://dm84.net/p/42-1-1.html")!))
        do {
            _ = try await client.playback(for: animation.id, at: rabbit, line: web, index: 0)
            XCTFail("An outdated station must never open the old page")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("失效"))
        }
    }

    func testSearchToFreshPlayerURL() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let subscription = try await client.subscription(at: url)
        var library = Library()
        try library.install(subscription, name: "家庭", url: url)
        let station = try XCTUnwrap(library.station(library.selection))
        let result = try await client.page(at: station, for: .search("潮汐 A+B", 1))
        let match = Listing(origin: station.id, movie: try XCTUnwrap(result.movies.first))
        library.toggleFavorite(match)
        let listing = try await client.details(for: library.favorites[0], at: station)
        let line = try XCTUnwrap(listing.movie.lines.first)
        let video = try await client.playback(for: listing.origin, at: station, line: line, index: 1)
        XCTAssertEqual(video, .media(URL(string: "https://cdn.example/2.mp4?sig=%2B%2F")!))
    }

    func testPlayerReusesPreparedEpisodeButRefreshesExpiredLinksAndIsolatesRoutes() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let site = Site(key: "a", name: "站点", api: URL(string: "https://media.example/rotate")!, type: 4)
        let origin = Origin.site(UUID(), site.key)
        let revision = UUID()
        let episodes = [Episode(name: "一", value: "a"), Episode(name: "二", value: "b")]
        let lines = ["电影", "高清", "代理", "夸克"].map { Line(name: $0, episodes: episodes) }
        let movie = Movie(id: "1", name: "海", remark: "", summary: "", lines: lines)
        let listing = Listing(origin: origin, movie: movie)
        func route(_ line: Int, revision: UUID) -> PlaybackRoute {
            let station = Station(id: origin, revision: revision, name: site.name, site: site, channels: [])
            return PlaybackRoute(listing: listing, station: station, lineIndex: line, manual: true)
        }
        let current = route(0, revision: revision)
        let first = try await client.playback(for: current, index: 0, intent: .prepare)
        let other = try await client.playback(for: current, index: 1, intent: .play)
        let switched = try await client.playback(for: route(1, revision: revision), index: 0, intent: .play)
        let back = try await client.playback(for: current, index: 0, intent: .play)
        XCTAssertNotEqual(first, other)
        XCTAssertNotEqual(first, switched)
        XCTAssertEqual(first, back)
        let fresh = try await client.playback(for: current, index: 0, intent: .refresh)
        let replay = try await client.playback(for: current, index: 0, intent: .play)
        XCTAssertNotEqual(fresh, first)
        XCTAssertEqual(fresh, replay)
        let updated = try await client.playback(for: route(0, revision: UUID()), index: 0, intent: .play)
        XCTAssertNotEqual(updated, fresh)
        for index in [2, 3] {
            let selected = route(index, revision: revision)
            let a = try await client.playback(for: selected, index: 0, intent: .play)
            let b = try await client.playback(for: selected, index: 0, intent: .play)
            XCTAssertNotEqual(a, b, "Never reuse a loopback proxy or a drive operation")
        }
        do {
            _ = try await client.playback(for: route(3, revision: revision), index: 0, intent: .prepare)
            XCTFail("Drive operations require an explicit selection")
        } catch is MediaError {}
    }

    @MainActor
    func testCrossSiteSearchPublishesChineseMatchesAndSeparateFailures() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let source = """
            {"sites":[{"key":"bad","type":1,"api":"./missing"},
                      {"key":"ok","type":4,"api":"./api"},
                      {"key":"skip","type":1,"api":"./unused","searchable":0}]}
            """
        var library = Library()
        try library.install(Catalog.subscription(Data(source.utf8), base: url), name: "家庭", url: url)
        let station = try XCTUnwrap(library.stations.first)
        let sources = library.searchSources(for: station)
        var hits = [String]()
        var failures = [String]()
        await client.search("  潮汐 A+B \n", in: sources) { site, movies, error in
            if let error { failures.append(error) }
            hits.append(contentsOf: movies.map(\.name))
        }
        XCTAssertEqual(hits, ["潮汐"])
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures.first?.contains("403") == true)
        let pending = Task {
            await client.search("潮汐 A+B", in: sources) { _, _, _ in XCTFail("Cancelled search published") }
        }
        pending.cancel()
        await pending.value
    }

    @MainActor
    func testUncachedFastSiteCanAnswerWhileFirstSixAreBlocked() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let revision = UUID()
        defer { SearchHealth.shared.remove(revision: revision) }
        let sources = (0..<7).map { index in
            let path = index == 6 ? "repeat" : "blocked"
            let api = URL(string: "https://s\(index).example/\(path)")!
            let site = Site(key: "\(index)", name: path, api: api, type: 1)
            return Station(id: .site(revision, site.key), revision: revision, name: path, site: site, channels: [])
        }
        let start = ContinuousClock.now
        var order = [Origin]()
        let search = Task {
            await client.search("海", in: sources) { station, movies, error in
                XCTAssertNil(error)
                XCTAssertFalse(movies.isEmpty)
                print("first uncached result \(start.duration(to: .now))")
                order.append(station.id)
            }
        }
        try await Task.sleep(for: .milliseconds(280))
        search.cancel()
        await search.value
        XCTAssertLessThan(start.duration(to: .now) / .seconds(1), 2.0)
        XCTAssertEqual(order, [sources[6].id])
    }

    func testAggregateSearchAllowsColdStartAndRetryUsesTheFullWindow() {
        let first = MediaClient.SearchWindow.aggregate
        let retry = MediaClient.SearchWindow.full
        XCTAssertEqual(first.limit(for: nil, runtimeReady: false), .seconds(15))
        XCTAssertEqual(first.limit(for: .jar, runtimeReady: true), .seconds(20))
        XCTAssertEqual(first.limit(for: .jar, runtimeReady: false), .seconds(30))
        XCTAssertEqual(retry.limit(for: nil, runtimeReady: false), .seconds(30))
        XCTAssertEqual(retry.limit(for: .jar, runtimeReady: true), .seconds(180))
        XCTAssertEqual(retry.limit(for: .jar, runtimeReady: false), .seconds(180))
    }

    @MainActor
    func testTimedOutSourcesReleaseSlotsForLaterResults() async {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let revision = UUID()
        defer { SearchHealth.shared.remove(revision: revision) }
        let sources = (0...10).map { index in
            let path = index == 10 ? "repeat" : "blocked"
            let api = URL(string: "https://s\(index).example/\(path)")!
            let site = Site(key: "\(index)", name: path, api: api, type: 1)
            return Station(id: .site(revision, site.key), revision: revision, name: path, site: site, channels: [])
        }
        let window = MediaClient.SearchWindow(regular: .milliseconds(300), jar: .seconds(1), startupGrace: .zero)
        var results = SearchResults()
        await MediaClient(session: session).search("海", in: sources, window: window) { station, movies, error in
            results.receive(station, movies: movies, error: error)
        }
        XCTAssertEqual(results.finished.count, sources.count)
        XCTAssertEqual(results.failures.count, 10)
        XCTAssertTrue(results.failures.allSatisfy { $0.reason.contains("超时") })
        XCTAssertEqual(results.groups.map(\.station.id), [sources[10].id])
    }

    @MainActor
    func testRepeatSearchAndSwitchReuseHitsOnlyForTheSameSiteAndRevision() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let data = Data(#"{"sites":[{"key":"media","type":4,"api":"./repeat"}]}"#.utf8)
        let catalog = try Catalog.subscription(data, base: url)
        var library = Library()
        try library.install(catalog, name: "家庭", url: url)
        let station = try XCTUnwrap(library.stations.first)
        var first: [Movie] = []
        await client.search("  潮汐  ", in: [station]) { _, movies, _ in first = movies }
        XCTAssertEqual(first.first?.name, "潮汐")
        let single = try await client.searchPage(at: station, keyword: "潮汐", number: 1)
        XCTAssertEqual(single.movies, first)
        let next = try await client.searchPage(at: station, keyword: "潮汐", number: 2)
        XCTAssertNotEqual(next.movies, first)
        await client.search("潮汐", in: [station]) { _, movies, _ in XCTAssertEqual(movies, first) }
        try library.install(catalog, name: "家庭", url: url)
        let updated = try XCTUnwrap(library.stations.first)
        XCTAssertEqual(updated.id, station.id)
        let fresh = try await client.searchPage(at: updated, keyword: "潮汐", number: 1)
        XCTAssertNotEqual(fresh.movies, first)
        let other = try await client.searchPage(at: updated, keyword: "海岸", number: 1)
        XCTAssertNotEqual(other.movies, fresh.movies)
    }

    func testExpiredEmptyAndUntrustedResultsAreNotReused() async throws {
        let recent = RecentSearch()
        let now = ContinuousClock.now
        let site = Site(key: "a", name: "站点", api: url, type: 3, plugin: .jar)
        let revision = UUID()
        var station = Station(id: .site(UUID(), "a"), revision: revision, name: site.name, site: site, channels: [])
        station.plugins = .init(origin: url, data: Data())
        let empty = Page(movies: [], categories: [], hasMore: false)
        await recent.save(empty, at: station, keyword: "海", now: now)
        let miss = await recent.page(at: station, keyword: "海", now: now)
        XCTAssertNil(miss)
        let card = Movie(id: "1", name: "海", remark: "", summary: "", lines: [])
        let page = Page(movies: [card], categories: [], hasMore: false)
        await recent.save(page, at: station, keyword: "海", now: now)
        let warm = await recent.page(at: station, keyword: "海", now: now + .seconds(119))
        let expired = await recent.page(at: station, keyword: "海", now: now + .seconds(120))
        XCTAssertEqual(warm, page)
        XCTAssertNil(expired)
        station.plugins = nil
        let blocked = await recent.page(at: station, keyword: "海", now: now)
        XCTAssertNil(blocked)
    }

    @MainActor
    func testHomeOpensFirstCategoryAndKeepsFiltersAndPagination() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let api = url.deletingLastPathComponent().appendingPathComponent("categories")
        let site = Site(key: "s", name: "家庭", api: api, type: 1)
        let station = Station(id: .site(UUID(), "s"), revision: UUID(), name: site.name, site: site, channels: [])
        let client = MediaClient(session: session)
        var previews = [StationHome]()
        let home = try await client.home(at: station) { previews.append($0) }
        XCTAssertEqual(previews.count, 1)
        XCTAssertEqual(previews.first?.category, "movie")
        XCTAssertEqual(previews.first?.page.categories, home.page.categories)
        XCTAssertEqual(previews.first?.page.movies, [])
        XCTAssertEqual(home.page.movies.map(\.name), ["电影"])
        XCTAssertEqual(home.category, "movie")
        XCTAssertEqual(home.page.categories.first?.name, "电影")
        XCTAssertTrue(home.page.hasMore)

        let interrupted = Task {
            try await client.home(at: station) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await interrupted.value
            XCTFail("Cancelled home continued to its first category")
        } catch is CancellationError {}
    }

    func testHomeAndSearchFillOnlyMissingPostersByID() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let api = url.deletingLastPathComponent().appendingPathComponent("catalog")
        let site = Site(key: "s", name: "家庭", api: api, type: 1)
        let station = Station(id: .site(UUID(), "s"), revision: UUID(), name: site.name, site: site, channels: [])
        for action in [Catalog.Action.home, .search("海", 1)] {
            let start = ContinuousClock.now
            let page = try await client.page(at: station, for: action)
            print("first list \(action) \(start.duration(to: .now))")
            XCTAssertEqual(page.movies.map { $0.poster?.lastPathComponent }, [nil, "existing.jpg", nil])
            let filled = try await client.fillingPosters(page, site: site, station: station)
            XCTAssertEqual(filled.movies.map { $0.poster?.lastPathComponent }, ["sea.jpg", "existing.jpg", "sun.jpg"])
            let listing = Listing(origin: station.id, movie: filled.movies[0])
            let details = try await client.details(for: listing, at: station)
            XCTAssertEqual(details.movie.lines.first?.episodes.first?.value, "https://cdn.example/sea.mp4")
            let updated = Station(id: station.id, revision: UUID(), name: site.name, site: site, channels: [])
            let old = await client.detailCache.cached(.init(station: updated, movie: listing.movie.id))
            XCTAssertNil(old)
        }
    }

    func testLiveOnlySubscriptionLoadsSelectedListAndRestoresFavorite() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let source = url.deletingLastPathComponent().appendingPathComponent("live-only")
        let catalog = try await client.subscription(at: source)
        var library = Library()
        try library.install(catalog, name: "直播", url: source)
        let station = try XCTUnwrap(library.station(library.selection))
        let home = try await client.page(at: station, for: .home)
        XCTAssertEqual(home.categories.map(\.name), ["风光", "音乐"])
        XCTAssertFalse(home.hasMore)
        let music = try await client.page(at: station, for: .category("音乐", 1))
        XCTAssertEqual(music.movies.map(\.name), ["演奏会"])
        let search = try await client.page(at: station, for: .search("岸", 1))
        XCTAssertEqual(search.movies.map(\.name), ["海岸线"])
        let match = Listing(origin: station.id, movie: try XCTUnwrap(search.movies.first))
        library.toggleFavorite(match)
        let restored = try await client.details(for: library.favorites[0], at: station)
        XCTAssertEqual(restored.movie.lines[0].episodes[0].value, "https://media.example/tv/sea.m3u8")
    }

    func testDirectLinksStayOnTheirOwnOrigin() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        let line = Line(name: "直链", episodes: [Episode(name: "正片", value: "https://example.org/a.mp4")])
        let target = try await client.playback(for: .link, at: nil, line: line, index: 0)
        let url = URL(string: "https://example.org/a.mp4")!
        XCTAssertEqual(target, .media(url))
        let site = Site(key: "a", name: "站点", api: url, type: 1)
        let other = Station(id: .site(UUID(), "a"), revision: UUID(), name: "站点", site: site, channels: [])
        do {
            _ = try await client.playback(for: .link, at: other, line: line, index: 0)
            XCTFail("A direct link must not be sent to a different station")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("失效"))
        }
    }

    func testRejectsOversizeAndBadHTTPWithoutShowingQuery() async {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = MediaClient(session: session)
        for (path, expected) in [("/huge", "8 MB"), ("/missing?key=secret", "403")] {
            do {
                _ = try await client.subscription(at: URL(string: path, relativeTo: url)!.absoluteURL)
                XCTFail("Unusable input must fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("secret"))
            }
        }
    }
}
