import Foundation

// A cancelled page drops just its waiter. The last waiter owns cancellation of the underlying request.
actor RequestCache<Key: Hashable & Sendable, Value: Sendable> {
    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Value, Error>]
    }

    private let limit: Int
    private let ttl: Duration
    private let keep: @Sendable (Value) -> Bool
    private var hits = [Key: (value: Value, expires: ContinuousClock.Instant)]()
    private var flights = [Key: Flight]()
    private var clearedAt: ContinuousClock.Instant?

    init(limit: Int, ttl: Duration, keep: @escaping @Sendable (Value) -> Bool = { _ in true }) {
        self.limit = limit
        self.ttl = ttl
        self.keep = keep
    }

    func cached(_ key: Key, now: ContinuousClock.Instant = .now) -> Value? {
        guard let hit = hits[key] else { return nil }
        guard hit.expires > now else {
            hits[key] = nil
            return nil
        }
        return hit.value
    }

    func store(_ value: Value, for key: Key, started: ContinuousClock.Instant = .now) {
        guard clearedAt.map({ $0 <= started }) ?? true, keep(value) else { return }
        hits[key] = (value, .now + ttl)
        if hits.count > limit, let oldest = hits.min(by: { $0.value.expires < $1.value.expires }) {
            hits[oldest.key] = nil
        }
    }

    func value(_ key: Key, load: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        if let value = cached(key) { return value }
        let waiter = UUID()
        let value: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if flights[key] != nil {
                    flights[key]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task {
                    let result: Result<Value, Error>
                    do {
                        try Task.checkCancellation()
                        result = .success(try await load())
                    } catch { result = .failure(error) }
                    guard flights[key]?.id == id, let flight = flights.removeValue(forKey: key) else { return }
                    if case .success(let value) = result { store(value, for: key) }
                    for reply in flight.waiters.values { reply.resume(with: result) }
                }
                flights[key] = Flight(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.cancel(waiter, for: key) }
        }
        // Completion can drain the waiters before the actor processes cancel(_:for:).
        try Task.checkCancellation()
        return value
    }

    private func cancel(_ waiter: UUID, for key: Key) {
        flights[key]?.waiters.removeValue(forKey: waiter)?.resume(throwing: CancellationError())
        if flights[key]?.waiters.isEmpty == true { flights.removeValue(forKey: key)?.task.cancel() }
    }

    func clear() {
        clearedAt = .now
        remove { _ in true }
    }

    func remove(where matches: @Sendable (Key) -> Bool) {
        hits = hits.filter { !matches($0.key) }
        for key in flights.keys.filter(matches) {
            guard let flight = flights.removeValue(forKey: key) else { continue }
            flight.task.cancel()
            for reply in flight.waiters.values { reply.resume(throwing: CancellationError()) }
        }
    }
}

struct DetailKey: Hashable, Sendable {
    let origin: Origin
    let revision: UUID
    let movie: String

    init(station: Station, movie: String) {
        origin = station.id
        revision = station.revision
        self.movie = movie
    }
}

struct StreamKey: Hashable, Sendable {
    let detail: DetailKey
    let line: String
    let episode: Episode
}

extension Station {
    private static func requiresSelection(_ text: String) -> Bool {
        guard text.utf8.count < 8192 else { return true }
        let value = (text.removingPercentEncoding ?? text).lowercased()
        return [
            "pan.", "drive.", "cloud.", "alipan.", "aliyundrive.", "115.com", "123pan.", "123684.",
            "189.cn", "139.com", "login", "oauth", "transfer", "token=", "cookie=", "password=", "push://",
            "网盘", "網盤", "云盘", "雲盤", "转存", "轉存", "登录", "登入", "驗證", "验证",
        ].contains(where: value.contains)
    }

    func canPrepare(_ line: Line, index: Int) -> Bool {
        guard let site, !frozen || plugins != nil, site.push != true, line.episodes.indices.contains(index),
            !Opening.isDriveLine(line.name), !Opening.isDriveLine(site.name)
        else { return false }
        let episode = line.episodes[index]
        let value = episode.value
        guard !value.isEmpty, !Opening.isDriveLine(episode.flag ?? ""),
            ![value, episode.name, episode.flag ?? "", line.name, site.name].contains(where: Self.requiresSelection)
        else { return false }
        // A type 4 play request also sends the station's API query and opaque extension.
        if site.type == 4, !["", "{}", "[]"].contains(site.ext) || Self.requiresSelection(site.api.absoluteString) {
            return false
        }
        if site.plugin != nil {
            #if canImport(TVCore)
                return plugins != nil && !usesSpiderGateway && canWarmPlayback(episode)
            #else
                return false
            #endif
        }
        if site.source == .bili { return canWarmPlayback(episode) }
        guard episode.webPage == nil, episode.pluginID == nil, episode.headers?.isEmpty != false else { return false }
        if let url = Catalog.webURL(episode.value) {
            return ["m3u8", "mp4", "m4v", "mov", "mkv", "webm", "ts"].contains(url.pathExtension.lowercased())
        }
        return site.type == 4 && value.utf8.count <= 256
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_+.".contains($0)) }
    }
}
