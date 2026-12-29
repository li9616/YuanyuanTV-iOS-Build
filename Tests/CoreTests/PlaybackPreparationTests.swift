import Foundation
import XCTest

@testable import YuanyuanTV

private actor Requests {
    var count = 0
    func load() async throws -> Int {
        count += 1
        try await Task.sleep(for: .milliseconds(40))
        return count
    }
}

final class PlaybackPreparationTests: XCTestCase {
    private let station = Station(
        id: .site(UUID(), "station"), revision: UUID(), name: "电影",
        site: Site(key: "station", name: "电影", api: URL(string: "https://tv.example/api")!, type: 4), channels: [])

    func testDefaultAndResumeUseTheSameSourceIndicesAsTheEpisodePicker() {
        let episodes = ["第3集", "第2集", "第1集"].map { Episode(name: $0, value: $0) }
        let movie = Movie(
            id: "movie", name: "Tide", remark: "", summary: "",
            lines: [
                Line(name: "A", episodes: episodes), Line(name: "B", episodes: [episodes[1], episodes[2]]),
            ])
        let listing = Listing(origin: station.id, movie: movie)
        let route = PlaybackRoute(listing: listing, station: station, lineIndex: 0, manual: false)
        func history(_ title: String, finished: Bool = false) -> Played {
            Played(listing: listing, line: "A", episode: title, seconds: 8, duration: 30, finished: finished)
        }
        XCTAssertEqual(route.startingPoint(nil).index, 2)
        XCTAssertEqual(route.startingPoint(history("02")).index, 1)
        XCTAssertEqual(route.startingPoint(history("02")).seconds, 8)
        let finished = route.startingPoint(history("02", finished: true))
        XCTAssertEqual(finished.index, 2)
        XCTAssertEqual(finished.selected, 1)
        XCTAssertEqual(finished.seconds, 0)
        let switched = route.selecting(1, manual: true)
        XCTAssertTrue(switched.manual)
        XCTAssertEqual(switched.startingPoint(history("02")).index, 0)
        XCTAssertEqual(switched.startingPoint(history("03")).index, 1)
        XCTAssertEqual(switched.startingPoint(history("03")).seconds, 0)
    }

    func testCacheCoalescesExpiresEvictsAndDoesNotCacheErrors() async throws {
        let cache = RequestCache<String, Int>(limit: 2, ttl: .seconds(120))
        let counter = Requests()
        async let first = cache.value("a") { try await counter.load() }
        async let second = cache.value("a") { try await counter.load() }
        let results = try await [first, second]
        XCTAssertEqual(results, [1, 1])
        let hit = await cache.cached("a")
        let expired = await cache.cached("a", now: .now + .seconds(121))
        XCTAssertEqual(hit, 1)
        XCTAssertNil(expired)
        for key in ["a", "b", "c"] { await cache.store(1, for: key) }
        let evicted = await cache.cached("a")
        XCTAssertNil(evicted)
        do {
            _ = try await cache.value("failure") { throw MediaError("offline") }
            XCTFail("errors must reach callers")
        } catch {}
        let recovered = try await cache.value("failure") { 7 }
        XCTAssertEqual(recovered, 7)
        await cache.clear()
        let cleared = await cache.cached("failure")
        XCTAssertNil(cleared)
    }

    func testClearStopsLateRequestsAndOneCancelledWaiterDoesNotCancelOthers() async throws {
        let cache = RequestCache<String, Int>(limit: 4, ttl: .seconds(10))
        let (gate, release) = AsyncStream<Void>.makeStream()
        let joined = expectation(description: "Both callers entered the cache")
        joined.expectedFulfillmentCount = 2
        @Sendable func request(_ cache: isolated RequestCache<String, Int>) async throws -> Int {
            joined.fulfill()
            return try await cache.value("x") {
                for await _ in gate {}
                try Task.checkCancellation()
                return 1
            }
        }
        let first = Task { try await request(cache) }
        let other = Task { try await request(cache) }
        await fulfillment(of: [joined], timeout: 5)
        first.cancel()
        release.finish()
        let value = try await other.value
        XCTAssertEqual(value, 1)
        guard case .failure(is CancellationError) = await first.result else {
            return XCTFail("cancelled waiter received content")
        }

        let (late, finish) = AsyncStream<Void>.makeStream()
        let started = expectation(description: "Second request started")
        let stale = Task {
            try await cache.value("y") {
                started.fulfill()
                for await _ in late {}
                return 2
            }
        }
        await fulfillment(of: [started], timeout: 5)
        await cache.clear()
        finish.finish()
        guard case .failure(is CancellationError) = await stale.result else {
            return XCTFail("cleared request received content")
        }
        let cached = await cache.cached("y")
        XCTAssertNil(cached)
    }

