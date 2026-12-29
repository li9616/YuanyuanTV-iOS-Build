import Foundation

/// Only the transport is stubbed. The probe uses TVCore's real range parser and wake-up logic.
final class CloudProbe {
    static let chunkSize = 2 << 20
    let source = (name: "clip.mp4", length: 16 << 20)
    var sourceLength: Int { source.length }
    var chunks: Int { sourceLength / Self.chunkSize }
    var cache = [Int: Data]()
    var partial = [Int: (download: UUID, bytes: Data)]()
    var inflight = [Int: Bool]()
    var arrivals = [Int: [CheckedContinuation<Void, Never>]]()
    var indexBytes: Range<Int>?
    var frontIndex: Bool?
    var waitingForFrontIndex: Int?

    func start(_ index: Int) -> Int {
        precondition(inflight[index] == nil)
        inflight[index] = true
        return index
    }
}

@main enum MediaOpeningCheck {
    static func main() {
        let origin = URL(string: "https://media.example/watch/playlist.m3u8")!
        let urls = (0..<8).map { URL(string: "\($0).ts?sign=abc", relativeTo: origin)!.absoluteURL }
        let lines = urls.map { "#EXTINF:4,\n" + $0.absoluteString }
        let list = (["#EXTM3U"] + lines + ["#EXT-X-ENDLIST"]).joined(separator: "\r\n")
        var window = HLSReadAhead(list, origin: origin, urls: urls)!
        precondition(window.first == [urls[0]])
        precondition(window.successors(of: urls[0]) == nil)
        precondition(window.requested(urls[0]) == Array(urls[0...2]))
        precondition(window.successors(of: urls[0]) == Array(urls[1...2]))
        precondition(window.requested(urls[2]) == Array(urls[2...4]))
        precondition(window.requested(urls[1]) == nil)
        precondition(window.successors(of: urls[0]) == nil)
        precondition(window.successors(of: urls[2]) == Array(urls[3...4]))
        precondition(window.requested(urls[7]) == [urls[7]])
        precondition(window.successors(of: urls[7]) == [])
        precondition(window.requested(urls[1]) == Array(urls[1...3]))
        precondition(HLSReadAhead.targets([urls[3], urls[4]], serving: Set(urls[0...1])) == [urls[3]])
        precondition(HLSReadAhead.targets([urls[3], urls[4]], serving: Set(urls[0...2])).isEmpty)
        precondition(HLSReadAhead.targets([urls[3], urls[4]], serving: [urls[3]]) == [urls[4]])

        let live = list.replacingOccurrences(of: "#EXT-X-ENDLIST", with: "")
        precondition(HLSReadAhead(live, origin: origin, urls: urls) == nil)
        for tag in [
            "#EXT-X-BYTERANGE:123@0", "#EXT-X-KEY:METHOD=AES-128", "#EXT-X-MAP:URI=\"a\"",
            "#EXT-X-START:TIME-OFFSET=5", "#EXT-X-GAP", "#EXT-X-PART:DURATION=1",
            "#EXT-X-PLAYLIST-TYPE:EVENT", "#EXT-X-STREAM-INF:BANDWIDTH=1000",
        ] {
            precondition(HLSReadAhead(tag + "\n" + list, origin: origin, urls: urls) == nil)
        }
        for target in [
            "https://other.example/a.ts", "http://media.example/a.ts", "https://media.example:8443/a.ts",
            "https://user@media.example/a.ts", "https://media.example/a.ts#part", urls[1].absoluteString,
        ] {
            var changed = urls
            changed[0] = URL(string: target)!
            precondition(HLSReadAhead(list, origin: origin, urls: changed) == nil)
        }

        // The moov header fits in the first 4 KiB but its contents need 8 KiB.
        for fragmented in [false, true] {
            let probe = CloudProbe()
            var moov = Data([0, 0, 32, 0]) + Data("moovtrak".utf8)
            moov.append(Data(repeating: 0, count: 8188 - moov.count))
            moov.append(Data((fragmented ? "mvex" : "free").utf8))
            probe.fetchIndexEarly(Data(moov.prefix(4096)))
            precondition(probe.waitingForFrontIndex == 8192 && probe.inflight.isEmpty)
            probe.partial[0] = (UUID(), moov)
            probe.wake(0)
            precondition(probe.frontIndex == !fragmented && probe.waitingForFrontIndex == nil)
            precondition(probe.inflight.isEmpty == !fragmented)
            if fragmented { precondition(probe.inflight[probe.chunks - 1] == true) }
        }
        let tail = CloudProbe()
        tail.fetchIndexEarly(Data([0, 0, 32, 0]) + Data("mdat".utf8))
        precondition(tail.inflight[tail.chunks - 1] == true)
        print("HLS startup, bounded read-ahead and seeks, VOD exclusions and MP4 index probes passed")
    }
}
