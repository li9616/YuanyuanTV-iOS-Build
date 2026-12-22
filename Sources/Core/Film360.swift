import Foundation

enum Film360 {
    private typealias Object = [String: Any]
    private static let categories = [
        Category(id: "1", name: "电影"), Category(id: "2", name: "电视剧"),
        Category(id: "3", name: "综艺"), Category(id: "4", name: "动漫"),
    ]

    static func page(_ site: Site, _ action: Catalog.Action, client: MediaClient) async throws -> Page {
        let api = site.api
        switch action {
        case .home:
            let result = try await fetch(api, "v1/rank", ["cat": "1", "size": "10"], client)
            return Page(movies: movies(result["data"], api), categories: categories, hasMore: false)
        case let .category(cat, page):
            guard categories.contains(where: { $0.id == cat }), page > 0 else { throw MediaError("无效的影视分类。") }
            let query = ["catid": cat, "rank": "rankhot", "size": "20", "pageno": String(page)]
            let result = try await fetch(api, "v1/filter/list", query, client)
            guard let data = result["data"] as? Object else { throw MediaError("360 影视未返回分类数据。") }
            let items = movies(data["movies"], api, category: cat)
            let total = Int(string(data["total"])) ?? 0
            let hasMore = !items.isEmpty && total > 0 && (page - 1) < (total - 1) / 20
            return Page(movies: items, categories: categories, hasMore: hasMore)
        case let .search(keyword, page):
            guard page == 1 else { return Page(movies: [], categories: [], hasMore: false) }
            let search = URL(string: "https://api.so.360kan.com/")!
            let result = try await fetch(search, "index", ["kw": keyword], client)
            let data = result["data"] as? Object
            let section = data?["longData"] as? Object
            return Page(movies: movies(section?["rows"], api), categories: [], hasMore: false)
        case let .detail(id):
            let parts = id.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, categories.contains(where: { $0.id == parts[0] }) else {
                throw MediaError("无法识别这部影片，请重新搜索。")
            }
            let cat = String(parts[0])
            let query = ["cat": cat, "id": String(parts[1])]
            let result = try await fetch(api, "v1/detail", query, client)
            guard let data = result["data"] as? Object, !string(data["title"]).isEmpty else {
                throw MediaError("360 影视未返回影片详情。")
            }
            var movie = movie(data, id: id, api: api)
            movie.lines = try await lines(data, query: query, api: api, client: client)
            return Page(movies: [movie], categories: [], hasMore: false)
        case .play:
            throw MediaError("请从影片详情中选择播放线路。")
        }
    }