    func testCancellationDuringResultDeliveryWinsOverSuccess() async {
        let (caches, sender) = AsyncStream<RequestCache<String, Int>>.makeStream()
        let caller = Task {
            for await cache in caches { return try await cache.value("x") { 1 } }
            throw MediaError("missing cache")
        }
        // keep runs after the flight is removed, immediately before the waiters are resumed.
        let cache = RequestCache<String, Int>(limit: 1, ttl: .seconds(10)) { _ in
            caller.cancel()
            return true
        }
        sender.yield(cache)
        sender.finish()
        guard case .failure(is CancellationError) = await caller.result else {
            return XCTFail("a cancelled page consumed the completed response")
        }
    }

    func testPrewarmingRequiresReadOnlyPlaybackAndNeverGuessesAnAdjacentEpisode() {
        let vod = Episode(name: "第2集", value: "https://cdn.example/2.m3u8")
        let line = Line(name: "高清", episodes: [vod, Episode(name: "第3集", value: "next")])
        XCTAssertTrue(station.canPrepare(line, index: 0))
        XCTAssertFalse(station.canPrepare(line, index: 2))
        XCTAssertFalse(station.canPrepare(Line(name: "夸克原画", episodes: [vod]), index: 0))
        for value in ["https://pan.quark.cn/s/123", "https://drive.uc.cn/s/1", "push://video", "https://x/login?id=1"] {
            XCTAssertFalse(
                station.canPrepare(Line(name: "蓝光", episodes: [Episode(name: "01", value: value)]), index: 0))
        }
        var plugin = station.site!
        plugin.plugin = .jar
        let unknown = Station(id: station.id, revision: station.revision, name: "未知", site: plugin, channels: [])
        XCTAssertFalse(unknown.canPrepare(line, index: 0))
        var web = vod
        web.webPage = URL(string: vod.value)
        XCTAssertFalse(station.canPrepare(Line(name: "官网", episodes: [web]), index: 0))
        XCTAssertTrue(Opening.canPrefetch(live: false, drive: false, resume: 0, intro: 0))
        XCTAssertFalse(Opening.canPrefetch(live: true, drive: false, resume: 0, intro: 0))
        XCTAssertFalse(Opening.canPrefetch(live: false, drive: true, resume: 0, intro: 0))
        XCTAssertFalse(Opening.canPrefetch(live: false, drive: false, resume: 42, intro: 0))
        XCTAssertFalse(Opening.canPrefetch(live: false, drive: false, resume: 0, intro: 30))
    }

