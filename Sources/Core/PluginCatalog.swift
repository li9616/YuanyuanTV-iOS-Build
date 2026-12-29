#if canImport(TVCore)
    import Foundation
    import TVCore

    private final class PluginDocument {
        static let cache: NSCache<NSUUID, PluginDocument> = {
            let cache = NSCache<NSUUID, PluginDocument>()
            cache.countLimit = 4
            return cache
        }()
        private static let parsing = NSLock()
        let subscription: TVCore.Subscription
        let sites: [String: TVCore.Site]
        let archive: URL?
        private let adapters: [String: SourceAdapter]
        private let directoryLock = NSLock()
        private var directories: [String: PublicCatalogSearch] = [:]
        private static let directoryFields: Set<String> = [
            "key", "name", "type", "api", "searchable", "quickSearch", "changeable", "filterable", "ext", "timeout",
        ]

        private static func canAdapt(_ source: TVCore.Site) -> Bool {
            let raw = source.raw
            return source.type == 3 && source.runtime == .jar && raw["jar"] == nil
                && raw["header"] == nil && raw["headers"] == nil && raw["cookie"] == nil
                && (raw["playUrl"] == nil || raw["playUrl"]?.string == "")
        }

        private init(_ plugins: Subscription.Plugins) throws {
            subscription = try TVCore.Subscription.parse(plugins.data, origin: plugins.origin)
            sites = Dictionary(subscription.sites.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            archive = subscription.spiderURL.flatMap { Catalog.webURL($0.absoluteString) }
            adapters = sites.compactMapValues { source in
                let raw = source.raw
                guard Self.canAdapt(source) else { return nil }
                let options = raw["ext"]?.object ?? [:]
                return SourceAdapter(
                    api: source.api, origin: plugins.origin, address: raw["ext"]?.string,
                    options: options.mapValues { $0.string ?? "" })
            }
        }

        func adapter(for key: String) -> SourceAdapter? {
            directoryLock.lock()
            defer { directoryLock.unlock() }
            return directories[key].map(SourceAdapter.directory) ?? adapters[key]
        }

        func observeSearch(_ movies: [Movie], for key: String) {
            guard !movies.isEmpty, let source = sites[key], Self.canAdapt(source),
                adapters[key] == nil || adapters[key] == .wogg,
                source.raw.keys.allSatisfy(Self.directoryFields.contains)
            else { return }
            var declared: [String]?
            if let ext = source.raw["ext"],
                !(source.api == "csp_WoGGGuard" && ext.object?.keys.sorted() == ["Cloud-drive"])
            {
                guard let options = ext.object,
                    options.keys.allSatisfy({ $0 == "site" || ($0 == "filter" && source.api == "csp_Wogg") }),
                    let site = options["site"]
                else { return }
                if let sites = site.array {
                    guard sites.count <= 20, sites.allSatisfy({ $0.string != nil }) else { return }
                    declared = sites.compactMap(\.string)
                } else {
                    declared = [site.string ?? ""]
                }
            }
            let profile = PublicCatalogSearch(
                api: source.api, key: key, origin: subscription.origin, declared: declared, movies: movies)
            directoryLock.lock()
            defer { directoryLock.unlock() }
            directories[key] = profile
        }

        static func load(_ plugins: Subscription.Plugins, revision: NSUUID) throws -> PluginDocument {
            if let document = cache.object(forKey: revision) { return document }
            // The first parallel site requests share one parse, even during launch warm-up.
            parsing.lock()
            defer { parsing.unlock() }
            if let document = cache.object(forKey: revision) { return document }
            let document = try PluginDocument(plugins)
            cache.setObject(document, forKey: revision)
            return document
        }
    }

    extension Library {
        func warmPlugin() async {
            // A cold index is opening its own JAR now. Don't start a second spider for a future search.
            if let home = homeStation, home.site?.plugin == .jar, home.site?.indexOnly == true,
                home.plugins != nil, !home.usesSpiderGateway, !home.prefersPublicCharts, await home.cachedHome() == nil
            {
                return
            }
            var candidates = await warmUpCandidates
            if homeStation?.site?.indexOnly == true,
                !history.prefix(8).contains(where: { $0.listing.origin.feedID == homeStation?.id.feedID }),
                let index = candidates.firstIndex(where: { $0.sourceAdapter == .wogg })
            {
                // Prefer the drive on a new feed, while keeping measured fast hits ahead of it.
                let drive = candidates.remove(at: index)
                candidates = await SearchHealth.shared.ordered([drive] + candidates)
            }
            for station in candidates {
                guard !Task.isCancelled else { return }
                if station.id != selection, station.sourceAdapter?.directSearch == true { continue }
                guard let client = try? station.pluginClient(), PluginWarmUp.eligible(client.site) else { continue }
                await PluginWarmUp.start(client, revision: station.revision)
                return
            }
        }
    }

    extension Station {
        var runtimeLabel: String? {
            guard let site, let plugin = site.plugin else { return nil }
            guard plugins != nil else { return plugin.name }
            if usesSpiderGateway { return "安卓网关" }
            #if os(iOS) || os(tvOS)
                if plugin == .python && !EmbeddedPythonHost.available { return "缺少 Python" }
                if plugin == .catPawOpen && !EmbeddedNodeHost.available { return "缺少 Node.js" }
            #endif
            // Never parse a subscription or start a runtime while scrolling the source list.
            if plugin == .jar, let doc = PluginDocument.cache.object(forKey: revision as NSUUID),
                doc.archive == site.api, doc.adapter(for: site.key)?.directSearch == true
            {
                return "JAR · 支持直搜"
            }
            return plugin.name
        }

        var pluginProgress: PluginPreparation.Snapshot? {
            guard !usesSpiderGateway, let plugins, let key = site?.key,
                let source = PluginDocument.cache.object(forKey: revision as NSUUID)?.sites[key]
            else { return nil }
            return PluginPreparation.snapshot(site: source, origin: plugins.origin)
        }

        func pluginClient(forPlayback: Bool = false) throws -> TVCore.CatalogClient {
            guard let site, let kind = site.plugin, let plugins, case .site(_, let key) = id, key == site.key else {
                throw MediaError("请先在「设置 → 片源」信任此订阅，才能运行插件。")
            }
            let parsed = try PluginDocument.load(plugins, revision: revision as NSUUID)
            let document = parsed.subscription
            guard let source = parsed.sites[key], source.type == 3 else {
                throw MediaError("订阅里找不到这个插件，请更新订阅。")
            }
            let url: URL?
            switch (kind, source.runtime) {
            case (.jar, .jar):
                url = try source.pluginURL(origin: document.origin, fallback: document.spiderURL)
            case (.javascript, .javascript) where !source.isCatPawOpen:
                url = try source.scriptURL(origin: document.origin)
            #if os(iOS) || os(tvOS)
                case (.python, .python) where EmbeddedPythonHost.available,
                    (.catPawOpen, .javascript) where source.isCatPawOpen && EmbeddedNodeHost.available:
                    url = try source.scriptURL(origin: document.origin)
                case (.python, .python), (.catPawOpen, .unsupported):
                    throw MediaError("当前安装包缺少此站点的运行环境。")
            #endif
            default:
                throw MediaError("插件类型已改变，请更新订阅。")
            }
            guard let url, Catalog.webURL(url.absoluteString) == site.api else {
                throw MediaError("插件地址和订阅不一致，请更新订阅。")
            }
            var http = TVCore.HTTPClient()
            http.pluginPackage = { [version, revision, frozen, pluginVersion] requested, progress in
                guard Catalog.webURL(requested.absoluteString) == site.api else { throw PluginVersionError.stale }
                return try await PluginVersions.shared.data(
                    for: site, version: version, revision: revision, frozen: frozen
                ) {
                    if pluginVersion == nil, let legacy = await TVCore.HTTPClient.cachedPlugin(at: site.api),
                        (try? PluginVersions.validate(legacy, for: site)) != nil
                    {
                        return legacy
                    }
                    return try await MediaClient.package(site, progress: progress)
                }
            }
            let client = TVCore.CatalogClient(
                site: source, origin: document.origin, http: http, jarURL: document.spiderURL)
            return forPlayback ? client.applying(document) : client
        }

        private var adapterDocument: PluginDocument? {
            guard let site, site.plugin == .jar, !usesSpiderGateway, let plugins, case .site(_, let key) = id,
                key == site.key, let document = try? PluginDocument.load(plugins, revision: revision as NSUUID),
                document.subscription.origin == plugins.origin, document.archive == site.api
            else { return nil }
            return document
        }

        var sourceAdapter: SourceAdapter? {
            guard let key = site?.key else { return nil }
            return adapterDocument?.adapter(for: key)
        }

        func pluginPage(
            _ action: Catalog.Action,
            filters: [String: String],
            preview: MediaClient.HomeHandler? = nil
        ) async throws -> Page {
            try Task.checkCancellation()
            let client = try pluginClient()
            let result: CatalogPage
            let page: Int
            switch action {
            case .home:
                if site?.plugin == .jar, let preview {
                    let first = try await client.homePreview()
                    try Task.checkCancellation()
                    let initial = Self.homePage(first.page, items: first.items)
                    guard let token = first.token else { return initial }
                    if !initial.movies.isEmpty || !initial.categories.isEmpty {
                        await preview(StationHome(page: initial))
                    }
                    try Task.checkCancellation()
                    let final = try await client.homeContinue(token: token)
                    try Task.checkCancellation()
                    return Self.homePage(final.page, items: final.items)
                }
                if site?.indexOnly == true {
                    let recommendations = try await client.recommendationPage()
                    return Self.indexPage(recommendations.items, categories: recommendations.categories)
                }
                result = try await client.home()
                page = 1
            case .category(let category, let number):
                result = try await client.list(
                    category: category.isEmpty ? nil : category, query: "", page: number, filters: filters)
                page = number
            case .search(let keyword, let number):
                result = try await client.list(
                    category: nil, query: NovelScript.simplified.convert(keyword), page: number)
                page = number
            case .detail(let id):
                let video = try await client.detail(id).opened(as: id)
                // A fresh JAR spider reopens details before playback. A drive's returned vod_id may lead to folders.
                let movie = Movie(plugin: video, detailID: site?.plugin == .jar ? id : nil)
                return Page(movies: [movie], categories: [], hasMore: false)
            case .play:
                throw MediaError("请选择播放线路和剧集。")
            }
            try Task.checkCancellation()
            let movies = Self.movies(result)
            if case .search(_, 1) = action, let key = site?.key {
                adapterDocument?.observeSearch(movies, for: key)
            }
            return Page(
                movies: movies, categories: Self.categories(result.categories),
                hasMore: !movies.isEmpty && page < result.pageCount)
        }

        private static func homePage(_ page: CatalogPage, items: [Recommendation]?) -> Page {
            if let items { return indexPage(items, categories: page.categories) }
            let movies = Self.movies(page)
            return Page(
                movies: movies, categories: categories(page.categories), hasMore: !movies.isEmpty && page.pageCount > 1)
        }

        private static func indexPage(_ items: [Recommendation], categories options: [TVCore.Category]) -> Page {
            let movies = items.map { item -> Movie in
                if case .detail(let video) = item.destination { return Movie(plugin: video) }
                return Movie(
                    id: item.id, name: item.name, poster: item.poster?.url, remark: item.remarks,
                    summary: "", lines: [], posterHeaders: item.poster?.headers)
            }
            return Page(movies: movies, categories: categories(options), hasMore: false)
        }

        static func movies(_ result: CatalogPage) -> [Movie] {
            var ids = Set<String>()
            return result.videos.filter { ids.insert($0.id).inserted }.map { Movie(plugin: $0) }
        }

        static func categories(_ options: [TVCore.Category]) -> [Category] {
            var ids = Set<String>()
            return options.filter { !$0.id.isEmpty && ids.insert($0.id).inserted }.map { category in
                Category(
                    id: category.id, name: category.name,
                    filters: category.filters.map { filter in
                        Category.Filter(
                            key: filter.key, name: filter.name, initial: filter.initial,
                            options: filter.options.map { .init(value: $0.value, name: $0.name) })
                    })
            }
        }

        func pluginPlayback(_ episode: Episode) async throws -> TVCore.Channel {
            guard let id = episode.pluginID, let flag = episode.flag, !episode.value.isEmpty else {
                throw MediaError("请重新打开影片，刷新播放线路。")
            }
            let entry = TVCore.Episode(
                id: id, name: episode.name, address: episode.value,
                flag: flag, videoID: episode.videoID)
            return try await pluginClient(forPlayback: true).playback(entry)
        }
    }

    extension MediaClient {
        func adaptedPage(at station: Station, for action: Catalog.Action, filters: [String: String]) async throws
            -> Page?
        {
            try Task.checkCancellation()
            guard filters.isEmpty else { return nil }
            guard let adapter = station.sourceAdapter, adapter.directSearch else { return nil }
            let request: Catalog.Action
            switch (adapter, action) {
            case (.pan, .category(let id, 1)): return try PanSearch.folder(id)
            case (.bili, .detail), (.cms, .detail): request = action
            case (_, .search(let term, let number)): request = .search(NovelScript.simplified.convert(term), number)
            default: return nil
            }
            // Reserve time for the original spider when a public endpoint stalls or changes format.
            do {
                let result = try await withThrowingTaskGroup(of: Page?.self) { group in
                    defer { group.cancelAll() }
                    group.addTask { try await adapter.page(request, client: self) }
                    group.addTask {
                        try await Task.sleep(for: .seconds(3))
                        return nil
                    }
                    return try await group.next() ?? nil
                }
                try Task.checkCancellation()
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                return nil
            }
        }

        func adaptedPlayback(at station: Station, episode: Episode) async throws -> PlaybackTarget? {
            try Task.checkCancellation()
            guard let adapter = station.sourceAdapter, adapter.canPlay(episode) else { return nil }
            if adapter == .bili, let web = episode.webPage {
                do {
                    return .media(try await BiliSource.stream(episode.value, client: self), fallback: web)
                } catch {
                    try Task.checkCancellation()
                    return .web(web)
                }
            }
            guard let url = Catalog.webURL(episode.value) else { return nil }
            return .media(url)
        }
    }

    extension Movie {
        init(plugin video: TVCore.Video, detailID: String? = nil) {
            var lines: [Line] = []
            var previousGroup: Substring?
            for episode in video.episodes {
                // Some spiders give multiple unnamed groups. Keep the original flag for playerContent.
                let group = episode.id.prefix { $0 != "-" }
                if group != previousGroup || lines.last?.episodes.last?.flag != episode.flag {
                    let name = episode.flag.isEmpty ? "线路 \(lines.count + 1)" : episode.flag
                    lines.append(Line(name: name, episodes: []))
                    previousGroup = group
                }
                lines[lines.count - 1].episodes.append(
                    Episode(
                        name: episode.name, value: episode.address, pluginID: episode.id,
                        videoID: detailID ?? episode.videoID, flag: episode.flag))
            }
            self.init(
                id: video.id, name: video.displayName, poster: video.poster,
                remark: video.displayRemarks, summary: video.displaySynopsis, lines: lines,
                folder: video.isFolder, action: video.action, posterHeaders: video.posterHeaders)
        }

        init(live channel: TVCore.Channel) {
            let lines = channel.lines.enumerated().map { index, candidate in
                Line(
                    name: "线路 \(index + 1)",
                    episodes: [
                        Episode(name: channel.name, value: candidate.url.absoluteString, headers: candidate.headers)
                    ])
            }
            self.init(
                id: channel.url.absoluteString, name: channel.name, poster: channel.logo, remark: channel.group,
                summary: "", lines: lines)
        }
    }
#endif
