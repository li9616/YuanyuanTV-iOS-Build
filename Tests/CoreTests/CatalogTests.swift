import Foundation
import XCTest

@testable import YuanyuanTV

final class CatalogTests: XCTestCase {
    func testLiveFavoriteSurvivesRotatingURLWithoutPickingAnotherGroupOrAmbiguousChannel() throws {
        let old = Movie(id: "old", name: "卫视", remark: "地方", summary: "", lines: [])
        var first = old
        first.id = "new"
        var other = first
        other.remark = "高清"
        other.id = "hd"
        var page = Page(movies: [other], categories: [], hasMore: false)
        XCTAssertNil(page.liveIndex(for: old))
        page.movies.append(first)
        XCTAssertEqual(page.liveIndex(for: old), 1)
        var duplicate = first
        duplicate.id = "another"
        page.movies.append(duplicate)
        XCTAssertNil(page.liveIndex(for: old))
        XCTAssertEqual(page.liveIndex(for: duplicate), 2)
    }

    func testFilteringLiveChannelsKeepsAllLinesAndThePlaylistOrder() throws {
        let playlist =
            "体育,#genre#\nCCTV5,http://a.example/1#http://a.example/2\nCCTV5+,http://a.example/3\n新闻,#genre#\nCCTV13,http://a.example/4"
        let source = try Catalog.subscription(Data(playlist.utf8), base: URL(string: "https://test.example/")!)
        let page = Page(movies: source.channels, categories: [], hasMore: false)
        let sport = page.liveChannels(group: "体育", query: " cctv ")
        XCTAssertEqual(sport.map(\.name), ["CCTV5", "CCTV5+"])
        XCTAssertEqual(sport.first?.lines.count, 2)
        XCTAssertEqual(page.liveChannels(group: "", query: "13").map(\.name), ["CCTV13"])
        XCTAssertTrue(page.liveChannels(group: "体育", query: "13").isEmpty)
    }

    private let base = URL(string: "https://media.example/family/sub.json?sig=a%2Bb")!
    private var site: Site { Site(key: "k", name: "家庭", api: base, type: 1) }

    func testNonSearchableAPIsAndIndexSourcesAreSkipped() throws {
        let source = """
            {"sites":[{"key":"a","type":1,"api":"./a","searchable":0},
                      {"key":"b","type":4,"api":"./b","indexs":1},
                      {"key":"c","type":1,"api":"./c"}]}
            """
        let url = URL(string: "https://example.org/feed")!
        var library = Library()
        try library.install(Catalog.subscription(Data(source.utf8), base: url), name: "家庭", url: url)
        XCTAssertEqual(library.stations.filter(\.canSearch).map { $0.site?.key }, ["c"])
    }

    func testWrappedPluginFeedKeepsSupportedStationsAndResolvesCategories() throws {
        let body = """
            {
              // channels
              "sites":[
                {"key":"video","name":"视频","api":"csp_BiliGuard","type":3,"ext":{"json":"./cats.json","cookie":"private"}},
                {"key":"animation","api":"csp_Dm84Guard","type":"3"},
                {"key":"children","api":"csp_TuXiaoBei","type":3},
                {"key":"movies","api":"csp_Kan360","type":3},
                {"key":"other","api":"csp_Unknown","type":3}
              ],
              "lives":[{"url":"./channels"}]
            }
            """
        let data = Data([0xff, 0xd8, 0xff, 0xd9]) + Data(("AbcD1234**" + Data(body.utf8).base64EncodedString()).utf8)
        let catalog = try Catalog.subscription(data, base: base)
        XCTAssertEqual(catalog.sites.map(\.key), ["video", "animation", "children", "movies"])
        XCTAssertEqual(catalog.sites.first?.ext, "https://media.example/family/cats.json")
        XCTAssertEqual(catalog.playlists.count, 1)
        XCTAssertEqual(catalog.skipped, 1)
        let encoded = try JSONEncoder().encode(catalog)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private"))
        XCTAssertEqual(try JSONDecoder().decode(Subscription.self, from: encoded), catalog)
    }

