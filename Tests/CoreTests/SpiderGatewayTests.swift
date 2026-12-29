import XCTest

@testable import YuanyuanTV

final class SpiderGatewayTests: XCTestCase {
    private let base = URL(string: "https://private.invalid/hidden/subscription.json?key=private")!
    private let address = "http://192.168.1.20:9978"
    private let token = "test-pairing-only"

    private func source() throws -> Subscription {
        let source = """
            {"spider":"./hidden.jar","sites":[
                {"key":"show","name":"影库","api":"csp_Example","type":3,
                 "ext":{"token":"secretValue","cookie":"private"},"header":{"Authorization":"private"}},
                {"key":"other","api":"csp_Other","type":3},
                {"key":"push","api":"csp_Push","type":3},
                {"key":"src","api":"./source.py","type":3},
                {"key":"json","api":"./cms","type":1}
            ]}
            """
        return try Catalog.subscription(Data(source.utf8), base: base)
    }

    private func station(_ gateway: SpiderGateway) throws -> Station {
        var library = Library()
        let feed = try library.install(source(), name: "订阅", url: base)
        library.allowPlugins(true, for: feed.id)
        library.setSpiderGateway(gateway.id, for: [.site(feed.id, "show")])
        return try XCTUnwrap(library.homeStation)
    }

    func testGatewayIsOptInPerTrustedJarAndNeverRestoresAcrossFeedVersions() throws {
        let gateway = try SpiderGateway(address: address, token: token)
        var library = Library()
        let catalog = try source()
        let feed = try library.install(catalog, name: "订阅", url: base)
        let show = Origin.site(feed.id, "show")
        let selected: Set<Origin> = [show, .site(feed.id, "src"), .site(feed.id, "json"), .site(feed.id, "push")]
        library.setSpiderGateway(gateway.id, for: selected)
        XCTAssertNil(library.feeds.first?.gateway)
        library.allowPlugins(true, for: feed.id)
        let trusted = try XCTUnwrap(library.station(show))
        XCTAssertFalse(trusted.usesSpiderGateway)
        library.setSpiderGateway(gateway.id, for: selected)
        XCTAssertEqual(library.stations.filter(\.usesSpiderGateway).map(\.id), [show])
        XCTAssertNotEqual(trusted.revision, library.station(show)?.revision)
        let persisted = String(decoding: try JSONEncoder().encode(library), as: UTF8.self)
        XCTAssertFalse(persisted.contains(token))
        XCTAssertFalse(persisted.contains("192.168.1.20"))
        let authorized = try XCTUnwrap(library.station(show))
        library.setSpiderGateway(gateway.id, for: selected)
        XCTAssertEqual(authorized.revision, library.station(show)?.revision)
        library.setSpiderGateway(nil, for: [])
        XCTAssertNotEqual(authorized.revision, library.station(show)?.revision)
        XCTAssertNil(library.station(show)?.gatewayID)
        library.setSpiderGateway(gateway.id, for: selected)
        library.allowPlugins(false, for: feed.id)
        library.allowPlugins(true, for: feed.id)
        XCTAssertNil(library.station(show)?.gatewayID)
        library.setSpiderGateway(gateway.id, for: selected)
        let previous = try XCTUnwrap(library.feeds.first)
        let backup = Feed.Backup(
            version: previous.version, catalog: previous.catalog, confirmed: ["show"],
            manualPackage: nil, lastSite: nil, lastList: nil)
        let update = Feed.Update(replacing: previous.revision, version: UUID(), previous: backup)
        let fresh = try library.install(catalog, name: "新版", url: base, replacing: feed.id, prepared: update)
        XCTAssertNil(fresh.gateway)
        try library.restore(fresh)
        library.setSpiderGateway(gateway.id, for: selected)
        XCTAssertNil(library.feeds.first?.gateway)
        XCTAssertTrue(library.homeStation?.frozen == true)
    }

