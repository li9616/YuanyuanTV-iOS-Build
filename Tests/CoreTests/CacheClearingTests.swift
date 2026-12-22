import XCTest

@testable import YuanyuanTV

final class CacheClearingTests: XCTestCase {
    func testClearingDiscardsSearchResultsAlreadyInFlightAndAcceptsNewOnes() async throws {
        let site = Site(key: "a", name: "站点", api: URL(string: "https://example.org/")!, type: 1)
        let station = Station(id: .site(UUID(), "a"), revision: UUID(), name: site.name, site: site, channels: [])
        let cache = RecentSearch()
        let card = Movie(id: "1", name: "海", remark: "", summary: "", lines: [])
        let page = Page(movies: [card], categories: [], hasMore: false)
        let start = ContinuousClock.now
        await cache.save(page, at: station, keyword: "海")
        let original = await cache.page(at: station, keyword: "海")
        XCTAssertEqual(original, page)

        await cache.clear()
        let cleared = await cache.page(at: station, keyword: "海")
        XCTAssertNil(cleared)
        await cache.save(page, at: station, keyword: "海", started: start)
        let stale = await cache.page(at: station, keyword: "海")
        XCTAssertNil(stale)
        await cache.save(page, at: station, keyword: "海", started: .now)
        let fresh = await cache.page(at: station, keyword: "海")
        XCTAssertEqual(fresh, page)
    }
}
