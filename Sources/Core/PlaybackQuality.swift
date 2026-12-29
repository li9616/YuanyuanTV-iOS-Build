import Foundation

struct EpisodeNumber: Hashable, Sendable {
    let season: Int?
    let number: Int

    private static let pattern = try! NSRegularExpression(
        pattern: #"^(?:(?:S([0-9]{1,3})E|第([0-9]{1,3})季第?)|第|EP?)?([0-9]{1,5})(?:集|话|話|期)?$"#)

    init?(_ title: String) {
        let value = title.uppercased().filter { !$0.isWhitespace }
        guard let match = Self.pattern.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else {
            return nil
        }
        func field(_ index: Int) -> Int? {
            guard let range = Range(match.range(at: index), in: value) else { return nil }
            return Int(value[range])
        }
        guard let number = field(3) else { return nil }
        self.number = number
        season = field(1) ?? field(2)
    }
}

struct PlaybackRoute: Sendable {
    let listing: Listing
    let station: Station?
    let lineIndex: Int
    let manual: Bool
    let groups: EpisodeGroups
    var line: Line { listing.movie.lines[lineIndex] }

    init(listing: Listing, station: Station?, lineIndex: Int, manual: Bool) {
        self.listing = listing
        self.station = station
        self.lineIndex = lineIndex
        self.manual = manual
        groups = EpisodeGroups(listing.movie.lines[lineIndex].episodes.map(\.name))
    }

    func selecting(_ index: Int, manual: Bool) -> Self {
        Self(listing: listing, station: station, lineIndex: index, manual: manual)
    }

    func startingPoint(_ history: Played?) -> (index: Int?, seconds: Double, selected: Int?) {
        let selected = history?.id == listing.id ? history?.index(in: line) : nil
        if let selected, let history, !history.finished, history.seconds.isFinite, history.seconds > 0 {
            return (selected, history.seconds, selected)
        }
        return (groups.first, 0, selected)
    }
}

extension Line {
    // Index order varies across stations. Never substitute an extra, trailer, or a different season.
    func match(_ title: String) -> Int? {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let number = EpisodeNumber(normalized)
        let matches = episodes.indices.filter { index in
            let name = episodes[index].name
            if let number { return EpisodeNumber(name) == number }
            return name.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        }
        return matches.count == 1 ? matches.first : nil
    }
}

extension Station {
    func backup(for title: String, lines: [Line], ranked: [Int], excluding: Set<Int>) -> (line: Int, episode: Int)? {
        for i in ranked where lines.indices.contains(i) && !excluding.contains(i) {
            if let episode = lines[i].match(title), canPrepare(lines[i], index: episode) {
                return (i, episode)
            }
        }
        return nil
    }
}

@MainActor
final class PlaybackQuality {
    enum Network: String, Sendable { case wifi, cellular, wired, other }
    enum Event {
        case started(Double, mpv: Bool)
        case stall, recovered, failed
    }

    struct Key: Hashable, Sendable {
        let value: String

        init(_ station: Station, line: String, network: Network) {
            let site = station.site?.key ?? ""
            let name = "\(site.utf8.count):\(site)\(line)"
            let digest = name.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
            value = "\(station.revision)|\(network.rawValue)|\(digest)"
        }
    }

    struct Entry: Codable {
        var seconds = 0.0
        var starts = 0
        var stalls = 0
        var recoveries = 0
        var failures = 0
        var mpv: Bool?
        var format: String?
        var updated = Date()

        var score: Double {
            let cost = Double(2 * stalls + recoveries + 6 * failures) / Double(max(starts, 1))
            return (starts == 0 ? 0 : 4 - seconds) - cost
        }

        var summary: String {
            guard starts > 0 else { return "暂未起播成功" }
            let status = score < -2 ? "不稳定" : score > 1 ? "流畅" : "一般"
            return String(format: "%.1f 秒 · %@", seconds, status)
        }
    }

    static let shared = PlaybackQuality()
    private let storage = "playbackQuality.v1"
    private let defaults: UserDefaults
    private var entries: [String: Entry]
    private(set) var pending: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: storage).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        entries = saved?.filter { $0.value.updated > cutoff } ?? [:]
    }

    func entry(_ key: Key) -> Entry? { entries[key.value] }

    func record(_ key: Key, _ event: Event, format: String? = nil) {
        var stat = entries[key.value] ?? Entry()
        switch event {
        case .started(let seconds, let mpv):
            guard seconds.isFinite, seconds >= 0 else { return }
            let cost = min(60, seconds)
            stat.seconds = stat.starts == 0 ? cost : (stat.seconds * 0.7 + cost * 0.3)
            stat.starts += 1
            stat.mpv = mpv
            stat.format = format
        case .stall: stat.stalls += 1
        case .recovered: stat.recoveries += 1
        case .failed: stat.failures += 1
        }
        stat.updated = Date()
        entries[key.value] = stat
        if entries.count > 256, let oldest = entries.min(by: { $0.value.updated < $1.value.updated }) {
            entries[oldest.key] = nil
        }
        save()
    }

    func preferred(_ lines: [Line], at station: Station?, network: Network, history: String?) -> Int {
        if let index = lines.firstIndex(where: { $0.name == history && !$0.episodes.isEmpty }) { return index }
        return ranked(lines, at: station, network: network).first ?? 0
    }

    func ranked(_ lines: [Line], at station: Station?, network: Network) -> [Int] {
        let candidates = lines.indices.filter { !lines[$0].episodes.isEmpty }
        guard let station else { return candidates }
        return candidates.map { index in
            (index, entry(Key(station, line: lines[index].name, network: network))?.score ?? 0)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    func remove(revision: UUID) {
        let prefix = revision.uuidString + "|"
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        save()
    }

    private func save() {
        pending?.cancel()
        if entries.isEmpty {
            pending = nil
            defaults.removeObject(forKey: storage)
            return
        }
        // Encode away from the first-frame callback. Only the latest snapshot can reach defaults.
        pending = Task(priority: .utility) { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let data = await Task.detached(priority: .utility) { [entries] in
                try? JSONEncoder().encode(entries)
            }.value
            guard !Task.isCancelled else { return }
            if let data { defaults.set(data, forKey: storage) }
            pending = nil
        }
    }
}
