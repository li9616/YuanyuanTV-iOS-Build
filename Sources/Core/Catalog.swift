import Foundation

#if canImport(TVCore)
    import TVCore
#endif

#if canImport(FoundationXML)
    import FoundationXML
#endif

struct Site: Codable, Hashable, Sendable {
    enum Plugin: String, Codable, Sendable {
        case jar, javascript, python, catPawOpen

        var name: String {
            switch self {
            case .jar: return "JAR"
            case .javascript: return "JavaScript"
            case .python: return "Python"
            case .catPawOpen: return "猫源 · Node.js"
            }
        }
    }
    var key: String
    var name: String
    var api: URL
    var type: Int
    var ext: String = ""
    var source: VideoSource?
    var plugin: Plugin?
    var pluginMD5: String?
    var searchable: Bool?
    var indexOnly: Bool?
    var push: Bool?
    var publicCharts: Bool?
}

struct Movie: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var poster: URL?
    var remark: String
    var summary: String
    var lines: [Line]
    var folder: Bool?
    var action: String?
    var posterHeaders: [String: String]?
}

struct Line: Codable, Hashable, Sendable {
    var name: String
    var episodes: [Episode]
}

struct Episode: Codable, Hashable, Sendable {
    var name: String
    var value: String
    var webPage: URL?
    var pluginID: String?
    var videoID: String?
    var flag: String?
    var headers: [String: String]?
    var gatewayRevision: UUID?
}

struct Category: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var filters: [Filter]?

    struct Filter: Codable, Hashable, Sendable {
        struct Choice: Codable, Hashable, Sendable {
            let value: String
            let name: String
        }
        let key: String
        let name: String
        let initial: String
        let options: [Choice]
    }
}

struct Subscription: Codable, Hashable, Sendable {
    struct Playlist: Codable, Hashable, Sendable {
        let name: String
        let url: URL
        var userAgent: String?
    }

    struct Plugins: Codable, Hashable, Sendable {
        let origin: URL
        let data: Data
    }

    var sites: [Site] = []
    var playlists: [Playlist] = []
    var channels: [Movie] = []
    var skipped = 0
    var plugins: Plugins?
}

struct Page: Codable, Hashable, Sendable {
    func liveIndex(for saved: Movie) -> Int? {
        if let exact = movies.firstIndex(where: { $0.id == saved.id }) { return exact }
        // Signed channel URLs rotate. Only reopen an unambiguous match in the same group.
        let matches = movies.indices.filter { movies[$0].name == saved.name && movies[$0].remark == saved.remark }
        return matches.count == 1 ? matches.first : nil
    }

    func liveChannels(group: String, query: String) -> [Movie] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if group.isEmpty && term.isEmpty { return movies }
        return movies.filter {
            (group.isEmpty || $0.remark == group) && (term.isEmpty || $0.name.localizedCaseInsensitiveContains(term))
        }
    }

    var movies: [Movie]
    var categories: [Category]
    var hasMore: Bool
}

private struct CatalogError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private typealias Object = [String: Any]

private func string(_ value: Any?) -> String {
    if let value = value as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
    return (value as? NSNumber)?.stringValue ?? ""
}

private func requiresHeaders(_ object: Object) -> Bool {
    ["header", "headers"].contains { key in
        switch object[key] {
        case nil, is NSNull: return false
        case let headers as Object: return !headers.isEmpty
        case let headers as [Any]: return !headers.isEmpty
        default: return !["", "{}", "[]"].contains(string(object[key]))
        }
    }
}

enum Catalog {
    enum Action: Sendable {
        case home
        case category(String, Int)
        case search(String, Int)
        case detail(String)
        case play(String, String)
    }

