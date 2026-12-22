import Foundation

#if canImport(TVCore)
    import TVCore
#endif

// Only the most recent successful first page per station stays in this client.
actor RecentSearch {
    private struct Hit {
        let revision: UUID
        let keyword: String
        let page: Page
        let expires: ContinuousClock.Instant
    }
    private var hits: [Origin: Hit] = [:]
    private var clearedAt: ContinuousClock.Instant?

    func clear() {
        clearedAt = .now
        hits.removeAll()
    }

    func page(at station: Station, keyword: String, now: ContinuousClock.Instant = .now) -> Page? {
        guard station.canSearch, let hit = hits[station.id], hit.revision == station.revision,
            hit.expires > now, hit.keyword == keyword
        else { return nil }
        return hit.page
    }

    func save(
        _ page: Page, at station: Station, keyword: String, started: ContinuousClock.Instant = .now,
        now: ContinuousClock.Instant = .now
    ) {
        if let clearedAt, started < clearedAt { return }
        guard station.site != nil, !page.movies.isEmpty, page.movies.count <= 200,
            !page.movies.contains(where: { $0.action != nil || !$0.lines.isEmpty }),
            let bytes = try? JSONEncoder().encode(page), bytes.count <= 256 * 1024
        else { return }
        hits[station.id] = Hit(
            revision: station.revision, keyword: keyword, page: page, expires: now + .seconds(120))
        if hits.count > 64, let oldest = hits.min(by: { $0.value.expires < $1.value.expires }) {
            hits[oldest.key] = nil
        }
    }
}

extension MediaClient {
    typealias SearchHandler = @MainActor @Sendable (Station, [Movie], String?) -> Void
    static let initialSearchWidth = 6
    private static let additionalSearchWidth = 4

    static func searchQueue(_ pending: [Station], direct: Set<Origin>) async -> [Station] {
        // Break ties with up to two direct sites while Java starts.
        let seeded = direct.isEmpty ? pending : pending.sorted { direct.contains($0.id) && !direct.contains($1.id) }
        var ranked = await SearchHealth.shared.ordered(seeded)
        guard !direct.isEmpty, ranked.contains(where: { $0.site?.plugin == .jar && !direct.contains($0.id) }) else {
            return ranked
        }
        // Even after a miss, let one direct request through per wave before every slot waits for Java.
        let limits = [initialSearchWidth, initialSearchWidth + additionalSearchWidth]
        let positions = ranked.indices.filter { direct.contains(ranked[$0].id) }
        for (index, limit) in zip(positions, limits) where index >= limit {
            let station = ranked.remove(at: index)
            ranked.insert(station, at: limit - 1)
        }
        return ranked
    }

    // Android TV's SiteViewModel gives each site its time only after a slot opens.
    func search(_ query: String, in sources: [Station], receive: @escaping SearchHandler) async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !Task.isCancelled else { return }
        let keyword = Self.searchTerm(text)
        var pending = [Station]()
        for station in sources where station.canSearch {
            guard !Task.isCancelled else { return }
            if let page = await recentSearch.page(at: station, keyword: keyword) {
                if !Task.isCancelled { await receive(station, page.movies, nil) }
            } else {
                pending.append(station)
            }
        }
        guard !pending.isEmpty, !Task.isCancelled else { return }
        #if canImport(TVCore)
            let direct = Set(
                pending.lazy.filter { $0.site?.plugin == nil || $0.supportsPanSearch }.prefix(2).map(\.id))
        #else
            let direct = Set<Origin>()
        #endif
        let ranked = await Self.searchQueue(pending, direct: direct)
        var iterator = ranked.makeIterator()
        await withTaskGroup(of: Int.self) { group in
            var remaining = ranked.count
            func enqueue(_ source: Station) {
                group.addTask {
                    do {
                        let page = try await self.fetchSearch(at: source, keyword: keyword, number: 1)
                        if !Task.isCancelled { await receive(source, page.movies, nil) }
                    } catch {
                        if !Task.isCancelled { await receive(source, [], error.localizedDescription) }
                    }
                    return 1
                }
            }
            for _ in 0..<Self.initialSearchWidth {
                if let source = iterator.next() { enqueue(source) }
            }
            // Give cached and local hits one short head start before filling the remaining Java slots.
            if remaining > Self.initialSearchWidth {
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(80))
                    return Self.additionalSearchWidth
                }
            }
            for await slots in group {
                guard !Task.isCancelled else { return }
                if slots == 1 { remaining -= 1 }
                if remaining == 0 {
                    group.cancelAll()
                    return
                }
                for _ in 0..<slots {
                    if let source = iterator.next() { enqueue(source) }
                }
            }
        }
    }

    private static func searchTerm(_ text: String) -> String {
        #if canImport(TVCore)
            return NovelScript.simplified.convert(text)
        #else
            return text
        #endif
    }

    func searchPage(at station: Station, keyword: String, number: Int) async throws -> Page {
        try Task.checkCancellation()
        let term = Self.searchTerm(keyword.trimmingCharacters(in: .whitespacesAndNewlines))
        if number == 1, let hit = await recentSearch.page(at: station, keyword: term) { return hit }
        return try await fetchSearch(at: station, keyword: term, number: number)
    }

    private func fetchSearch(at station: Station, keyword: String, number: Int) async throws -> Page {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        do {
            let page = try await withThrowingTaskGroup(of: Page.self) { group in
                group.addTask { try await self.page(at: station, for: .search(keyword, number)) }
                group.addTask {
                    // Java starts its 30 s search clock inside the spider. This bounds a stalled cold start.
                    let limit = station.site?.plugin == .jar ? 180 : 30
                    try await Task.sleep(for: .seconds(limit))
                    throw MediaError("搜索超时，请稍后重试。")
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
            try Task.checkCancellation()
            await SearchHealth.shared.record(
                station, count: page.movies.count,
                seconds: start.duration(to: .now) / .seconds(1), failed: false)
            if number == 1 { await recentSearch.save(page, at: station, keyword: keyword, started: start) }
            return page
        } catch {
            try Task.checkCancellation()
            await SearchHealth.shared.record(
                station, count: 0,
                seconds: start.duration(to: .now) / .seconds(1), failed: true)
            throw error
        }
    }
}
