import Foundation

struct MediaError: LocalizedError {
    let errorDescription: String?

    init(_ text: String) {
        errorDescription = text
    }
}

enum FeedPreset: String, Identifiable, CaseIterable, Codable, Sendable {
    case fan = "饭太硬"
    case wang = "王二小"
    case fish = "摸鱼儿"

    var id: String { rawValue }
    var name: String { rawValue }
    var url: URL {
        switch self {
        case .fan: return URL(string: "http://www.xn--sss604efuw.net/tv")!
        case .wang: return URL(string: "https://9280.kstore.vip/newwex.json")!
        case .fish: return URL(string: "http://fish.y456y.com")!
        }
    }

    func matches(_ address: URL?) -> Bool {
        guard let address else { return false }
        return address == url || (self == .fish && address.absoluteString == url.absoluteString + "/")
    }
}

struct Feed: Identifiable, Codable, Sendable {
    enum Kind: Hashable, Sendable { case vod, live }

    let id: UUID
    var revision = UUID()
    let name: String
    let url: URL?
    var catalog: Subscription
    var pluginsAllowed: Bool?
    var lastSite: Origin?
    var lastList: Origin?
    // Separate from revision, which also changes on trust and navigation cache invalidation.
    var pluginVersion: UUID?
    var previous: Backup?
    var frozen: Bool?
    var gateway: Gateway?
    var version: UUID { pluginVersion ?? id }

    struct Gateway: Codable, Equatable, Sendable {
        let connection: UUID
        let keys: Set<String>
    }

    struct Backup: Codable, Sendable {
        let version: UUID
        let catalog: Subscription
        let confirmed: Set<String>
        let manualPackage: URL?
        let lastSite: Origin?
        let lastList: Origin?
    }

    struct Update: Sendable {
        // A standalone script is pinned before its first installation, too.
        let replacing: UUID?
        let version: UUID
        let previous: Backup?
    }
}

extension Feed {
    func stations(for kind: Kind) -> [Station] {
        if kind == .vod { return catalog.sites.map(station(for:)) }
        var lists = catalog.playlists.map(station(for:))
        if let channelStation { lists.append(channelStation) }
        return lists
    }

    func supports(_ kind: Kind) -> Bool {
        kind == .vod ? !catalog.sites.isEmpty : !catalog.playlists.isEmpty || !catalog.channels.isEmpty
    }

    func availableKind(_ kind: Kind) -> Kind {
        supports(kind) ? kind : (kind == .vod ? .live : .vod)
    }

    func preferred(_ kind: Kind) -> Origin? {
        let options = stations(for: kind)
        let last = kind == .vod ? lastSite : lastList
        return options.first { $0.id == last }?.id ?? options.first?.id
    }

    fileprivate func station(for site: Site) -> Station {
        Station(
            id: .site(id, site.key), revision: revision, name: site.name, site: site, channels: [],
            plugins: site.plugin != nil && pluginsAllowed == true ? catalog.plugins : nil,
            pluginVersion: pluginVersion, frozen: frozen == true,
            gatewayID: gateway?.keys.contains(site.key) == true ? gateway?.connection : nil)
    }

    fileprivate func station(for list: Subscription.Playlist) -> Station {
        Station(
            id: .playlist(id, list.url), revision: revision, name: list.name, site: nil, channels: [],
            userAgent: list.userAgent)
    }

    fileprivate var channelStation: Station? {
        guard !catalog.channels.isEmpty else { return nil }
        return Station(id: .channels(id), revision: revision, name: name, site: nil, channels: catalog.channels)
    }
}

enum Origin: Codable, Hashable, Sendable {
    case site(UUID, String)
    case playlist(UUID, URL)
    case channels(UUID)
    case link
    case file(Data)
    case sample

    var feedID: UUID? {
        switch self {
        case .site(let id, _), .playlist(let id, _), .channels(let id): return id
        default: return nil
        }
    }
}

struct Station: Identifiable, Sendable {
    let id: Origin
    let revision: UUID
    let name: String
    let site: Site?
    let channels: [Movie]
    var plugins: Subscription.Plugins?
    var pluginVersion: UUID?
    var frozen = false
    var userAgent: String?
    var gatewayID: UUID?
    var version: UUID { pluginVersion ?? id.feedID ?? revision }
    var usesSpiderGateway: Bool {
        gatewayID != nil && site?.plugin == .jar && site?.push != true && plugins != nil && !frozen
    }

