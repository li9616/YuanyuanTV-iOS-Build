import XCTest

@testable import YuanyuanTV

final class PlaybackLayoutTests: XCTestCase {
    func testNextEpisodeUsesTheNumberedOrderWithoutRenumberingSourceIDs() {
        let episodes = EpisodeGroups(["S02E01", "S01E02", "S01E01"])
        XCTAssertEqual(episodes.first, 2)
        XCTAssertEqual(episodes.next(after: 2), 1)
        XCTAssertEqual(episodes.next(after: 1), 0)
        XCTAssertNil(episodes.next(after: 0))
        XCTAssertNil(episodes.next(after: -1))
        XCTAssertNil(EpisodeGroups([]).first)
        XCTAssertNil(EpisodeGroups(["01"]).next(after: 0))
    }

    func testChannelsAndAmbiguousEpisodesPreserveTheOriginalSequence() {
        let live = EpisodeGroups(["3", "2", "1"], live: true)
        XCTAssertEqual(live.indices(season: nil, reversed: true), [0, 1, 2])
        XCTAssertEqual(live.next(after: 0), 1)
        for titles in [["03", "特别篇", "01"], ["S02E01", "01"], ["第2集", "第1集", "01"]] {
            let episodes = EpisodeGroups(titles)
            XCTAssertEqual(episodes.indices(season: nil, reversed: false), Array(titles.indices))
            XCTAssertEqual(episodes.next(after: 0), 1)
        }
    }

    func testSeasonAndDirectionKeepOriginalPlaybackIndices() {
        let episodes = EpisodeGroups(["S02E02", "第1季第2集", "S02E01", "预告", "S01E01"])
        XCTAssertEqual(episodes.seasons, [1, 2])
        XCTAssertEqual(episodes.indices(season: 2, reversed: false), [2, 0])
        XCTAssertEqual(episodes.indices(season: 1, reversed: true), [1, 4])
        XCTAssertEqual(episodes.indices(season: nil, reversed: true), [4, 3, 2, 1, 0])
        XCTAssertEqual(EpisodeGroups(["03", "02", "01"]).indices(season: nil, reversed: false), [2, 1, 0])
        XCTAssertEqual(EpisodeGroups([]).indices(season: nil, reversed: true), [])
    }

    func testHoldingSpeedRemainsBoundedAndLocksOnlyOnUpwardDrag() {
        XCTAssertEqual(HoldSpeed(horizontal: 0, vertical: 0).rate, 2)
        XCTAssertEqual(HoldSpeed(horizontal: -500, vertical: 12).rate, 0.5)
        XCTAssertEqual(HoldSpeed(horizontal: 500, vertical: -10).rate, 3)
        XCTAssertFalse(HoldSpeed(horizontal: 36, vertical: 45).locked)
        XCTAssertTrue(HoldSpeed(horizontal: 36, vertical: -54).locked)
    }

    func testRatesUseElapsedTimeAndResetOnSourceChanges() {
        var speed = DownloadSpeed()
        let start = ContinuousClock.now
        XCTAssertNil(speed.sample(bytes: 10_000, video: false, now: start))
        XCTAssertEqual(speed.sample(bytes: 14_096, video: false, now: start + .seconds(2)), "2 KB/s")
        XCTAssertNil(speed.sample(bytes: 128, video: true, now: start + .seconds(3)))
        XCTAssertEqual(speed.sample(bytes: 1_572_992, video: true, now: start + .seconds(4)), "1.5 MB/s")
        XCTAssertEqual(speed.sample(bytes: 1_572_992, video: true, now: start + .seconds(5)), "0 KB/s")
        XCTAssertNil(speed.sample(bytes: 0, video: true, now: start + .seconds(6)))
    }

    func testLandscapeWorksInPortraitWindowWithoutDoubleRotation() {
        var layout = PlaybackLayout()
        XCTAssertFalse(layout.needsRotation(windowIsWide: false))
        XCTAssertFalse(layout.needsRotation(windowIsWide: true))
        layout.toggleLandscape()
        XCTAssertTrue(layout.needsRotation(windowIsWide: false))
        XCTAssertFalse(layout.needsRotation(windowIsWide: true))
        layout.toggleLandscape()
        XCTAssertFalse(layout.needsRotation(windowIsWide: false))
    }

    func testTabletCanExpandTheVideoWithoutRotatingTheScene() {
        var layout = PlaybackLayout()
        layout.toggleLandscape(windowIsWide: true, split: true)
        XCTAssertEqual(layout.forcedWide, true)
        XCTAssertFalse(layout.needsRotation(windowIsWide: true))
        layout.toggleLandscape(windowIsWide: true)
        XCTAssertNil(layout.forcedWide)
        XCTAssertTrue(layout.isWide(windowIsWide: true))
    }

    func testLockDuringRotationKeepsLandscapeAndRemembersTheManualChoice() {
        var layout = PlaybackLayout()
        layout.toggleLandscape()
        layout.lock(windowIsWide: false)
        layout.toggleLandscape()
        XCTAssertTrue(layout.isLocked)
        XCTAssertTrue(layout.needsRotation(windowIsWide: false))
        XCTAssertFalse(layout.needsRotation(windowIsWide: true))
        layout.unlock()
        XCTAssertEqual(layout.forcedWide, true)
        XCTAssertFalse(layout.isLocked)
    }

    func testLockFreezesEitherShapeAndReleasesBackToAutomatic() {
        for wide in [true, false] {
            var layout = PlaybackLayout()
            layout.lock(windowIsWide: wide)
            XCTAssertTrue(layout.needsRotation(windowIsWide: !wide))
            XCTAssertFalse(layout.needsRotation(windowIsWide: wide))
            layout.unlock()
            XCTAssertFalse(layout.needsRotation(windowIsWide: !wide))
            XCTAssertNil(layout.forcedWide)
        }
    }

    func testExitNaturalLandscapeAndLockBeforeUIKitResizes() {
        var layout = PlaybackLayout()
        layout.toggleLandscape(windowIsWide: true)
        XCTAssertFalse(layout.isWide(windowIsWide: true))
        XCTAssertTrue(layout.needsRotation(windowIsWide: true))
        layout.lock(windowIsWide: true)
        XCTAssertEqual(layout.lockedWide, false)
        layout.unlock()
        layout.toggleLandscape(windowIsWide: false)
        XCTAssertTrue(layout.isWide(windowIsWide: true))
        XCTAssertFalse(layout.isWide(windowIsWide: false))
    }

    func testLargeEpisodeListsOpenAtSelectionAndKeepPartialLastGroup() {
        XCTAssertEqual(EpisodePages(count: 0).range(containing: 0), 0..<0)
        XCTAssertEqual(EpisodePages(count: 24).range(containing: 8), 0..<24)
        let pages = EpisodePages(count: 123)
        XCTAssertEqual(pages.range(containing: 62), 50..<100)
        XCTAssertEqual(pages.range(containing: 122), 100..<123)
        XCTAssertEqual(pages.range(containing: 324), 0..<50)
        XCTAssertEqual(pages.range(containing: -1), 0..<50)
    }
}
