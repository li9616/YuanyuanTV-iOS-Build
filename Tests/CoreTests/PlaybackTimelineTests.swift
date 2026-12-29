import XCTest

@testable import YuanyuanTV

final class PlaybackTimelineTests: XCTestCase {
    func testCountdownIsDisplayOnlyAndLimitedToTheFinalFiveSeconds() throws {
        let timeline = try XCTUnwrap(PlaybackTimeline(duration: 100, end: 84))
        XCTAssertNil(timeline.countdown(at: 54, rate: 2))
        XCTAssertEqual(timeline.countdown(at: 75, rate: 2), 5)
        XCTAssertEqual(timeline.countdown(at: 83.8, rate: 1), 1)
        XCTAssertNil(timeline.countdown(at: 84, rate: 1))
        XCTAssertNil(timeline.countdown(at: 83, rate: 0))
    }

    func testLiveOrMissingDurationHasNoSeekBar() {
        for duration in [0.0, -1.0, .nan, .infinity] {
            XCTAssertNil(PlaybackTimeline(duration: duration))
        }
    }

    func testBarCoversWholeProgrammeButSwipeIsForShortCorrections() throws {
        let episode = try XCTUnwrap(PlaybackTimeline(duration: 2400))
        XCTAssertEqual(episode.position(fraction: 0.75), 1800)
        XCTAssertEqual(episode.swipe(from: 530, fraction: -0.25), 500)
        XCTAssertEqual(episode.swipe(from: 530, fraction: 0.25), 560)
        XCTAssertEqual(episode.swipe(from: 5, fraction: -0.8), 0)
        XCTAssertEqual(episode.position(fraction: -0.1), 0)
        XCTAssertEqual(episode.position(fraction: 1.2), 2400)
    }

    func testShortClipAndSkippedEndingBoundTheTarget() throws {
        let clip = try XCTUnwrap(PlaybackTimeline(duration: 24, end: 14))
        XCTAssertEqual(clip.position(fraction: 0.5), 7)
        XCTAssertEqual(clip.swipe(from: 3, fraction: 0.5), 10)
        XCTAssertEqual(clip.swipe(from: 13, fraction: 0.5), 14)
        XCTAssertEqual(clip.position(fraction: 1), 14)
    }

    func testOnlyLastSeekFollowsTheOneInFlight() {
        var seeks = PlaybackSeeks()
        XCTAssertTrue(seeks.request(30))
        XCTAssertFalse(seeks.request(45))
        XCTAssertFalse(seeks.request(60))
        XCTAssertEqual(seeks.target, 60)
        XCTAssertEqual(seeks.completed(30), 60)
        XCTAssertNil(seeks.completed(60))
        XCTAssertNil(seeks.target)
        XCTAssertTrue(seeks.request(0))
        XCTAssertFalse(seeks.request(0))
        XCTAssertNil(seeks.completed(0))
    }

    func testDoubleTapSkipsTenSecondsWithoutEnteringCreditsOrSeekingInTheMiddle() throws {
        let timeline = try XCTUnwrap(PlaybackTimeline(duration: 120, end: 90))
        XCTAssertEqual(timeline.doubleTap(from: 62, fraction: 0.2), 52)
        XCTAssertEqual(timeline.doubleTap(from: 62, fraction: 0.8), 72)
        XCTAssertEqual(timeline.doubleTap(from: 3, fraction: 0.1), 0)
        XCTAssertEqual(timeline.doubleTap(from: 84, fraction: 0.9), 90)
        XCTAssertNil(timeline.doubleTap(from: 62, fraction: 0.5))
        XCTAssertNil(timeline.doubleTap(from: .nan, fraction: 0.7))
    }

    func testVerticalDragUsesStartLevelAndCannotBlackOutScreenOrAmplifyAudio() {
        let light = PlaybackLevel.brightness(0.5)
        XCTAssertEqual(light.adjusted(vertical: -50, height: 200), 0.75)
        XCTAssertEqual(light.adjusted(vertical: 20, height: 200), 0.4)
        XCTAssertEqual(light.adjusted(vertical: 200, height: 200), 0.05)
        XCTAssertNil(light.adjusted(vertical: 1, height: 0))
        let sound = PlaybackLevel.volume(0.75)
        XCTAssertEqual(sound.adjusted(vertical: 25, height: 100), 0.5)
        XCTAssertEqual(sound.adjusted(vertical: -150, height: 100), 1)
        XCTAssertEqual(sound.adjusted(vertical: 150, height: 100), 0)
        XCTAssertNil(sound.adjusted(vertical: .nan, height: 100))
    }

    func testVerticalGestureCannotTurnIntoAccidentalSeekAndAnchorDoesNotMove() throws {
        let timeline = try XCTUnwrap(PlaybackTimeline(duration: 1000))
        var vertical = PlaybackDrag(start: 200, horizontal: 4, vertical: 18)
        vertical.update(timeline: timeline, horizontal: 220, width: 400)
        XCTAssertNil(vertical.target)
        var swipe = PlaybackDrag(start: 200, horizontal: -14, vertical: 2)
        swipe.update(timeline: timeline, horizontal: -100, width: 400)
        XCTAssertEqual(swipe.target, 170)
        swipe.update(timeline: timeline, horizontal: 100, width: 400)
        XCTAssertEqual(swipe.target, 230)
    }

    func testInvalidTimeNeverBlocksTheNextSeek() {
        var seeks = PlaybackSeeks()
        XCTAssertFalse(seeks.request(.nan))
        XCTAssertFalse(seeks.request(-1))
        XCTAssertTrue(seeks.request(8))
        XCTAssertFalse(seeks.request(.infinity))
        XCTAssertNil(seeks.completed(8))
    }
}