    var canSearch: Bool {
        site?.searchable != false && site?.indexOnly != true && (site?.plugin == nil || plugins != nil)
    }
}

struct Listing: Identifiable, Codable, Hashable, Sendable {
    struct ID: Hashable, Sendable {
        let origin: Origin
        let movie: String
    }

    let origin: Origin
    let movie: Movie
    var id: ID { ID(origin: origin, movie: movie.id) }

    static let sample = single(.sample, name: "潮汐之间", address: "sample", remark: "本机短片")

    static func single(_ origin: Origin, name: String, address: String, remark: String) -> Listing {
        let line = Line(name: remark, episodes: [Episode(name: "正片", value: address)])
        return Listing(
            origin: origin,
            movie: Movie(
                id: address, name: name, poster: nil,
                remark: remark, summary: "", lines: [line]))
    }

    // Site playback URLs can expire. Keep only the identity and poster for the next lookup.
    var snapshot: Listing {
        guard origin.feedID != nil else { return self }
        var copy = movie
        copy.lines = []
        copy.summary = ""
        if copy.poster?.scheme == "data" { copy.poster = nil }
        copy.posterHeaders = copy.posterHeaders?.filter { key, value in
            guard !value.contains("\r"), !value.contains("\n") else { return false }
            if key.lowercased() == "user-agent" { return true }
            guard key.lowercased() == "referer", let url = Catalog.webURL(value) else { return false }
            return url.query == nil && url.fragment == nil
        }
        if copy.posterHeaders?.isEmpty == true { copy.posterHeaders = nil }
        return Listing(origin: origin, movie: copy)
    }
}

struct Played: Codable, Identifiable, Sendable {
    let listing: Listing
    let line: String
    let episode: String
    let seconds: Double
    let duration: Double
    let finished: Bool
    var id: Listing.ID { listing.id }

    var fraction: Double {
        if finished { return 1 }
        return duration > 0 ? min(seconds / duration, 1) : 0
    }

    func index(in line: Line) -> Int? {
        line.match(episode)
    }

    func resume(in line: Line, at index: Int) -> Double {
        guard !finished, self.index(in: line) == index else { return 0 }
        return seconds
    }
}

struct Library: Codable, Sendable {
    // Playback updates should never rewrite a large channel list.
    private enum CodingKeys: CodingKey {
        case feeds, selection, liveSelection, favorites, hiddenPresets
    }

    private(set) var feeds: [Feed] = []
    private(set) var selection: Origin?
    private var liveSelection: Origin?
    private(set) var favorites: [Listing] = []
    private(set) var history: [Played] = []
    private var hiddenPresets: Set<String>?

    var availablePresets: [FeedPreset] {
        FeedPreset.allCases.filter { preset in
            hiddenPresets?.contains(preset.id) != true && !feeds.contains { preset.matches($0.url) }
        }
    }

    var defaultPreset: FeedPreset? {
        feeds.isEmpty && availablePresets.contains(.fan) ? .fan : nil
    }

    func feed(at url: URL) -> Feed? {
        let preset = FeedPreset.allCases.first { $0.matches(url) }
        return feeds.first { $0.url == url || preset?.matches($0.url) == true }
    }

    mutating func hidePreset(_ preset: FeedPreset) {
        hiddenPresets = (hiddenPresets ?? []).union([preset.id])
    }

    var stations: [Station] {
        feeds.flatMap { $0.stations(for: .vod) + $0.stations(for: .live) }
    }

    var homeStation: Station? {
        if let selected = station(selection), selected.site != nil { return selected }
        return fallback(.vod)
    }

    var homeFeed: Feed? {
        guard let id = homeStation?.id.feedID else { return nil }
        return feeds.first { $0.id == id }
    }

    var liveStations: [Station] {
        feeds.flatMap { $0.stations(for: .live) }
    }

    var liveStation: Station? {
        if let selected = station(liveSelection ?? selection), selected.site == nil { return selected }
        return fallback(.live)
    }

