import Foundation

extension Station {
    func canWarmPlayback(_ episode: Episode) -> Bool {
        if site?.source == .bili { return SourceAdapter.bili.canPlay(episode) }
        #if canImport(TVCore)
            return sourceAdapter?.canPlay(episode) == true
        #else
            return false
        #endif
    }
}

enum SourceAdapter: Equatable, Sendable {
    case pan(URL)
    case cms(URL)
    case suggest(String, String, String)
    case directory(PublicCatalogSearch)
    case bili
    case wogg

    init?(api: String, origin: URL, address: String? = nil, options: [String: String] = [:]) {
        switch api {
        case "csp_WoGGGuard" where FeedPreset.fan.matches(origin),
            "csp_AiNewWoggGuard" where FeedPreset.wang.matches(origin),
            "csp_Wogg" where FeedPreset.fish.matches(origin):
            // These sites don't declare a public API. Prioritize their spider without guessing a mirror.
            self = .wogg
        case "csp_BiliGuard" where FeedPreset.fan.matches(origin) || FeedPreset.wang.matches(origin),
            "csp_Bili" where FeedPreset.fish.matches(origin):
            guard address == nil, options.count == 1, let config = options["json"], Catalog.webURL(config) != nil else {
                return nil
            }
            self = .bili
        case "csp_S_zpsGuard", "csp_S_zps", "csp_PanSou":
            guard address == nil, options.count == 1, let server = options["siteUrl"],
                let base = Catalog.webURL(server),
                base.query == nil, base.fragment == nil, api != "csp_PanSou" || base.path.hasSuffix("/api/search")
            else { return nil }
            self = .pan(base)
        case "csp_AppleCms", "csp_Maccms", "csp_MacCMS", "csp_CMS":
            guard options.isEmpty, let address, let base = Catalog.webURL(address),
                base.query == nil, base.fragment == nil
            else { return nil }
            let path = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path.isEmpty, api == "csp_AppleCms" {
                self = .cms(base.appendingPathComponent("api.php/provide/vod", isDirectory: true))
            } else if path == "api.php/provide/vod" || path.hasSuffix("/api.php/provide/vod") {
                self = .cms(base)
            } else {
                return nil
            }
        case "csp_XBPQ":
            let fieldsForSearch = ["搜索模式", "搜索url", "搜索二次截取", "搜索数组", "搜索标题", "搜索图片", "搜索链接"]
            guard address == nil,
                options.keys.allSatisfy({ key in
                    !key.contains("请求头") && !["cookie", "header", "headers", "ua"].contains(key.lowercased())
                        && (!key.hasPrefix("搜索") || fieldsForSearch.contains(key))
                }), options["搜索模式"] == "1",
                options["搜索二次截取"] == nil || options["搜索二次截取"] == #""list":[&&]"#,
                options["搜索数组"] == nil || options["搜索数组"] == "{&&}",
                options["搜索图片"] == nil || options["搜索图片"] == #""pic":"&&""#,
                let template = options["搜索url"], let search = Self.suggestURL(template, keyword: "1"),
                options["搜索标题"] == #""name":"&&""#,
                let fields = options["搜索链接"]?.components(separatedBy: "+"), fields.count == 3,
                [#""id":&&,"#, #""id":"&&""#].contains(fields[1]),
                let detail = Catalog.webURL(fields[0] + "1" + fields[2]), detail.scheme == search.scheme,
                detail.host == search.host, detail.port == search.port, detail.query == nil, detail.fragment == nil,
                fields[0].hasSuffix("/"), ["", ".html", "html", ".htm", "/"].contains(fields[2])
            else { return nil }
            self = .suggest(template, fields[0], fields[2])
        default: return nil
        }
    }

    var directSearch: Bool { self != .wogg }

    private static func numericID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 20 && id.utf8.allSatisfy { (48...57).contains($0) }
    }

    func canPlay(_ episode: Episode) -> Bool {
        guard episode.pluginID == nil, episode.headers == nil, let url = Catalog.webURL(episode.value) else {
            return false
        }
        switch self {
        case .cms:
            return episode.webPage == nil && ["m3u8", "mp4", "m4v", "mov"].contains(url.pathExtension.lowercased())
        case .bili:
            guard let web = episode.webPage, web.scheme == "https", web.host == "www.bilibili.com",
                web.port == nil, web.user == nil, web.password == nil, web.fragment == nil,
                web.pathComponents.count == 3, web.pathComponents[1] == "video",
                let id = web.pathComponents.last, id.hasPrefix("BV"), id.utf8.count == 12,
                id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                let page = web.query, page.hasPrefix("p="), let index = Int(page.dropFirst(2)), index > 0,
                let cid = url.query?.components(separatedBy: "&cid=").last, let part = Int(cid), part > 0
            else { return false }
            return url.absoluteString == web.absoluteString + "&cid=\(part)"
        default: return false
        }
    }

