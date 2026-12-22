import Foundation

struct RecentKeywords: RawRepresentable {
    static let key = "searchHistory.v1"
    private(set) var terms: [String] = []

    init(rawValue: String = "") {
        let saved = (try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8))) ?? []
        for text in saved.prefix(9).reversed() { remember(text) }
    }

    var rawValue: String {
        String(decoding: (try? JSONEncoder().encode(terms)) ?? Data(), as: UTF8.self)
    }

    mutating func remember(_ text: String) {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term != terms.first else { return }
        remove(term)
        terms.insert(term, at: 0)
        if terms.count > 9 { terms.removeLast() }
    }

    mutating func remove(_ term: String? = nil) {
        terms.removeAll { term == nil || term == $0 }
    }
}

struct SearchResults {
    typealias Group = (station: Station, movies: [Movie])
    private(set) var groups: [Group] = []
    private(set) var finished = Set<Origin>()
    private(set) var failures: [(station: Station, reason: String)] = []
    var selected: Origin?

    var visible: [Group] {
        guard let selected else { return groups }
        return groups.filter { $0.station.id == selected }
    }

    mutating func receive(_ source: Station, movies: [Movie], error: String?) {
        guard finished.insert(source.id).inserted else { return }
        if let error {
            failures.append((source, error))
        } else if !movies.isEmpty {
            groups.append((source, movies))
        }
    }

    mutating func retryFailures() {
        finished.subtract(failures.map(\.station.id))
        failures = []
    }
}
