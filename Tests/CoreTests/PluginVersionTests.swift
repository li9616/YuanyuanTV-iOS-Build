import XCTest

@testable import YuanyuanTV

final class PluginVersionTests: XCTestCase {
    private let url = URL(string: "https://example.org/config.json")!

    private func catalog(_ name: String) throws -> Subscription {
        let raw = """
            {"spider":"./shared.jar","sites":[
                {"key":"a","name":"\(name)","api":"csp_A","type":3},
                {"key":"b","name":"B","api":"csp_B","type":3}],
             "lives":[{"url":"./news.m3u"},{"url":"./movies.m3u"}]}
            """
        return try Catalog.subscription(Data(raw.utf8), base: url)
    }

    func testMalformedPluginUpdateCannotReplaceWorkingVODWithJustOneLiveList() throws {
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        let revision = library.homeStation?.revision
        let broken = try Catalog.subscription(
            Data(#"{"sites":[{"key":"a","api":"csp_A","type":3}],"lives":[{"url":"./news.m3u"}]}"#.utf8), base: url)
        XCTAssertThrowsError(try library.install(broken, name: "源", url: url, replacing: feed.id))
        let onlyLive = Subscription(playlists: [.init(name: "新闻", url: url)])
        XCTAssertThrowsError(try library.install(onlyLive, name: "源", url: url, replacing: feed.id))
        XCTAssertEqual(library.homeStation?.name, "原版")
        XCTAssertEqual(library.homeStation?.revision, revision)
        XCTAssertTrue(library.homeStation?.canSearch == true)
    }

    private var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func vault(_ root: URL) -> PluginVersions {
        PluginVersions(directory: root) { data in
            // A deterministic file identifier for the test fixture. The app uses CryptoKit.
            String(data.count) + "-" + data.suffix(25).map { String(format: "%02x", $0) }.joined()
        }
    }

    private var jar: Data {
        get throws {
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Playback/local.jar")
            return try Data(contentsOf: file)
        }
    }

    func testSameURLStaysPinnedUntilAnExplicitUpdateAndOldBytesSurviveRestart() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        let active = library.feeds[0]
        let old = try jar
        let comment = Data("fixture".utf8)
        let new = old.dropLast(2) + Data([UInt8(comment.count), 0]) + comment
        let a = active.catalog.sites[0]
        let b = active.catalog.sites[1]
        let original = try await packages.data(for: a, version: active.version) { old }
        XCTAssertEqual(original, old)
        await packages.confirm(a, version: active.version)
        let next = try await packages.data(for: b, version: active.version) { new }
        XCTAssertEqual(next, old, "Two sites using one plugin must get the same bytes")
        await packages.confirm(b, version: active.version)
        let saved = Listing(origin: Origin.site(feed.id, "b"), movie: Listing.sample.movie)
        library.select(saved.origin)
        library.selectLive(.playlist(feed.id, active.catalog.playlists[1].url))
        library.toggleFavorite(saved)
        library.record(saved, line: saved.movie.lines[0], index: 0, seconds: 30, duration: 120, finished: false)
        let live = library.liveStation?.id
        let update = try await packages.prepare(catalog("新版"), replacing: library.feeds[0]) { _ in new }
        let installed = try library.install(catalog("新版"), name: "源", url: url, replacing: feed.id, prepared: update)
        XCTAssertNil(library.homeStation?.plugins)
        XCTAssertNotNil(installed.previous)
        library.allowPlugins(true, for: feed.id)
        let newer = try await packages.data(for: b, version: library.feeds[0].version) {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(newer, new)
        let file = folder.appendingPathComponent("library.json")
        try library.save(to: file)
        var reopened = try Library.read(from: file)
        let offline = vault(folder)
        let current = reopened.feeds[0]
        try await offline.verify(current, failed: reopened.homeStation)
        try reopened.restore(current)
        XCTAssertEqual(reopened.homeStation?.id, saved.origin)
        XCTAssertEqual(reopened.feeds[0].catalog.sites.first?.name, "原版")
        XCTAssertEqual(reopened.liveStation?.id, live)
        XCTAssertEqual(reopened.history.first?.seconds, 30)
        XCTAssertEqual(reopened.favorites.first?.id, saved.id)
        XCTAssertNotNil(reopened.homeStation?.plugins)
        XCTAssertNotEqual(reopened.homeStation?.revision, current.revision)
        XCTAssertNil(reopened.feeds[0].previous)
        XCTAssertThrowsError(try reopened.restore(current))
        let restored = try await offline.data(for: b, version: reopened.feeds[0].version, frozen: true) {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(restored, old)
    }

    func testBadOrUnreachableUpdateCannotOverwriteConfirmedPackage() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        let active = library.feeds[0]
        let old = try jar
        let site = active.catalog.sites[0]
        _ = try await packages.data(for: site, version: active.version) { old }
        await packages.confirm(site, version: active.version)
        do {
            _ = try await packages.prepare(catalog("新版"), replacing: active) { _ in Data("<html>502</html>".utf8) }
            XCTFail("An HTML error page cannot become the active JAR")
        } catch is PluginVersionError {}
        do {
            _ = try await packages.prepare(catalog("新版"), replacing: active) { _ in throw URLError(.timedOut) }
            XCTFail("Offline updates cannot replace a working plugin")
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        let pinned = try await vault(folder).data(for: site, version: active.version) { throw URLError(.badURL) }
        XCTAssertEqual(pinned, old)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [active.version.uuidString])
    }

    func testUnconfirmedRevisionCannotDisplaceBackupAndRevocationCancelsRollback() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        let active = library.feeds[0]
        let old = try jar
        let site = active.catalog.sites[0]
        _ = try await packages.data(for: site, version: active.version) { old }
        await packages.confirm(site, version: active.version)
        for name in ["待测试", "再次更新"] {
            let next = try catalog(name)
            let update = try await packages.prepare(next, replacing: library.feeds[0]) { _ in old }
            try library.install(next, name: "源", url: url, replacing: feed.id, prepared: update)
            library.allowPlugins(true, for: feed.id)
            XCTAssertEqual(library.feeds[0].previous?.catalog.sites.first?.name, "原版")
        }
        let current = library.feeds[0]
        let staleUpdate = try await packages.prepare(catalog("过期结果"), replacing: current) { _ in old }
        library.allowPlugins(false, for: feed.id)
        XCTAssertNil(library.feeds[0].previous)
        XCTAssertNil(library.homeStation?.plugins)
        XCTAssertThrowsError(try library.restore(current))
        XCTAssertThrowsError(
            try library.install(catalog("过期结果"), name: "源", url: url, replacing: feed.id, prepared: staleUpdate))
        library.removeFeed(feed.id)
        XCTAssertThrowsError(try library.restore(current))
        XCTAssertTrue(library.pluginVersions.isEmpty)
    }

    func testCorruptBackupAndUnseenArchiveNeverSilentlyRedownloadOnRollback() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        let active = library.feeds[0]
        let old = try jar
        let site = active.catalog.sites[0]
        _ = try await packages.data(for: site, version: active.version) { old }
        await packages.confirm(site, version: active.version)
        let update = try await packages.prepare(catalog("新版"), replacing: active) { _ in old }
        try library.install(catalog("新版"), name: "源", url: url, replacing: feed.id, prepared: update)
        library.allowPlugins(true, for: feed.id)
        let version = folder.appendingPathComponent(active.version.uuidString)
        for file in try FileManager.default.contentsOfDirectory(at: version, includingPropertiesForKeys: nil) {
            try Data("corrupt".utf8).write(to: file)
        }
        do {
            try await packages.verify(library.feeds[0], failed: nil)
            XCTFail("Damaged snapshots cannot be promoted")
        } catch is PluginVersionError {}
        do {
            _ = try await packages.data(for: site, version: UUID(), frozen: true) { old }
            XCTFail("Unseen URLs cannot fetch new code under the previous version's trust")
        } catch is PluginVersionError {}
    }

