import Foundation

enum BiliSource {
    private typealias Object = [String: Any]
    private static let headers = ["User-Agent": "YuanyuanTV/1.0 (iOS)", "Referer": "https://www.bilibili.com/"]
    private static let pageSize = 20

    static func page(_ site: Site, _ action: Catalog.Action, client: MediaClient) async throws -> Page {
        switch action {
        case .home:
            async let groups = categories(site.ext, client: client)
            var result = try await popular(1, client: client)
            result.categories = try await groups
            return result
        case .category("", let number):
            return try await popular(number, client: client)
        case .category(let keyword, let number), .search(let keyword, let number):
            let data = try await request(
                "web-interface/search/type",
                [
                    "search_type": "video", "keyword": keyword, "page": String(number),
                ], client: client)
            let rows = data["result"] as? [Object] ?? []
            let more = Int(text(data["numPages"])).map { number < $0 } ?? (rows.count >= pageSize)
            return listing(rows, more: more)
        case .detail(let id):
            guard validID(id) else { throw MediaError("视频编号无效。") }
            let data = try await request("web-interface/view", ["bvid": id], client: client)
            guard var item = movie(data), item.id == id else { throw MediaError("找不到该视频。") }
            let pages = data["pages"] as? [Object] ?? []
            var seen = Set<Int>()
            let episodes = (pages.isEmpty ? [data] : pages).enumerated().compactMap { index, part -> Episode? in
                guard let cid = positive(part["cid"]), seen.insert(cid).inserted else { return nil }
                let number = positive(part["page"]) ?? index + 1
                let title = text(part["part"])
                let name = title.isEmpty ? "第 \(number) 集" : title
                let web = "https://www.bilibili.com/video/\(id)/?p=\(number)"
                return Episode(name: name, value: "\(web)&cid=\(cid)", webPage: URL(string: web))
            }
            item.lines = episodes.isEmpty ? [] : [Line(name: VideoSource.bili.title, episodes: episodes)]
            return Page(movies: [item], categories: [], hasMore: false)
        case .play:
            throw MediaError("请从视频详情选择分集。")
        }
    }

    static func stream(_ value: String, client: MediaClient) async throws -> URL {
        guard let url = Catalog.webURL(value), url.scheme == "https", url.host == "www.bilibili.com",
            url.port == nil, let id = url.pathComponents.last, validID(id), url.pathComponents == ["/", "video", id],
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            let cid = positive(query.first { $0.name == "cid" }?.value)
        else { throw MediaError("视频分集地址无效，请重新打开详情。") }
        let data = try await request(
            "player/playurl",
            [
                "bvid": id, "cid": String(cid), "qn": "64", "fnval": "1", "platform": "html5",
            ], client: client)
        // A durl array with several entries contains sequential fragments, not interchangeable mirrors.
        guard let clips = data["durl"] as? [Object], clips.count == 1, let clip = clips.first,
            !text(data["format"]).lowercased().contains("flv"), !flag(data["is_drm"]), !flag(data["is_preview"]),
            let stream = Catalog.webURL(text(clip["url"])),
            ["mp4", "m4v", "m3u8"].contains(stream.pathExtension.lowercased())
                || (stream.pathExtension.isEmpty && text(data["format"]).lowercased().contains("mp4"))
        else { throw MediaError("此分集没有完整的公开播放地址，请在原站播放。") }
        return stream
    }

    private static func popular(_ number: Int, client: MediaClient) async throws -> Page {
        let data = try await request(
            "web-interface/popular",
            [
                "pn": String(number), "ps": String(pageSize),
            ], client: client)
        let rows = data["list"] as? [Object] ?? []
        let more = data["no_more"].map { !flag($0) } ?? (rows.count >= pageSize)
        return listing(rows, more: more)
    }

    private static func categories(_ ext: String, client: MediaClient) async throws -> [Category] {
        let defaults = ["动画", "音乐", "美食", "知识", "纪录片"].map { Category(id: $0, name: $0) }
        guard let url = Catalog.webURL(ext), let (data, _) = try? await client.load(url),
            let config = try? JSONSerialization.jsonObject(with: data) as? Object,
            let groups = (config["classes"] ?? config["class"]) as? [Object]
        else {
            try Task.checkCancellation()
            return defaults
        }
        var seen = Set<String>()
        let result = groups.compactMap { group -> Category? in
            let id = text(group["type_id"])
            let name = text(group["type_name"])
            guard !id.isEmpty, id != "peizhi", !name.isEmpty, seen.insert(id).inserted else { return nil }
            return Category(id: id, name: name)
        }
        return result.isEmpty ? defaults : result
    }

    private static func listing(_ rows: [Object], more: Bool) -> Page {
        var seen = Set<String>()
        let movies = rows.compactMap(movie).filter { seen.insert($0.id).inserted }
        return Page(movies: movies, categories: [], hasMore: more && !movies.isEmpty)
    }

    private static func movie(_ row: Object) -> Movie? {
        let id = text(row["bvid"])
        let name = text(row["title"]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
        guard validID(id), !name.isEmpty else { return nil }
        let owner = row["owner"] as? Object
        let pic = text(row["pic"])
        return Movie(
            id: id, name: name, poster: Catalog.webURL(pic.hasPrefix("//") ? "https:" + pic : pic),
            remark: text(owner?["name"] ?? row["author"]), summary: text(row["desc"] ?? row["description"]), lines: [])
    }

    private static func request(_ path: String, _ params: [String: String], client: MediaClient) async throws -> Object
    {
        var components = URLComponents()
        components.scheme = "https"
        components.host = VideoSource.bili.api.host
        components.path = "/x/" + path
        components.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw MediaError("无法生成视频请求地址。") }
        let (data, base) = try await client.load(url, headers: headers)
        guard base.host == url.host, base.scheme == "https",
            let result = try? JSONSerialization.jsonObject(with: data) as? Object,
            text(result["code"]) == "0", let payload = result["data"] as? Object
        else { throw MediaError("哔哩哔哩暂未提供公开内容，请稍后重试或前往原站。") }
        return payload
    }

    private static func validID(_ value: String) -> Bool {
        value.utf8.count == 12 && value.hasPrefix("BV")
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func text(_ value: Any?) -> String {
        if let raw = value as? String { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (value as? NSNumber)?.stringValue ?? ""
    }

    private static func positive(_ value: Any?) -> Int? {
        guard let result = Int(text(value)), result > 0 else { return nil }
        return result
    }

    private static func flag(_ value: Any?) -> Bool {
        ["1", "true"].contains(text(value).lowercased())
    }
}