    func liveService(for origin: Origin) -> Station? {
        guard case .playlist(let feedID, let url) = origin,
            url.absoluteString == "http://127.0.0.1:5266/iptv.m3u",
            let feed = feeds.first(where: { $0.id == feedID }), FeedPreset.fish.matches(feed.url),
            let service = station(.site(feedID, "ALLLive")), service.site?.plugin == .jar
        else { return nil }
        return service
    }

    private func fallback(_ kind: Feed.Kind) -> Station? {
        let feed =
            feeds.first { $0.id == selection?.feedID && $0.supports(kind) }
            ?? feeds.first { $0.supports(kind) }
        return station(feed?.preferred(kind))
    }

    mutating func selectLive(_ origin: Origin) {
        guard let selected = station(origin), selected.site == nil,
            let index = feeds.firstIndex(where: { $0.id == origin.feedID })
        else { return }
        feeds[index].lastList = origin
        liveSelection = origin
    }

    mutating func useFeed(_ id: UUID, for kind: Feed.Kind) {
        guard let feed = feeds.first(where: { $0.id == id }), let origin = feed.preferred(kind) else { return }
        if kind == .live {
            if liveStation?.id.feedID != id { selectLive(origin) }
        } else if homeStation?.id.feedID != id {
            select(origin)
        }
    }

    func searchSources(for station: Station) -> [Station] {
        guard let feed = feeds.first(where: { $0.id == station.id.feedID }) else { return [] }
        let sources = feed.stations(for: .vod).filter(\.canSearch)
        let recent = Set(history.prefix(8).map(\.listing.origin))
        func priority(_ source: Station) -> Int {
            if source.id == station.id { return 0 }
            if recent.contains(source.id) { return 1 }
            return 2
        }
        return sources.sorted { priority($0) < priority($1) }
    }

    func station(_ origin: Origin?) -> Station? {
        guard let origin, let id = origin.feedID, let feed = feeds.first(where: { $0.id == id }) else { return nil }
        switch origin {
        case .site(_, let key):
            return feed.catalog.sites.first { $0.key == key }.map(feed.station(for:))
        case .playlist(_, let url):
            return feed.catalog.playlists.first { $0.url == url }.map(feed.station(for:))
        case .channels: return feed.channelStation
        default: return nil
        }
    }

    @MainActor var warmUpCandidates: [Station] {
        guard let feed = homeFeed else { return [] }
        let jars = feed.stations(for: .vod).filter {
            $0.plugins != nil && $0.site?.plugin == .jar && !$0.usesSpiderGateway
                && ($0.id == selection || ($0.canSearch && $0.site?.push != true))
        }
        let recent = history.prefix(8).map(\.listing.origin)
        func priority(_ station: Station) -> Int {
            // An index opens a search, so prepare a source that can answer it first.
            if station.site?.indexOnly == true { return 10 }
            if station.id == selection { return 0 }
            return 1 + (recent.firstIndex(of: station.id) ?? recent.count)
        }
        return SearchHealth.shared.ordered(jars).sorted { priority($0) < priority($1) }
    }

    func isAvailable(_ origin: Origin) -> Bool {
        origin.feedID == nil || station(origin) != nil
    }

    mutating func select(_ origin: Origin) {
        guard let selected = station(origin) else { return }
        if selected.site == nil {
            selectLive(origin)
        } else if let index = feeds.firstIndex(where: { $0.id == origin.feedID }) {
            if liveSelection == nil { liveSelection = liveStation?.id }
            feeds[index].lastSite = origin
        }
        selection = origin
    }

    mutating func allowPlugins(_ enabled: Bool, for id: UUID) {
        guard let index = feeds.firstIndex(where: { $0.id == id }),
            feeds[index].catalog.plugins != nil || (!enabled && feeds[index].previous != nil)
        else { return }
        guard feeds[index].pluginsAllowed != enabled else { return }
        if !enabled {
            feeds[index].previous = nil
            feeds[index].pluginVersion = UUID()
            feeds[index].frozen = nil
            feeds[index].gateway = nil
        } else if feeds[index].pluginVersion == nil {
            // Only a feed already trusted before this release may import a legacy cached package.
            feeds[index].pluginVersion = UUID()
        }
        feeds[index].pluginsAllowed = enabled
        feeds[index].revision = UUID()
    }

