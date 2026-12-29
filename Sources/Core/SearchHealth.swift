import Foundation

@MainActor
final class SearchHealth {
    enum Outcome: String, Codable { case results, empty, failed, incompatible }

    static let shared = SearchHealth()
    private let key = "searchHealth.v1"
    private let defaults: UserDefaults
    private var entries: [String: Entry]
    private var pending: Task<Void, Never>?

    private struct Entry: Codable {
        var successes = 0
        var failures = 0
        var outcome: Outcome?
        var lastBonus = 0.0
        var updated = Date()

        // Let repeated useful hits break ties without crowding out a faster source.
        var score: Double {
            if lastBonus <= 0 { return lastBonus }
            return 12 * Double(successes - failures) / Double(successes + failures + 4) + lastBonus
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
        let cutoff = Date().addingTimeInterval(-90 * 86400)
        entries = saved?.filter { $0.value.updated > cutoff } ?? [:]
    }

    private func id(_ source: Station) -> String? {
        guard let site = source.site, !site.key.isEmpty, site.push != true else { return nil }
        // Site keys can be signed URLs. Persist only a stable FNV-1a identifier scoped to this revision.
        let digest = site.key.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return "\(source.revision)|\(digest)"
    }

    func ordered(_ sources: [Station]) -> [Station] {
        sources.map { source in
            (source, id(source).flatMap { entries[$0]?.score } ?? 0)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    func lastSearch(at source: Station) -> Outcome? {
        id(source).flatMap { entries[$0]?.outcome }
    }

    func record(
        _ source: Station, count: Int, seconds: Double, failed: Bool,
        incompatible: Bool = false, firstPage: Bool = true
    ) {
        guard let id = id(source) else { return }
        var entry = entries[id] ?? Entry()
        if firstPage {
            entry.outcome = failed ? (incompatible ? .incompatible : .failed) : (count > 0 ? .results : .empty)
        }
        if failed {
            entry.failures += 1
            entry.lastBonus = -12
        } else if count > 0 {
            entry.successes += 1
            let cost = seconds.isFinite ? min(max(seconds, 0), 30) : 30
            entry.lastBonus = 60 / (1 + cost) + Double(min(count, 20)) / 20
        } else {
            // A missing title says little about a site's usual speed. Repeated misses still demote it.
            entry.lastBonus = max(-3, entry.lastBonus / 2 - 3)
        }
        entry.updated = Date()
        entries[id] = entry
        if entries.count > 512, let oldest = entries.min(by: { $0.value.updated < $1.value.updated }) {
            entries[oldest.key] = nil
        }
        guard pending == nil else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.save()
        }
    }

    func remove(revision: UUID) {
        let prefix = revision.uuidString + "|"
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        pending?.cancel()
        save()
    }

    private func save() {
        pending = nil
        if entries.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }
}
