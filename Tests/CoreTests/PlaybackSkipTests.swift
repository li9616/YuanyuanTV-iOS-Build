import XCTest

@testable import YuanyuanTV

final class PlaybackSkipTests: XCTestCase {
    func testEarlyResumeMustLandNearTheSavedTimeAndRespectTheFinalStart() {
        let skip = PlaybackSkip(opening: 75, ending: 90)
        XCTAssertNil(skip.earlyResume(0))
        XCTAssertNil(skip.earlyResume(.infinity))
        XCTAssertNil(skip.earlyResume(30))
        XCTAssertNil(skip.earlyResume(75))
        XCTAssertEqual(skip.earlyResume(78)?.tolerance, 3)
        XCTAssertEqual(skip.earlyResume(300, exact: true)?.tolerance, 0)
        XCTAssertFalse(skip.earlyResume(300, exact: true)?.landed(at: 299, target: 300) == true)
        XCTAssertFalse(PlaybackSkip().earlyResume(3)?.landed(at: 0, target: 3) == true)
        let early = skip.earlyResume(300)
        XCTAssertTrue(early?.landed(at: 299, target: 300) == true)
        for position in [Double.nan, 0, 240, 302] {
            XCTAssertFalse(early?.landed(at: position, target: 300) == true)
        }
        // The saved episode might have been replaced by a shorter clip.
        for duration in [Double.nan, 180, 330] {
            let target = skip.start(resume: 300, duration: duration)
            XCTAssertFalse(early?.landed(at: 300, target: target) == true)
        }
    }

    func testResumeKeepsProgressAndRestartsFromOpeningInsideCredits() {
        let skip = PlaybackSkip(opening: 75, ending: 90)
        XCTAssertEqual(skip.start(resume: 0, duration: 2700), 75)
        XCTAssertEqual(skip.start(resume: 30, duration: 2700), 75)
        XCTAssertEqual(skip.start(resume: 300, duration: 2700), 300)
        XCTAssertEqual(skip.end(duration: 2700), 2610)
        XCTAssertEqual(skip.start(resume: 2610, duration: 2700), 75)
        XCTAssertEqual(skip.start(resume: .nan, duration: 2700), 75)
    }

    func testShortExtrasAndUnknownDurationsNeverJumpPastContent() {
        let skip = PlaybackSkip(opening: 75, ending: 90)
        for duration in [Double.nan, .infinity, -1, 0] {
            XCTAssertEqual(skip.start(resume: 20, duration: duration), 0)
            XCTAssertNil(skip.end(duration: duration))
        }
        XCTAssertEqual(skip.start(resume: 20, duration: 100), 20)
        XCTAssertNil(skip.end(duration: 100))
        XCTAssertNil(PlaybackSkip().end(duration: 100))
        XCTAssertEqual(PlaybackSkip.limit(for: 24), 11)
        XCTAssertEqual(PlaybackSkip.limit(for: 899), 180)
        XCTAssertEqual(PlaybackSkip.limit(for: 900), 360)
        XCTAssertEqual(PlaybackSkip.limit(for: 1800), 600)
    }

    func testSettingsArePrivatePerTitleAndStationAndCanBeCleared() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let feed = UUID()
        let id = Listing.ID(origin: .site(feed, "site-key"), movie: "private-movie-id")
        let other = Listing.ID(origin: .site(feed, "other"), movie: id.movie)
        let next = Listing.ID(origin: id.origin, movie: "next")
        let skip = PlaybackSkip(opening: 31, ending: 60)
        skip.save(for: id, defaults: defaults)
        XCTAssertEqual(PlaybackSkip.load(for: id, defaults: defaults), skip)
        XCTAssertEqual(PlaybackSkip.load(for: other, defaults: defaults), PlaybackSkip())
        XCTAssertEqual(PlaybackSkip.load(for: next, defaults: defaults), PlaybackSkip())
        let stored = String(describing: defaults.persistentDomain(forName: suite))
        XCTAssertFalse(stored.contains("site-key"))
        XCTAssertFalse(stored.contains(id.movie))
        PlaybackSkip().save(for: id, defaults: defaults)
        XCTAssertEqual(PlaybackSkip.load(for: id, defaults: defaults), PlaybackSkip())
    }
}
