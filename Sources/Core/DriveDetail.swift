import Foundation

#if canImport(TVCore)
    import TVCore
#endif

/// A public share is a directory, never an account file ID or a playable URL.
enum DriveDetail {
    struct Entry: Sendable {
        let id: String
        let name: String
        let folder: Bool
    }

    struct Batch: Sendable {
        let entries: [Entry]
        let hasMore: Bool
    }

    typealias Preview = @MainActor @Sendable (Listing) -> Void
    private static let marker = "yy-public-quark:"
    private static let drive = "夸克网盘"

    private static func token(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count)
            && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
    }

    static func share(_ value: String) -> URL? {
        // A listing's ID survives library snapshots. Leave password-protected shares to the source.
        let prefix = "https://pan.quark.cn/s/"
        guard value.utf8.count <= prefix.utf8.count + 64, value.hasPrefix(prefix),
            token(String(value.dropFirst(prefix.count)))
        else { return nil }
        return URL(string: value)
    }

    static func isPublic(_ episode: Episode) -> Bool {
        episode.pluginID == nil && episode.flag == drive && episode.value.hasPrefix(marker)
    }

    /// Keep published lines and episodes in place as subsequent pages arrive.
    static func read(
        _ listing: Listing, page: @Sendable (String, Int) async throws -> Batch, preview: Preview
    ) async throws -> Listing? {
        guard share(listing.movie.id) != nil else { return nil }
        var movie = listing.movie
        movie.lines = []
        var folders = [(id: "0", path: drive, depth: 0)]
        var seen: Set<String> = ["0"]
        var index = 0
        var remaining = 48
        do {
            while index < folders.count {
                let folder = folders[index]
                index += 1
                var number = 1
                var hasLine = false
                while true {
                    try Task.checkCancellation()
                    guard remaining > 0, number <= 20, folder.depth < 4 else {
                        throw MediaError("分享目录较大，请读取原站线路。")
                    }
                    remaining -= 1
                    let batch = try await page(folder.id, number)
                    try Task.checkCancellation()
                    var added = false
                    for file in batch.entries {
                        let name = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard token(file.id), !name.isEmpty, name.utf8.count <= 1024, seen.insert(file.id).inserted
                        else {
                            continue
                        }
                        if file.folder {
                            folders.append((file.id, folder.path + " · " + name, folder.depth + 1))
                            continue
                        }
                        if !hasLine {
                            hasLine = true
                            movie.lines.append(Line(name: folder.path, episodes: []))
                        }
                        movie.lines[movie.lines.count - 1].episodes.append(
                            Episode(name: name, value: marker + file.id, videoID: movie.id, flag: drive))
                        added = true
                    }
                    if added { await preview(Listing(origin: listing.origin, movie: movie)) }
                    if !batch.hasMore { break }
                    number += 1
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard !movie.lines.isEmpty else { return nil }
            // An interrupted directory should never replace an already selectable line.
            movie.remark = "已显示部分目录，可读取原站线路。"
        }
        try Task.checkCancellation()
        return movie.lines.isEmpty ? nil : Listing(origin: listing.origin, movie: movie)
    }

    /// Only the original trusted spider can interpret its play tokens. Never substitute the first episode.
    static func original(_ selected: Episode, in movie: Movie) -> Episode? {
        guard isPublic(selected), movie.id == selected.videoID, let share = share(movie.id),
            selected.webPage == nil, selected.headers == nil
        else { return nil }
        let id = String(selected.value.dropFirst(marker.count))
        guard token(id) else { return nil }
        let candidates = movie.lines.flatMap(\.episodes).filter {
            $0.videoID == movie.id && $0.pluginID?.isEmpty == false && $0.flag != nil && !$0.value.isEmpty
        }
        var exact = [Episode]()
        var named = [Episode]()
        let stem = (selected.name as NSString).deletingPathExtension
        for item in candidates {
            if item.value == id {
                exact.append(item)
                continue
            }
            if item.value.contains("://") {
                if item.value == share.absoluteString + "?fid=" + id { exact.append(item) }
                continue
            }
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name == selected.name || name == stem { named.append(item) }
        }
        let matches = exact.isEmpty ? named : exact
        return matches.count == 1 ? matches.first : nil
    }
}

#if canImport(TVCore)
    extension MediaClient {
        /// Only the known PanSou adapter defines a share URL as its original detail ID.
        func driveDetails(for listing: Listing, at station: Station?, preview: DriveDetail.Preview) async throws
            -> Listing
        {
            try Task.checkCancellation()
            if let station, station.id == listing.origin, case .pan = station.sourceAdapter,
                let address = DriveDetail.share(listing.movie.id)
            {
                do {
                    let deadline = ContinuousClock.now + .seconds(15)
                    let share = try await Self.driveRead(until: deadline) { try await PublicQuarkShare(address) }
                    if let loaded = try await DriveDetail.read(
                        listing,
                        page: { folder, number in
                            let batch = try await Self.driveRead(until: deadline) {
                                try await share.page(folder: folder, number: number)
                            }
                            return DriveDetail.Batch(
                                entries: batch.files.map { .init(id: $0.id, name: $0.name, folder: $0.isFolder) },
                                hasMore: batch.hasMore)
                        }, preview: preview)
                    {
                        return loaded
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch { try Task.checkCancellation() }
            }
            return try await details(for: listing, at: station)
        }

        private static func driveRead<Value: Sendable>(
            until deadline: ContinuousClock.Instant, load: @escaping @Sendable () async throws -> Value
        ) async throws -> Value {
            try Task.checkCancellation()
            let stop = min(deadline, .now + .seconds(3))
            guard stop > .now else { throw URLError(.timedOut) }
            return try await withThrowingTaskGroup(of: Value.self) { group in
                defer { group.cancelAll() }
                group.addTask { try await load() }
                group.addTask {
                    try await Task.sleep(until: stop)
                    throw URLError(.timedOut)
                }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
        }

        /// Called only for a selected episode. Resolve the original detail once, leaving the sole play call to MediaClient.
        func originalDriveEpisode(_ episode: Episode, at station: Station) async throws -> Episode {
            guard DriveDetail.isPublic(episode) else { return episode }
            guard case .pan = station.sourceAdapter, let id = episode.videoID, DriveDetail.share(id) != nil else {
                throw MediaError("网盘来源已更改，请重新打开影片。")
            }
            let movie = Movie(id: id, name: episode.name, remark: "", summary: "", lines: [])
            let loaded = try await details(for: Listing(origin: station.id, movie: movie), at: station)
            try Task.checkCancellation()
            guard let original = DriveDetail.original(episode, in: loaded.movie) else {
                throw MediaError("原站无法确认所选文件，请返回详情读取原站线路。")
            }
            return original
        }
    }
#endif