    func testFishPublicSitesKeepDeclaredIdentityAndOtherSpidersStillRequireTrust() throws {
        let data = Data(
            """
            {"spider":"./fish.jar","sites":[
              {"key":"Kan360","name":"三六","type":3,"api":"csp_Kan360"},
              {"key":"TuXiaoBei","name":"小兔","type":3,"api":"csp_TuXiaoBei"},
              {"key":"Wogg","name":"玩偶","type":3,"api":"csp_Wogg"},
              {"key":"other","type":3,"api":"csp_TuXiaoBei","jar":"./custom.jar"}]}
            """.utf8)
        let fish = try Catalog.subscription(data, base: FeedPreset.fish.url)
        XCTAssertEqual(fish.sites.map(\.key), ["Kan360", "TuXiaoBei", "Wogg", "other"])
        XCTAssertEqual(fish.sites.map(\.source), [.film360, .rabbit, nil, nil])
        var library = Library()
        try library.install(fish, name: "摸鱼儿", url: FeedPreset.fish.url)
        XCTAssertEqual(library.searchSources(for: try XCTUnwrap(library.homeStation)).map(\.name), ["三六", "小兔"])
        let other = try Catalog.subscription(data, base: base)
        XCTAssertTrue(other.sites.allSatisfy { $0.plugin == .jar })
    }

    func testFanIndexCanUseThePublicChartWhenItsAndroidPluginFails() throws {
        let data = Data(
            """
            {"spider":"./site.jar","sites":[
              {"key":"点我切源","type":3,"api":"csp_DouDouGuard","indexs":1},
              {"key":"玩偶","type":3,"api":"csp_WoGGGuard"},
              {"key":"other","type":3,"api":"csp_DouDouGuard","indexs":1}]}
            """.utf8)
        var catalog = try Catalog.subscription(data, base: FeedPreset.fan.url)
        XCTAssertEqual(catalog.sites.filter { $0.publicCharts == true }.map(\.key), ["点我切源"])
        XCTAssertNil(try Catalog.subscription(data, base: base).sites.first?.publicCharts)
        catalog.sites[0].publicCharts = nil
        var library = Library()
        let feed = try library.install(catalog, name: "饭太硬", url: FeedPreset.fan.url)
        library.allowPlugins(true, for: feed.id)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("library.json")
        try library.save(to: file)
        let restored = try Library.read(from: file)
        XCTAssertEqual(restored.homeStation?.site?.publicCharts, true)
        XCTAssertEqual(restored.homeStation?.prefersPublicCharts, false)
        XCTAssertEqual(restored.homeStation?.plugins, catalog.plugins)
        XCTAssertEqual(restored.homeStation?.id.feedID, feed.id)
    }

    func testPublicChartsMatchOnlyTheDeclaredPresetAndMainIndex() throws {
        for (preset, api) in [(FeedPreset.fish, "csp_PianDan"), (.wang, "csp_NewDouBanGuard")] {
            let data = Data(
                """
                {"spider":"./site.jar","sites":[
                  {"key":"Douban","type":3,"api":"\(api)","indexs":1},
                  {"key":"other","type":3,"api":"\(api)","indexs":1},
                  {"key":"videos","type":3,"api":"\(api)","indexs":0},
                  {"key":"search","type":1,"api":"./search"}]}
                """.utf8)
            let sub = try Catalog.subscription(data, base: preset.url)
            XCTAssertEqual(sub.sites.filter { $0.publicCharts == true }.map(\.key), ["Douban"])
            XCTAssertNil(try Catalog.subscription(data, base: FeedPreset.fan.url).sites.first?.publicCharts)
            var library = Library()
            let feed = try library.install(sub, name: preset.name, url: preset.url)
            XCTAssertEqual(library.homeStation?.prefersPublicCharts, false)
            library.allowPlugins(true, for: feed.id)
            XCTAssertEqual(library.homeStation?.prefersPublicCharts, true)
            let home = try XCTUnwrap(library.homeStation)
            XCTAssertTrue(home.site?.indexOnly == true)
            XCTAssertEqual(
                library.searchSources(for: home).map(\.id), [.site(feed.id, "videos"), .site(feed.id, "search")])
        }
    }

    func testHTMLIsNotAnXMLFeed() {
        XCTAssertThrowsError(try Catalog.subscription(Data("<!DOCTYPE html><html></html>".utf8), base: base)) {
            XCTAssertTrue($0.localizedDescription.contains("网页"))
        }
    }

