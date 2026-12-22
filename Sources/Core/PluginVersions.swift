import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#endif

enum PluginVersionError: LocalizedError {
    case invalid, damaged, stale, unavailable

    var errorDescription: String? {
        switch self {
        case .invalid: return "插件文件格式或校验值异常，未启用新文件。请稍后更新订阅。"
        case .damaged: return "本机插件副本缺失或损坏，请更新订阅后重试。"
        case .stale: return "订阅或信任状态已改变，请重新选择。"
        case .unavailable: return "旧版未保存这个站点的插件，请更新订阅或换站。"
        }
    }
}

// One directory per subscription version. A URL can serve different bytes tomorrow, so an already
// trusted version never revalidates its package against the network. The regular cache may be cleared.
actor PluginVersions {
    #if canImport(CryptoKit)
        static let shared = PluginVersions(
            directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StationPlugins", isDirectory: true)
        ) { data in SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    #endif

    private let directory: URL
    private let digest: @Sendable (Data) -> String
    private let files = FileManager.default
    private struct Package {
        let file: URL
        let site: Site
        let data: Data

        func checked(for requested: Site) throws -> Data {
            if site.plugin != requested.plugin || site.pluginMD5 != requested.pluginMD5 {
                try PluginVersions.validate(data, for: requested)
            }
            return data
        }
    }

    private var last: Package?
    private var pending: [URL: Task<Package, Error>] = [:]
    private var retired = Set<UUID>()
    static let limit = 50_000_000

    init(directory: URL, digest: @escaping @Sendable (Data) -> String) {
        self.directory = directory
        self.digest = digest
    }

    private func folder(_ version: UUID) -> URL {
        directory.appendingPathComponent(version.uuidString, isDirectory: true)
    }

    private func file(_ version: UUID, _ url: URL) -> URL {
        folder(version).appendingPathComponent(digest(Data(url.absoluteString.utf8)))
    }

    private func read(_ file: URL) throws -> Data {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size <= Self.limit + 65, let packed = try? Data(contentsOf: file),
            let split = packed.prefix(65).firstIndex(of: 10)
        else { throw PluginVersionError.damaged }
        let data = packed.subdata(in: (split + 1)..<packed.endIndex)
        guard !data.isEmpty, digest(data).utf8.elementsEqual(packed.prefix(split)) else {
            throw PluginVersionError.damaged
        }
        return data
    }

    private func save(_ data: Data, to file: URL) throws {
        var parent = file.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        #if os(iOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try parent.setResourceValues(values)
        #endif
        var packed = Data((digest(data) + "\n").utf8)
        packed.append(data)
        try packed.write(to: file, options: .atomic)
    }

    static func validate(_ data: Data, for site: Site) throws {
        guard !data.isEmpty, data.count <= limit else { throw PluginVersionError.invalid }
        let start = String(decoding: data.prefix(256), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\u{FEFF}"))).lowercased()
        guard !start.hasPrefix("<html"), !start.hasPrefix("<!doctype") else { throw PluginVersionError.invalid }
        switch site.plugin {
        case .jar:
            // TVBox also accepts archives with an image prefix. Check the directory and end record.
            guard let end = data.suffix(65_557).range(of: Data([80, 75, 5, 6]), options: .backwards)?.lowerBound,
                end + 22 <= data.endIndex
            else { throw PluginVersionError.invalid }
            func word(_ offset: Int) -> Int { Int(data[end + offset]) + 256 * Int(data[end + offset + 1]) }
            let size = word(12) + 65_536 * word(14)
            guard size >= 46, end - size >= data.startIndex, word(10) > 0, end + 22 + word(20) == data.endIndex
            else { throw PluginVersionError.invalid }
            let directory = data[(end - size)..<end]
            guard directory.starts(with: [80, 75, 1, 2]),
                directory.range(of: Data(".dex".utf8)) != nil || directory.range(of: Data(".class".utf8)) != nil
            else { throw PluginVersionError.invalid }
            #if canImport(CryptoKit)
                if let expected = site.pluginMD5 {
                    let actual = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard actual == expected else { throw PluginVersionError.invalid }
                }
            #endif
        case .javascript:
            guard !start.isEmpty, !start.hasPrefix("<"), !data.contains(0), String(data: data, encoding: .utf8) != nil
            else { throw PluginVersionError.invalid }
        case nil: throw PluginVersionError.invalid
        }
    }

    func data(
        for site: Site, version: UUID, revision: UUID? = nil, frozen: Bool = false,
        fetch: @escaping @Sendable () async throws -> Data
    ) async throws -> Data {
        try checkActive(version, revision: revision)
        let file = file(version, site.api)
        if let last, last.file == file { return try last.checked(for: site) }
        if let task = pending[file] {
            let result = try await task.value
            try checkActive(version, revision: revision)
            return try result.checked(for: site)
        }
        if files.fileExists(atPath: file.path) {
            let data = try read(file)
            try Self.validate(data, for: site)
            last = Package(file: file, site: site, data: data)
            return data
        }
        guard !frozen else { throw PluginVersionError.unavailable }
        guard !files.fileExists(atPath: file.appendingPathExtension("ok").path) else {
            throw PluginVersionError.damaged
        }
        let task = Task {
            let data = try await fetch()
            try checkActive(version, revision: revision)
            try Self.validate(data, for: site)
            try save(data, to: file)
            let result = Package(file: file, site: site, data: data)
            last = result
            return result
        }
        pending[file] = task
        defer { pending[file] = nil }
        let result = try await task.value
        try checkActive(version, revision: revision)
        return result.data
    }

    private func checkActive(_ version: UUID, revision: UUID?) throws {
        try Task.checkCancellation()
        guard !retired.contains(version), !retired.contains(revision ?? version) else { throw PluginVersionError.stale }
    }

    private func confirmed(_ file: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: file.appendingPathExtension("ok")) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    // A warm-up or a successful download doesn't demonstrate that a source works.
    func confirm(_ site: Site, version: UUID) {
        let file = file(version, site.api)
        guard !retired.contains(version), files.fileExists(atPath: file.path) else { return }
        var keys = confirmed(file)
        guard keys.insert(site.key).inserted else { return }
        try? JSONEncoder().encode(keys).write(to: file.appendingPathExtension("ok"), options: .atomic)
    }

    private static func primary(in catalog: Subscription) -> Site? {
        let candidates = catalog.sites.filter { $0.plugin != nil }
        let groups = Dictionary(grouping: candidates, by: \.api)
        func priority(_ site: Site) -> (Int, Int) { (groups[site.api]?.count ?? 0, site.plugin == .jar ? 1 : 0) }
        return candidates.max(by: { priority($0) < priority($1) })
    }

    func prepare(
        _ catalog: Subscription, replacing feed: Feed,
        legacy: @Sendable (URL) async -> Data? = { _ in nil },
        fetch: @Sendable (Site) async throws -> Data
    ) async throws -> Feed.Update {
        try checkActive(feed.version, revision: feed.revision)
        let version = UUID()
        var backup = feed.previous
        if feed.pluginsAllowed == true {
            var keys = Set<String>()
            let primary = Self.primary(in: feed.catalog)?.api
            var savedPrimary: URL?
            for (url, sites) in Dictionary(grouping: feed.catalog.sites.filter { $0.plugin != nil }, by: \.api) {
                let saved = file(feed.version, url)
                if feed.pluginVersion == nil, let site = sites.first,
                    !files.fileExists(atPath: saved.path), let bytes = await legacy(url),
                    !retired.contains(feed.version), pending[saved] == nil, !files.fileExists(atPath: saved.path),
                    (try? Self.validate(bytes, for: site)) != nil
                {
                    try checkActive(feed.version, revision: feed.revision)
                    try? save(bytes, to: saved)
                }
                guard (try? read(saved)) != nil else { continue }
                if url == primary { savedPrimary = url }
                let matches = confirmed(saved).intersection(sites.map(\.key))
                keys.formUnion(matches)
            }
            // Upgrading an older app can give us a checksum-verified cache but no usage record.
            // It may be restored explicitly. It can never displace a proven backup or trigger itself.
            if let savedPrimary, !keys.isEmpty || backup == nil {
                backup = Feed.Backup(
                    version: feed.version, catalog: feed.catalog, confirmed: keys,
                    manualPackage: keys.isEmpty ? savedPrimary : nil,
                    lastSite: feed.lastSite, lastList: feed.lastList)
            }
        }

        // Check the shared package once. Independent site packages are checked on their first use.
        if feed.pluginsAllowed == true, let primary = Self.primary(in: catalog) {
            do {
                try checkActive(feed.version, revision: feed.revision)
                let bytes = try await fetch(primary)
                try checkActive(feed.version, revision: feed.revision)
                try Self.validate(bytes, for: primary)
                try save(bytes, to: file(version, primary.api))
                try Task.checkCancellation()
            } catch {
                discard(version)
                throw error
            }
        }
        return Feed.Update(replacing: feed.revision, version: version, previous: backup)
    }

    func verify(_ feed: Feed, failed: Station?) throws {
        guard let backup = feed.previous, feed.pluginsAllowed != false, !retired.contains(backup.version) else {
            throw PluginVersionError.stale
        }
        // Older backups could contain only a secondary script. Restoring freezes the entire feed.
        guard let primary = Self.primary(in: backup.catalog) else { throw PluginVersionError.unavailable }
        if backup.confirmed.isEmpty {
            guard failed == nil, let url = backup.manualPackage else { throw PluginVersionError.unavailable }
            if url != primary.api { _ = try read(file(backup.version, url)) }
        } else if let failed {
            guard failed.revision == feed.revision, failed.id.feedID == feed.id, feed.pluginsAllowed == true,
                let site = backup.catalog.sites.first(where: { $0.key == failed.site?.key }),
                site.plugin != nil, backup.confirmed.contains(site.key)
            else { throw PluginVersionError.unavailable }
        }
        let sites = backup.catalog.sites.filter { $0.plugin != nil && backup.confirmed.contains($0.key) }
        guard sites.count == backup.confirmed.count else { throw PluginVersionError.damaged }
        for url in Set(sites.map(\.api)).union([primary.api]) {
            _ = try read(file(backup.version, url))
        }
    }

    // A superseded revision may point to a retained backup. Only a fresh revision may reopen it.
    func retire(_ version: UUID, revision: UUID? = nil) {
        retired.insert(revision ?? version)
        let path = folder(version)
        for (key, task) in pending where key.deletingLastPathComponent() == path { task.cancel() }
        if last?.file.deletingLastPathComponent() == path { last = nil }
    }

    func discard(_ version: UUID) {
        retire(version)
        let path = folder(version)
        if files.fileExists(atPath: path.path) { try? files.removeItem(at: path) }
    }

    // Run once after loading the real library. A crash during staging must not keep packages forever.
    func removeOrphans(keeping versions: Set<UUID>, libraryAt url: URL) {
        // A missing library is not an empty saved library. Its packages may still be restored.
        guard files.fileExists(atPath: url.path),
            let entries = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else {
            return
        }
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent), !versions.contains(id) else { continue }
            discard(id)
        }
    }
}