    static func suggestURL(_ template: String, keyword: String) -> URL? {
        guard template.components(separatedBy: "{wd}").count == 2,
            let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
            let url = Catalog.webURL(template.replacingOccurrences(of: "{wd}", with: encoded)),
            url.path.hasSuffix("/ajax/suggest"), url.fragment == nil,
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            items.allSatisfy({ item in
                if item.name == "wd" { return item.value == keyword }
                if item.name == "mid" { return item.value == "1" }
                if item.name == "limit", let value = item.value, let limit = Int(value) {
                    return (1...500).contains(limit)
                }
                return false
            }), items.contains(where: { $0.name == "wd" }), Set(items.map(\.name)).count == items.count
        else { return nil }
        return url
    }

    static func suggestions(_ data: Data, base: URL, prefix: String, suffix: String) throws -> Page {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rows = json["list"] as? [[String: Any]]
        else { throw MediaError("搜索接口未返回影片列表。") }
        var seen = Set<String>()
        let movies = rows.prefix(200).compactMap { row -> Movie? in
            guard let id = row["id"] as? String ?? (row["id"] as? NSNumber)?.stringValue,
                numericID(id),
                let name = row["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let detail = Catalog.webURL(prefix + id + suffix), detail.host == base.host, detail.port == base.port,
                detail.scheme == base.scheme, seen.insert(id).inserted
            else { return nil }
            let poster = (row["pic"] as? String).flatMap { Catalog.webURL($0, relativeTo: base) }
            return Movie(id: detail.absoluteString, name: name, poster: poster, remark: "", summary: "", lines: [])
        }
        return Page(movies: movies, categories: [], hasMore: false)
    }

    func page(_ action: Catalog.Action, client: MediaClient) async throws -> Page? {
        let result: Page
        switch (self, action) {
        case (.pan(let base), .search(let query, 1)):
            let url = try PanSearch.request(query, base: base)
            let (data, final) = try await client.load(url, headers: ["User-Agent": "okhttp/4.12.0"])
            guard final.host == base.host, final.port == base.port, final.scheme == base.scheme else { return nil }
            return try PanSearch.page(data, keyword: query)
        case (.suggest(let request, let prefix, let suffix), .search(let query, 1)):
            guard let url = Self.suggestURL(request, keyword: query) else { return nil }
            let (data, base) = try await client.load(url)
            guard base.host == url.host, base.port == url.port, base.scheme == url.scheme else { return nil }
            result = try Self.suggestions(data, base: base, prefix: prefix, suffix: suffix)
        case (.directory(let profile), .search(let query, 1)):
            guard let url = profile.request(query) else { return nil }
            let (data, final) = try await client.load(url)
            guard final == url else { return nil }
            return profile.page(data)
        case (.cms(let base), .search), (.cms(let base), .detail):
            if case .detail(let id) = action, !Self.numericID(id) { return nil }
            let site = Site(key: "", name: "", api: base, type: 1)
            let (data, final) = try await client.load(Catalog.request(site, action))
            guard final.host == base.host, final.port == base.port, final.scheme == base.scheme else { return nil }
            var page = try Catalog.page(data, site: site)
            if case .search = action {
                guard page.movies.allSatisfy({ Self.numericID($0.id) }) else { return nil }
                for index in page.movies.indices { page.movies[index].lines.removeAll() }
            } else {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let rows = json["list"] as? [[String: Any]], rows.count == 1, let row = rows.first,
                    ["header", "headers", "vod_play_server", "vod_play_note", "parse", "jx"].allSatisfy({
                        row[$0] == nil || (row[$0] as? String) == ""
                    })
                else { return nil }
            }
            result = page
        case (.bili, .search), (.bili, .detail):
            let site = Site(key: "", name: "", api: VideoSource.bili.api, type: 3, source: .bili)
            if case .search(let query, 1) = action {
                result = try await client.recentSearch.bili.value(query) {
                    try await BiliSource.page(site, action, client: client)
                }
            } else {
                result = try await BiliSource.page(site, action, client: client)
            }
        default: return nil
        }
        guard !result.movies.isEmpty else { return nil }
        if case .detail(let id) = action {
            guard let movie = result.movies.first(where: { $0.id == id }), !movie.lines.isEmpty,
                movie.lines.allSatisfy({ !$0.episodes.isEmpty && $0.episodes.allSatisfy(canPlay) })
            else { return nil }
        }
        return result
    }
}
