import Foundation

#if canImport(TVCore)
    import TVCore
#endif

struct StationHome: Codable, Sendable {
    var page: Page
    var category = ""

    var filters: [String: String] {
        page.categories.first(where: { $0.id == category })?.initialChoices ?? [:]
    }

    func snapshot(for station: Station) -> StationHome? {
        guard station.homeKey != nil else { return nil }
        var copy = self
        copy.page.movies = page.movies.compactMap { movie in
            guard movie.action == nil else { return nil }
            return Listing(origin: station.id, movie: movie).snapshot.movie
        }
        guard !copy.page.movies.isEmpty else { return nil }
        return copy
    }
}

extension Category {
    var initialChoices: [String: String] {
        Dictionary((filters ?? []).map { ($0.key, $0.initial) }, uniquingKeysWith: { a, _ in a })
    }
}

extension Station {
    var prefersPublicCharts: Bool {
        !usesSpiderGateway && site?.publicCharts == true && plugins != nil && !FeedPreset.fan.matches(plugins?.origin)
    }

    var homeKey: String? {
        guard case .site(let feed, let key) = id, let site, site.plugin == nil || plugins != nil else { return nil }
        return "home-v1|\(feed)|\(revision)|\(key)"
    }
}

extension MediaClient {
    typealias HomeHandler = @MainActor @Sendable (StationHome) -> Void

    func home(at station: Station, preview: HomeHandler? = nil) async throws -> StationHome {
        try Task.checkCancellation()
        let home = try await page(at: station, for: .home, preview: preview)
        try Task.checkCancellation()
        #if canImport(TVCore)
            if station.site?.publicCharts == true, home.categories == Category.charts {
                return StationHome(page: home, category: Category.charts[0].id)
            }
        #endif
        guard station.site != nil, home.movies.isEmpty, let first = home.categories.first else {
            return StationHome(page: home)
        }
        await preview?(StationHome(page: home, category: first.id))
        try Task.checkCancellation()
        var list = try await page(at: station, for: .category(first.id, 1), filters: first.initialChoices)
        list.categories = home.categories
        return StationHome(page: list, category: first.id)
    }
}

#if canImport(TVCore)
    extension Category {
        static let charts = [
            Category(id: "chart:" + DoubanCatalog.Feed.movies.rawValue, name: "热播电影"),
            Category(id: "chart:" + DoubanCatalog.Feed.television.rawValue, name: "热播剧集"),
            Category(id: "chart:" + DoubanCatalog.Feed.variety.rawValue, name: "热门综艺"),
        ]
    }

    extension MediaClient {
        static let movieChartKey = "douban-hot-movies-v1"

        func loadHome(
            at station: Station, force: Bool, keepingVisible: Bool = false,
            show: @escaping HomeHandler
        ) async throws {
            let ticket = MediaCache.shared.ticket()
            let cached = await station.cachedHome()
            try Task.checkCancellation()
            if let cached, !keepingVisible { await show(cached.value) }
            var result: StationHome
            if let cached, !force, (0..<1800).contains(cached.age()) {
                result = cached.value
            } else {
                // Fan's index can fail on either its home request or the automatic first category.
                do {
                    // A refresh should keep the last usable grid visible until its replacement is complete.
                    result = try await home(at: station, preview: cached == nil && !keepingVisible ? show : nil)
                } catch let failure as PluginIncompatible
                    where station.site?.publicCharts == true && FeedPreset.fan.matches(station.plugins?.origin)
                {
                    try Task.checkCancellation()
                    let category = Category.charts[0].id
                    do {
                        let list = try await page(at: station, for: .category(category, 1))
                        result = StationHome(page: list, category: category)
                    } catch {
                        try Task.checkCancellation()
                        throw failure
                    }
                }
                try Task.checkCancellation()
                if cached != nil || keepingVisible, result.page.movies.isEmpty { throw MediaError("站点暂时没有返回影片。") }
                await show(result)
                await station.saveHome(result, ticket: ticket)
            }
            // A slow CMS detail call must not hold back the titles or their offline snapshot.
            guard let site = station.site, result.category.isEmpty, site.type == 0 || site.type == 1 else { return }
            try Task.checkCancellation()
            let filled = try await fillingPosters(result.page, site: site, station: station)
            try Task.checkCancellation()
            guard filled != result.page else { return }
            result.page = filled
            await show(result)
            await station.saveHome(result, ticket: ticket)
        }
    }

    extension Station {
        func cachedHome() async -> AnswerCache.Kept<StationHome>? {
            guard let homeKey else { return nil }
            // Only the public chart endpoint writes this key. Plugin answers stay under their station revision.
            if prefersPublicCharts,
                let chart = AnswerCache.shared.kept(StationHome.self, for: MediaClient.movieChartKey),
                (0..<300).contains(chart.age())
            {
                return chart
            }
            let cached = AnswerCache.shared.kept(StationHome.self, for: homeKey)
            // Older builds could save the plugin's verification notice as a film.
            if let movies = cached?.value.page.movies, movies.count == 1,
                let id = movies.first?.id, id == "__host_pending__" || id == "search:宿主验证未就绪，请稍候"
            {
                return nil
            }
            return cached
        }

        func saveHome(_ home: StationHome, ticket: MediaCache.Ticket) async {
            guard let homeKey, !Task.isCancelled, let snapshot = home.snapshot(for: self) else { return }
            // Never persist plugin actions. Refresh a partial snapshot even on a quick return.
            let fetched: Date = snapshot.page.movies.count == home.page.movies.count ? Date() : .distantPast
            AnswerCache.shared.store(snapshot, for: homeKey, fetched: fetched, keep: 7 * 86400, ticket: ticket)
        }
    }
#endif
