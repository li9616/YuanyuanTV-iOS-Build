import XCTest

@testable import YuanyuanTV

final class OpeningTests: XCTestCase {
    private let bridge = "http://127.0.0.1:9978/5F564D04-F088-49CF-8E0F-AD00DABC42C1/media?"

    func testReconnectionReusesTheSourceBeforeRefreshingAndNeverReplaysAPlugin() {
        XCTAssertEqual(Opening.Recovery.initial.next(canRefresh: true), .reuse)
        XCTAssertEqual(Opening.Recovery.initial.next(canRefresh: false), .reuse)
        XCTAssertEqual(Opening.Recovery.reuse.next(canRefresh: true), .refresh)
        XCTAssertNil(Opening.Recovery.reuse.next(canRefresh: false))
        XCTAssertNil(Opening.Recovery.refresh.next(canRefresh: true))
    }

    func testOnlyStalledForegroundPlaybackSpendsTheReconnectBudget() {
        var recovery = Opening.Connection()
        for _ in 0..<30 { XCTAssertFalse(recovery.sample(waiting: false, playing: false, bytes: 0, ahead: 0)) }
        for i in 1...10 { XCTAssertFalse(recovery.sample(waiting: true, playing: false, bytes: 0, ahead: Double(i))) }
        for _ in 0..<5 { XCTAssertFalse(recovery.sample(waiting: true, playing: false, bytes: 0, ahead: 10)) }
        XCTAssertTrue(recovery.sample(waiting: true, playing: false, bytes: 0, ahead: 10))
        recovery = Opening.Connection(attempt: .reuse)
        for _ in 0..<14 { _ = recovery.sample(waiting: false, playing: true, bytes: 0, ahead: 0) }
        XCTAssertNil(recovery.attempt.next(canRefresh: false))
        _ = recovery.sample(waiting: false, playing: true, bytes: 0, ahead: 0)
        XCTAssertEqual(recovery.attempt.next(canRefresh: false), .reuse)
    }

    func testPlaybackWaitsForBothTheVideoCheckAndTheCurrentPicture() {
        var picture = Opening.Picture()
        XCTAssertFalse(picture.ready)
        picture.displayed = true
        XCTAssertFalse(picture.ready)
        picture.requirement = .video
        XCTAssertFalse(picture.ready, "A layer can be ready with no decoded frames")
        picture.rendered = true
        XCTAssertTrue(picture.ready)
        picture = Opening.Picture()
        picture.requirement = .video
        XCTAssertFalse(picture.ready)
        picture.requirement = .audioOnly
        XCTAssertTrue(picture.ready, "An audio-only file has no frame")
    }

    func testResumingOrLosingThePictureInvalidatesTheOldFrame() {
        for kind in [Opening.Picture.Requirement.video, .driveVideo] {
            var picture = Opening.Picture()
            picture.requirement = kind
            for _ in 0..<3 { XCTAssertFalse(picture.stalled(playing: true)) }
            picture.displayed = true
            picture.rendered = true
            XCTAssertTrue(picture.ready)
            picture.displayed = false
            XCTAssertFalse(picture.ready)
            picture.displayed = true
            XCTAssertFalse(picture.ready)
            for _ in 0..<3 { XCTAssertFalse(picture.stalled(playing: true), "A recovered frame resets the budget") }
            XCTAssertTrue(picture.stalled(playing: true))
            XCTAssertFalse(picture.stalled(playing: true))
        }
    }

    func testOnlyExplicitAudioSkipsTheVideoCheck() {
        typealias Requirement = Opening.Picture.Requirement
        XCTAssertEqual(Requirement(audioFile: false, videoTrack: false), .video)
        XCTAssertEqual(Requirement(audioFile: false, videoTrack: false, drive: true), .driveVideo)
        XCTAssertEqual(Requirement(audioFile: true, videoTrack: true), .video)
        XCTAssertEqual(Requirement(audioFile: true, videoTrack: false), .audioOnly)
        XCTAssertEqual(Requirement(audioFile: true, videoTrack: false, drive: true), .audioOnly)
    }

