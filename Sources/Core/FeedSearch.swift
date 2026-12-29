import Foundation

#if canImport(TVCore)
    import TVCore
#endif

// Switching between recent titles shares the same bounded first-page cache.
actor RecentSearch {
    private struct Key: Hashable {
        let station: Origin
        let keyword: String
    }

    private struct Hit {
        let revision: UUID
        let page: Page
        let expires: ContinuousClock.Instant
    }
    private var hits: [Key: Hit] = [:]
    private var clearedAt: ContinuousClock.Instant?
    // Several category-only Bili spiders issue exactly the same public first-page search.
    nonisolated let bili = RequestCache<String, Page>(limit: 3, ttl: .seconds(3)) { page in
        guard !page.movies.isEmpty, let data = try? JSONEncoder().encode(page) else { return false }
        return data.count <= 256 * 1024
    }

    func clear() async {
        clearedAt = .now
        hits.removeAll()
        await bili.clear()
    }

    func page(at station: Station, keyword: String, now: ContinuousClock.Instant = .now) -> Page? {
        guard station.canSearch, let hit = hits[Key(station: station.id, keyword: keyword)],
            hit.revision == station.revision, hit.expires > now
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
        hits[Key(station: station.id, keyword: keyword)] = Hit(
            revision: station.revision, page: page, expires: now + .seconds(120))
        if hits.count > 64, let oldest = hits.min(by: { $0.value.expires < $1.value.expires }) {
            hits[oldest.key] = nil
        }
    }
}

extension MediaClient {
    typealias SearchHandler = @MainActor @Sendable (Station, [Movie], String?) -> Void
    struct SearchWindow: Sendable {
        let regular: Duration
        let jar: Duration
        let startupGrace: Duration

        static let aggregate = Self(regular: .seconds(15), jar: .seconds(20), startupGrace: .seconds(10))
        static let full = Self(regular: .seconds(30), jar: .seconds(180), startupGrace: .zero)

        func limit(for plugin: Site.Plugin?, runtimeReady: Bool) -> Duration {
            guard plugin == .jar else { return regular }
            return runtimeReady ? jar : jar + startupGrace
        }
    }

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
    func search(
        _ query: String, in sources: [Station], window: SearchWindow = .aggregate, receive: @escaping SearchHandler
    ) async {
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
            var preferred = [Origin]()
            var other = [Origin]()
            for station in pending {
                let adapter = station.sourceAdapter
                if case .pan = adapter {
                    preferred.append(station.id)
                    if preferred.count == 2 { break }
                } else if other.count < 2,
                    station.site?.plugin == nil || station.usesSpiderGateway || adapter?.directSearch == true
                {
                    other.append(station.id)
                }
            }
            let direct = Set((preferred + other).prefix(2))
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
                        let page = try await self.fetchSearch(at: source, keyword: keyword, number: 1, window: window)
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

    private func fetchSearch(
        at station: Station, keyword: String, number: Int, window: SearchWindow = .full
    ) async throws -> Page {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        do {
            // A task group would keep the slot until a cancelled Java call actually returned.
            let (answers, reply) = AsyncStream<Result<Page, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
            #if canImport(TVCore)
                let ready = PluginPreparation.runtimeReady
            #else
                let ready = true
            #endif
            let limit = window.limit(for: station.site?.plugin, runtimeReady: ready)
            let request = Task {
                do {
                    try Task.checkCancellation()
                    let page = try await self.page(at: station, for: .search(keyword, number))
                    reply.yield(.success(page))
                } catch {
                    reply.yield(.failure(error))
                }
            }
            let timer = Task {
                try await Task.sleep(for: limit)
                reply.yield(.failure(MediaError("搜索超时，请稍后重试。")))
            }
            var iterator = answers.makeAsyncIterator()
            let answer = await iterator.next()
            reply.finish()
            request.cancel()
            timer.cancel()
            guard let result = answer else { throw CancellationError() }
            let page = try result.get()
            try Task.checkCancellation()
            await SearchHealth.shared.record(
                station, count: page.movies.count,
                seconds: start.duration(to: .now) / .seconds(1), failed: false, firstPage: number == 1)
            if number == 1 { await recentSearch.save(page, at: station, keyword: keyword, started: start) }
            return page
        } catch {
            try Task.checkCancellation()
            #if canImport(TVCore)
                let incompatible =
                    error is PluginClassMissing || (error as? PluginIncompatible)?.unsupportedRuntime == true
            #else
                let incompatible = false
            #endif
            await SearchHealth.shared.record(
                station, count: 0,
                seconds: start.duration(to: .now) / .seconds(1), failed: true,
                incompatible: incompatible, firstPage: number == 1)
            throw error
        }
    }
}
