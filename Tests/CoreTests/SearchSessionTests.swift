import Foundation
import XCTest

@testable import YuanyuanTV

final class SearchSessionTests: XCTestCase {
    func testRecentKeywordsPersistInNewestFirstOrderAndCanBeRemoved() {
        var history = RecentKeywords(rawValue: "invalid")
        XCTAssertTrue(history.terms.isEmpty)
        for n in 1...10 { history.remember("潮汐 \(n)") }
        history.remember(" \n潮汐 3  ")
        history.remember(" \t ")
        var restored = RecentKeywords(rawValue: history.rawValue)
        XCTAssertEqual(restored.terms, [3, 10, 9, 8, 7, 6, 5, 4, 2].map { "潮汐 \($0)" })
        restored.remove("潮汐 10")
        XCTAssertEqual(restored.terms.count, 8)
        XCTAssertFalse(RecentKeywords(rawValue: restored.rawValue).terms.contains("潮汐 10"))
        restored.remove()
        XCTAssertTrue(RecentKeywords(rawValue: restored.rawValue).terms.isEmpty)
    }

    func testSelectingOneSourcePersistsAsResultsAndRetriesArrive() {
        let feed = UUID()
        func source(_ key: String) -> Station {
            Station(id: .site(feed, key), revision: feed, name: "同名站", site: nil, channels: [])
        }
        let movie = Listing.sample.movie
        var results = SearchResults()
        results.receive(source("empty"), movies: [], error: nil)
        results.receive(source("fast"), movies: [movie], error: nil)
        results.receive(source("down"), movies: [], error: "超时")
        results.selected = source("fast").id
        results.receive(source("slow"), movies: [movie], error: nil)
        results.receive(source("fast"), movies: [movie], error: nil)
        XCTAssertEqual(results.groups.map(\.station.id), [source("fast").id, source("slow").id])
        XCTAssertEqual(results.finished.count, 4)
        XCTAssertEqual(results.failures.count, 1)
        results.retryFailures()
        XCTAssertFalse(results.finished.contains(source("down").id))
        XCTAssertEqual(results.finished.count, 3)
        XCTAssertTrue(results.failures.isEmpty)
        results.receive(source("down"), movies: [movie], error: nil)
        XCTAssertEqual(results.visible.map(\.station.id), [source("fast").id])
        results.selected = nil
        XCTAssertEqual(results.visible.map(\.station.id), results.groups.map(\.station.id))
        XCTAssertEqual(results.visible.count, 3)
    }
}
