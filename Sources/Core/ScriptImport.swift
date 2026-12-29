import Foundation

#if canImport(TVCore)
    import TVCore
#endif

/// A standalone script stays in memory until the viewer approves it. Reading a CatPawOpen
/// directory runs the bundle, so even listing its stations must wait for approval.
struct ScriptImport: Sendable {
    let origin: URL
    let site: Site
    let bytes: Data?

    init?(_ data: Data, origin: URL) throws {
        guard Catalog.webURL(origin.absoluteString) != nil else { return nil }
        let path = origin.path.lowercased()
        guard path.hasSuffix(".js.md5") || ["py", "js", "mjs"].contains(origin.pathExtension.lowercased())
        else { return nil }
        guard !data.isEmpty, data.count <= PluginVersions.limit else { throw PluginVersionError.invalid }
        let api: URL
        let kind: Site.Plugin
        var checksum: String?
        if path.hasSuffix(".js.md5") {
            guard data.count <= 128 else { throw PluginVersionError.invalid }
            let md5 = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard md5.count == 32, md5.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw PluginVersionError.invalid
            }
            api = origin.deletingPathExtension()
            checksum = md5.lowercased()
            kind = .catPawOpen
        } else {
            // Some TVBox configuration files are published with a .js suffix.
            let first = String(decoding: data.prefix(512), as: UTF8.self)
                .first { !$0.isWhitespace && $0 != "\u{FEFF}" }
            guard first != "{", first != "[", first != "<" else { return nil }
            api = origin
            if path.hasSuffix(".py") {
                kind = .python
            } else if data.range(of: Data("catServerFactory".utf8)) != nil {
                kind = .catPawOpen
            } else {
                let prefix = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
                guard ["__JS_SPIDER__", "__jsEvalReturn", "export default"].contains(where: prefix.contains)
                else { return nil }
                kind = .javascript
            }
        }
        let name = api.deletingPathExtension().lastPathComponent
        self.origin = origin
        self.site = Site(
            key: name.isEmpty ? "spider" : name, name: name.isEmpty ? kind.name : name,
            api: api, type: 3, plugin: kind, pluginMD5: checksum)
        self.bytes = checksum == nil ? data : nil
    }

    func approvedCatalog(
        _ data: Data, expand: @Sendable () async throws -> Data
    ) async throws -> Subscription {
        try PluginVersions.validate(data, for: site)
        try Task.checkCancellation()
        let document: Data
        if site.plugin == .catPawOpen {
            document = try await expand()
        } else {
            let source: [String: Any] = [
                "key": site.key, "name": site.name, "type": 3, "api": site.api.absoluteString,
            ]
            document = try JSONSerialization.data(withJSONObject: ["sites": [source]])
        }
        try Task.checkCancellation()
        var catalog = try Catalog.subscription(document, base: origin)
        guard !catalog.sites.isEmpty, catalog.playlists.isEmpty, catalog.channels.isEmpty,
            catalog.sites.allSatisfy({ $0.plugin == site.plugin && $0.api == site.api })
        else { throw PluginVersionError.invalid }
        for index in catalog.sites.indices { catalog.sites[index].pluginMD5 = site.pluginMD5 }
        return catalog
    }
}

extension PluginVersions {
    /// Pin the exact bytes used to enumerate the stations, even on first install or after revocation.
    func stage(
        _ script: ScriptImport, bytes: Data, catalog: Subscription, replacing feed: Feed?
    ) async throws -> Feed.Update {
        let update: Feed.Update
        if let feed {
            update = try await prepare(catalog, replacing: feed) { site in
                guard site.api == script.site.api else { throw PluginVersionError.stale }
                return bytes
            }
        } else {
            update = Feed.Update(replacing: nil, version: UUID(), previous: nil)
        }
        do {
            _ = try await data(for: script.site, version: update.version) { bytes }
            return update
        } catch {
            discard(update.version)
            throw error
        }
    }
}

#if canImport(TVCore)
    extension MediaClient {
        func prepare(_ script: ScriptImport, replacing feed: Feed?) async throws -> (Subscription, Feed.Update) {
            if script.site.plugin == .catPawOpen, !EmbeddedNodeHost.available {
                throw MediaError("此安装包未包含猫源运行环境。")
            }
            if script.site.plugin == .python, !EmbeddedPythonHost.available {
                throw MediaError("此安装包未包含 Python 运行环境。")
            }
            let bytes: Data
            if let scriptData = script.bytes {
                bytes = scriptData
            } else {
                bytes = try await Self.package(script.site)
            }
            let catalog = try await script.approvedCatalog(bytes) {
                var http = TVCore.HTTPClient()
                http.pluginPackage = { url, _ in
                    guard url == script.site.api else { throw PluginVersionError.stale }
                    return bytes
                }
                let result = try await TVCore.CatPawOpen.subscription(
                    bundle: script.site.api, origin: script.origin, http: http)
                return try JSONEncoder().encode(result.raw)
            }
            let update = try await PluginVersions.shared.stage(script, bytes: bytes, catalog: catalog, replacing: feed)
            return (catalog, update)
        }
    }
#endif