    // A station selection belongs to this exact feed version. A new subscription, an update,
    // restored copies and revoked feeds always start without a gateway.
    mutating func setSpiderGateway(_ connection: UUID?, for selected: Set<Origin>) {
        for index in feeds.indices {
            let feed = feeds[index]
            let keys = Set(
                feed.catalog.sites.compactMap { site -> String? in
                    guard site.plugin == .jar, site.push != true, selected.contains(.site(feed.id, site.key)) else {
                        return nil
                    }
                    return site.key
                })
            var binding: Feed.Gateway?
            if let connection, feed.pluginsAllowed == true, feed.catalog.plugins != nil,
                feed.frozen != true, !keys.isEmpty
            {
                binding = Feed.Gateway(connection: connection, keys: keys)
            }
            guard binding != feed.gateway else { continue }
            feeds[index].gateway = binding
            feeds[index].revision = UUID()
        }
    }

    var pluginVersions: Set<UUID> {
        var versions = Set<UUID>()
        for feed in feeds {
            if feed.catalog.plugins != nil { versions.insert(feed.version) }
            if let previous = feed.previous { versions.insert(previous.version) }
        }
        return versions
    }

    @discardableResult
    mutating func install(
        _ catalog: Subscription, name: String, url: URL?, replacing id: UUID? = nil, for kind: Feed.Kind = .vod,
        prepared: Feed.Update? = nil
    ) throws -> Feed {
        guard !catalog.sites.isEmpty || !catalog.playlists.isEmpty || !catalog.channels.isEmpty else {
            throw MediaError("没有可用站点。已跳过 \(catalog.skipped) 项，请检查接口和插件地址。")
        }
        if let id, !feeds.contains(where: { $0.id == id }) { throw MediaError("这条订阅已被删除。") }
        let existingID = id ?? url.flatMap { self.feed(at: $0)?.id }
        let index = feeds.firstIndex { $0.id == existingID }
        let previous = index.map { feeds[$0] }
        if let prepared, previous?.revision != prepared.replacing { throw PluginVersionError.stale }
        if previous?.catalog.plugins != nil, catalog.sites.isEmpty {
            throw MediaError("新版订阅的点播插件无法读取，已保留原版。")
        }
        let home = homeStation?.id
        let live = liveStation?.id
        let feed = Feed(
            id: previous?.id ?? UUID(), name: name, url: url, catalog: catalog,
            lastSite: previous?.lastSite, lastList: previous?.lastList,
            pluginVersion: catalog.plugins == nil ? nil : (prepared?.version ?? UUID()),
            previous: prepared?.previous)
        if let index { feeds[index] = feed } else { feeds.append(feed) }
        let target = feed.availableKind(kind)
        func choice(_ scope: Feed.Kind, keeping current: Origin?) -> Origin? {
            if id == nil, target == scope, current?.feedID != feed.id { return feed.preferred(scope) }
            if let current, station(current) != nil { return current }
            if let replacement = feed.preferred(scope) { return replacement }
            return feeds.first { $0.supports(scope) }?.preferred(scope)
        }
        liveSelection = choice(.live, keeping: live)
        selection = choice(.vod, keeping: home) ?? liveSelection
        return feed
    }

    // Verification can suspend. Never restore a deleted, superseded or explicitly revoked feed.
    mutating func restore(_ expected: Feed) throws {
        guard let index = feeds.firstIndex(where: { $0.id == expected.id && $0.revision == expected.revision }),
            feeds[index].pluginsAllowed != false, let backup = feeds[index].previous
        else { throw PluginVersionError.stale }
        let vod = homeStation?.id
        let live = liveStation?.id
        var restored = Feed(
            id: expected.id, name: expected.name, url: expected.url, catalog: backup.catalog, pluginsAllowed: true,
            lastSite: backup.lastSite, lastList: backup.lastList, pluginVersion: backup.version, frozen: true)
        if let site = feeds[index].lastSite, restored.stations(for: .vod).contains(where: { $0.id == site }) {
            restored.lastSite = site
        }
        if let list = feeds[index].lastList, restored.stations(for: .live).contains(where: { $0.id == list }) {
            restored.lastList = list
        }
        feeds[index] = restored
        if vod?.feedID == restored.id {
            selection = station(vod) != nil ? vod : restored.preferred(.vod)
        }
        if live?.feedID == restored.id {
            liveSelection = station(live) != nil ? live : restored.preferred(.live)
        }
    }

