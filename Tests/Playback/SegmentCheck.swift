import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@main enum SegmentCheck {
    static func main() async throws {
        let pool = HLSProxy.SegmentPool()
        let base = URL(string: CommandLine.arguments[1])!
        func request(_ path: String) -> URLRequest { URLRequest(url: base.appendingPathComponent(path)) }
        let short = request("prepare/0.ts")
        let large = request("test/drive/front.mp4")
        async let one = HLSProxy.WarmSegment.start(short, pool: pool)
        async let two = HLSProxy.WarmSegment.start(large, pool: pool)
        async let three = HLSProxy.WarmSegment.start(large, pool: pool)
        guard let active = await one, let stopped = await two, let paused = await three else {
            throw TVError.unsupported("missing segment headers")
        }
        defer {
            active.stream.close()
            paused.stream.close()
        }
        // Let the larger replies hit the relay's high-water mark before reading either.
        try await Task.sleep(for: .milliseconds(160))
        stopped.stream.close()
        func read(_ part: HLSProxy.WarmSegment) async throws -> Data {
            var buffer = part.prefix
            while let chunk = try await part.stream.next() { buffer.append(chunk) }
            return buffer
        }
        let sample = try Data(contentsOf: URL(fileURLWithPath: "Tests/Playback/Opening.ts"))
        var expected = try Data(contentsOf: URL(fileURLWithPath: "Resources/Tide.mp4"))
        let padding = (8 << 20) - expected.count
        var size = UInt32(padding).bigEndian
        expected.append(Data(bytes: &size, count: 4))
        expected.append(Data("free".utf8))
        expected.append(Data(repeating: 0, count: padding - 8))
        guard try await read(active) == sample, try await read(paused) == expected else {
            throw TVError.unsupported("segment changed across suspension or cancellation")
        }
        let delayed = request("test/drive/delayed.mp4")
        let slow = Task { await HLSProxy.WarmSegment.start(delayed, pool: pool) }
        try await Task.sleep(for: .milliseconds(50))
        slow.cancel()
        guard await slow.value == nil, let again = await HLSProxy.WarmSegment.start(short, pool: pool) else {
            throw TVError.unsupported("failed to reuse segment pool")
        }
        again.stream.close()
        print("Concurrent HLS transfers, 8 MiB backpressure, cancellation and pool reuse passed")
    }
}
