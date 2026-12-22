import Foundation

enum WebVideo {
    static func page(_ site: Site, _ action: Catalog.Action, client: MediaClient) async throws -> Page {
        let rabbitSite = site.source == .rabbit
        let path: String
        switch action {
        case .home:
            path = rabbitSite ? "/list/mip-data?typeId=2&page=1&callback=callback" : "/"
        case .category("", let page) where rabbitSite:
            path = "/list/mip-data?typeId=2&page=\(page)&callback=callback"
        case .category(let id, let page):
            guard let type = Int(id), (1...4).contains(type), page > 0 else { throw MediaError("分类无效。") }
            path =
                rabbitSite
                ? "/list/mip-data?typeId=\(type)&page=\(page)&callback=callback"
                : "/list-\(type)\(page > 1 ? "-\(page)" : "").html"
        case .search(let keyword, let page):
            guard let term = keyword.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
                throw MediaError("搜索词无效。")
            }
            path =
                rabbitSite
                ? "/search?keyword=\(term)"
                : (page == 1 ? "/s----------.html?wd=\(term)" : "/s-\(term)---------\(page).html")
        case .detail(let id):
            guard let number = Int(id), number > 0 else { throw MediaError("影片编号无效。") }
            path = rabbitSite ? "/play/\(number)" : "/v/\(number).html"
        case .play:
            throw MediaError("请从影片详情选择剧集。")
        }
        guard let url = Catalog.webURL(path, relativeTo: site.api) else { throw MediaError("影片地址无效。") }
        let agent =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"
        let (data, base) = try await client.load(url, headers: ["User-Agent": agent])
        let text = String(decoding: data, as: UTF8.self)
        return try rabbitSite ? rabbit(text, action: action, base: base) : animation(text, action: action, base: base)
    }

    static func rabbit(_ text: String, action: Catalog.Action, base: URL) throws -> Page {
        let categories = [Category(id: "2", name: "儿歌"), Category(id: "3", name: "故事"), Category(id: "4", name: "国学")]
        var seen = Set<String>()
        switch action {
        case .detail(let id):
            guard let name = rows(#"<h1>([^<]+)</h1>"#, text).first?.first,
                let address = rows(#"<mip-search-video\b[^>]*\bvideo-src="([^"]+)""#, text).first?.first,
                let url = Catalog.webURL(address, relativeTo: base)
            else { throw MediaError("没有找到可播放的视频。") }
            let line = Line(name: "兔小贝", episodes: [Episode(name: "正片", value: url.absoluteString)])
            let video = Movie(id: id, name: name, poster: nil, remark: "", summary: "", lines: [line])
            return Page(movies: [video], categories: [], hasMore: false)
        case .search:
            let pattern =
                #"<a href="/play/(\d+)">\s*<mip-img src="([^"]+)"[^>]*>\s*</a></div>\s*<div class="text">\s*<a href="/play/\1">\s*<p class="title">([^<]+)"#
            let movies = rows(pattern, text).compactMap { row -> Movie? in
                guard seen.insert(row[0]).inserted else { return nil }
                return Movie(
                    id: row[0], name: row[2], poster: Catalog.webURL(row[1], relativeTo: base),
                    remark: "", summary: "", lines: [])
            }
            return Page(movies: movies, categories: [], hasMore: false)
        default:
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("callback("), value.hasSuffix(");"),
                let root = try? JSONSerialization.jsonObject(with: Data(value.dropFirst(9).dropLast(2).utf8))
                    as? [String: Any],
                let data = root["data"] as? [String: Any], let items = data["items"] as? [[String: Any]]
            else { throw MediaError("兔小贝没有返回影片列表。") }
            let movies = items.compactMap { row -> Movie? in
                guard let number = row["video_id"] as? Int, number > 0, seen.insert(String(number)).inserted,
                    let name = row["name"] as? String, !name.isEmpty
                else { return nil }
                return Movie(
                    id: String(number), name: name, poster: Catalog.webURL(row["image"] as? String ?? ""),
                    remark: row["duration_string"] as? String ?? "", summary: "", lines: [])
            }
            return Page(movies: movies, categories: categories, hasMore: items.count >= 30 && !movies.isEmpty)
        }
    }

    static func animation(_ text: String, action: Catalog.Action, base: URL) throws -> Page {
        let invalid = MediaError("动漫巴士没有返回可用的影片信息。")
        var seen = Set<String>()
        if case .detail(let id) = action {
            guard let name = rows(#"<h1[^>]*>\s*<a[^>]*>([^<]+)</a>"#, text).first?.first else { throw invalid }
            let poster = rows(#"property="og:image"\s+content="([^"]+)""#, text).first?.first
            let summary = rows(#"剧情：([^<]+)</p>"#, text).first?.first ?? ""
            var groups = [Int: [(Int, Episode)]]()
            for row in rows(#"<a href="(/p/(\d+)-(\d+)-(\d+)\.html)"[^>]*>([^<]+)</a>"#, text) {
                guard row[1] == id, let line = Int(row[2]), let order = Int(row[3]), seen.insert(row[0]).inserted,
                    let url = Catalog.webURL(row[0], relativeTo: base)
                else { continue }
                groups[line, default: []].append(
                    (order, Episode(name: row[4], value: url.absoluteString, webPage: url)))
            }
            let lines = groups.keys.sorted().map { key in
                Line(name: "线路 \(key)", episodes: (groups[key] ?? []).sorted { $0.0 < $1.0 }.map(\.1))
            }
            guard !lines.isEmpty else { throw invalid }
            let movie = Movie(
                id: id, name: name, poster: poster.flatMap { Catalog.webURL($0, relativeTo: base) },
                remark: "", summary: summary, lines: lines)
            return Page(movies: [movie], categories: [], hasMore: false)
        }

        let categories = rows(#"<a href="/list-(\d+)\.html"[^>]*>([^<]+)</a>"#, text).compactMap { row -> Category? in
            guard seen.insert(row[0]).inserted else { return nil }
            return Category(id: row[0], name: row[1])
        }
        seen.removeAll()
        let pattern =
            #"<a href="/v/(\d+)\.html"[^>]*data-bg="([^"]*)"[^>]*>[^<]*</a>\s*<a class="title"[^>]*>([^<]+)</a>\s*<span class="desc">([^<]*)</span>"#
        let movies = rows(pattern, text).compactMap { row -> Movie? in
            guard seen.insert(row[0]).inserted else { return nil }
            return Movie(
                id: row[0], name: row[2], poster: Catalog.webURL(row[1], relativeTo: base),
                remark: row[3], summary: "", lines: [])
        }
        guard !movies.isEmpty || !categories.isEmpty else { throw invalid }
        let next = rows(#"<a href="(/[^"]+)">下一页</a>"#, text).first?.first
        let number: Int
        switch action {
        case .category(_, let page), .search(_, let page): number = page
        default: number = 1
        }
        return Page(
            movies: movies, categories: categories,
            hasMore: number < Int.max && next?.hasSuffix("-\(number + 1).html") == true)
    }

    private static func rows(_ pattern: String, _ text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let input = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: input.length)).map { match in
            (1..<match.numberOfRanges).map { index in
                input.substring(with: match.range(at: index)).trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&quot;", with: "\"")
                    .replacingOccurrences(of: "&#39;", with: "'")
            }
        }
    }
}
