import Foundation
import XCTest

@testable import YuanyuanTV

final class SearchHealthTests: XCTestCase {
    @MainActor
    func testSearchStatusDistinguishesEmptyAnswersFromPluginIncompatibility() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let health = SearchHealth(defaults: defaults)
        let station = source("one", revision: UUID(), jar: true)
        XCTAssertNil(health.lastSearch(at: station))
        health.record(station, count: 0, seconds: 1, failed: true, incompatible: true)
        XCTAssertEqual(health.lastSearch(at: station), .incompatible)
        health.record(station, count: 0, seconds: 1, failed: true)
        XCTAssertEqual(health.lastSearch(at: station), .failed)
        health.record(station, count: 0, seconds: 1, failed: false)
        XCTAssertEqual(health.lastSearch(at: station), .empty)
        health.record(station, count: 4, seconds: 1, failed: false)
        health.record(station, count: 0, seconds: 2, failed: false, firstPage: false)
        XCTAssertEqual(health.lastSearch(at: station), .results)
        XCTAssertNil(health.lastSearch(at: source("one", revision: UUID(), jar: true)))
        health.remove(revision: station.revision)
        XCTAssertNil(health.lastSearch(at: station))
    }

    private func source(_ key: String, revision: UUID, name: String = "private", jar: Bool = false) -> Station {
        let api = URL(string: "https://private.example/api?token=secret")!
        let site = Site(key: key, name: name, api: api, type: jar ? 3 : 1, plugin: jar ? .jar : nil)
        return Station(id: .site(revision, key), revision: revision, name: site.name, site: site, channels: [])
    }

    @MainActor
    func testDirectSearchDoesNotQueueBehindColdJavaAfterEmptyOrFailedAnswers() async {
        let revision = UUID()
        let health = SearchHealth.shared
        defer { health.remove(revision: revision) }
        let sites = (0..<32).map { source(String($0), revision: revision, jar: true) }
        let direct = Set(sites.suffix(2).map(\.id))
        health.record(sites[30], count: 0, seconds: 1, failed: true)
        health.record(sites[31], count: 0, seconds: 1, failed: false)
        let ranked = await MediaClient.searchQueue(sites, direct: direct)
        XCTAssertEqual(ranked[5].id, sites[31].id)
        XCTAssertEqual(ranked[9].id, sites[30].id)
        XCTAssertEqual(ranked.filter { !direct.contains($0.id) }.map(\.id), sites.prefix(30).map(\.id))
        XCTAssertEqual(ranked.count, sites.count)
    }

    @MainActor
    func testSearchQueueKeepsProvenHitsAndFeedOrderWithoutDirectSites() async {
        let revision = UUID()
        let health = SearchHealth.shared
        defer { health.remove(revision: revision) }
        let sites = (0..<90).map { source(String($0), revision: revision, jar: true) }
        let cold = await MediaClient.searchQueue(sites, direct: [])
        XCTAssertEqual(cold.map(\.id), sites.map(\.id))
        for site in sites.prefix(10) { health.record(site, count: 1, seconds: 1, failed: false) }
        let direct = Set(sites.suffix(2).map(\.id))
        let ranked = await MediaClient.searchQueue(sites, direct: direct)
        XCTAssertEqual(ranked.prefix(5).map(\.id), sites.prefix(5).map(\.id))
        XCTAssertEqual(ranked.prefix(10).filter { direct.contains($0.id) }.map(\.id), sites.suffix(2).map(\.id))
        health.record(sites[89], count: 5, seconds: 0.1, failed: false)
        let warm = await MediaClient.searchQueue(sites, direct: direct)
        XCTAssertEqual(warm.first?.id, sites[89].id)
        XCTAssertEqual(warm[9].id, sites[88].id)
        XCTAssertEqual(warm.filter { !direct.contains($0.id) }.map(\.id), sites.prefix(88).map(\.id))
    }

    @MainActor
    func testFastHitsFirstAndFailedSourcesLastWithStableTies() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let health = SearchHealth(defaults: defaults)
        let revision = UUID()
        let sites = ["down", "slow", "fast", "unknown", "many", "tie"].map { source($0, revision: revision) }
        XCTAssertEqual(health.ordered(sites).map(\.id), sites.map(\.id))
        health.record(sites[0], count: 0, seconds: 1, failed: true)
        health.record(sites[1], count: 3, seconds: 6, failed: false)
        health.record(sites[2], count: 3, seconds: 1, failed: false)
        health.record(sites[4], count: 40, seconds: 8, failed: false)
        health.record(sites[5], count: 20, seconds: 60, failed: false)
        XCTAssertEqual(health.ordered(sites).map { $0.site?.key }, ["fast", "slow", "many", "tie", "unknown", "down"])
        health.remove(revision: revision)
        XCTAssertEqual(health.ordered(sites).map(\.id), sites.map(\.id))
    }

    @MainActor
    func testEmptyAnswersDoNotOutrankUsefulOrUntriedSources() async throws {
        let revision = UUID()
        let health = SearchHealth.shared
        defer { health.remove(revision: revision) }
        let sites = ["empty", "new", "useful"].map { source($0, revision: revision) }
        for _ in 0..<10 { health.record(sites[0], count: 0, seconds: 0.05, failed: false) }
        health.record(sites[2], count: 1, seconds: 2, failed: false)
        XCTAssertEqual(health.ordered(sites).map(\.id), [sites[2].id, sites[1].id, sites[0].id])
    }

    @MainActor
    func testOneMissDoesNotEraseFastHitsButRepeatedMissesFade() async {
        let revision = UUID()
        let health = SearchHealth.shared
        defer { health.remove(revision: revision) }
        let sites = (0..<90).map { source(String($0), revision: revision) }
        let fast = sites[16]
        for _ in 0..<10 { health.record(fast, count: 2, seconds: 0.02, failed: false) }
        health.record(fast, count: 0, seconds: 0.02, failed: false)
        XCTAssertEqual(health.ordered(sites).first?.id, fast.id)
        for _ in 0..<8 { health.record(fast, count: 0, seconds: 0.02, failed: false) }
        XCTAssertEqual(health.ordered(sites).last?.id, fast.id)
    }

    @MainActor
    func testUntriedSourcesKeepFeedOrderRegardlessOfLabels() async {
        let revision = UUID()
        let health = SearchHealth.shared
        defer { health.remove(revision: revision) }
        let drives = (0..<16).map { source(String($0), revision: revision, name: "站\($0)┃4K") }
        let sites =
            drives + [
                source("plain", revision: revision, name: "站┃秒播"),
                source("pan", revision: revision, name: "站┃综合"),
            ]
        XCTAssertEqual(health.ordered(sites).map(\.id), sites.map(\.id))
        let proven = [drives[13], drives[4], drives[7], drives[0]]
        for (index, station) in proven.enumerated() {
            health.record(station, count: 1, seconds: Double(index), failed: false)
        }
        let ranked = health.ordered(sites)
        let top = Set(proven.map(\.id))
        XCTAssertEqual(ranked.prefix(4).map(\.id), proven.map(\.id))
        XCTAssertEqual(ranked.dropFirst(4).map(\.id), sites.filter { !top.contains($0.id) }.map(\.id))
    }

    @MainActor
    func testOnlyOpaquePerRevisionScoresSurviveRestartAndRemoval() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let health = SearchHealth(defaults: defaults)
        let key = "https://private.example/api?token=secret"
        let first = source(key, revision: UUID())
        let second = source(key, revision: UUID())
        let other = source("other", revision: second.revision)
        health.record(first, count: 2, seconds: 1, failed: false)
        health.record(second, count: 3, seconds: 1, failed: false)
        health.remove(revision: first.revision)
        let restored = SearchHealth(defaults: defaults)
        XCTAssertEqual(restored.ordered([other, first, second]).map(\.id), [second.id, other.id, first.id])
        let values = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        for (name, value) in values {
            XCTAssertFalse(name.contains("private"))
            let bytes = try XCTUnwrap(value as? Data)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("secret"))
        }
        restored.remove(revision: second.revision)
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
    }
}