    mutating func removeFeed(_ id: UUID) {
        if let feed = feeds.first(where: { $0.id == id }),
            let preset = FeedPreset.allCases.first(where: { $0.matches(feed.url) })
        {
            hidePreset(preset)
        }
        feeds.removeAll { $0.id == id }
        favorites.removeAll { $0.origin.feedID == id }
        history.removeAll { $0.listing.origin.feedID == id }
        if liveSelection?.feedID == id { liveSelection = liveStation?.id }
        if selection?.feedID == id { selection = homeStation?.id ?? liveStation?.id }
    }

    mutating func toggleFavorite(_ item: Listing) {
        if let index = favorites.firstIndex(where: { $0.id == item.id }) {
            favorites.remove(at: index)
        } else if isAvailable(item.origin) {
            favorites.insert(item.snapshot, at: 0)
        }
    }

    mutating func record(_ item: Listing, line: Line, index: Int, seconds: Double, duration: Double, finished: Bool) {
        guard isAvailable(item.origin), line.episodes.indices.contains(index), seconds.isFinite, seconds >= 0 else {
            return
        }
        if seconds == 0 && !finished {
            guard
                history.contains(where: {
                    $0.id == item.id && $0.line == line.name && $0.episode == line.episodes[index].name
                })
            else { return }
        }
        let length = duration.isFinite && duration > 0 ? duration : 0
        let played = Played(
            listing: item.snapshot, line: line.name, episode: line.episodes[index].name,
            seconds: length > 0 ? min(seconds, length) : seconds, duration: length, finished: finished)
        forget(item.id)
        history.insert(played, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
    }

    mutating func forget(_ id: Listing.ID? = nil) {
        history.removeAll { id == nil || $0.id == id }
    }

    static func read(from url: URL) throws -> Library {
        var library: Library
        do {
            library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            library = Library()
        }
        // Upgrade the saved local document without re-downloading or trusting any new code.
        for index in library.feeds.indices {
            let saved = library.feeds[index].catalog
            guard let plugins = saved.plugins else { continue }
            let preset = FeedPreset.allCases.contains(where: { $0.matches(plugins.origin) })
            let refresh = preset && !saved.sites.contains(where: { $0.publicCharts == true })
            guard refresh || library.feeds[index].pluginVersion == nil,
                let current = try? Catalog.subscription(plugins.data, base: plugins.origin),
                current.sites.map(\.key) == saved.sites.map(\.key), current.sites != saved.sites,
                !zip(current.sites, saved.sites).contains(where: { updated, original in
                    (updated.plugin == .python || updated.plugin == .catPawOpen)
                        && (original.plugin != updated.plugin || original.api != updated.api)
                })
            else { continue }
            if refresh {
                library.feeds[index].catalog.sites = current.sites
                library.feeds[index].gateway = nil
                library.feeds[index].revision = UUID()
            } else {
                for i in saved.sites.indices where saved.sites[i].api == current.sites[i].api {
                    library.feeds[index].catalog.sites[i].pluginMD5 = current.sites[i].pluginMD5
                }
            }
        }
        // Older libraries kept the two active choices only at the top level.
        if let live = library.liveStation { library.selectLive(live.id) }
        if let home = library.homeStation { library.select(home.id) }
        do {
            let data = try Data(contentsOf: url.appendingPathExtension("history"))
            let feeds = Set(library.feeds.map(\.id))
            library.history = try JSONDecoder().decode([Played].self, from: data).filter {
                $0.listing.origin.feedID.map(feeds.contains) ?? true
            }
        } catch CocoaError.fileReadNoSuchFile {
            return library
        }
        return library
    }

    func save(to url: URL, historyOnly: Bool = false) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        if !historyOnly {
            try JSONEncoder().encode(self).write(to: url, options: options)
        }
        try JSONEncoder().encode(history).write(to: url.appendingPathExtension("history"), options: options)
    }
}

extension Double {
    var playTime: String {
        let value = isFinite && self > 0 ? Int(min(self, 359_999_999)) : 0
        if value >= 3600 { return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) }
        return String(format: "%02d:%02d", value / 60, value % 60)
    }
}