    static func webURL(_ text: String, relativeTo base: URL? = nil) -> URL? {
        let value = string(text)
        guard !value.isEmpty, !value.contains("\\"),
            value.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }
        // iOS 16 requires escaped spaces and non-ASCII paths. Preserve existing signatures.
        let address =
            URL(string: value, relativeTo: base)
            ?? value.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed.union(CharacterSet(charactersIn: "%#[]"))
            )
            .flatMap { URL(string: $0, relativeTo: base) }
        guard let url = address?.absoluteURL,
            let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let host = url.host, !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
            url.user == nil, url.password == nil
        else { return nil }
        return url
    }

    static func subscription(_ payload: Data, base: URL) throws -> Subscription {
        guard payload.count <= MediaClient.limit else { throw CatalogError("订阅文件不能超过 8 MB。") }
        let data = try SubscriptionDecoder.decode(payload)
        let input = String(decoding: data, as: UTF8.self)
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if text.hasPrefix("{") || text.hasPrefix("<") {
            let object = try? JSONSerialization.jsonObject(with: data) as? Object
            if let object, object["sites"] is [Any] || object["lives"] is [Any] {
                var result = Subscription()
                var keys = Set<String>()
                let spider = string(object["spider"])
                for item in object["sites"] as? [Any] ?? [] {
                    guard let site = site(from: item, base: base, spider: spider), keys.insert(site.key).inserted else {
                        result.skipped += 1
                        continue
                    }
                    result.sites.append(site)
                }
                if result.sites.contains(where: { $0.plugin != nil }) {
                    // TVCore needs the original JSON types, extension fields and archive checksums.
                    result.plugins = .init(origin: base, data: data)
                }
                var addresses = Set<URL>()
                for raw in object["lives"] as? [Any] ?? [] {
                    guard let item = raw as? Object, !requiresHeaders(item),
                        ["", "0"].contains(string(item["type"])),
                        let url = webURL(string(item["url"]), relativeTo: base),
                        addresses.insert(url).inserted
                    else {
                        result.skipped += 1
                        continue
                    }
                    let name = string(item["name"])
                    let ua = string(item["ua"])
                    result.playlists.append(
                        .init(
                            name: name.isEmpty ? url.host ?? "直播" : name, url: url,
                            userAgent: ua.isEmpty || ua.rangeOfCharacter(from: .controlCharacters) != nil ? nil : ua))
                }
                return result
            }
            guard let url = webURL(base.absoluteString), let host = url.host else {
                throw CatalogError("远程点播接口需要 HTTP 或 HTTPS 地址。")
            }
            let direct = Site(key: url.absoluteString, name: host, api: url, type: text.hasPrefix("<") ? 0 : 1)
            _ = try page(data, site: direct)
            return Subscription(sites: [direct])
        }
        return try playlist(text, base: base)
    }

    private static func site(from value: Any, base: URL, spider: String) -> Site? {
        guard let item = value as? Object, let type = Int(string(item["type"])) else { return nil }
        let key = string(item["key"])
        let name = string(item["name"])
        let address = string(item["api"])
        let searchable = string(item["searchable"]) != "0"
        let indexOnly = string(item["indexs"]) == "1"
        if type == 3 {
            guard !address.isEmpty else { return nil }
            let path = address.lowercased().components(separatedBy: "?")[0]
            let js = path.hasSuffix(".js") || path.hasSuffix(".mjs")
            let script: String
            let kind: Site.Plugin?
            if let route = item["catPawOpen"] {
                guard let value = route as? String, validCatPawRoute(value) else { return nil }
                script = address
                kind = .catPawOpen
            } else if js {
                script = address
                kind = .javascript
            } else if path.hasSuffix(".py") || address.hasPrefix("py_") {
                script = address.hasPrefix("py_") ? string(item["ext"]) : address
                guard let url = webURL(script, relativeTo: base), url.pathExtension.lowercased() == "py" else {
                    return nil
                }
                kind = .python
            } else {
                script = ""
                kind = nil
            }
            let jar = string(item["jar"])
            let fields = (jar.isEmpty ? spider : jar).components(separatedBy: ";md5;")
            let archive = fields[0]
            let checksum = fields.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let md5 = checksum.flatMap { value in
                value.count == 32 && value.allSatisfy({ $0.isASCII && $0.isHexDigit }) ? value : nil
            }
            // These two Fish stations publish their catalog and playback pages without a Java host.
            let native =
                jar.isEmpty && (path == "csp_kan360" || path == "csp_tuxiaobei")
                && FeedPreset.fish.matches(base) && !requiresHeaders(item) && string(item["playUrl"]).isEmpty
            if kind != nil
                || (!native && !archive.isEmpty && !path.contains(".py")
                    && !path.hasSuffix(".yxjs") && !path.hasSuffix(".yxpy"))
            {
                guard !key.isEmpty, let url = webURL(kind == nil ? archive : script, relativeTo: base)
                else { return nil }
                let charts =
                    indexOnly && jar.isEmpty && !requiresHeaders(item)
                    && ((key == "点我切源" && path == "csp_doudouguard" && FeedPreset.fan.matches(base))
                        || (key == "Douban" && path == "csp_piandan" && FeedPreset.fish.matches(base))
                        || (key == "Douban" && path == "csp_newdoubanguard" && FeedPreset.wang.matches(base)))
                return Site(
                    key: key, name: name.isEmpty ? key : name, api: url, type: type,
                    plugin: kind ?? .jar, pluginMD5: kind == nil ? md5 : nil, searchable: searchable,
                    indexOnly: indexOnly, push: key == "push_agent" || path.hasPrefix("csp_push"),
                    publicCharts: charts ? true : nil)
            }
            guard !requiresHeaders(item), string(item["playUrl"]).isEmpty else { return nil }
            guard let source = VideoSource(plugin: address) else { return nil }
            let raw = (item["ext"] as? Object)?["json"] ?? item["ext"]
            let ext = source == .bili ? webURL(string(raw), relativeTo: base)?.absoluteString ?? "" : ""
            return Site(
                key: key.isEmpty ? address : key, name: name.isEmpty ? source.title : name,
                api: source.api, type: type, ext: ext, source: source, searchable: searchable, indexOnly: indexOnly)
        }
        guard !requiresHeaders(item), string(item["playUrl"]).isEmpty,
            [0, 1, 4].contains(type), let api = webURL(address, relativeTo: base)
        else { return nil }
        var ext = string(item["ext"])
        if let raw = item["ext"], JSONSerialization.isValidJSONObject(raw),
            let encoded = try? JSONSerialization.data(
                withJSONObject: raw, options: [.sortedKeys, .withoutEscapingSlashes])
        {
            ext = String(decoding: encoded, as: UTF8.self)
        }
        return Site(
            key: key.isEmpty ? api.absoluteString : key, name: name.isEmpty ? api.host ?? key : name,
            api: api, type: type, ext: ext, searchable: searchable, indexOnly: indexOnly)
    }

    private static func validCatPawRoute(_ route: String) -> Bool {
        guard route.hasPrefix("/spider/"), let path = route.removingPercentEncoding,
            !path.contains("\\"), !path.contains("?"), !path.contains("#"),
            path.rangeOfCharacter(from: .controlCharacters) == nil
        else { return false }
        let segments = path.split(separator: "/")
        return segments.count >= 3 && !segments.contains(".") && !segments.contains("..")
    }

    static func request(_ site: Site, _ action: Action) throws -> URL {
        guard [0, 1, 4].contains(site.type), let api = webURL(site.api.absoluteString),
            var parts = URLComponents(url: api, resolvingAgainstBaseURL: false)
        else {
            throw CatalogError("暂不支持这个站点。")
        }
        let ac = site.type == 0 ? "videolist" : "detail"
        var params: [(String, String)]
        switch action {
        case .home:
            guard site.type == 4 else { return api }
            params = [("filter", "true")]
        case .category(let id, let page):
            params = [("ac", ac), ("t", id), ("pg", String(page))]
            if site.type == 4 { params.append(("ext", Data("{}".utf8).base64EncodedString())) }
        case .search(let keyword, let page):
            params = [("wd", keyword), ("quick", "false")]
            if page > 1 { params.append(("pg", String(page))) }
            if site.ext.isEmpty { params.append(("extend", "")) }
        case .detail(let id):
            params = [("ac", ac), ("ids", id)]
        case .play(let flag, let id):
            params = [("play", id), ("flag", flag)]
        }
        if !site.ext.isEmpty { params.append(("extend", site.ext)) }

        // Keep the original escaping and order of signed query parameters.
        let names = Set(params.map { $0.0 })
        var fields = (parts.percentEncodedQuery ?? "").split(separator: "&").filter { field in
            let key = String(field.prefix { $0 != "=" })
            return !names.contains(key.removingPercentEncoding ?? key)
        }.map(String.init)
        parts.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
        if let encoded = parts.percentEncodedQuery { fields.append(encoded.replacingOccurrences(of: "+", with: "%2B")) }
        parts.percentEncodedQuery = fields.joined(separator: "&")
        guard let url = parts.url else { throw CatalogError("无法生成站点请求地址。") }
        return url
    }

    static func stream(_ data: Data, site: Site) throws -> URL {
        guard let result = try? JSONSerialization.jsonObject(with: data) as? Object else {
            throw CatalogError("播放接口没有返回有效的 JSON。")
        }
        guard ["", "0"].contains(string(result["parse"])), ["", "0"].contains(string(result["jx"])) else {
            throw CatalogError("这条线路需要额外的网页解析，请切换线路。")
        }
        guard !requiresHeaders(result) else {
            throw CatalogError("这条线路要求自定义请求头，请切换线路。")
        }
        guard let url = webURL(string(result["url"]), relativeTo: site.api) else {
            throw CatalogError("播放接口没有返回可用的媒体地址。")
        }
        return url
    }

    static func page(_ data: Data, site: Site) throws -> Page {
        let object: Object
        if site.type == 0 {
            object = try XMLPage.read(data)
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? Object,
            json["class"] is [Any] || json["list"] is [Any]
        {
            object = json
        } else {
            throw CatalogError("没有找到影片或分类列表，请检查接口地址。")
        }
        var ids = Set<String>()
        let categories = (object["class"] as? [Any] ?? []).compactMap { raw -> Category? in
            guard let item = raw as? Object else { return nil }
            let id = string(item["type_id"])
            let name = string(item["type_name"])
            guard !id.isEmpty, !name.isEmpty, ids.insert(id).inserted else { return nil }
            return Category(id: id, name: name)
        }
        ids.removeAll()
        let movies = (object["list"] as? [Any] ?? []).compactMap { raw -> Movie? in
            guard let item = raw as? Object else { return nil }
            let id = string(item["vod_id"])
            let name = string(item["vod_name"])
            guard !id.isEmpty, !name.isEmpty, ids.insert(id).inserted else { return nil }
            let flags = string(item["vod_play_from"]).components(separatedBy: "$$$")
            let urls = string(item["vod_play_url"]).components(separatedBy: "$$$")
            let lines = urls.enumerated().compactMap { index, value -> Line? in
                let episodes = Self.episodes(value, site: site)
                guard !episodes.isEmpty else { return nil }
                let flag = flags.indices.contains(index) ? string(flags[index]) : ""
                return Line(name: flag.isEmpty ? "线路 \(index + 1)" : flag, episodes: episodes)
            }
            let summary = string(item["vod_content"])
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let address = string(item["vod_pic"])
            #if canImport(TVCore)
                let artwork = address.isEmpty ? nil : PosterResource(address: address, origin: site.api)
                let poster = artwork?.url
                let headers = artwork?.headers
            #else
                let poster = webURL(address, relativeTo: site.api)
                let headers: [String: String]? = nil
            #endif
            return Movie(
                id: id, name: name, poster: poster, remark: string(item["vod_remarks"]),
                summary: summary, lines: lines, posterHeaders: headers)
        }
        let page = Int(string(object["page"])) ?? 1
        let pageCount = Int(string(object["pagecount"])) ?? 1
        return Page(movies: movies, categories: categories, hasMore: !movies.isEmpty && page < pageCount)
    }

    private static func episodes(_ text: String, site: Site) -> [Episode] {
        var depth = 0
        let entries = text.split { char in
            if "[(（【《".contains(char) { depth += 1 }
            if "])）】》".contains(char), depth > 0 { depth -= 1 }
            return char == "#" && depth == 0
        }
        var seen = Set<Episode>()
        return entries.enumerated().compactMap { index, entry -> Episode? in
            let prefix = entry.prefix(8).lowercased()
            let isURL = prefix.hasPrefix("https://") || prefix.hasPrefix("http://") || prefix.hasPrefix("//")
            let pair = entry.split(separator: "$", maxSplits: isURL ? 0 : 1, omittingEmptySubsequences: false)
            let title = pair.count > 1 ? string(String(pair[0])) : ""
            let raw = string(String(pair.last ?? ""))
            guard !raw.isEmpty else { return nil }
            let value: String
            if site.type == 4 {
                value = raw
            } else if let url = webURL(raw, relativeTo: site.api) {
                value = url.absoluteString
            } else {
                return nil
            }
            let episode = Episode(name: title.isEmpty ? String(format: "%02d", index + 1) : title, value: value)
            return seen.insert(episode).inserted ? episode : nil
        }
    }

    private static func playlist(_ text: String, base: URL) throws -> Subscription {
        let rows = text.split(whereSeparator: \.isNewline).map { string(String($0)) }
        let m3u = rows.first?.hasPrefix("#EXTM3U") == true || rows.first?.hasPrefix("#EXTINF:") == true
        var result = Subscription()
        var seen = Set<String>()
        var group = ""
        var title = ""
        var poster: URL?

        func append(_ name: String, _ addresses: [URL]) {
            guard !name.isEmpty, let first = addresses.first, seen.insert(first.absoluteString).inserted else {
                result.skipped += 1
                return
            }
            let lines = addresses.enumerated().map { index, url in
                Line(name: "线路 \(index + 1)", episodes: [Episode(name: name, value: url.absoluteString)])
            }
            result.channels.append(
                Movie(
                    id: first.absoluteString, name: name, poster: poster,
                    remark: group, summary: "", lines: lines))
        }
        if m3u, rows.contains(where: { $0.hasPrefix("#EXT-X-") }) {
            guard let url = webURL(base.absoluteString) else {
                throw CatalogError("请使用远程 HLS 播放地址。")
            }
            append(url.lastPathComponent.isEmpty ? url.host ?? "直播" : url.lastPathComponent, [url])
            return result
        }
        for row in rows where !row.isEmpty {
            if m3u {
                if row.hasPrefix("#EXTINF:") {
                    func attribute(_ key: String) -> String {
                        guard let start = row.range(of: key + "=\"")?.upperBound else { return "" }
                        return String(row[start...].prefix { $0 != "\"" })
                    }
                    title = string(row.firstIndex(of: ",").map { String(row[row.index(after: $0)...]) })
                    if title.isEmpty { title = attribute("tvg-name") }
                    group = attribute("group-title")
                    poster = webURL(attribute("tvg-logo"), relativeTo: base)
                } else if !row.hasPrefix("#") {
                    let url = webURL(row, relativeTo: base)
                    append(title.isEmpty ? url?.lastPathComponent ?? "" : title, [url].compactMap { $0 })
                    title = ""
                    poster = nil
                    group = ""
                }
            } else if !row.hasPrefix("#"), let comma = row.firstIndex(of: ",") {
                let name = string(String(row[..<comma]))
                let value = string(String(row[row.index(after: comma)...]))
                if value.lowercased() == "#genre#" {
                    group = name
                } else {
                    append(name, value.components(separatedBy: "#").compactMap { webURL($0) })
                }
            }
        }
        guard !result.channels.isEmpty else {
            throw CatalogError("未识别到可用的订阅或频道，请检查链接和文件内容。")
        }
        return result
    }
}