    func testSecondaryScriptAloneCannotRestoreAFeedMissingItsSharedArchive() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        let raw = """
            {"spider":"./shared.jar","sites":[{"key":"js","api":"./main.js","type":3},
                {"key":"a","api":"csp_A","type":3},{"key":"b","api":"csp_B","type":3}]}
            """
        let old = try Catalog.subscription(Data(raw.utf8), base: url)
        let script = old.sites[0]
        let previous = Feed(id: UUID(), name: "源", url: url, catalog: old, pluginsAllowed: true)
        let bytes = try jar
        let update = try await packages.prepare(
            catalog("新版"), replacing: previous,
            legacy: { $0 == script.api ? Data("function home() {}".utf8) : nil }, fetch: { _ in bytes })
        XCTAssertNil(update.previous)
        await packages.confirm(script, version: previous.version)
        let confirmed = try await packages.prepare(catalog("新版"), replacing: previous) { _ in bytes }
        XCTAssertNil(confirmed.previous)

        // A previous app version could already have persisted either kind of partial backup.
        var current = Feed(
            id: previous.id, name: "源", url: url, catalog: try catalog("新版"), pluginsAllowed: true,
            pluginVersion: update.version)
        for manual in [true, false] {
            current.previous = Feed.Backup(
                version: previous.version, catalog: old, confirmed: manual ? [] : [script.key],
                manualPackage: manual ? script.api : nil, lastSite: nil, lastList: nil)
            do {
                try await packages.verify(current, failed: nil)
                XCTFail("Restoring a secondary script alone would disable the shared JAR sites")
            } catch is PluginVersionError {}
        }
        _ = try await packages.data(for: old.sites[1], version: previous.version) { bytes }
        try await packages.verify(current, failed: nil)
    }

    func testFirstUpgradeImportsOldCacheForManualUseOnlyAndRevocationSurvivesRestart() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("library.json")
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        try library.save(to: file)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var feeds = try XCTUnwrap(json["feeds"] as? [[String: Any]])
        feeds[0]["pluginVersion"] = nil
        json["feeds"] = feeds
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        library = try Library.read(from: file)
        let previous = library.feeds[0]
        let old = try jar
        let next = try catalog("新版")
        let packages = vault(folder)
        let update = try await packages.prepare(next, replacing: previous, legacy: { _ in old }, fetch: { _ in old })
        try library.install(next, name: "源", url: url, replacing: feed.id, prepared: update)
        library.allowPlugins(true, for: feed.id)
        let active = library.feeds[0]
        do {
            try await packages.verify(active, failed: library.homeStation)
            XCTFail("A migrated cache cannot count as a successful request")
        } catch is PluginVersionError {}
        try await packages.verify(active, failed: nil)
        try library.restore(active)
        let restored = try await packages.data(for: previous.catalog.sites[0], version: previous.version, frozen: true)
        {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(restored, old)
        let versions = library.pluginVersions
        library.allowPlugins(false, for: feed.id)
        try library.save(to: file)
        library = try Library.read(from: file)
        XCTAssertNil(library.homeStation?.plugins)
        XCTAssertNil(library.feeds[0].previous)
        XCTAssertTrue(library.pluginVersions.isDisjoint(with: versions))
        library.allowPlugins(true, for: feed.id)
        XCTAssertNotNil(library.feeds[0].pluginVersion)
        XCTAssertTrue(library.pluginVersions.isDisjoint(with: versions))
    }

    func testSuccessAtOneSiteCannotAutomaticallyRestoreADifferentSiteUsingSameArchive() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        let active = library.feeds[0]
        let old = try jar
        let site = active.catalog.sites[0]
        _ = try await packages.data(for: site, version: active.version) { old }
        await packages.confirm(site, version: active.version)
        let update = try await packages.prepare(catalog("新版"), replacing: active) { _ in old }
        try library.install(catalog("新版"), name: "源", url: url, replacing: feed.id, prepared: update)
        library.allowPlugins(true, for: feed.id)
        do {
            try await packages.verify(library.feeds[0], failed: library.station(.site(feed.id, "b")))
            XCTFail("An unrelated site sharing the archive cannot cause a rollback")
        } catch is PluginVersionError {}
        try await packages.verify(library.feeds[0], failed: library.homeStation)
    }

    private actor Download {
        var calls = 0
        private var ready: CheckedContinuation<Void, Never>?
        private var resume: CheckedContinuation<Void, Never>?

        func fetch(_ data: Data, paused: Bool = false) async -> Data {
            calls += 1
            ready?.resume()
            if paused { await withCheckedContinuation { resume = $0 } }
            return data
        }

        func waitForStart() async {
            if calls == 0 { await withCheckedContinuation { ready = $0 } }
        }

        func release() { resume?.resume() }
    }

    func testConcurrentSitesCoalesceDownloadsAndRevocationRejectsLateResults() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        let sites = try catalog("原版").sites
        let bytes = try jar
        let first = UUID()
        let second = UUID()
        let fetch = Download()
        try await withThrowingTaskGroup(of: Data.self) { group in
            for i in 0..<30 {
                group.addTask {
                    try await packages.data(for: sites[i % sites.count], version: first) { await fetch.fetch(bytes) }
                }
            }
            for try await result in group { XCTAssertEqual(result, bytes) }
        }
        let count = await fetch.calls
        XCTAssertEqual(count, 1)
        let slow = Download()
        let request = Task {
            try await packages.data(for: sites[0], version: second) { await slow.fetch(bytes, paused: true) }
        }
        await slow.waitForStart()
        await packages.discard(second)
        await slow.release()
        do {
            _ = try await request.value
            XCTFail("A late download cannot recreate a revoked version")
        } catch is CancellationError {} catch is PluginVersionError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(second.uuidString).path))
        let oldRevision = UUID()
        await packages.retire(first, revision: oldRevision)
        do {
            _ = try await packages.data(for: sites[0], version: first, revision: oldRevision) { bytes }
            XCTFail("A stale station should not retrieve the backup")
        } catch PluginVersionError.stale {}
        let restored = try await packages.data(for: sites[0], version: first, revision: UUID(), frozen: true) {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(restored, bytes)
    }

    func testUntrustedFeedMakesNoRequestsAndMissingOrDamagedPinnedFilesNeverRedownload() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        let update = try await packages.prepare(catalog("新版"), replacing: feed) { _ in throw URLError(.badURL) }
        XCTAssertNil(update.previous)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let site = feed.catalog.sites[0]
        let bytes = try jar
        _ = try await packages.data(for: site, version: feed.version) { bytes }
        await packages.confirm(site, version: feed.version)
        let version = folder.appendingPathComponent(feed.version.uuidString)
        let entries = try FileManager.default.contentsOfDirectory(at: version, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(entries.first(where: { $0.pathExtension.isEmpty }))
        try FileManager.default.removeItem(at: file)
        do {
            _ = try await vault(folder).data(for: site, version: feed.version) { bytes }
            XCTFail("Missing confirmed files must not be fetched silently")
        } catch PluginVersionError.damaged {}
    }

    func testScriptAndJARStayIndependentAndOrphanCleanupOnlyRemovesUnusedVersions() async throws {
        let home = root
        let folder = home.appendingPathComponent("StationPlugins", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let packages = vault(folder)
        let archive = try catalog("A").sites[0]
        let js = Site(key: "js", name: "脚本", api: url.appendingPathComponent("main.js"), type: 3, plugin: .javascript)
        let code = Data("function home() { return 1; }".utf8)
        let bytes = try jar
        let version = UUID()
        let abandoned = UUID()
        _ = try await packages.data(for: js, version: version) { code }
        _ = try await packages.data(for: archive, version: version) { bytes }
        _ = try await packages.data(for: js, version: abandoned) { code }
        let library = home.appendingPathComponent("library.json")
        await packages.removeOrphans(keeping: [], libraryAt: library)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(version.uuidString).path))
        try Library().save(to: library)
        await packages.removeOrphans(keeping: [version], libraryAt: library)
        let cached = try await packages.data(for: js, version: version) { Data("new".utf8) }
        XCTAssertEqual(cached, code)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [version.uuidString])
        XCTAssertThrowsError(try PluginVersions.validate(Data("<html>oops</html>".utf8), for: js))
        XCTAssertThrowsError(try PluginVersions.validate(Data(bytes.dropLast(32)), for: archive))
        XCTAssertThrowsError(try PluginVersions.validate(Data(bytes.dropLast(1)), for: archive))
        var prefixed = Data("image placeholder".utf8)
        prefixed.append(bytes)
        XCTAssertNoThrow(try PluginVersions.validate(prefixed, for: archive))
    }

    func testRestoreKeepsSelectionsMadeAfterUpdateWhenChangingFeeds() async throws {
        let folder = root
        defer { try? FileManager.default.removeItem(at: folder) }
        let packages = vault(folder)
        var library = Library()
        let feed = try library.install(catalog("原版"), name: "源", url: url)
        library.allowPlugins(true, for: feed.id)
        let previous = library.feeds[0]
        let bytes = try jar
        let site = previous.catalog.sites[0]
        _ = try await packages.data(for: site, version: previous.version) { bytes }
        await packages.confirm(site, version: previous.version)
        let update = try await packages.prepare(catalog("新版"), replacing: previous) { _ in bytes }
        try library.install(catalog("新版"), name: "异地", url: url, replacing: feed.id, prepared: update)
        library.allowPlugins(true, for: feed.id)
        let second = Origin.site(feed.id, "b")
        let channels = Origin.playlist(feed.id, previous.catalog.playlists[1].url)
        library.select(second)
        library.selectLive(channels)
        let other = try library.install(catalog("其他"), name: "其他", url: url.appendingPathComponent("2"))
        library.useFeed(other.id, for: .live)
        let active = library.feeds[0]
        try await packages.verify(active, failed: nil)
        try library.restore(active)
        XCTAssertEqual(library.homeStation?.id.feedID, other.id)
        XCTAssertEqual(library.liveStation?.id.feedID, other.id)
        library.useFeed(feed.id, for: .vod)
        library.useFeed(feed.id, for: .live)
        XCTAssertEqual(library.homeStation?.id, second)
        XCTAssertEqual(library.liveStation?.id, channels)
    }
}
