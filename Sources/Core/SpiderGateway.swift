import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(TVCore)
    import TVCore
#endif

/// The Android companion resolves this pair against its own subscription. Never send the
/// subscription, its URL, JAR, extension, headers or drive accounts to the gateway.
struct SpiderGateway: Codable, Sendable {
    static let protocolID = "marco-spider-gateway-v1"
    private static let relay = "/marco-gateway/v1/proxy"
    let id: UUID
    let base: URL
    let token: String

    init(address: String, token: String, id: UUID = UUID()) throws {
        guard let url = Catalog.webURL(address), let host = url.host?.lowercased(),
            url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/",
            url.port.map({ (1...65535).contains($0) }) ?? true,
            url.scheme?.lowercased() == "https" || Self.local(host)
        else { throw MediaError("请输入 HTTPS 网关地址，或局域网内的 HTTP 地址和端口。") }
        // The Android pairing screen groups its token into four blocks.
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "")
        guard !value.isEmpty, value.utf8.count <= 512, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw MediaError("请输入安卓网关的访问令牌。")
        }
        self.id = id
        self.base = url
        self.token = value
    }

    private static func local(_ host: String) -> Bool {
        if ["localhost", "::1", "[::1]"].contains(host) || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4, octets.map(String.init).joined(separator: ".") == host
        else { return false }
        return octets[0] == 10 || octets[0] == 127 || (octets[0] == 192 && octets[1] == 168)
            || (octets[0] == 172 && (16...31).contains(octets[1]))
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
    }()

    func request(body: Data? = nil) -> URLRequest {
        let path = body == nil ? "marco-gateway/v1/health" : "marco-gateway/v1/invoke"
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: body == nil ? 8 : 18)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.protocolID, forHTTPHeaderField: "X-Marco-Gateway-Protocol")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    func health() async throws -> String {
        let data = try await send(request())
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            result["ok"] as? Bool == true, result["protocol"] as? String == Self.protocolID
        else { throw MediaError("该服务不支持所需的安卓网关协议。") }
        let rawName = (result["deviceName"] as? String) ?? ""
        let name = rawName.isEmpty || containsToken(rawName) ? "安卓网关" : String(rawName.prefix(48))
        return "已连接 \(name)" + (result["supportsNativeSo"] as? Bool == true ? " · 支持原生库" : "")
    }

    private func send(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let (data, response): (Data, URLResponse)
        do {
            #if canImport(TVCore)
                (data, response) = try await BoundedHTTPData.load(
                    request, session: Self.session, maximumBytes: MediaClient.limit)
            #else
                (data, response) = try await Self.session.data(for: request)
            #endif
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            if error.code == .dataLengthExceedsMaximum { throw MediaError("安卓网关响应超过 8 MB。") }
            throw MediaError("连接安卓网关失败，请检查设备和地址。可在「设置 → 安卓网关」停用并恢复本机处理。")
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, response.url == request.url, data.count <= MediaClient.limit
        else { throw MediaError("安卓网关响应无效或超过 8 MB。") }
        if [401, 403].contains(http.statusCode) { throw MediaError("网关拒绝访问，请核对令牌和局域网连接。") }
        guard (200...299).contains(http.statusCode) else {
            throw MediaError("网关返回 HTTP \(http.statusCode)，请核对安卓端是否已导入相同站点。")
        }
        return data
    }

    private static func safe(_ value: String) -> Bool {
        // Only identifiers, flags and search text. A local share URL or serialized source options
        // can otherwise end up in an ID when restoring a favorite from before the switch.
        guard value.utf8.count <= 16_384,
            value.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "%?&@{}\\\""))) == nil
        else { return false }
        let text = value.lowercased().filter { !$0.isWhitespace }
        return ![
            "//", "http:", "https:", "file:", "data:", "cookie", "authorization", "bearer",
            "token=", "token:", "password=", "secret=", "session=", "apikey=",
        ].contains { text.contains($0) }
    }

    private static func safeFilterKey(_ key: String) -> Bool {
        guard safe(key) else { return false }
        let name = key.lowercased().filter(\.isLetter)
        return !["token", "password", "secret", "session", "apikey"].contains { name.contains($0) }
    }

    static func className(for station: Station) -> String? {
        guard station.plugins != nil, let site = station.site, site.plugin == .jar, site.push != true,
            !station.frozen, case .site(_, let key) = station.id, key == site.key, safe(key)
        else { return nil }
        #if canImport(TVCore)
            guard let api = try? station.pluginClient().site.api else { return nil }
        #else
            guard let plugins = station.plugins,
                let raw = try? JSONSerialization.jsonObject(with: plugins.data) as? [String: Any],
                let sites = raw["sites"] as? [[String: Any]],
                let api = sites.first(where: { $0["key"] as? String == key })?["api"] as? String
            else { return nil }
        #endif
        guard api.range(of: #"^csp_[A-Za-z0-9_.$]{1,160}$"#, options: .regularExpression) != nil else { return nil }
        return api
    }

    func body(
        at station: Station, for action: Catalog.Action, filters: [String: String] = [:], recommendations: Bool = false
    ) throws -> Data {
        guard station.usesSpiderGateway, station.gatewayID == id, let site = station.site,
            let api = Self.className(for: station)
        else { throw MediaError("请在设置中重新选择已信任的 JAR 站点。") }
        let operation: String
        var params: [String: Any] = [:]
        switch action {
        case .home:
            operation = recommendations ? "homeVod" : "home"
        case .category(let key, let page):
            operation = "category"
            guard filters.allSatisfy({ Self.safeFilterKey($0.key) && Self.safe($0.value) }) else {
                throw MediaError("筛选条件含敏感信息，未发送至网关。")
            }
            params = ["tid": key, "pg": max(1, page), "filter": filters]
        case .search(let term, let page):
            operation = "search"
            params = ["wd": term, "pg": max(1, page)]
        case .detail(let key):
            operation = "detail"
            params = ["id": key]
        case .play(let flag, let value):
            operation = "play"
            params = ["flag": flag, "id": value]
        }
        guard params.values.compactMap({ $0 as? String }).allSatisfy(Self.safe) else {
            throw MediaError("站点参数含敏感信息，未发送至网关。")
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "protocol": Self.protocolID, "action": operation,
            "site": ["key": site.key, "api": api, "type": 3] as [String: Any], "params": params,
        ])
        guard body.count <= 128 * 1024 else { throw MediaError("网关请求过大。") }
        return body
    }

    static func payload(_ data: Data) throws -> Data {
        guard data.count <= MediaClient.limit,
            let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            envelope["ok"] as? Bool == true, let value = envelope["data"]
        else { throw MediaError("安卓网关未返回有效数据，请检查安卓端站点。") }
        if let text = value as? String { return Data(text.utf8) }
        guard JSONSerialization.isValidJSONObject(value) else { throw MediaError("网关返回的内容格式不正确。") }
        return try JSONSerialization.data(withJSONObject: value)
    }

    private func invoke(
        _ station: Station, _ action: Catalog.Action, filters: [String: String] = [:], recommendations: Bool = false
    ) async throws -> Data {
        #if canImport(CryptoKit)
            try await PluginVersions.shared.checkActive(station.version, revision: station.revision)
        #endif
        let arguments = try body(at: station, for: action, filters: filters, recommendations: recommendations)
        let reply = try await send(request(body: arguments))
        #if canImport(CryptoKit)
            try await PluginVersions.shared.checkActive(station.version, revision: station.revision)
        #endif
        let data = try Self.payload(reply)
        // The Android server embeds its token only in proxy URLs in a play reply. Other
        // replies can become persistent images, favorites and history, so reject an echo.
        if case .play = action { return data }
        guard data.range(of: Data(token.utf8)) == nil else { throw MediaError("网关响应包含配对令牌。") }
        return data
    }

    private static func current(for station: Station) async throws -> SpiderGateway {
        guard station.usesSpiderGateway, let config = try await SpiderGatewayVault.shared.read(),
            config.id == station.gatewayID
        else { throw MediaError("该站点的网关配置已变更，请在设置中重新选择。") }
        return config
    }

    static func page(at station: Station, for action: Catalog.Action, filters: [String: String]) async throws -> Page {
        let gateway = try await current(for: station)
        let data = try await gateway.invoke(station, action, filters: filters)
        var result = try decode(data, at: station, for: action)
        if case .home = action, result.movies.isEmpty {
            do {
                let extra = try await gateway.invoke(station, .home, recommendations: true)
                result.movies = try decode(extra, at: station, for: .home).movies
            } catch {
                try Task.checkCancellation()
                if result.categories.isEmpty || error is PluginVersionError { throw error }
            }
        }
        return result
    }

    static func decode(_ data: Data, at station: Station, for action: Catalog.Action) throws -> Page {
        guard station.usesSpiderGateway, let origin = station.plugins?.origin else { throw PluginVersionError.stale }
        #if canImport(TVCore)
            let json = try JSONDecoder().decode([String: TVCore.JSONValue].self, from: data)
            let result = TVCore.CatalogPage(json: json, origin: origin)
            var page = Page(
                movies: Station.movies(result), categories: Station.categories(result.categories),
                hasMore: result.pageCount > 1)
            if case .detail(let id) = action,
                let video = result.videos.first(where: { $0.id == id }) ?? result.videos.first
            {
                page.movies = [Movie(plugin: video.opened(as: id), detailID: id)]
            }
            switch action {
            case .search(_, let number), .category(_, let number):
                page.hasMore = !page.movies.isEmpty && number < result.pageCount
            default: break
            }
        #else
            guard var api = station.site else { throw PluginVersionError.stale }
            api.api = origin
            api.type = 4
            var page = try Catalog.page(data, site: api)
        #endif
        for movie in page.movies.indices {
            // A remote station's action must never become a local plugin dialog.
            page.movies[movie].action = nil
            for line in page.movies[movie].lines.indices {
                let entry = page.movies[movie].lines[line]
                page.movies[movie].lines[line].episodes = entry.episodes.map { item in
                    var episode = item
                    episode.pluginID = "gateway"
                    episode.gatewayRevision = station.revision
                    episode.flag = item.flag ?? entry.name
                    return episode
                }
            }
        }
        return page
    }

    static func playback(at station: Station, episode: Episode) async throws -> PlaybackTarget {
        let gateway = try await current(for: station)
        return try await gateway.resolve(at: station, episode: episode)
    }

    func resolve(at station: Station, episode: Episode) async throws -> PlaybackTarget {
        guard episode.pluginID == "gateway", episode.gatewayRevision == station.revision,
            let flag = episode.flag, !episode.value.isEmpty
        else {
            throw MediaError("网关线路已改变，请重新打开影片。")
        }
        let data = try await invoke(station, .play(flag, episode.value))
        let stream = try self.stream(data)
        #if canImport(TVCore)
            if let authorization = stream.headers["Authorization"] {
                let local = try await PlaybackRescue.gateway(stream.url, authorization: authorization)
                do {
                    try await PluginVersions.shared.checkActive(station.version, revision: station.revision)
                } catch {
                    PlaybackRescue.stop(local)
                    throw error
                }
                return .plugin(TVCore.Channel(name: episode.name, url: local))
            }
            return .plugin(TVCore.Channel(name: episode.name, url: stream.url, headers: stream.headers))
        #else
            return .media(stream.url)
        #endif
    }

    func stream(_ data: Data) throws -> (url: URL, headers: [String: String]) {
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            ["parse", "jx"].allSatisfy({ key in
                guard let value = result[key] else { return true }
                return ["0", "false", ""].contains(String(describing: value))
            }),
            let address = result["url"] as? String, let url = Catalog.webURL(address)
        else { throw MediaError("网关未返回可直接播放的媒体地址，请切换线路。") }
        if url.path == Self.relay {
            guard url.host?.lowercased() == base.host?.lowercased(), url.scheme == base.scheme, url.port == base.port,
                var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { throw MediaError("网关代理地址和已配置的设备不一致。") }
            // Android adds its pairing token to proxy links. Keep it out of the URL and logs.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.split(separator: "&")
                .filter { !$0.hasPrefix("token=") }.joined(separator: "&")
            guard let relay = parts.url, !containsToken(relay.absoluteString) else { throw PluginVersionError.invalid }
            return (relay, ["Authorization": "Bearer \(token)"])
        }
        guard !containsToken(address) else { throw MediaError("网关将配对令牌写入了外部地址，已拒绝播放。") }
        var headers: [String: String] = [:]
        let raw = result["header"] ?? result["headers"]
        var supplied = raw as? [String: Any]
        if let text = raw as? String, text.utf8.count <= 16_384 {
            supplied = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        }
        for (key, item) in supplied ?? [:] {
            guard let name = ["User-Agent", "Referer", "Origin"].first(where: { $0.lowercased() == key.lowercased() }),
                let value = item as? String, value.utf8.count <= 4096,
                value.rangeOfCharacter(from: .controlCharacters) == nil,
                !containsToken(value)
            else { continue }
            if name != "User-Agent" {
                guard let source = Catalog.webURL(value), source.query == nil, source.fragment == nil else { continue }
            }
            headers[name] = value
        }
        return (url, headers)
    }

    private func containsToken(_ text: String) -> Bool {
        text.contains(token) || text.removingPercentEncoding?.contains(token) == true
    }
}
