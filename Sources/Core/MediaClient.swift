import Foundation

#if canImport(TVCore)
    import TVCore
#endif

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

enum PlaybackTarget: Equatable, Sendable {
    #if canImport(TVCore)
        case plugin(TVCore.Channel)
    #endif
    case media(URL, fallback: URL? = nil)
    case web(URL)
}

struct MediaClient: Sendable {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 18
        configuration.timeoutIntervalForResource = 45
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
    static let limit = 8 * 1024 * 1024

    let recentSearch = RecentSearch()
    let detailCache = RequestCache<DetailKey, Movie>(limit: 48, ttl: .seconds(300)) { movie in
        guard movie.action == nil, movie.folder != true, movie.lines.contains(where: { !$0.episodes.isEmpty }),
            let bytes = try? JSONEncoder().encode(movie)
        else { return false }
        return bytes.count <= 512 * 1024
    }
    let streamCache = RequestCache<StreamKey, PlaybackTarget>(limit: 16, ttl: .seconds(120)) { target in
        // Local adapters and drive handles have a single owner. Never hand them to a later player.
        guard case .media(let url, _) = target, Catalog.webURL(url.absoluteString) != nil,
            let host = url.host?.lowercased(), !["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
        else { return false }
        return url.absoluteString.utf8.count <= 16_384
    }

    func clearMemory() async {
        await recentSearch.clear()
        await detailCache.clear()
        await streamCache.clear()
    }

    private let session: URLSession
    var recoverPlugin: (@Sendable (Station) async -> Station?)?

    init(session: URLSession = MediaClient.session) {
        self.session = session
    }

    func subscription(at url: URL) async throws -> Subscription {
        guard case .catalog(let result) = try await readSubscription(at: url) else {
            throw MediaError("请在「设置 → 片源」中确认并启用脚本订阅。")
        }
        return result
    }

    enum SourceDocument: Sendable {
        case catalog(Subscription)
        case script(ScriptImport)
    }

    func readSubscription(at url: URL) async throws -> SourceDocument {
        let headers = ["User-Agent": "okhttp/4.12.0"]
        let data: Data
        let base: URL
        #if canImport(TVCore)
            if ["js", "mjs", "py"].contains(url.pathExtension.lowercased()) {
                guard Catalog.webURL(url.absoluteString) != nil else { throw PluginVersionError.invalid }
                (data, base) = try await TVCore.HTTPClient(session: session).get(
                    url, headers: headers, fresh: true, limit: PluginVersions.limit)
                guard Catalog.webURL(base.absoluteString) != nil else { throw PluginVersionError.invalid }
            } else {
                (data, base) = try await load(url, headers: headers)
            }
        #else
            (data, base) = try await load(url, headers: headers)
        #endif
        if let script = try ScriptImport(data, origin: base) { return .script(script) }
        return .catalog(try Catalog.subscription(data, base: base))
    }

    func page(
        at station: Station, for action: Catalog.Action, filters: [String: String] = [:],
        preview: HomeHandler? = nil
    ) async throws -> Page {
        if let site = station.site {
            if site.plugin != nil {
                guard station.plugins != nil else { throw MediaError("请先在「设置 → 片源」信任此订阅，才能运行插件。") }
                #if canImport(TVCore)
                    if station.usesSpiderGateway {
                        return try await SpiderGateway.page(at: station, for: action, filters: filters)
                    }
                    if site.publicCharts == true {
                        switch action {
                        case .home where station.prefersPublicCharts:
                            let empty = Page(movies: [], categories: Category.charts, hasMore: false)
                            await preview?(StationHome(page: empty, category: Category.charts[0].id))
                            try Task.checkCancellation()
                            do {
                                return try await chart(.movies, page: 1)
                            } catch {
                                try Task.checkCancellation()
                                // The original index is still available when the public chart is offline.
                            }
                        case .category(let id, let page) where id.hasPrefix("chart:"):
                            if let feed = DoubanCatalog.Feed(rawValue: String(id.dropFirst(6))) {
                                return try await chart(feed, page: page)
                            }
                        default: break
                        }
                    }
                    if let page = try await adaptedPage(at: station, for: action, filters: filters) { return page }
                    do {
                        return try await pluginPage(at: station, action: action, filters: filters, preview: preview)
                    } catch {
                        // A background search of every source must never change the active subscription.
                        if case .search = action { throw error }
                        guard let previous = await recover(station, from: error) else { throw error }
                        try Task.checkCancellation()
                        return try await pluginPage(at: previous, action: action, filters: filters, preview: preview)
                    }
                #else
                    throw MediaError("需要使用包含 TVCore 的 iOS 安装包。")
                #endif
            }
            if let source = site.source {
                switch source {
                case .bili: return try await BiliSource.page(site, action, client: self)
                case .dm84, .rabbit: return try await WebVideo.page(site, action, client: self)
                case .film360: return try await Film360.page(site, action, client: self)
                }
            }
            let (data, _) = try await load(Catalog.request(site, action))
            return try Catalog.page(data, site: site)
        }
        let channels: [Movie]
        if case .playlist(_, let url) = station.id {
            let requestHeaders = ["User-Agent": station.userAgent ?? "okhttp/4.12.0"]
            #if canImport(TVCore)
                guard Catalog.webURL(url.absoluteString) != nil else { throw MediaError("直播列表地址无效。") }
                // Use the same GitHub mirror fallback as the subscription's plugin downloads.
                let (data, base) = try await TVCore.HTTPClient(session: session).get(
                    url, headers: requestHeaders, limit: Self.limit)
                guard Catalog.webURL(base.absoluteString) != nil else { throw MediaError("直播列表重定向地址无效。") }
                let headers = station.userAgent.map { ["User-Agent": $0] } ?? [:]
                if let list = try? TVCore.Playlist.parse(TVCore.Playlist.text(data), origin: base, headers: headers),
                    !list.isEmpty
                {
                    var seen = Set<URL>()
                    channels = list.filter { seen.insert($0.url).inserted }.map(Movie.init(live:))
                } else {
                    channels = try Catalog.subscription(data, base: base).channels
                }
            #else
                let (data, base) = try await load(url, headers: requestHeaders)
                channels = try Catalog.subscription(data, base: base).channels
            #endif
            guard !channels.isEmpty else { throw MediaError("直播地址没有返回 M3U 或 TXT 频道列表。") }
        } else {
            channels = station.channels
        }
        var groups = Set<String>()
        let categories = channels.compactMap { channel -> Category? in
            let group = channel.remark
            guard !group.isEmpty, groups.insert(group).inserted else { return nil }
            return Category(id: group, name: group)
        }
        let matches = channels.filter { channel in
            switch action {
            case .home: return true
            case .category(let group, _): return group.isEmpty || channel.remark == group
            case .search(let keyword, _): return channel.name.localizedCaseInsensitiveContains(keyword)
            case .detail(let id): return channel.id == id
            case .play: return false
            }
        }
        return Page(movies: matches, categories: categories, hasMore: false)
    }

    #if canImport(TVCore)
        func prepare(_ catalog: Subscription, replacing feed: Feed) async throws -> Feed.Update {
            try await PluginVersions.shared.prepare(
                catalog, replacing: feed, legacy: { await TVCore.HTTPClient.cachedPlugin(at: $0) },
                fetch: { try await Self.package($0) })
        }

        static func package(_ site: Site, progress: PluginPreparation? = nil) async throws -> Data {
            try await TVCore.HTTPClient(session: Self.session).freshPlugin(at: site.api, progress: progress)
        }

        private func pluginPage(
            at station: Station, action: Catalog.Action, filters: [String: String],
            preview: HomeHandler?
        ) async throws -> Page {
            let page = try await station.pluginPage(action, filters: filters, preview: preview)
            try Task.checkCancellation()
            if let site = station.site, !page.movies.isEmpty || !page.categories.isEmpty {
                await PluginVersions.shared.confirm(site, version: station.version)
            }
            return page
        }

        private func recover(_ station: Station, from error: Error) async -> Station? {
            guard !Task.isCancelled,
                error is PluginClassMissing || (error as? PluginIncompatible)?.unsupportedRuntime == true
                    || (error as? PluginVersionError) == .damaged
            else { return nil }
            return await recoverPlugin?(station)
        }

        private func chart(_ feed: DoubanCatalog.Feed, page: Int) async throws -> Page {
            let ticket = MediaCache.shared.ticket()
            let rows = try await DoubanCatalog.items(feed, start: (page - 1) * 30, session: session)
            try Task.checkCancellation()
            if rows.isEmpty && page == 1 { throw MediaError("暂时无法读取豆瓣片单。") }
            let movies = rows.map { row in
                Movie(
                    id: row.id, name: row.title, poster: row.cover,
                    remark: row.rating.map { String(format: "%.1f 分", $0) } ?? row.year.map(String.init) ?? "",
                    summary: row.subtitle, lines: [])
            }
            let list = Page(movies: movies, categories: Category.charts, hasMore: rows.count == 30)
            if feed == .movies, page == 1 {
                let home = StationHome(page: list, category: Category.charts[0].id)
                AnswerCache.shared.store(home, for: Self.movieChartKey, keep: 300, ticket: ticket)
            }
            return list
        }
    #endif

    // Some CMS list calls omit vod_pic. Ask for one batch, and keep the list even if details fail.
    func fillingPosters(_ page: Page, site: Site, station: Station? = nil) async throws -> Page {
        guard site.type == 0 || site.type == 1 else { return page }
        let ids = page.movies.lazy.filter { $0.poster == nil && !$0.id.contains(",") }.prefix(50).map(\.id)
        guard !ids.isEmpty else { return page }
        do {
            let started = ContinuousClock.now
            let (data, _) = try await load(Catalog.request(site, .detail(ids.joined(separator: ","))))
            let details = try Catalog.page(data, site: site)
            let byID = Dictionary(details.movies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if let station, station.site == site, site.plugin == nil {
                for id in ids {
                    if let movie = byID[id] {
                        await detailCache.store(movie, for: DetailKey(station: station, movie: id), started: started)
                    }
                }
            }
            var result = page
            for index in result.movies.indices where result.movies[index].poster == nil {
                guard let detail = byID[result.movies[index].id] else { continue }
                result.movies[index].poster = detail.poster
                result.movies[index].posterHeaders = detail.posterHeaders
            }
            return result
        } catch {
            try Task.checkCancellation()
            return page
        }
    }

    func details(for listing: Listing, at station: Station?) async throws -> Listing {
        let movie: Movie
        if listing.origin.feedID != nil {
            guard let station, station.id == listing.origin else {
                throw MediaError("订阅中已找不到原站点，请更换片源。")
            }
            let id = listing.movie.id
            let fetch: @Sendable () async throws -> Movie = {
                let page = try await self.page(at: station, for: .detail(id))
                guard let found = page.movies.first(where: { $0.id == id }) else {
                    throw MediaError("未找到该影片或频道，请更新订阅或更换片源。")
                }
                return found
            }
            var details: Movie
            // JAR episodes include the detail ID. PluginSession restores that Spider state on demand.
            if let site = station.site, site.plugin == nil || (site.plugin == .jar && station.plugins != nil) {
                details = try await detailCache.value(DetailKey(station: station, movie: id), load: fetch)
            } else {
                details = try await fetch()
            }
            try Task.checkCancellation()
            if details.poster == nil {
                details.poster = listing.movie.poster
                details.posterHeaders = listing.movie.posterHeaders
            } else if details.poster == listing.movie.poster, details.posterHeaders?.isEmpty != false {
                details.posterHeaders = listing.movie.posterHeaders
            }
            if details.remark.isEmpty { details.remark = listing.movie.remark }
            movie = details
        } else {
            movie = listing.movie
        }
        guard movie.lines.contains(where: { !$0.episodes.isEmpty }) else {
            throw MediaError("没有可直接播放的线路，请更换片源。")
        }
        return Listing(origin: listing.origin, movie: movie)
    }

    enum PlaybackIntent { case prepare, play, refresh }

    func playback(for route: PlaybackRoute, index: Int, intent: PlaybackIntent) async throws -> PlaybackTarget {
        let listing = route.listing
        let line = route.line
        guard let station = route.station, station.id == listing.origin else {
            throw MediaError("原站点已失效，请更换片源。")
        }
        guard station.canPrepare(line, index: index) else {
            guard intent != .prepare else { throw MediaError("请在选择剧集后获取此线路。") }
            return try await playback(for: listing.origin, at: station, line: line, index: index)
        }
        let key = StreamKey(
            detail: DetailKey(station: station, movie: listing.movie.id), line: line.name, episode: line.episodes[index]
        )
        if intent == .refresh { await streamCache.remove { $0 == key } }
        return try await streamCache.value(key) {
            #if canImport(TVCore)
                if intent == .prepare, station.site?.plugin != nil {
                    guard let target = try await self.adaptedPlayback(at: station, episode: key.episode) else {
                        throw MediaError("请重新打开影片，刷新播放线路。")
                    }
                    return target
                }
            #endif
            return try await self.playback(for: listing.origin, at: station, line: line, index: index)
        }
    }

    func playback(for origin: Origin, at station: Station?, line: Line, index: Int) async throws -> PlaybackTarget {
        guard origin.feedID == nil ? station == nil : station?.id == origin else {
            throw MediaError("原站点已失效，请更换片源。")
        }
        guard line.episodes.indices.contains(index) else { throw MediaError("没有这一集。") }
        let episode = line.episodes[index]
        let value = episode.value
        if let station, station.site?.plugin != nil {
            #if canImport(TVCore)
                if station.usesSpiderGateway { return try await SpiderGateway.playback(at: station, episode: episode) }
                guard episode.pluginID != "gateway" else { throw MediaError("网关已更改，请重新打开影片。") }
                let episode = try await originalDriveEpisode(episode, at: station)
                if let target = try await adaptedPlayback(at: station, episode: episode) { return target }
                do {
                    return .plugin(try await station.pluginPlayback(episode))
                } catch {
                    guard await recover(station, from: error) != nil else { throw error }
                    // A second play request may transfer another file to a user's drive.
                    throw MediaError("已恢复上次可用的订阅，请重新打开影片后选集。")
                }
            #else
                throw MediaError("需要使用包含 TVCore 的 iOS 安装包。")
            #endif
        }
        let page = episode.webPage.flatMap { Catalog.webURL($0.absoluteString) }
        if station?.site?.source == .bili {
            do {
                return .media(try await BiliSource.stream(value, client: self), fallback: page)
            } catch {
                try Task.checkCancellation()
                guard let page else { throw error }
                return .web(page)
            }
        }
        if let page { return .web(page) }
        if let site = station?.site, site.type == 4 {
            let (data, _) = try await load(Catalog.request(site, .play(line.name, value)))
            return .media(try Catalog.stream(data, site: site))
        }
        guard let url = Catalog.webURL(value) else { throw MediaError("请使用有效的 HTTP 或 HTTPS 视频地址。") }
        #if canImport(TVCore)
            let headers = episode.headers ?? station?.userAgent.map { ["User-Agent": $0] } ?? [:]
            // Extensionless live links also need format recovery when AVPlayer cannot identify the stream.
            if !headers.isEmpty || (station != nil && station?.site == nil) {
                return .plugin(TVCore.Channel(name: episode.name, url: url, headers: headers))
            }
        #endif
        return .media(url)
    }

    func load(_ url: URL, headers: [String: String] = [:], jsonBody: Data? = nil) async throws -> (Data, URL) {
        guard Catalog.webURL(url.absoluteString) != nil else { throw MediaError("请输入有效的 HTTP 或 HTTPS 地址。") }
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        if let jsonBody {
            request.httpMethod = "POST"
            request.httpBody = jsonBody
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let tooLarge = MediaError("内容超过 8 MB，请检查是否误填了视频文件地址。")
        func validate(_ response: URLResponse) throws {
            guard let http = response as? HTTPURLResponse, let base = response.url,
                Catalog.webURL(base.absoluteString) != nil
            else { throw MediaError("站点返回了无效地址。") }
            guard (200...299).contains(http.statusCode) else {
                throw MediaError("站点返回 HTTP \(http.statusCode)，请检查链接或稍后重试。")
            }
            guard response.expectedContentLength <= Self.limit else { throw tooLarge }
        }
        #if canImport(TVCore)
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await BoundedHTTPData.load(
                    request, session: session, maximumBytes: Self.limit, validate: validate)
            } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                throw tooLarge
            }
        #else
            let (data, response) = try await session.data(for: request)
            try validate(response)
        #endif
        try Task.checkCancellation()
        guard data.count <= Self.limit else { throw tooLarge }
        guard let base = response.url else { throw MediaError("站点返回了无效地址。") }
        return (data, base)
    }
}
