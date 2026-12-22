import Foundation

// S_zps returns one folder per drive. Its detail ID is the original share URL.
enum PanSearch {
    private static let drives = [
        ("quark", "夸克", ["pan.quark.cn"]),
        ("uc", "UC", ["drive.uc.cn", "fast.uc.cn"]),
        ("baidu", "百度", ["pan.baidu.com", "yun.baidu.com"]),
        ("aliyun", "阿里", ["www.alipan.com", "www.aliyundrive.com", "alipan.com", "aliyundrive.com"]),
    ]
    private static let prefix = "yy-pan:"

    private struct Share: Codable {
        let url: String
        let note: String?
        let images: [String]?
    }

    private struct Answer: Decodable {
        let code: Int
        let data: Groups
        struct Groups: Decodable {
            let mergedByType: [String: [Share]]
        }
    }

    static func request(_ keyword: String, base: URL) throws -> URL {
        guard Catalog.webURL(base.absoluteString) != nil, base.query == nil, base.fragment == nil,
            var parts = URLComponents(url: base.appendingPathComponent("api/search"), resolvingAgainstBaseURL: false)
        else { throw MediaError("网盘搜索地址无效。") }
        parts.queryItems = [
            URLQueryItem(name: "kw", value: keyword),
            URLQueryItem(name: "res", value: "merge"),
            URLQueryItem(name: "cloud_types", value: drives.map(\.0).joined(separator: ",")),
        ]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw MediaError("无法生成网盘搜索地址。") }
        return url
    }

    static func page(_ data: Data, keyword: String) throws -> Page {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let answer = try decoder.decode(Answer.self, from: data)
        guard answer.code == 0 else { throw MediaError("网盘搜索未成功。") }
        var folders = [Movie]()
        for (key, name, hosts) in drives {
            var seen = Set<String>()
            let shares = (answer.data.mergedByType[key] ?? []).filter {
                guard let url = Catalog.webURL($0.url), let host = url.host?.lowercased(),
                    hosts.contains(host), url.port == nil
                else { return false }
                return seen.insert($0.url).inserted
            }
            if shares.isEmpty { continue }
            let id = prefix + String(decoding: try JSONEncoder().encode(shares), as: UTF8.self)
            let poster = shares.lazy.compactMap { image($0) }.first
            folders.append(
                Movie(
                    id: id, name: "\(name) · \(keyword)", poster: poster,
                    remark: "\(shares.count) 条分享", summary: "", lines: [], folder: true))
        }
        if folders.isEmpty, answer.data.mergedByType.values.contains(where: { !$0.isEmpty }) {
            throw MediaError("网盘搜索结果格式已变化。")
        }
        return Page(movies: folders, categories: [], hasMore: false)
    }

    static func folder(_ id: String) throws -> Page? {
        guard id.hasPrefix(prefix) else { return nil }
        let shares = try JSONDecoder().decode([Share].self, from: Data(id.dropFirst(prefix.count).utf8))
        let movies = shares.map { item in
            let title = item.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Movie(
                id: item.url, name: title.isEmpty ? "网盘分享" : title,
                poster: image(item), remark: "", summary: "", lines: [])
        }
        return Page(movies: movies, categories: [], hasMore: false)
    }

    private static func image(_ share: Share) -> URL? {
        share.images?.lazy.compactMap { Catalog.webURL($0) }.first
    }
}