    func testKnownCloudDriveLineAliasesRequirePictureConfirmation() {
        for group in [
            "夸克", "夸父", "优汐", "嘟嘟", "阿狸", "阿里云盘", "UC", "UC网盘", "Xunlei", "QuArK", "115 网盘",
            "🔥 UC 网盘", "百度网盘", "度盘", "迅雷", "115云盘", "123 云盘", "天翼云盘", "光鸭云盘", "中国移动云盘",
        ] {
            XCTAssertTrue(Opening.isDriveLine(group), group)
        }
        for group in ["腾讯", "影视", "第123集", "线路115", ""] {
            XCTAssertFalse(Opening.isDriveLine(group), group)
        }
    }

    func testMutedUntilActiveAndConfirmedAfterSeekOrExternalPlayback() {
        var picture = Opening.Picture()
        XCTAssertFalse(picture.permitsSound(active: true, seeking: false, external: true))
        picture.requirement = .video
        XCTAssertFalse(picture.permitsSound(active: true, seeking: false))
        XCTAssertTrue(picture.permitsSound(active: true, seeking: false, external: true))
        XCTAssertFalse(picture.permitsSound(active: true, seeking: false))
        picture.displayed = true
        picture.rendered = true
        XCTAssertTrue(picture.permitsSound(active: true, seeking: false))
        XCTAssertFalse(picture.permitsSound(active: false, seeking: false))
        XCTAssertFalse(picture.permitsSound(active: true, seeking: true))
        picture.rendered = false
        XCTAssertFalse(picture.permitsSound(active: true, seeking: false))
        picture.rendered = true
        XCTAssertTrue(picture.permitsSound(active: true, seeking: false))
    }

    func testDriveNeedsFramesEvenWhenTheLayerReportsReady() {
        var picture = Opening.Picture()
        picture.requirement = .driveVideo
        picture.displayed = true
        XCTAssertFalse(picture.ready)
        for _ in 0..<3 { XCTAssertFalse(picture.stalled(playing: true)) }
        XCTAssertTrue(picture.stalled(playing: true))
        XCTAssertFalse(picture.stalled(playing: true), "Only one retry per item")
        picture.rendered = true
        XCTAssertTrue(picture.ready)
        XCTAssertFalse(picture.stalled(playing: true))
        picture.displayed = false
        XCTAssertFalse(picture.ready, "A detached layer cannot show a frame")
        picture.displayed = true
        XCTAssertFalse(picture.ready, "A new display must render its own frame")
    }

    func testMissingPictureCountsOnlyActivePlaybackAndStopsOnFirstFrame() {
        var picture = Opening.Picture()
        for _ in 0..<10 { XCTAssertFalse(picture.stalled(playing: true)) }
        picture.requirement = .video
        XCTAssertFalse(picture.stalled(playing: true))
        for _ in 0..<30 { XCTAssertFalse(picture.stalled(playing: false)) }
        XCTAssertFalse(picture.stalled(playing: true))
        XCTAssertFalse(picture.stalled(playing: true))
        XCTAssertTrue(picture.stalled(playing: true))
        picture.displayed = true
        XCTAssertFalse(picture.stalled(playing: true))
        picture = Opening.Picture()
        picture.requirement = .audioOnly
        for _ in 0..<10 { XCTAssertFalse(picture.stalled(playing: true)) }
    }

    func testPluginPlaylistKeepsTheExactSignedAddress() throws {
        let raw = "https%3A%2F%2Fvideo.example%2Fv%2F1.m3u8%3Fsign%3Da%252Bb%2Bc%253D%26k%3D1%26k%3D2"
        let url = try XCTUnwrap(URL(string: bridge + "seg=1&url=" + raw + "&do=m3u8"))
        let expected = "https://video.example/v/1.m3u8?sign=a%2Bb+c%3D&k=1&k=2"
        XCTAssertEqual(Opening.upstreamPlaylist(url, headers: [:])?.url.absoluteString, expected)
        let fields = ["Origin": "https://watch.example", "User-Agent": "Player", "Referer": "https://watch.example/"]
        XCTAssertEqual(Opening.upstreamPlaylist(url, headers: fields)?.url.absoluteString, expected)
        for key in ["Cookie", "AUTHORIZATION", "Host", "X-Token", "Range"] {
            XCTAssertNil(Opening.upstreamPlaylist(url, headers: [key: "private"]))
        }
        XCTAssertNil(Opening.upstreamPlaylist(url, headers: ["User-Agent": "bad\r\nInjected: 1"]))
    }