    func testMixedSubscriptionKeepsHTTPAndCountsUnavailableSites() throws {
        let input = """
            {"spider":"https://example.org/spider.jar","sites":[
              {"key":"a","name":"点播","type":"1","api":"./api?v=1"},
              {"key":"b","type":0,"api":"https://xml.example/"},
              {"key":"c","type":4,"api":"//four.example/","ext":"source"},
              {"key":"d","type":3,"api":"csp_Spider"},
              {"key":"e","type":1,"api":"file:///tmp/demo"},
              {"key":"a","type":1,"api":"https://dup.example/"},
              {"key":"f","type":4,"api":"https://secret.example/","header":{"Cookie":"x"}}
            ]}
            """
        let result = try Catalog.subscription(Data(input.utf8), base: base)
        XCTAssertEqual(result.skipped, 3)
        XCTAssertEqual(result.sites.map(\.key), ["a", "b", "c", "d"])
        XCTAssertEqual(result.sites.first?.api.absoluteString, "https://media.example/family/api?v=1")
        XCTAssertEqual(result.sites[2].ext, "source")
        XCTAssertEqual(result.sites.last?.plugin, .jar)
        XCTAssertTrue(result.channels.isEmpty)
        let unsupported = try Catalog.subscription(Data(#"{"sites":[{"api":"csp_A","type":3}]}"#.utf8), base: base)
        XCTAssertEqual(unsupported.skipped, 1)
        XCTAssertTrue(unsupported.sites.isEmpty)
    }

    func testPluginsKeepTheirOwnSettingsAndRequireTrustAfterRefresh() async throws {
        let input = """
            {"spider":"./image.jpg;md5;0123456789abcdef0123456789abcdef","sites":[
              {"key":"drive","type":3,"api":"csp_MyDriveGuard","ext":{"Cloud-drive":"tvfan/Cloud-drive.txt"}},
              {"key":"one","type":3,"api":"csp_S_zpsGuard","ext":{"siteUrl":"./one"}},
              {"key":"two","type":3,"api":"csp_S_zpsGuard","ext":{"siteUrl":"./two"}},
              {"key":"other","type":3,"api":"csp_Dm84Guard","jar":"./other.jar"},
              {"key":"live","type":3,"api":"./drpy2.min.js?v=1","ext":"./live.js"},
              {"key":"bad","type":3,"api":"csp_Empty","jar":"file:///private/a.jar"},
              {"key":"bad2","type":3,"api":"file:///private/a.js"},
              {"key":"two","type":3,"api":"csp_Another"}
            ],"lives":[{"name":"家庭","type":0,"url":"./live.m3u","ua":"TVPlayer/1"}]}
            """
        let catalog = try Catalog.subscription(Data(input.utf8), base: base)
        XCTAssertEqual(catalog.sites.map(\.key), ["drive", "one", "two", "other", "live"])
        XCTAssertEqual(catalog.sites.map(\.plugin), [.jar, .jar, .jar, .jar, .javascript])
        XCTAssertEqual(catalog.skipped, 3)
        XCTAssertNil(catalog.sites[3].source)
        XCTAssertEqual(catalog.sites[3].api.lastPathComponent, "other.jar")
        XCTAssertEqual(catalog.sites[4].api.query, "v=1")
        XCTAssertEqual(catalog.plugins?.origin, base)
        XCTAssertEqual(catalog.playlists.first?.userAgent, "TVPlayer/1")
        var library = Library()
        try library.install(catalog, name: "家庭", url: base)
        let first = try XCTUnwrap(library.stations.first)
        XCTAssertNil(first.plugins)
        do {
            _ = try await MediaClient().page(at: first, for: .home)
            XCTFail("An untrusted feed should not launch a plugin.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("信任")) }
        let id = try XCTUnwrap(first.id.feedID)
        library.allowPlugins(true, for: id)
        let restored = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(library))
        let document = try XCTUnwrap(restored.station(first.id)?.plugins)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
        let entries = try XCTUnwrap(json["sites"] as? [[String: Any]])
        XCTAssertEqual((entries[0]["ext"] as? [String: String])?["Cloud-drive"], "tvfan/Cloud-drive.txt")
        XCTAssertEqual((entries[1]["ext"] as? [String: String])?["siteUrl"], "./one")
        XCTAssertEqual((entries[2]["ext"] as? [String: String])?["siteUrl"], "./two")
        XCTAssertTrue((json["spider"] as? String)?.contains(";md5;") == true)
        XCTAssertNotEqual(restored.station(first.id)?.revision, first.revision)
        try library.install(catalog, name: "家庭", url: base, replacing: id)
        XCTAssertNil(library.station(first.id)?.plugins)
    }

    func testRequestPreservesRawSignatureAndEscapesNewValues() throws {
        let api = URL(string: "https://api.example/v?sig=%2F%3D+a%26b&pg=1")!
        let site = Site(key: "s", name: "站点", api: api, type: 4, ext: "a+b")
        let url = try Catalog.request(site, .search("A+B & 剧#3", 2))
        XCTAssertTrue(url.absoluteString.contains("sig=%2F%3D+a%26b"))
        XCTAssertTrue(url.absoluteString.contains("A%2BB"))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.filter { $0.name == "pg" }.compactMap(\.value), ["2"])
        XCTAssertEqual(items.first { $0.name == "wd" }?.value, "A+B & 剧#3")
        XCTAssertEqual(items.first { $0.name == "extend" }?.value, "a+b")
        XCTAssertTrue(try Catalog.request(site, .home).absoluteString.contains("filter=true"))
        XCTAssertTrue(try Catalog.request(site, .category("5", 1)).absoluteString.contains("ext=e30"))
        let play = try Catalog.request(site, .play("4K", "a+b&b"))
        XCTAssertTrue(play.absoluteString.contains("flag=4K"))
        XCTAssertTrue(play.absoluteString.contains("play=a%2Bb%26b"))
        XCTAssertTrue(try Catalog.request(site, .detail("1")).absoluteString.contains("ids=1"))
        XCTAssertThrowsError(try Catalog.request(Site(key: "a", name: "A", api: api, type: 3), .home))
    }

    func testDirectJSONPageAndEpisodeBoundaries() throws {
        let body = """
            {"page":"1","pagecount":2,"class":[{"type_id":13,"type_name":"科幻"}],"list":[
              {"vod_id":27,"vod_name":"测试","vod_pic":"/p.jpg","vod_remarks":"全集","vod_content":"<p>简介</p>",
               "vod_play_from":"线路 A$$$线路 B",
               "vod_play_url":"一[1#2]$https://cdn.example/1?x=a$b%2Bc#二$./2.mp4#二$./2.mp4$$$第三集$https://cdn.example/3"}
            ]}
            """
        let data = Data(body.utf8)
        let direct = try Catalog.subscription(data, base: base)
        XCTAssertEqual(direct.sites.first?.type, 1)
        let page = try Catalog.page(data, site: site)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.categories, [Category(id: "13", name: "科幻")])
        let movie = try XCTUnwrap(page.movies.first)
        XCTAssertEqual(movie.id, "27")
        XCTAssertEqual(movie.poster?.absoluteString, "https://media.example/p.jpg")
        XCTAssertEqual(movie.summary, "简介")
        XCTAssertEqual(movie.lines.map(\.name), ["线路 A", "线路 B"])
        XCTAssertEqual(movie.lines.first?.episodes.map(\.name), ["一[1#2]", "二"])
        XCTAssertEqual(
            movie.lines.first?.episodes.map(\.value),
            ["https://cdn.example/1?x=a$b%2Bc", "https://media.example/family/2.mp4"])
    }

    func testXMLPreservesCDATAAndFlagsWithoutExternalEntities() throws {
        let body = """
            <?xml version="1.0" encoding="UTF-8"?>
            <rss><list page="2" pagecount="2"><video>
              <id>88</id><name><![CDATA[电影 & 预告]]></name><note>高清</note>
              <dl><dd flag="第一线"><![CDATA[预告$https://dvd.example/v.mp4?x=1&y=2]]></dd>
              <dd flag="第二线">正片$https://dvd.example/2.mp4</dd></dl>
              <des><![CDATA[<p>电影简介</p>]]></des>
            </video></list><class><ty id="a">电影</ty></class></rss>
            """
        let data = Data(body.utf8)
        let xml = try XCTUnwrap(Catalog.subscription(data, base: base).sites.first)
        XCTAssertEqual(xml.type, 0)
        XCTAssertTrue(try Catalog.request(xml, .category("a", 2)).absoluteString.contains("ac=videolist"))
        let page = try Catalog.page(data, site: xml)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(page.categories.first?.id, "a")
        let movie = try XCTUnwrap(page.movies.first)
        XCTAssertEqual(movie.name, "电影 & 预告")
        XCTAssertEqual(movie.remark, "高清")
        XCTAssertEqual(movie.summary, "电影简介")
        XCTAssertEqual(movie.lines.map(\.name), ["第一线", "第二线"])
        XCTAssertEqual(movie.lines.first?.episodes.first?.value, "https://dvd.example/v.mp4?x=1&y=2")
        for invalid in ["<rss><list>", "<html>错误</html>", "<!DOCTYPE rss><rss><list/></rss>"] {
            XCTAssertThrowsError(try Catalog.page(Data(invalid.utf8), site: xml))
        }
    }

    func testInvalidRowsDoNotHideGoodDataOrBreakUnlabelledSignedURLs() throws {
        let input = """
            {"class":[true,{"type_id":2,"type_name":"纪录片"}],"list":[
                null,{"vod_id":45,"vod_name":"短片","vod_play_url":"https://media.example/show.mp4?signature=1$2"},
                {"vod_id":45,"vod_name":"重复"},{"vod_id":2}
            ]}
            """
        let result = try Catalog.page(Data(input.utf8), site: site)
        XCTAssertEqual(result.categories.map(\.name), ["纪录片"])
        XCTAssertEqual(result.movies.map(\.name), ["短片"])
        XCTAssertEqual(
            result.movies.first?.lines.first?.episodes.first?.value, "https://media.example/show.mp4?signature=1$2")
    }

    func testTypeFourLeavesOpaqueIDsAndRejectsUnsupportedPlayers() throws {
        let api = Site(key: "k", name: "家庭", api: base, type: 4)
        let detail = Data(#"{"list":[{"vod_id":"abc","vod_name":"电影","vod_play_url":"一$video+id$123"}]}"#.utf8)
        let page = try Catalog.page(detail, site: api)
        XCTAssertEqual(page.movies.first?.lines.first?.episodes.first?.value, "video+id$123")
        let response = Data(#"{"parse":"0","url":"https://cdn.example/x?sig=1%2B2","header":{}}"#.utf8)
        XCTAssertEqual(try Catalog.stream(response, site: api).absoluteString, "https://cdn.example/x?sig=1%2B2")
        for bad in [
            #"{"url":"https://example.org","parse":1}"#,
            #"{"url":"https://example.org","header":{"Cookie":"x"}}"#,
            #"{"url":"file:///foo"}"#, "{}",
        ] {
            XCTAssertThrowsError(try Catalog.stream(Data(bad.utf8), site: api))
        }
    }

    func testLiveListsAndHLSAreDistinct() throws {
        let list = """
            #EXTM3U
            #EXTINF:-1 group-title="新闻" tvg-logo="https://img.example/logo",家庭频道
            #EXTVLCOPT:network-caching=1000
            ../live.m3u8?auth=a%2Bb
            #EXTINF:-1,不可用
            rtsp://invalid.example/stream
            """
        let result = try Catalog.subscription(Data(list.utf8), base: base)
        XCTAssertEqual(result.channels.map(\.name), ["家庭频道"])
        XCTAssertEqual(result.channels.first?.remark, "新闻")
        XCTAssertEqual(
            result.channels.first?.lines.first?.episodes.first?.value, "https://media.example/live.m3u8?auth=a%2Bb")
        XCTAssertEqual(result.skipped, 1)
        let text = "\u{feff}地方,#genre#\r\n家庭,http://live.example/a#https://live.example/b\r\n"
        let channel = try XCTUnwrap(Catalog.subscription(Data(text.utf8), base: base).channels.first)
        XCTAssertEqual(channel.remark, "地方")
        XCTAssertEqual(channel.lines.count, 2)
        let hls = "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\n1.ts\n#EXTINF:5,\n2.ts"
        let single = try Catalog.subscription(Data(hls.utf8), base: base)
        XCTAssertEqual(single.channels.count, 1)
        XCTAssertEqual(single.channels.first?.lines.first?.episodes.first?.value, base.absoluteString)
    }

    func testMalformedInputsAndURLBoundaries() throws {
        for value in [
            "", "javascript:alert(1)", "ftp://media.example/", "https://u:p@media.example/",
            "https://@media.example/", "https://", "https://a.example\n/abc", "file:///foo",
        ] {
            XCTAssertNil(Catalog.webURL(value, relativeTo: base), value)
        }
        for value in ["", "{}", "<html>404</html>", "oops, not a playlist", "[]", "garbage"] {
            XCTAssertThrowsError(try Catalog.subscription(Data(value.utf8), base: base), value)
        }
        XCTAssertNil(Catalog.webURL("relative"))
        let video = try XCTUnwrap(Catalog.webURL("./家庭 电影/正片.mp4?sig=abc%2Bxyz", relativeTo: base))
        XCTAssertEqual(video.lastPathComponent, "正片.mp4")
        XCTAssertTrue(video.absoluteString.contains("%20"))
        XCTAssertTrue(video.absoluteString.hasSuffix("sig=abc%2Bxyz"))
        XCTAssertThrowsError(try Catalog.page(Data(#"{"code":0,"msg":"invalid"}"#.utf8), site: site))
    }
}