private final class XMLPage: NSObject, XMLParserDelegate {
    private var object: Object = [:]
    private var categories: [Object] = []
    private var videos: [Object] = []
    private var video: Object = [:]
    private var flags: [String] = []
    private var urls: [String] = []
    private var content = ""
    private var typeID = ""
    private var hasList = false

    static func read(_ data: Data) throws -> Object {
        let error = CatalogError("无法读取 XML 点播列表。")
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("\0"),
            !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY")
        else { throw error }
        let parser = XMLParser(data: data)
        let result = XMLPage()
        parser.delegate = result
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), parser.parserError == nil, result.hasList else { throw error }
        result.object["class"] = result.categories
        result.object["list"] = result.videos
        return result.object
    }

    func parser(
        _ parser: XMLParser, didStartElement tag: String, namespaceURI: String?,
        qualifiedName: String?, attributes attrs: [String: String]
    ) {
        content = ""
        switch tag {
        case "list":
            hasList = true
            object["page"] = attrs["page"]
            object["pagecount"] = attrs["pagecount"]
        case "ty": typeID = attrs["id"] ?? ""
        case "video":
            video = [:]
            flags = []
            urls = []
        case "dd": flags.append(attrs["flag"] ?? "")
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters text: String) { content += text }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { content += String(decoding: data, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement tag: String, namespaceURI: String?, qualifiedName: String?) {
        switch tag {
        case "ty": categories.append(["type_id": typeID, "type_name": content])
        case "id", "name", "pic": video["vod_" + tag] = content
        case "note": video["vod_remarks"] = content
        case "des": video["vod_content"] = content
        case "dd": urls.append(content)
        case "video":
            video["vod_play_from"] = flags.joined(separator: "$$$")
            video["vod_play_url"] = urls.joined(separator: "$$$")
            videos.append(video)
        default: break
        }
    }
}
