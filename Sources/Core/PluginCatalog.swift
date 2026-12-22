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

        private init(_ plugins: Subscription.Plugins) throws {
            subscription = try TVCore.Subscription.parse(plugins.data, origin: plugins.origin)
            sites = Dictionary(subscription.sites.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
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
                home.plugins != nil, !home.prefersPublicCharts, await home.cachedHome() == nil
            {
                return
            }
            for station in await warmUpCandidates {
                guard !Task.isCancelled else { return }
                guard let client = try? station.pluginClient(), PluginWarmUp.eligible(client.site) else { continue }
                await PluginWarmUp.start(client, revision: station.revision)
                return
            }
        }
    }

    extension Station {
        var pluginProgress: PluginPreparation.Snapshot? {
            guard let plugins, let key = site?.key,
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
            case (.javascript, .javascript):
                url = try source.scriptURL(origin: document.origin)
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

        var supportsPanSearch: Bool {
            guard site?.plugin == .jar, let key = site?.key, let plugins,
                let parsed = try? PluginDocument.load(plugins, revision: revision as NSUUID)
            else { return false }
            return parsed.sites[key]?.api == "csp_S_zpsGuard"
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

        private static func categories(_ options: [TVCore.Category]) -> [Category] {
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