    func testPluginHeadersWithAndWithoutSegmentRelay() throws {
        let base = bridge + "do=m3u8&url=https://video.example/index.m3u8"
        let encoded = "VXNlci1BZ2VudDpUZXN0K1NhbXBsZQ=="
        let url = try XCTUnwrap(URL(string: base + "&headers=" + encoded))
        let fields = ["User-Agent": "Test Sample"]
        XCTAssertEqual(
            Opening.upstreamPlaylist(url, headers: fields)?.url.absoluteString, "https://video.example/index.m3u8")
        XCTAssertEqual(Opening.upstreamPlaylist(url, headers: [:])?.headers["user-agent"], "Test Sample")
        XCTAssertNil(Opening.upstreamPlaylist(url, headers: ["User-Agent": "Different"]))
        let raw = "User-Agent:Test+Sample;Referer:https%3A%2F%2Fvideo.example%2Fa%2Bb"
        let jp = try XCTUnwrap(URL(string: base + "&seg=1&headers=" + Data(raw.utf8).base64EncodedString()))
        let jpFields = ["user-agent": "Test Sample", "Referer": "https://video.example/a+b"]
        XCTAssertEqual(Opening.upstreamPlaylist(jp, headers: jpFields)?.headers["referer"], "https://video.example/a+b")
        for bad in ["Cookie:x", "User-Agent:Test;User-Agent:Test", "User-Agent:x%0D", "Authorization:x", "bad"] {
            let invalid = try XCTUnwrap(URL(string: base + "&headers=" + Data(bad.utf8).base64EncodedString()))
            XCTAssertNil(Opening.upstreamPlaylist(invalid, headers: [:]))
        }
    }

    func testOnlyUnambiguousVideoPlaylistsUseTheNativeRoute() throws {
        let inner = "https://video.example/index.m3u8"
        let query = "do=m3u8&seg=1&url=" + inner
        for invalid in [
            "do=m3u8&seg=1", "do=m3u8&url=", "do=file&seg=1&url=" + inner,
            query + "&url=" + inner, query + "&do=m3u8", query + "&seg=1", query + "&custom=1",
            query + "&headers=opaque", "do=m3u8&seg=0&url=" + inner,
        ] {
            XCTAssertNil(Opening.upstreamPlaylist(try XCTUnwrap(URL(string: bridge + invalid)), headers: [:]))
        }
        for address in [
            "http://127.0.0.1:9978/drive/media?", "http://127.0.0.1:9978/other/media?",
            bridge.replacingOccurrences(of: "127.0.0.1", with: "user@127.0.0.1"),
            bridge.replacingOccurrences(of: "127.0.0.1", with: "remote.example"),
            bridge.replacingOccurrences(of: "/media", with: "/drive/media"),
        ] {
            XCTAssertNil(Opening.upstreamPlaylist(try XCTUnwrap(URL(string: address + query)), headers: [:]))
        }
        for value in [
            "http://localhost/a.m3u8", "http://127.0.0.1/a.m3u8", "http://127.1/a.m3u8",
            "http://[::1]/a.m3u8", "http://router.local/a.m3u8", "http://2130706433/a.m3u8",
            "file:///movie.m3u8", "https://user:password@video.example/a.m3u8", "https://video.example/video.mp4",
        ] {
            let url = try XCTUnwrap(URL(string: bridge + "do=m3u8&seg=1&url=" + value))
            XCTAssertNil(Opening.upstreamPlaylist(url, headers: [:]), value)
        }
    }