    func testPreparationAndAutomaticFallbackSkipAccountBoundEndpointsAndOperations() throws {
        let episode = Episode(name: "01", value: "opaque")
        let line = Line(name: "电影", episodes: [episode])
        func source(api: String, ext: String = "") throws -> Station {
            var site = try XCTUnwrap(station.site)
            site.api = try XCTUnwrap(URL(string: api))
            site.ext = ext
            return Station(id: station.id, revision: station.revision, name: site.name, site: site, channels: [])
        }
        let api = "https://tv.example/player"
        for candidate in [
            try source(api: api + "?access_token=example"),
            try source(api: api + "/%4Cogin"),
            try source(api: api, ext: #"{"cookie":"example"}"#),
        ] {
            XCTAssertFalse(candidate.canPrepare(line, index: 0))
            XCTAssertNil(candidate.backup(for: "01", lines: [line], ranked: [0], excluding: []))
        }
        for name in ["网盘原画", "登录后播放", "转存", "雲盤"] {
            XCTAssertFalse(station.canPrepare(Line(name: name, episodes: [episode]), index: 0))
        }
        let action = Line(name: "线路", episodes: [Episode(name: "请先登录", value: "opaque")])
        XCTAssertFalse(station.canPrepare(action, index: 0))
        XCTAssertTrue(try source(api: api + "?format=json", ext: "{}").canPrepare(line, index: 0))
    }

    func testSameEpisodeMatchesAcrossOrderAndRejectsAmbiguousNamesSeasonsAndExtras() {
        func line(_ names: [String]) -> Line {
            Line(name: "高清", episodes: names.map { Episode(name: $0, value: $0) })
        }
        XCTAssertEqual(line(["第 2 集", "第1集"]).match("01"), 1)
        XCTAssertEqual(line(["S02E03", "S01E03"]).match("第2季第03集"), 0)
        XCTAssertNil(line(["S02E03"]).match("第3集"))
        XCTAssertNil(line(["第1集", "1"]).match("01"))
        XCTAssertNil(line(["第2集预告"]).match("第2集"))
        XCTAssertNil(line(["预告"]).match("正片"))
        XCTAssertNil(line(["第1集", "第1集"]).match("第1集"))
        XCTAssertEqual(line(["特别篇", "开场"]).match("开场"), 1)
    }

    @MainActor
    func testQualityPrefersStablePlaybackWithHistoryAndNetworkIsolation() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let quality = PlaybackQuality(defaults: defaults)
        let line = Line(name: "一次性链接-signed", episodes: [Episode(name: "01", value: "https://cdn.example/1")])
        let second = Line(name: "备用", episodes: [Episode(name: "第1集", value: "https://cdn.example/2")])
        let lines = [line, second]
        let key = PlaybackQuality.Key(station, line: line.name, network: .wifi)
        let fast = PlaybackQuality.Key(station, line: second.name, network: .wifi)
        quality.record(key, .started(3.5, mpv: false))
        quality.record(fast, .started(0.8, mpv: true))
        XCTAssertEqual(quality.preferred(lines, at: station, network: .wifi, history: nil), 1)
        XCTAssertEqual(quality.preferred(lines, at: station, network: .wifi, history: line.name), 0)
        XCTAssertEqual(quality.preferred(lines, at: station, network: .cellular, history: nil), 0)
        XCTAssertEqual(quality.entry(fast)?.mpv, true)
        quality.record(fast, .stall)
        quality.record(fast, .recovered)
        quality.record(fast, .failed)
        XCTAssertEqual(quality.preferred(lines, at: station, network: .wifi, history: nil), 0)
        XCTAssertNil(defaults.data(forKey: "playbackQuality.v1"), "Opening a frame should not synchronously save")
        await quality.pending?.value
        XCTAssertEqual(PlaybackQuality(defaults: defaults).entry(fast)?.failures, 1)
        let bytes = try JSONEncoder().encode(
            defaults.dictionaryRepresentation().values.compactMap { $0 as? Data }
                .map { String(decoding: $0, as: UTF8.self) })
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("signed"))
        quality.record(fast, .recovered)
        let stale = quality.pending
        quality.remove(revision: station.revision)
        await stale?.value
        XCTAssertNil(quality.entry(fast))
        XCTAssertNil(PlaybackQuality(defaults: defaults).entry(fast))
    }

    func testAutomaticEngineAndProbeBoundaries() {
        XCTAssertFalse(Opening.prefersMPV(name: "video.mp4", drive: false))
        XCTAssertTrue(Opening.prefersMPV(name: "movie.MKV", drive: false))
        XCTAssertTrue(Opening.prefersMPV(name: "video.mp4", drive: false, complexTracks: true))
        XCTAssertFalse(Opening.prefersMPV(name: "movie.mkv", drive: false, remembered: false))
        XCTAssertTrue(Opening.prefersMPV(name: "movie.mp4", drive: true))
        var probe = Opening.DirectProbe()
        let now = ContinuousClock.now
        XCTAssertTrue(probe.allowed(at: now))
        for _ in 0..<2 { probe.record(success: false, at: now) }
        XCTAssertFalse(probe.allowed(at: now))
        XCTAssertTrue(probe.allowed(at: now + .seconds(601)))
        probe.record(success: true, at: now)
        XCTAssertTrue(probe.allowed(at: now))
    }

    func testFallbackOnlySelectsTheSameReadOnlyEpisodeOnce() {
        func line(_ name: String, _ titles: [String]) -> Line {
            Line(name: name, episodes: titles.map { Episode(name: $0, value: "https://cdn.example/main.m3u8") })
        }
        let lines = [
            line("已失败", ["1"]), line("夸克", ["1"]), line("预告", ["第2集"]),
            line("重复", ["1", "01"]), line("备用", ["02", "第1集"]),
        ]
        let match = station.backup(for: "01", lines: lines, ranked: [0, 1, 2, 3, 4], excluding: [0])
        XCTAssertEqual(match?.line, 4)
        XCTAssertEqual(match?.episode, 1)
        XCTAssertNil(station.backup(for: "01", lines: lines, ranked: [0, 1, 2, 3, 4], excluding: [0, 4]))
    }

    func testShortBufferDoesNotOverrideDriveLiveOrUnstableNetworks() {
        XCTAssertTrue(
            Opening.fastStart(live: false, drive: false, constrained: false, starts: 3, stalls: 0, failures: 0))
        XCTAssertFalse(
            Opening.fastStart(live: true, drive: false, constrained: false, starts: 3, stalls: 0, failures: 0))
        XCTAssertFalse(
            Opening.fastStart(live: false, drive: true, constrained: false, starts: 3, stalls: 0, failures: 0))
        XCTAssertFalse(
            Opening.fastStart(live: false, drive: false, constrained: true, starts: 3, stalls: 0, failures: 0))
        XCTAssertFalse(
            Opening.fastStart(live: false, drive: false, constrained: false, starts: 3, stalls: 2, failures: 0))
        XCTAssertFalse(
            Opening.fastStart(live: false, drive: false, constrained: false, starts: 0, stalls: 0, failures: 0))
    }
}
