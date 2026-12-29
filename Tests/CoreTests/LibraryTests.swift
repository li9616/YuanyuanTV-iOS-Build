import Foundation
import XCTest

@testable import YuanyuanTV

final class LibraryTests: XCTestCase {
    private let api = URL(string: "https://test.example/a")!
    private var site: Site { Site(key: "s", name: "原站", api: api, type: 1) }

    func testBuiltInChoicesRespectExistingFeedsAndManualRemovalAcrossRestarts() throws {
        var library = Library()
        XCTAssertEqual(library.availablePresets.map(\.name), ["饭太硬", "王二小", "摸鱼儿"])
        XCTAssertEqual(library.defaultPreset?.name, "饭太硬")
        let current = try XCTUnwrap(Catalog.webURL("http://www.饭太硬.net/tv"))
        let first = try library.install(Subscription(sites: [site]), name: "我的饭太硬", url: current)
        let feed = try library.install(
            Subscription(sites: [site]), name: "自定义鱼", url: URL(string: "http://fish.y456y.com/"))
        XCTAssertNil(library.defaultPreset)
        XCTAssertEqual(library.availablePresets.map(\.name), ["王二小"])
        library.removeFeed(first.id)
        library.removeFeed(feed.id)
        let restored = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(library))
        XCTAssertTrue(restored.feeds.isEmpty)
        XCTAssertNil(restored.defaultPreset)
        XCTAssertEqual(restored.availablePresets.map(\.name), ["王二小"])
        XCTAssertEqual(restored.availablePresets.first?.url.absoluteString, "https://9280.kstore.vip/newwex.json")
    }

    func testBuiltInLinksDoNotMergeDistinctSignedOrLocalSubscriptions() throws {
        var library = Library()
        let catalog = Subscription(sites: [site])
        try library.install(catalog, name: "文件", url: nil)
        try library.install(catalog, name: "分组", url: URL(string: "http://fish.y456y.com/?group=1"))
        XCTAssertNil(library.defaultPreset)
        XCTAssertEqual(library.availablePresets.count, 3)
        let fish = try XCTUnwrap(library.availablePresets.first { $0.name == "摸鱼儿" })
        library.hidePreset(fish)
        XCTAssertEqual(library.availablePresets.count, 2)
        try library.install(catalog, name: "摸鱼儿", url: fish.url)
        XCTAssertEqual(library.feeds.count, 3)
        XCTAssertEqual(library.homeStation?.id.feedID, library.feeds.last?.id)
    }

    func testOnlyFishLocalPlaylistUsesItsOwnTrustedService() throws {
        let json = Data(
            """
            {"spider":"./plugin.jar","sites":[{"key":"ALLLive","api":"csp_ALLLive","type":3}],
            "lives":[{"url":"http://127.0.0.1:5266/iptv.m3u"},{"url":"https://example.org/live.m3u"}]}
            """.utf8)
        var library = Library()
        let catalog = try Catalog.subscription(json, base: FeedPreset.fish.url)
        let fish = try library.install(catalog, name: "鱼", url: FeedPreset.fish.url)
        let local = try XCTUnwrap(library.liveStation)
        let remote = try XCTUnwrap(library.liveStations.last)
        XCTAssertNil(library.liveService(for: local.id)?.plugins)
        XCTAssertNil(library.liveService(for: remote.id))
        library.allowPlugins(true, for: fish.id)
        let second = try library.install(catalog, name: "其他订阅", url: api)
        XCTAssertNil(library.liveService(for: try XCTUnwrap(second.preferred(.live))))
        let service = try XCTUnwrap(library.liveService(for: local.id))
        XCTAssertEqual(service.id, .site(fish.id, "ALLLive"))
        XCTAssertNotNil(service.plugins)
        library.allowPlugins(false, for: fish.id)
        XCTAssertNil(library.liveService(for: local.id)?.plugins)
    }

    func testSavedFishSubscriptionGetsNativeSitesWithoutLosingTrustOrBookmarks() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("library.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let data = Data(
            """
            {"spider":"./plugin.jar","sites":[
            {"key":"Douban","api":"csp_PianDan","indexs":1,"type":3},
            {"key":"Kan360","api":"csp_Kan360","type":3},
            {"key":"Wogg","api":"csp_Wogg","type":3}]}
            """.utf8)
        let url = FeedPreset.fish.url
        var old = try Catalog.subscription(data, base: api)
        old.plugins = .init(origin: url, data: data)
        var library = Library()
        let feed = try library.install(old, name: "家庭", url: url)
        library.allowPlugins(true, for: feed.id)
        let saved = Listing(origin: .site(feed.id, "Kan360"), movie: Listing.sample.movie)
        library.select(saved.origin)
        library.toggleFavorite(saved)
        try library.save(to: file)
        let restored = try Library.read(from: file)
        XCTAssertEqual(restored.homeStation?.id, saved.origin)
        XCTAssertEqual(restored.favorites.first?.id, saved.id)
        XCTAssertEqual(restored.homeStation?.site?.source, .film360)
        XCTAssertEqual(restored.station(.site(feed.id, "Douban"))?.site?.publicCharts, true)
        XCTAssertEqual(restored.station(.site(feed.id, "Wogg"))?.plugins, old.plugins)
    }

    func testAddingMixedVodFeedKeepsPreviouslySelectedLiveList() throws {
        var library = Library()
        let other = api.appendingPathComponent("second")
        let mixed = Subscription(
            sites: [site], playlists: [.init(name: "新闻", url: api), .init(name: "体育", url: other)])
        try library.install(mixed, name: "甲", url: api)
        let first = try XCTUnwrap(library.feeds.first?.id)
        library.selectLive(.playlist(first, other))
        try library.install(mixed, name: "乙", url: other)
        let second = try XCTUnwrap(library.feeds.last?.id)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(library.homeStation?.id, .site(second, "s"))
        XCTAssertEqual(library.liveStation?.id, .playlist(first, other))
        let updated = Subscription(sites: [site], playlists: [.init(name: "体育", url: api)])
        try library.install(updated, name: "甲", url: api, replacing: first)
        XCTAssertEqual(library.homeStation?.id, .site(second, "s"))
        XCTAssertEqual(library.liveStation?.id, .playlist(first, api))
    }

    func testMixedFeedsSwitchIndependentlyWithoutReinstallingOrLosingData() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("library.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let secondURL = api.appendingPathComponent("second")
        let catalog = Subscription(
            sites: [site, Site(key: "more", name: "剧集", api: api, type: 1)],
            playlists: [.init(name: "新闻", url: api), .init(name: "体育", url: secondURL)],
            plugins: .init(origin: api, data: Data([0])))
        var library = Library()
        try library.install(catalog, name: "饭太硬", url: api)
        let first = try XCTUnwrap(library.feeds.first?.id)
        library.allowPlugins(true, for: first)
        library.select(.site(first, "more"))
        let saved = Listing(origin: .site(first, "more"), movie: Listing.sample.movie)
        library.toggleFavorite(saved)
        library.record(saved, line: saved.movie.lines[0], index: 0, seconds: 8, duration: 24, finished: false)
        try library.install(catalog, name: "摸鱼儿", url: secondURL, for: .live)
        let second = try XCTUnwrap(library.feeds.last?.id)
        XCTAssertEqual(library.liveStation?.id, .playlist(second, api))
        XCTAssertEqual(library.homeStation?.id, saved.origin)
        XCTAssertEqual(library.homeFeed?.stations(for: .vod).map(\.id), [.site(first, "s"), saved.origin])
        library.selectLive(.playlist(second, secondURL))
        library.useFeed(second, for: .vod)
        let home = try XCTUnwrap(library.homeStation)
        XCTAssertEqual(home.id, .site(second, "s"))
        XCTAssertEqual(library.homeFeed?.stations(for: .vod).map(\.id), [home.id, .site(second, "more")])
        XCTAssertEqual(library.searchSources(for: home).map(\.id), [.site(second, "s"), .site(second, "more")])
        library.useFeed(first, for: .live)
        XCTAssertEqual(library.liveStation?.id, .playlist(first, api))
        try library.save(to: file)
        library = try Library.read(from: file)
        XCTAssertEqual(library.feeds.map(\.url), [api, secondURL])
        XCTAssertEqual(library.homeStation?.id, home.id)
        XCTAssertEqual(library.homeFeed?.id, second)
        XCTAssertEqual(library.liveStation?.id, .playlist(first, api))
        library.useFeed(first, for: .vod)
        library.useFeed(second, for: .live)
        XCTAssertEqual(library.homeStation?.id, saved.origin)
        XCTAssertEqual(library.liveStation?.id, .playlist(second, secondURL))
        XCTAssertEqual(library.feeds.first?.pluginsAllowed, true)
        XCTAssertNotEqual(library.feeds.last?.pluginsAllowed, true)
        library.removeFeed(second)
        XCTAssertEqual(library.liveStation?.id, .playlist(first, api))
        XCTAssertEqual(library.homeStation?.id, saved.origin)
        XCTAssertEqual(library.history.first?.seconds, 8)
        XCTAssertEqual(library.favorites.first?.id, saved.id)
    }

    func testUpgradeKeepsBothPreviousChoicesWhenSwitchingAwayAndBack() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let other = api.appendingPathComponent("second")
        let mixed = Subscription(
            sites: [site, Site(key: "more", name: "剧集", api: api, type: 1)],
            playlists: [.init(name: "新闻", url: api), .init(name: "体育", url: other)])
        var library = Library()
        let first = try library.install(mixed, name: "甲", url: api)
        let previous = Origin.site(first.id, "more")
        let sports = Origin.playlist(first.id, other)
        library.select(previous)
        library.selectLive(sports)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(library)) as? [String: Any])
        var feeds = try XCTUnwrap(old["feeds"] as? [[String: Any]])
        feeds[0]["lastSite"] = nil
        feeds[0]["lastList"] = nil
        old["feeds"] = feeds
        try JSONSerialization.data(withJSONObject: old).write(to: file)
        library = try Library.read(from: file)
        let second = try library.install(mixed, name: "乙", url: other)
        library.useFeed(second.id, for: .live)
        library.useFeed(first.id, for: .vod)
        library.useFeed(first.id, for: .live)
        XCTAssertEqual(library.homeStation?.id, previous)
        XCTAssertEqual(library.liveStation?.id, sports)
        library.useFeed(second.id, for: .vod)
        library.useFeed(second.id, for: .live)
        library.removeFeed(second.id)
        XCTAssertEqual(library.homeStation?.id, previous)
        XCTAssertEqual(library.liveStation?.id, sports)
    }

    func testRemovingVodFallsBackToPlayableFeedEvenWhenFirstSavedFeedIsLiveOnly() throws {
        var library = Library()
        let liveOnly = Subscription(playlists: [.init(name: "直播", url: api)])
        try library.install(liveOnly, name: "频道", url: api)
        let live = try XCTUnwrap(library.liveStation?.id)
        try library.install(Subscription(sites: [site]), name: "甲", url: nil)
        let vod = try XCTUnwrap(library.homeStation?.id)
        try library.install(Subscription(sites: [site]), name: "乙", url: nil)
        library.removeFeed(try XCTUnwrap(library.homeStation?.id.feedID))
        XCTAssertEqual(library.homeStation?.id, vod)
        XCTAssertEqual(library.selection, vod)
        XCTAssertEqual(library.liveStation?.id, live)
    }

    func testLiveChoiceDoesNotChangeHomeOrSearchAndSurvivesRelaunch() throws {
        var library = Library()
        let mixed = Subscription(sites: [site], playlists: [.init(name: "新闻", url: api)])
        try library.install(mixed, name: "甲", url: api)
        let home = try XCTUnwrap(library.selection)
        let news = try XCTUnwrap(library.liveStation)
        let text = "体育,#genre#\n比赛,https://video.example/1#https://video.example/2"
        let channels = try Catalog.subscription(Data(text.utf8), base: api)
        try library.install(channels, name: "乙", url: nil)
        XCTAssertEqual(library.selection, home)
        XCTAssertEqual(library.liveStations.map(\.name), ["新闻", "乙"])
        let sport = try XCTUnwrap(library.liveStation)
        XCTAssertEqual(sport.channels.first?.lines.count, 2)
        library.selectLive(news.id)
        library.selectLive(home)
        XCTAssertEqual(library.selection, home)
        let restored = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(library))
        XCTAssertEqual(restored.liveStation?.id, news.id)
        library.removeFeed(try XCTUnwrap(home.feedID))
        XCTAssertEqual(library.liveStation?.id, sport.id)
        XCTAssertNil(library.homeStation)
        XCTAssertNil(library.homeFeed)
        library.removeFeed(try XCTUnwrap(sport.id.feedID))
        XCTAssertNil(library.liveStation)
    }

    func testFormerPlaylistSelectionOpensInLiveAndLeavesAPlayableHome() throws {
        let mixed = Subscription(
            sites: [site],
            playlists: [.init(name: "新闻", url: api), .init(name: "体育", url: api.appendingPathComponent("sport"))])
        var library = Library()
        try library.install(mixed, name: "甲", url: api)
        let playlist = try XCTUnwrap(library.stations.last)
        library.select(playlist.id)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(library)) as? [String: Any])
        old.removeValue(forKey: "liveSelection")
        library = try JSONDecoder().decode(Library.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(library.liveStation?.id, playlist.id)
        XCTAssertEqual(library.homeStation?.site?.key, site.key)
        library.select(try XCTUnwrap(library.homeStation?.id))
        XCTAssertEqual(library.liveStation?.id, playlist.id)
    }

    func testReplacingAnActivePlaylistKeepsTheMatchingListFromItsFeed() throws {
        var library = Library()
        try library.install(Subscription(sites: [site], playlists: [.init(name: "新闻", url: api)]), name: "甲", url: api)
        let other = api.appendingPathComponent("other")
        let sports = Subscription(playlists: [.init(name: "体育", url: other)])
        try library.install(sports, name: "乙", url: other)
        let id = try XCTUnwrap(library.liveStation?.id.feedID)
        let replacement = Subscription(playlists: [.init(name: "体育", url: other.appendingPathComponent("new"))])
        try library.install(replacement, name: "乙", url: other, replacing: id)
        XCTAssertEqual(library.liveStation?.id.feedID, id)
        XCTAssertEqual(library.homeStation?.site?.key, site.key)
    }

    func testLookupUsesOnlyTheMatchingFeedAndCurrentPluginPermission() throws {
        var library = Library()
        var jar = site
        jar.plugin = .jar
        let catalog = Subscription(
            sites: [jar], playlists: [.init(name: "体育", url: api, userAgent: "Fixture")],
            channels: [.init(id: "x", name: "本地", remark: "", summary: "", lines: [])],
            plugins: .init(origin: api, data: Data([0])))
        try library.install(catalog, name: "甲", url: nil)
        let first = try XCTUnwrap(library.selection)
        try library.install(catalog, name: "乙", url: nil)
        let second = try XCTUnwrap(library.selection)
        library.allowPlugins(true, for: try XCTUnwrap(second.feedID))
        XCTAssertNil(library.station(first)?.plugins)
        XCTAssertNotNil(library.station(second)?.plugins)
        for station in library.stations {
            let result = try XCTUnwrap(library.station(station.id))
            XCTAssertEqual(result.name, station.name)
            XCTAssertEqual(result.userAgent, station.userAgent)
            XCTAssertEqual(result.channels, station.channels)
            XCTAssertEqual(result.revision, station.revision)
            XCTAssertEqual(result.plugins, station.plugins)
        }
        library.removeFeed(try XCTUnwrap(second.feedID))
        XCTAssertNil(library.station(second))
        XCTAssertNil(library.station(.playlist(try XCTUnwrap(first.feedID), api.appendingPathComponent("other"))))
    }

    func testFailedRefreshKeepsLibraryAndDifferentFeedsDoNotMix() throws {
        var library = Library()
        try library.install(Subscription(sites: [site]), name: "甲", url: api)
        let first = try XCTUnwrap(library.selection)
        let originalRevision = try XCTUnwrap(library.station(first)?.revision)
        let line = Line(name: "高清", episodes: [.init(name: "第 2 集", value: "volatile-url")])
        let movie = Movie(id: "18", name: "电影", poster: nil, remark: "", summary: "", lines: [line])
        let original = Listing(origin: first, movie: movie)
        library.toggleFavorite(original)
        library.record(original, line: line, index: 0, seconds: 15, duration: 60, finished: false)
        XCTAssertThrowsError(try library.install(Subscription(skipped: 5), name: "失败", url: api))
        XCTAssertEqual(library.feeds[0].name, "甲")
        XCTAssertEqual(library.station(first)?.revision, originalRevision)
        XCTAssertEqual(library.selection, first)
        var changed = site
        changed.name = "新站"
        try library.install(Subscription(sites: [changed]), name: "甲", url: api)
        XCTAssertEqual(library.selection, first)
        XCTAssertEqual(library.feeds.count, 1)
        XCTAssertEqual(library.station(first)?.name, "新站")
        XCTAssertNotEqual(library.station(first)?.revision, originalRevision)
        try library.install(Subscription(sites: [site]), name: "乙", url: api.appendingPathComponent("b"))
        let second = try XCTUnwrap(library.selection)
        XCTAssertNotEqual(second, first)
        let other = Listing(origin: second, movie: movie)
        library.toggleFavorite(other)
        library.record(other, line: line, index: 0, seconds: 27, duration: 60, finished: false)
        XCTAssertEqual(library.history.map(\.seconds), [27, 15])
        XCTAssertEqual(library.favorites.map(\.id), [other.id, original.id])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(library), as: UTF8.self).contains("volatile-url"))
        library.removeFeed(try XCTUnwrap(second.feedID))
        library.toggleFavorite(other)
        library.record(other, line: line, index: 0, seconds: 33, duration: 60, finished: false)
        XCTAssertEqual(library.selection, first)
        XCTAssertEqual(library.history.map(\.id), [original.id])
        XCTAssertEqual(library.favorites.map(\.id), [original.id])
        XCTAssertThrowsError(
            try library.install(Subscription(sites: [site]), name: "乙", url: api, replacing: second.feedID))
    }

    func testHomeSurvivesRestartButNotUpdateOrRevocation() throws {
        var library = Library()
        let raw =
            #"{"spider":"./tv.jar","sites":[{"key":"a","api":"csp_A","type":3},{"key":"b","api":"csp_B","type":3}]}"#
        let catalog = try Catalog.subscription(Data(raw.utf8), base: api)
        try library.install(catalog, name: "甲", url: api)
        let id = try XCTUnwrap(library.feeds.first?.id)
        let origin = Origin.site(id, "a")
        XCTAssertNil(library.station(origin)?.homeKey)
        library.allowPlugins(true, for: id)
        let station = try XCTUnwrap(library.station(origin))
        let key = try XCTUnwrap(station.homeKey)
        let next = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(library))
        XCTAssertEqual(next.station(origin)?.homeKey, key)
        XCTAssertNotEqual(library.station(.site(id, "b"))?.homeKey, key)
        var sample = Listing.sample.movie
        sample.posterHeaders = ["Cookie": "secret"]
        var home = StationHome(page: Page(movies: [sample], categories: [], hasMore: false))
        let movie = try XCTUnwrap(home.snapshot(for: station)?.page.movies.first)
        XCTAssertNil(movie.posterHeaders)
        XCTAssertTrue(movie.lines.isEmpty)
        var setting = sample
        setting.action = "settings"
        home.page.movies = [setting, sample]
        XCTAssertEqual(home.snapshot(for: station)?.page.movies, [movie])
        home.page.movies = [setting]
        XCTAssertNil(home.snapshot(for: station))
        home.page.movies = []
        XCTAssertNil(home.snapshot(for: station))
        library.allowPlugins(false, for: id)
        XCTAssertNil(library.station(origin)?.homeKey)
        library.allowPlugins(true, for: id)
        XCTAssertNotEqual(library.station(origin)?.homeKey, key)
        let trusted = library.station(origin)?.homeKey
        try library.install(catalog, name: "甲", url: api)
        library.allowPlugins(true, for: id)
        XCTAssertNotEqual(library.station(origin)?.homeKey, trusted)
        library.removeFeed(id)
        XCTAssertNil(library.station(origin))
    }

    func testFeedSearchHonorsTrustKeepsCurrentFirstAndDoesNotMixSubscriptions() throws {
        var library = Library()
        let raw = """
            {"spider":"./plugins.jar","sites":[
                {"key":"index","type":3,"api":"csp_Index","indexs":1,"searchable":0},
                {"key":"drive","type":3,"api":"csp_Drive","quickSearch":0},
                {"key":"s","type":1,"api":"./api"}],"lives":[{"url":"./m3u"}]}
            """
        let catalog = try Catalog.subscription(Data(raw.utf8), base: api)
        try library.install(catalog, name: "甲", url: api)
        let id = try XCTUnwrap(library.feeds.first?.id)
        try library.install(catalog, name: "乙", url: api.appendingPathComponent("two"))
        let index = try XCTUnwrap(library.station(.site(id, "index")))
        XCTAssertEqual(library.searchSources(for: index).map(\.id), [.site(id, "s")])
        library.allowPlugins(true, for: id)
        let selected = try XCTUnwrap(library.station(.site(id, "s")))
        XCTAssertEqual(library.searchSources(for: selected).map(\.id), [.site(id, "s"), .site(id, "drive")])
        library.allowPlugins(false, for: id)
        XCTAssertEqual(library.searchSources(for: index).map(\.id), [.site(id, "s")])
    }

    @MainActor
    func testWarmUpFromIndexOrPlaylistStaysInTrustedFeedAndPrioritizesUsefulSites() async throws {
        let raw = """
            {"spider":"./plugins.jar","sites":[
                {"key":"index","type":3,"api":"csp_Index","indexs":1},
                {"key":"direct","type":1,"api":"./api"},
                {"key":"recent","type":3,"api":"csp_Recent"},
                {"key":"fast","type":3,"api":"csp_Fast"},
                {"key":"push_agent","type":3,"api":"csp_Push"},
                {"key":"js","type":3,"api":"./index.js"}],"lives":[{"url":"./list.m3u"}]}
            """
        let catalog = try Catalog.subscription(Data(raw.utf8), base: api)
        var library = Library()
        try library.install(catalog, name: "甲", url: api)
        let first = try XCTUnwrap(library.selection?.feedID)
        library.allowPlugins(true, for: first)
        try library.install(catalog, name: "乙", url: api.appendingPathComponent("b"))
        let id = try XCTUnwrap(library.selection?.feedID)
        XCTAssertTrue(library.warmUpCandidates.isEmpty)
        library.allowPlugins(true, for: id)
        let fast = try XCTUnwrap(library.station(.site(id, "fast")))
        defer { SearchHealth.shared.remove(revision: fast.revision) }
        SearchHealth.shared.record(fast, count: 4, seconds: 0.2, failed: false)
        XCTAssertEqual(library.warmUpCandidates.map(\.id), [fast.id, .site(id, "recent"), .site(id, "index")])
        library.select(.site(id, "direct"))
        XCTAssertEqual(library.warmUpCandidates.first?.id, fast.id)
        let recent = Listing(origin: .site(id, "recent"), movie: Listing.sample.movie)
        library.record(recent, line: recent.movie.lines[0], index: 0, seconds: 5, duration: 60, finished: false)
        library.select(try XCTUnwrap(library.stations.last?.id))
        XCTAssertEqual(library.warmUpCandidates.map(\.id), [recent.origin, fast.id])
        library.select(fast.id)
        XCTAssertEqual(library.warmUpCandidates.first?.id, fast.id)
        library.allowPlugins(false, for: id)
        XCTAssertTrue(library.warmUpCandidates.isEmpty)
    }

    func testHistoryKeepsPosterRefererWithoutPersistingCredentials() throws {
        var library = Library()
        try library.install(Subscription(sites: [site]), name: "家庭", url: api)
        let origin = try XCTUnwrap(library.selection)
        var movie = Listing.sample.movie
        movie.poster = api
        movie.posterHeaders = [
            "Referer": "https://movie.example/", "User-Agent": "Mobile",
            "Cookie": "secret", "authorization": "private", "X-API-Key": "token",
        ]
        library.toggleFavorite(Listing(origin: origin, movie: movie))
        let restored = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(library))
        XCTAssertEqual(
            restored.favorites.first?.movie.posterHeaders,
            [
                "Referer": "https://movie.example/", "User-Agent": "Mobile",
            ])
        movie.posterHeaders = ["Referer": "https://movie.example/?access_token=secret"]
        let saved = Listing(origin: origin, movie: movie).snapshot
        XCTAssertNil(saved.movie.posterHeaders?["Referer"])
    }

    func testResumeOnlyOnSameEpisodeAndNeverAfterCompletion() throws {
        var library = Library()
        let line = Line(name: "a", episodes: [Episode(name: "1", value: "url"), Episode(name: "2", value: "url2")])
        library.record(.sample, line: line, index: 1, seconds: 4.75, duration: 20, finished: false)
        library.record(.sample, line: line, index: 0, seconds: .nan, duration: .infinity, finished: false)
        library.record(.sample, line: line, index: -1, seconds: 10, duration: 20, finished: false)
        let entry = try XCTUnwrap(library.history.first)
        XCTAssertEqual(entry.index(in: line), 1)
        XCTAssertEqual(entry.resume(in: line, at: 1), 4.75)
        XCTAssertEqual(entry.resume(in: line, at: 0), 0)
        XCTAssertEqual(entry.resume(in: line, at: 2), 0)
        var alternate = line
        alternate.episodes.reverse()
        XCTAssertEqual(entry.index(in: alternate), 0)
        XCTAssertEqual(entry.resume(in: alternate, at: 0), 4.75)
        let numbered = Line(name: "b", episodes: [Episode(name: "第02集", value: "new")])
        XCTAssertEqual(entry.index(in: numbered), 0)
        XCTAssertEqual(entry.resume(in: numbered, at: 0), 4.75)
        let ambiguous = Line(name: "c", episodes: numbered.episodes + line.episodes)
        XCTAssertNil(entry.index(in: ambiguous))
        XCTAssertEqual(entry.resume(in: ambiguous, at: 2), 0)
        let otherSeason = Line(name: "d", episodes: [Episode(name: "S02E02", value: "other")])
        XCTAssertEqual(entry.resume(in: otherSeason, at: 0), 0)
        library.record(.sample, line: line, index: 1, seconds: 21, duration: 20, finished: true)
        XCTAssertEqual(library.history.count, 1)
        XCTAssertEqual(library.history.first?.fraction, 1)
        XCTAssertEqual(library.history.first?.resume(in: line, at: 1), 0)
        library.forget()
        XCTAssertTrue(library.history.isEmpty)
    }

    func testReturningToStartResetsThisEpisodeWithoutReplacingHistoryOnFailedStart() {
        var library = Library()
        let line = Line(name: "a", episodes: [Episode(name: "1", value: "a"), Episode(name: "2", value: "b")])
        library.record(.sample, line: line, index: 0, seconds: 0, duration: 90, finished: false)
        XCTAssertTrue(library.history.isEmpty)
        library.record(.sample, line: line, index: 1, seconds: 31, duration: 90, finished: false)
        library.record(.sample, line: line, index: 0, seconds: 0, duration: 90, finished: false)
        XCTAssertEqual(library.history.first?.seconds, 31)
        library.record(.sample, line: line, index: 1, seconds: 0, duration: 90, finished: false)
        XCTAssertEqual(library.history.first?.seconds, 0)
    }

    func testLocalPersistenceSurvivesRestartAndDetectsDamage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.json")
        var library = try Library.read(from: url)
        let file = Listing.single(.file(Data([0xF1, 42])), name: "短片", address: "id", remark: "网盘")
        library.toggleFavorite(file)
        library.record(file, line: file.movie.lines[0], index: 0, seconds: 63, duration: .nan, finished: false)
        try library.save(to: url)
        let restored = try Library.read(from: url)
        XCTAssertEqual(restored.favorites, [file])
        XCTAssertEqual(restored.history.first?.seconds.playTime, "01:03")
        XCTAssertEqual(restored.history.first?.duration, 0)
        XCTAssertEqual(Double(7265).playTime, "2:01:05")
        try Data("corrupt".utf8).write(to: url)
        XCTAssertThrowsError(try Library.read(from: url))
    }

    func testProgressWritesLeaveCatalogUntouchedAndSurviveDeletion() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.json")
        var library = Library()
        let line = Listing.sample.movie.lines[0]
        library.record(.sample, line: line, index: 0, seconds: 8, duration: 24, finished: false)
        try library.save(to: url, historyOnly: true)
        XCTAssertEqual(try Library.read(from: url).history.first?.seconds, 8)

        let list = try Catalog.subscription(Data("影片,https://c.example/a.mp4".utf8), base: api)
        try library.install(list, name: "家庭", url: api)
        try library.save(to: url)
        let catalog = try Data(contentsOf: url)
        let origin = try XCTUnwrap(library.selection)
        let item = Listing(origin: origin, movie: list.channels[0])
        library.record(item, line: item.movie.lines[0], index: 0, seconds: 12, duration: 80, finished: false)
        try library.save(to: url, historyOnly: true)
        XCTAssertEqual(try Data(contentsOf: url), catalog)
        XCTAssertEqual(try Library.read(from: url).history.map(\.seconds), [12, 8])
        library.removeFeed(try XCTUnwrap(origin.feedID))
        try library.save(to: url)
        XCTAssertEqual(try Library.read(from: url).history.map(\.seconds), [8])
    }

    func testRefreshAndLookupOfChannel() async throws {
        let list = try Catalog.subscription(Data("片名,https://c.example/movie.mp4".utf8), base: api)
        var library = Library()
        try library.install(list, name: "频道", url: nil)
        let origin = try XCTUnwrap(library.selection)
        let listing = Listing(origin: origin, movie: try XCTUnwrap(list.channels.first))
        library.toggleFavorite(listing)
        let restored = try await MediaClient().details(for: library.favorites[0], at: library.station(origin))
        XCTAssertEqual(restored, listing)
        let target = try await MediaClient().playback(
            for: origin, at: library.station(origin),
            line: restored.movie.lines[0], index: 0)
        XCTAssertEqual(target, .media(URL(string: "https://c.example/movie.mp4")!))
        library.removeFeed(try XCTUnwrap(origin.feedID))
        do {
            _ = try await MediaClient().playback(
                for: origin, at: library.station(origin),
                line: restored.movie.lines[0], index: 0)
            XCTFail("Deleted stations must not play cached addresses")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("失效"))
        }
    }

    func testMixedLiveAndVodKeepsBothStations() throws {
        let config = """
            {"sites":[{"key":"s","name":"短片","type":1,"api":"./api"}],
             "lives":[{"name":"家庭直播","type":0,"url":"./live.m3u"},
                      {"name":"失效","url":"file:///a.txt"}]}
            """
        let catalog = try Catalog.subscription(Data(config.utf8), base: api)
        var library = Library()
        try library.install(catalog, name: "我的订阅", url: api)
        XCTAssertEqual(catalog.skipped, 1)
        XCTAssertEqual(library.stations.map(\.name), ["短片", "家庭直播"])
        XCTAssertNotNil(library.stations.first?.site)
    }
}
