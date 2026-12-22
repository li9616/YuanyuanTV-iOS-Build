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
    private let session: URLSession
    var recoverPlugin: (@Sendable (Station) async -> Station?)?

    init(session: URLSession = MediaClient.session) {
        self.session = session
    }

    func subscription(at url: URL) async throws -> Subscription {
        let (data, base) = try await load(url, headers: ["User-Agent": "okhttp/4.12.0"])
        return try Catalog.subscription(data, base: base)
    }

    func page(
        at station: Station, for action: Catalog.Action, filters: [String: String] = [:],
        preview: HomeHandler? = nil
    ) async throws -> Page {
        if let site = station.site {
            if site.plugin != nil {
                guard station.plugins != nil else { throw MediaError("请先在「设置 → 片源」信任此订阅，才能运行插件。") }
                #if canImport(TVCore)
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
                    let firstPage: Bool =
                        switch action {
                        case .search(_, 1), .category(_, 1): true
                        default: false
                        }
                    if firstPage, station.supportsPanSearch, let client = try? station.pluginClient(),
                        let address = client.site.raw["ext"]?.object?["siteUrl"]?.string,
                        let base = Catalog.webURL(address)
                    {
                        switch action {
                        case .search(let keyword, _):
                            do {
                                let term = NovelScript.simplified.convert(keyword)
                                let url = try PanSearch.request(term, base: base)
                                let (data, _) = try await load(url, headers: ["User-Agent": "okhttp/4.12.0"])
                                return try PanSearch.page(data, keyword: keyword)
                            } catch {
                                try Task.checkCancellation()
                                // Nonstandard servers keep the subscription's original spider.
                            }
                        case .category(let id, _):
                            if let folder = try PanSearch.folder(id) { return folder }
                        default: break
                        }
                    }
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
    func fillingPosters(_ page: Page, site: Site) async throws -> Page {
        guard site.type == 0 || site.type == 1 else { return page }
        let ids = page.movies.lazy.filter { $0.poster == nil && !$0.id.contains(",") }.prefix(50).map(\.id)
        guard !ids.isEmpty else { return page }
        do {
            let (data, _) = try await load(Catalog.request(site, .detail(ids.joined(separator: ","))))
            let details = try Catalog.page(data, site: site)
            let byID = Dictionary(uniqueKeysWithValues: details.movies.map { ($0.id, $0) })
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
            let page = try await page(at: station, for: .detail(listing.movie.id))
            guard let found = page.movies.first(where: { $0.id == listing.movie.id }) else {
                throw MediaError("未找到该影片或频道，请更新订阅或更换片源。")
            }
            var details = found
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

    func playback(for origin: Origin, at station: Station?, line: Line, index: Int) async throws -> PlaybackTarget {
        guard origin.feedID == nil ? station == nil : station?.id == origin else {
            throw MediaError("原站点已失效，请更换片源。")
        }
        guard line.episodes.indices.contains(index) else { throw MediaError("没有这一集。") }
        let episode = line.episodes[index]
        let value = episode.value
        if let station, station.site?.plugin != nil {
            #if canImport(TVCore)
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