    func testOpeningStallOnlyCountsForegroundTimeWithoutProgress() {
        var opening = Opening(.buffering)
        for second in 1...12 {
            XCTAssertFalse(opening.stalled(active: true, bytes: Int64(second * 4096), buffered: 0))
        }
        for _ in 0..<30 { XCTAssertFalse(opening.stalled(active: false, bytes: 49152, buffered: 0)) }
        for _ in 0..<5 { XCTAssertFalse(opening.stalled(active: true, bytes: 49152, buffered: 0)) }
        XCTAssertFalse(opening.stalled(active: true, bytes: 49152, buffered: 0.5))
        for _ in 0..<5 { XCTAssertFalse(opening.stalled(active: true, bytes: 49152, buffered: 0.5)) }
        XCTAssertTrue(opening.stalled(active: true, bytes: 49152, buffered: 0.5))
    }

    func testPlaylistProxyDoesNotNeedAFileRangeProbe() throws {
        let base = "http://127.0.0.1:9978/session/"
        func playlist(_ path: String) throws -> Bool {
            Opening.isPlaylistProxy(try XCTUnwrap(URL(string: base + path)))
        }
        XCTAssertTrue(try playlist("media?do=m3u8&url=https%3A%2F%2Fvideo.example%2Fa.m3u8&seg=1"))
        XCTAssertTrue(try playlist("media?seg=1&do=m3u8"))
        XCTAssertFalse(try playlist("drive/media?do=m3u8"))
        XCTAssertFalse(try playlist("media?do=file&url=https%3A%2F%2Fvideo.example%2Fa.m3u8"))
        XCTAssertFalse(try playlist("media?do=m3u8&do=file"))
        XCTAssertFalse(Opening.isPlaylistProxy(try XCTUnwrap(URL(string: "https://video.example/id/media?do=m3u8"))))
    }

    func testOnlyContinuousPlayableTimeAtThePlayheadCounts() {
        let ranges = [0.0..<2, 15.0..<23, 50.0..<120]
        XCTAssertEqual(Opening.bufferAhead(at: 1.75, ranges: ranges), 0.25)
        XCTAssertEqual(Opening.bufferAhead(at: 10, ranges: ranges), 0)
        XCTAssertEqual(Opening.bufferAhead(at: 16, ranges: ranges), 7)
        XCTAssertEqual(Opening.bufferAhead(at: 23, ranges: ranges), 0)
        XCTAssertEqual(Opening.bufferAhead(at: .nan, ranges: ranges), 0)
        XCTAssertEqual(Opening.bufferAhead(at: 0, ranges: [0.0..<Double.infinity]), 0)
    }

    func testAdjacentOrOverlappingSegmentsCountTogetherUntilFirstGap() {
        let split = [7.0..<10.0, 0.0..<1.0, 1.0..<2.5, 2.0..<3.5, 1.5..<2.0, 3.51..<5.0]
        XCTAssertEqual(Opening.bufferAhead(at: 0.5, ranges: split), 3)
        XCTAssertEqual(Opening.bufferAhead(at: 1.5, ranges: split), 2)
        XCTAssertEqual(Opening.bufferAhead(at: 3.5, ranges: split), 0)
    }

    func testLoginAndBackgroundDoNotSpendThePlaybackBudget() {
        var opening = Opening(.resolving)
        XCTAssertFalse(opening.tick(active: true, seconds: 29))
        XCTAssertFalse(opening.tick(active: false, seconds: 120))
        XCTAssertTrue(opening.tick(active: true))
        opening = Opening(.buffering)
        XCTAssertFalse(opening.tick(active: true))
        XCTAssertTrue(opening.tick(active: true, seconds: 24))
    }

    func testConvertingAPluginDoesNotSpendTheDetailNetworkBudgetButIsBounded() {
        var opening = Opening(.detail)
        XCTAssertFalse(opening.tick(active: true, preparing: true, seconds: 80))
        XCTAssertFalse(opening.tick(active: true, seconds: 29))
        XCTAssertTrue(opening.tick(active: true))
        opening = Opening(.detail)
        XCTAssertTrue(opening.tick(active: true, preparing: true, seconds: 180))
    }
}