    func testNetworkPermissionsAndAuthorizationNeverInRequestURL() throws {
        for invalid in [
            "http://example.org", "http://172.32.0.1", "http://192.168.1.20.invalid",
            "https://user:pw@example.org", "https://example.org/path", "https://example.org?token=secret",
            "https://example.org#frag", "file:///tmp/server", "http://192.168.1.1:0",
        ] {
            XCTAssertThrowsError(try SpiderGateway(address: invalid, token: token), invalid)
        }
        XCTAssertThrowsError(try SpiderGateway(address: address, token: ""))
        XCTAssertThrowsError(try SpiderGateway(address: address, token: "a\nb"))
        for valid in ["https://example.org", "http://172.16.2.4", "http://device.local:8877", address] {
            let gateway = try SpiderGateway(address: valid, token: "abcd efgh ijkl mnop")
            let check = gateway.request()
            XCTAssertEqual(check.httpMethod, "GET")
            XCTAssertEqual(check.url?.absoluteString, valid + "/marco-gateway/v1/health")
            XCTAssertEqual(check.value(forHTTPHeaderField: "Authorization"), "Bearer abcdefghijklmnop")
            XCTAssertEqual(check.value(forHTTPHeaderField: "X-Marco-Gateway-Protocol"), SpiderGateway.protocolID)
            XCTAssertFalse(check.httpShouldHandleCookies)
            let invoke = gateway.request(body: Data("{}".utf8))
            XCTAssertEqual(invoke.httpMethod, "POST")
            XCTAssertEqual(invoke.url?.absoluteString, valid + "/marco-gateway/v1/invoke")
            XCTAssertEqual(invoke.httpBody, Data("{}".utf8))
        }
    }

