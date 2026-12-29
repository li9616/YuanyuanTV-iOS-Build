import Foundation
import XCTest

@testable import YuanyuanTV

@MainActor
private final class DrivePreviews {
    var items: [Listing] = []
}

final class DriveDetailTests: XCTestCase {
    private let listing = Listing(
        origin: .site(UUID(), "pan"),
        movie: Movie(id: "https://pan.quark.cn/s/album", name: "电影", remark: "", summary: "", lines: []))

    func testOnlyAnonymousQuarkLinksCanUseTheNativeDirectory() {
        let address = "https://pan.quark.cn/s/Az0_-"
        XCTAssertEqual(DriveDetail.share(address)?.absoluteString, address)
        for invalid in [
            "http://pan.quark.cn/s/album", "https://pan.quark.cn.example/s/album", "https://user@pan.quark.cn/s/album",
            "https://pan.quark.cn:443/s/album", "https://drive.uc.cn/s/album", "https://pan.quark.cn/s/",
            address + "/a", address + "%2F", address + "?fid=f", address + "?pwd=abc", address + "#/dir",
            address + String(repeating: "a", count: 64), "tvbox-files://file?drive=quark&id=a",
        ] {
            XCTAssertNil(DriveDetail.share(invalid), invalid)
        }
    }

    @MainActor
    func testEachPageAppendsToTheSameListingAndSkipsDuplicateOrMalformedEntries() async throws {
        let previews = DrivePreviews()
        let result = try await DriveDetail.read(
            listing,
            page: { folder, number in
                switch (folder, number) {
                case ("0", 1):
                    return .init(
                        entries: [
                            .init(id: "A", name: "第一季", folder: true),
                            .init(id: "one", name: "片头.mp4", folder: false),
                            .init(id: "malformed&id", name: "错误.mp4", folder: false),
                            .init(id: "empty", name: " ", folder: false),
                        ], hasMore: true)
                case ("0", 2):
                    return .init(
                        entries: [
                            .init(id: "A", name: "重复目录", folder: true),
                            .init(id: "one", name: "重复.mp4", folder: false),
                            .init(id: "two", name: "片尾.mp4", folder: false),
                        ], hasMore: false)
                case ("A", 1):
                    return .init(
                        entries: [
                            .init(id: "0", name: "回到根目录", folder: true),
                            .init(id: "three", name: "第1集.mkv", folder: false),
                        ], hasMore: false)
                default:
                    XCTFail("Unexpected page")
                    throw MediaError("unexpected")
                }
            }, preview: { previews.items.append($0) })
        let loaded = try XCTUnwrap(result)
        XCTAssertEqual(previews.items.map(\.id), [listing.id, listing.id, listing.id])
        XCTAssertEqual(previews.items.map { $0.movie.lines.flatMap(\.episodes).count }, [1, 2, 3])
        XCTAssertEqual(loaded, previews.items.last)
        XCTAssertEqual(loaded.movie.lines.map(\.name), ["夸克网盘", "夸克网盘 · 第一季"])
        let first = try XCTUnwrap(previews.items.first?.movie.lines.first?.episodes.first)
        XCTAssertEqual(loaded.movie.lines.first?.episodes.first, first)
        XCTAssertTrue(DriveDetail.isPublic(first))
        XCTAssertEqual(first.videoID, listing.movie.id)
        XCTAssertNil(first.headers)
        XCTAssertNil(first.pluginID)
        XCTAssertNil(Catalog.webURL(first.value))
        XCTAssertTrue(loaded.snapshot.movie.lines.isEmpty)
    }

    func testFailedOrEmptyDirectoryReturnsToTheOriginalSourceUntilAFileAppears() async throws {
        let empty = try await DriveDetail.read(
            listing,
            page: { _, _ in
                .init(entries: [], hasMore: false)
            }, preview: { _ in XCTFail("Empty preview") })
        XCTAssertNil(empty)
        let failed = try await DriveDetail.read(
            listing,
            page: { _, _ in
                throw MediaError("offline")
            }, preview: { _ in XCTFail("Failed preview") })
        XCTAssertNil(failed)
        let partial = try await DriveDetail.read(
            listing,
            page: { _, number in
                guard number == 1 else { throw MediaError("offline") }
                return .init(entries: [.init(id: "abc", name: "片头.mp4", folder: false)], hasMore: true)
            }, preview: { _ in })
        XCTAssertEqual(partial?.movie.lines.first?.episodes.first?.name, "片头.mp4")
        XCTAssertTrue(partial?.movie.remark.contains("部分目录") == true)
    }

    func testUnboundedPagingStopsAndCancellationNeverTriggersFallback() async throws {
        let partial = try await DriveDetail.read(
            listing,
            page: { _, number in
                .init(entries: [.init(id: "file_\(number)", name: "第\(number)集.mp4", folder: false)], hasMore: true)
            }, preview: { _ in })
        XCTAssertEqual(partial?.movie.lines.first?.episodes.count, 20)
        do {
            _ = try await DriveDetail.read(
                listing,
                page: { _, number in
                    if number > 1 { throw CancellationError() }
                    return .init(entries: [.init(id: "a", name: "片头.mp4", folder: false)], hasMore: true)
                }, preview: { _ in })
            XCTFail("Cancellation must not open the original source or publish a partial result.")
        } catch is CancellationError {}
    }

    func testOnlyTheUniqueMatchingOriginalEpisodeCanPlay() async throws {
        let value = try await DriveDetail.read(
            listing,
            page: { _, _ in
                .init(entries: [.init(id: "two", name: "第2集.mp4", folder: false)], hasMore: false)
            }, preview: { _ in })
        let selected = try XCTUnwrap(value?.movie.lines.first?.episodes.first)
        let id = listing.movie.id
        func episode(_ name: String, _ value: String) -> Episode {
            Episode(name: name, value: value, pluginID: "1-2", videoID: id, flag: "原站")
        }
        func match(_ entries: [Episode]) -> Episode? {
            var movie = listing.movie
            movie.lines = [Line(name: "原站", episodes: entries)]
            return DriveDetail.original(selected, in: movie)
        }
        let first = episode("第1集", "ignored")
        let named = episode("第2集", "opaque$original")
        let exact = episode("2", "two")
        let link = episode("2", id + "?fid=two")
        XCTAssertEqual(match([first, named]), named)
        XCTAssertEqual(match([named, exact]), exact)
        XCTAssertEqual(match([first, link]), link)
        XCTAssertNil(match([first]))
        XCTAssertNil(match([named, episode(selected.name, "other")]))
        XCTAssertNil(match([link, exact]))
        XCTAssertNil(match([episode(selected.name, id + "?fid=one")]))
        XCTAssertNil(match([episode(selected.name, "https://other.example/s/album?fid=two")]))
        var unrelated = exact
        unrelated.videoID = "https://pan.quark.cn/s/other"
        XCTAssertNil(match([unrelated, selected]))
        var fabricated = exact
        fabricated.pluginID = nil
        XCTAssertNil(match([fabricated]))
    }
}
