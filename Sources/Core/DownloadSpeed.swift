import Foundation

struct DownloadSpeed {
    private var previous: (bytes: Int64, video: Bool, time: ContinuousClock.Instant)?

    mutating func sample(bytes: Int64, video: Bool, now: ContinuousClock.Instant = .now) -> String? {
        defer { previous = (bytes, video, now) }
        guard let previous, previous.video == video, bytes >= previous.bytes, now > previous.time else { return nil }
        let seconds = previous.time.duration(to: now) / .seconds(1)
        let kilobytes = Double(bytes - previous.bytes) / (1024 * seconds)
        return kilobytes < 1024
            ? String(format: "%.0f KB/s", kilobytes)
            : String(format: "%.1f MB/s", kilobytes / 1024)
    }
}