    private static func fetch(_ api: URL, _ path: String, _ params: [String: String], _ client: MediaClient)
        async throws -> Object
    {
        var parts = URLComponents(url: api.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        parts?.queryItems = params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let encoded = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = encoded
        guard let url = parts?.url else { throw MediaError("无法创建 360 影视请求。") }
        let (payload, _) = try await client.load(url, headers: ["Referer": "https://www.360kan.com/"])
        guard let result = try? JSONSerialization.jsonObject(with: payload) as? Object,
            string(result["errno"] ?? result["code"]) == "0"
        else { throw MediaError("360 影视暂时无法提供此内容，请稍后再试。") }
        return result
    }

    private static func string(_ value: Any?) -> String {
        if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (value as? NSNumber)?.stringValue ?? ""
    }

    private static func movies(_ raw: Any?, _ api: URL, category: String? = nil) -> [Movie] {
        var seen = Set<String>()
        return (raw as? [Any] ?? []).compactMap { row in
            guard let item = row as? Object else { return nil }
            let cat = category ?? string(item["cat_id"] ?? item["cat"])
            let key = string(item["ent_id"] ?? item["en_id"] ?? item["id"])
            let id = cat + ":" + key
            guard categories.contains(where: { $0.id == cat }), !key.isEmpty else { return nil }
            let value = movie(item, id: id, api: api)
            return !value.name.isEmpty && seen.insert(id).inserted ? value : nil
        }
    }

    private static func movie(_ data: Object, id: String, api: URL) -> Movie {
        let title = string(data["titleTxt"] ?? data["title"]).replacingOccurrences(
            of: "<[^>]*>", with: "", options: .regularExpression)
        let poster = Catalog.webURL(string(data["cdncover"] ?? data["cover"]), relativeTo: api)
        let label = (data["coverInfo"] as? Object)?["txt"] ?? data["upinfo"]
        var remark = string(label)
        if Int(remark) != nil { remark = "更新至 \(remark) 集" }
        if remark.isEmpty { remark = String(string(data["pubdate"] ?? data["year"]).prefix(4)) }
        return Movie(
            id: id, name: title, poster: poster, remark: remark,
            summary: string(data["description"] ?? data["comment"]), lines: [])
    }

    private static func lines(_ data: Object, query: [String: String], api: URL, client: MediaClient)
        async throws -> [Line]
    {
        let links = data["playlinks"] as? Object ?? [:]
        let details = data["playlinksdetail"] as? Object ?? [:]
        let counts = data["allupinfo"] as? Object ?? [:]
        let episodes = data["allepidetail"] as? Object ?? [:]
        let names = [
            "qiyi": "爱奇艺", "youku": "优酷", "qq": "腾讯视频", "imgo": "芒果 TV", "leshi": "乐视",
            "bilibili1": "哔哩哔哩", "cntv": "央视网", "sohu": "搜狐视频", "xigua": "西瓜视频",
        ]
        var providers = data["playlink_sites"] as? [String] ?? []
        var seenProviders = Set<String>()
        providers = providers.filter { !$0.isEmpty && seenProviders.insert($0).inserted }
        let available = Set(links.keys).union(details.keys).union(episodes.keys)
        providers += available.subtracting(providers).sorted()
        var lines: [Line] = []
        for (index, provider) in providers.enumerated() {
            try Task.checkCancellation()
            let fallback = index == 0 ? data["defaultepisode"] : nil
            var entries = (episodes[provider] ?? fallback) as? [Object] ?? []
            let count = Int(string(counts[provider])) ?? 0
            if ["2", "4"].contains(query["cat"]), count > max(entries.count, 1) {
                // shortcut: limit long series to ten 200-item requests until the picker supports lazy loading.
                var full: [Object] = []
                for start in stride(from: 1, through: min(count, 2000), by: 200) {
                    let range = ["site": provider, "start": String(start), "end": String(min(count, start + 199))]
                    let args = query.merging(range) { _, value in value }
                    let result = try? await fetch(api, "v1/detail", args, client)
                    try Task.checkCancellation()
                    guard let data = result?["data"] as? Object, let items = data["allepidetail"] as? Object,
                        let page = items[provider] as? [Object], !page.isEmpty
                    else { break }
                    full += page
                    if page.count < 200 { break }
                }
                if !full.isEmpty {
                    let fetched = Set(full.map { string($0["url"]) })
                    entries = full + entries.filter { !fetched.contains(string($0["url"])) }
                }
            }
            let detail = details[provider] as? Object
            if entries.isEmpty, let link = links[provider] as? String ?? detail?["default_url"] as? String {
                entries = [["url": link, "name": "正片"]]
            }
            var seen = Set<URL>()
            let items = entries.compactMap { row -> Episode? in
                let value = string(row["url"])
                guard let url = Catalog.webURL(value.hasPrefix("//") ? "https:" + value : value),
                    seen.insert(url).inserted
                else { return nil }
                let number = string(row["playlink_num"])
                let title = string(row["name"] ?? row["period"])
                let name = title.isEmpty ? (number.isEmpty ? "正片" : "第 \(number) 集") : title
                let direct = ["mp4", "m4v", "mov", "m3u8"].contains(url.pathExtension.lowercased())
                return Episode(name: name, value: url.absoluteString, webPage: direct ? nil : url)
            }
            if !items.isEmpty { lines.append(Line(name: names[provider] ?? provider, episodes: items)) }
        }
        return lines
    }
}
