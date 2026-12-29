import Foundation

// A spider's public catalog may be searched directly once it has demonstrated its exact
// detail ID format. Keep only that origin and format, never a keyword, cookie or movie ID.
struct PublicCatalogSearch: Equatable, Sendable {
    private enum Layout: Equatable, Sendable {
        case grid, cards, modules, animation

        func accepts(_ path: String) -> Bool {
            let prefix: String
            switch self {
            case .modules: prefix = "/index.php/vod/detail/id/"
            case .animation: prefix = "/v/"
            case .grid, .cards: prefix = "/voddetail/"
            }
            let suffix = self == .cards ? "/" : ".html"
            guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return false }
            let id = path.dropFirst(prefix.count).dropLast(suffix.count)
            return (1...18).contains(id.utf8.count) && id.first != "0" && id.utf8.allSatisfy { (48...57).contains($0) }
        }
    }

    private let base: URL
    private let layout: Layout

    init?(api: String, key: String, origin: URL, declared: [String]?, movies: [Movie]) {
        let style: Layout
        if FeedPreset.fan.matches(origin), declared == nil {
            switch (api, key) {
            case ("csp_WoGGGuard", "玩偶"): style = .modules
            case ("csp_Dm84Guard", "Dm84"): style = .animation
            default: return nil
            }
        } else if FeedPreset.wang.matches(origin), declared == nil {
            switch (api, key) {
            case ("csp_AiNewWoggGuard", "玩偶"): style = .modules
            case ("csp_AiNewPianKuGuard", "AiNewPianKu"): style = .grid
            case ("csp_AiNewWoNiu4KGuard", "蜗牛"): style = .cards
            case ("csp_AiNewDuoDuoGuard", "AiNewDuoDuo"): style = .modules
            default: return nil
            }
        } else if FeedPreset.fish.matches(origin), declared != nil {
            switch (api, key) {
            case ("csp_WoNiu", "WoNiu"): style = .cards
            case ("csp_FishCloud", "FishDuoduo"), ("csp_Wogg", "Wogg"): style = .modules
            default: return nil
            }
        } else {
            return nil
        }

        guard (2...200).contains(movies.count), let first = movies.first,
            let url = Catalog.webURL(first.id), url.scheme == "https", url.port == nil,
            let host = url.host, host.contains("."), host.utf8.count <= 253, !host.hasSuffix("."),
            host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
            let top = host.split(separator: ".").last, top.count >= 2, top.allSatisfy({ $0.isASCII && $0.isLetter }),
            !["local", "localhost", "lan", "internal"].contains(top.lowercased()),
            let root = Catalog.webURL("https://" + host)
        else { return nil }
        let prefix = root.absoluteString
        if style == .animation && host != VideoSource.dm84.api.host { return nil }
        if let declared, !declared.contains(prefix), !declared.contains(prefix + "/") { return nil }
        guard movies.contains(where: { $0.id != first.id }),
            movies.allSatisfy({ movie in
                movie.action == nil && movie.folder != true && movie.lines.isEmpty
                    && movie.posterHeaders?.isEmpty != false && movie.id.hasPrefix(prefix)
                    && style.accepts(String(movie.id.dropFirst(prefix.count)))
            })
        else { return nil }
        base = root
        layout = style
    }

    func request(_ query: String) -> URL? {
        guard !query.isEmpty, let term = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            return nil
        }
        let path: String
        switch layout {
        case .modules: path = "/index.php/vod/search/page/1/wd/\(term).html"
        case .animation: path = "/s----------.html?wd=\(term)"
        case .grid, .cards: path = "/vodsearch/-------------.html?wd=\(term)"
        }
        return Catalog.webURL(path, relativeTo: base)
    }

    func page(_ data: Data) -> Page? {
        guard data.count <= 1_048_576, let html = String(data: data, encoding: .utf8),
            !html.contains("Just a moment..."), !html.contains("cf-chl-"), !html.contains("type=\"password\""),
            !html.contains("验证码")
        else { return nil }
        let marker: String
        switch layout {
        case .animation:
            guard html.contains("搜索结果 - 动漫巴士</title>"),
                var result = try? WebVideo.animation(html, action: .search("", 1), base: base),
                (1...200).contains(result.movies.count)
            else { return nil }
            for index in result.movies.indices {
                let path = "/v/\(result.movies[index].id).html"
                guard layout.accepts(path) else { return nil }
                result.movies[index].id = base.absoluteString + path
            }
            return result
        case .grid: marker = #"<div class="vod-item">"#
        case .cards: marker = #"<a href="/voddetail/"#
        case .modules: marker = #"<div class="module-search-item">"#
        }
        guard html.contains("<title>搜索") else { return nil }
        let cards = html.components(separatedBy: marker).dropFirst()
        guard (1...200).contains(cards.count) else { return nil }
        var seen = Set<String>()
        var movies = [Movie]()
        for card in cards {
            let block = marker + String(card.prefix(3000))
            func field(_ start: String, until end: String = "\"") -> String? {
                guard let begin = block.range(of: start)?.upperBound,
                    let stop = block[begin...].range(of: end)?.lowerBound
                else { return nil }
                return block[begin..<stop].trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&quot;", with: "\"")
                    .replacingOccurrences(of: "&#39;", with: "'")
            }
            let anchor: String
            let remark: String?
            switch layout {
            case .grid:
                anchor = #"<a href=""#
                remark = field(#"<span class="remarks">"#, until: "<")
            case .cards:
                guard block.contains(#"class="video-card""#) else { return nil }
                anchor = #"<a href=""#
                remark = field(#"<div class="video-episode">"#, until: "<")
            case .modules:
                anchor = #"<a class="video-serial" href=""#
                remark = field(anchor, until: "</a>")?.components(separatedBy: ">").dropFirst().first
            case .animation: return nil
            }
            let title = layout == .cards ? #"" class="video-card" title=""# : #"" title=""#
            guard let path = field(anchor), layout.accepts(path),
                let name = field(anchor + path + title),
                !name.isEmpty, name.utf8.count <= 1024, !name.contains("<"),
                let detail = Catalog.webURL(path, relativeTo: base)
            else { return nil }
            guard seen.insert(path).inserted else { continue }
            let image = field(layout == .modules ? #"data-src=""# : #"<img src=""#)
            let poster = image.flatMap { Catalog.webURL($0, relativeTo: base) }
            movies.append(
                Movie(
                    id: detail.absoluteString, name: name, poster: poster, remark: remark ?? "", summary: "", lines: [])
            )
        }
        return Page(movies: movies, categories: [], hasMore: html.contains("下一页</a>"))
    }
}
