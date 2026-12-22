import XCTest

@testable import YuanyuanTV

final class PlaybackLayoutTests: XCTestCase {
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