    func testReinterpretingSavedPresetRequiresNewPermission() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("library.json")
        let data = Data(
            """
            {"spider":"./plugin.jar","sites":[{"key":"Douban","api":"csp_PianDan","indexs":1,"type":3}]}
            """.utf8)
        let url = FeedPreset.fish.url
        var catalog = try Catalog.subscription(data, base: url)
        catalog.sites[0].publicCharts = nil
        var library = Library()
        let feed = try library.install(catalog, name: "测试", url: url)
        library.allowPlugins(true, for: feed.id)
        library.setSpiderGateway(UUID(), for: [.site(feed.id, "Douban")])
        XCTAssertTrue(library.homeStation?.usesSpiderGateway == true)
        try library.save(to: file)
        let updated = try Library.read(from: file)
        XCTAssertEqual(updated.homeStation?.site?.publicCharts, true)
        XCTAssertNil(updated.homeStation?.gatewayID)
    }

    func testOnlyStationIdentityAndAllowedOperationFieldsReachAndroid() throws {
        let gateway = try SpiderGateway(address: address, token: token)
        let station = try station(gateway)
        let actions: [(Catalog.Action, Bool, String, [String: Any])] = [
            (.home, false, "home", [:]),
            (.home, true, "homeVod", [:]),
            (.category("movies", 2), false, "category", ["tid": "movies", "pg": 2, "filter": ["year": "2026"]]),
            (.search("影", 0), false, "search", ["wd": "影", "pg": 1]),
            (.detail("123"), false, "detail", ["id": "123"]),
            (.play("标清", "opaque:id"), false, "play", ["flag": "标清", "id": "opaque:id"]),
        ]
        for (action, extra, name, params) in actions {
            let data = try gateway.body(at: station, for: action, filters: ["year": "2026"], recommendations: extra)
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
            XCTAssertEqual(
                object,
                [
                    "protocol": SpiderGateway.protocolID, "action": name, "params": params,
                    "site": ["type": 3, "api": "csp_Example", "key": "show"] as [String: Any],
                ] as NSDictionary)
        }
        let another = try SpiderGateway(address: address, token: "different")
        XCTAssertThrowsError(try another.body(at: station, for: .home))
        for field in ["token", "Access_Token", "API-Key", "password", "clientSecret", "sessionID"] {
            XCTAssertThrowsError(try gateway.body(at: station, for: .category("movie", 1), filters: [field: "value"]))
        }
        for sensitive in [
            "https://private.invalid/path", "https%3A%2F%2Fprivate.invalid", "Cookie: abc", "a\nb",
            #"{"token":"private"}"#, "key?password=private", "Bearer private",
        ] {
            XCTAssertThrowsError(try gateway.body(at: station, for: .detail(sensitive)))
            XCTAssertThrowsError(try gateway.body(at: station, for: .play("blue", sensitive)))
            XCTAssertThrowsError(try gateway.body(at: station, for: .category("movie", 1), filters: ["x": sensitive]))
        }
    }

    func testCatalogRetainsOpaqueEpisodeValuesAndGatewayOrigin() throws {
        let gateway = try SpiderGateway(address: address, token: token)
        let station = try station(gateway)
        let raw = """
            {"ok":true,"data":{"list":[{"vod_name":"短片","vod_id":"id1","vod_play_from":"蓝光",
                "vod_play_url":"第一集$opaque:1#第二集$opaque:2"}]}}
            """
        let payload = try SpiderGateway.payload(Data(raw.utf8))
        let page = try SpiderGateway.decode(payload, at: station, for: .detail("id1"))
        let line = try XCTUnwrap(page.movies.first?.lines.first)
        XCTAssertEqual(line.episodes.map(\.value), ["opaque:1", "opaque:2"])
        XCTAssertEqual(line.episodes.map(\.flag), ["蓝光", "蓝光"])
        XCTAssertEqual(line.episodes.map(\.pluginID), ["gateway", "gateway"])
        XCTAssertTrue(line.episodes.allSatisfy { $0.gatewayRevision == station.revision })
        XCTAssertThrowsError(try SpiderGateway.payload(Data(#"{"ok":false,"error":"secret"}"#.utf8)))
        XCTAssertThrowsError(try SpiderGateway.payload(Data(#"{"ok":true}"#.utf8)))
    }

    func testStreamHeadersAreScopedAndPairingTokenIsStrippedFromRelayURL() throws {
        let gateway = try SpiderGateway(address: address, token: token)
        let relay = "/marco-gateway/v1/proxy?token=\(token)&id=hello%2Bworld"
        func data(_ address: String, parse: Int = 0) throws -> Data {
            try JSONSerialization.data(
                withJSONObject: [
                    "url": address, "parse": parse,
                    "header": [
                        "User-Agent": "app", "Cookie": "secret", "Authorization": "danger",
                        "Referer": "https://example.org/", "Origin": "https://foo.invalid/?token=secret",
                    ],
                ] as [String: Any])
        }
        let routed = try gateway.stream(data(address + relay))
        XCTAssertEqual(routed.url.absoluteString, address + "/marco-gateway/v1/proxy?id=hello%2Bworld")
        XCTAssertEqual(routed.headers, ["Authorization": "Bearer \(token)"])
        let cdn = "https://cdn.invalid/video.m3u8"
        let direct = try gateway.stream(data(cdn))
        XCTAssertEqual(direct.headers, ["User-Agent": "app", "Referer": "https://example.org/"])
        let older = try JSONSerialization.data(withJSONObject: [
            "url": cdn, "header": #"{"user-agent":"TV","cookie":"secret","X-Key":"private"}"#,
        ])
        XCTAssertEqual(try gateway.stream(older).headers, ["User-Agent": "TV"])
        XCTAssertThrowsError(try gateway.stream(data("http://192.168.1.21:9978" + relay)))
        XCTAssertThrowsError(try gateway.stream(data("http://192.168.1.20:9979" + relay)))
        XCTAssertThrowsError(try gateway.stream(data("http://cdn.invalid/?key=\(token)")))
        XCTAssertThrowsError(try gateway.stream(data(cdn, parse: 1)))
    }

    func testSwitchedGatewayCannotReuseAnEarlierStationsEpisode() async throws {
        let gateway = try SpiderGateway(address: address, token: token)
        let source = try station(gateway)
        let episode = Episode(
            name: "正片", value: "id", pluginID: "gateway", flag: "main", gatewayRevision: UUID())
        do {
            _ = try await gateway.resolve(at: source, episode: episode)
            XCTFail("An episode from another station revision must not trigger a remote call")
        } catch let error as MediaError {
            XCTAssertEqual(error.errorDescription, "网关线路已改变，请重新打开影片。")
        }
    }
}
