#if DEBUG && targetEnvironment(simulator)
    import Foundation
    import enum TVCore.PlaybackRescue

    enum ScriptHostsProbe {
        static func run() async throws {
            // These reserved addresses cannot supply code. Both hosts must use the pinned bytes.
            try await check(
                file: "smoke.py",
                source: """
                    from base.spider import Spider
                    from pyquery import PyQuery
                    from Crypto.Cipher import AES
                    class Spider(Spider):
                        def init(self, extend=''):
                            pass
                        def searchContent(self, key, quick):
                            title = PyQuery('<b>' + key + '</b>')('b').text()
                            return {'list': [{'vod_id': 'video', 'vod_name': title}]}
                    """)
            try await check(
                file: "index.js",
                source: """
                    exports.start = async () => {
                      const server = globalThis.catServerFactory(async (req, res) => {
                        let body = '';
                        for await (const chunk of req) body += chunk;
                        res.setHeader('content-type', 'application/json');
                        if (req.url === '/config') {
                          res.end(JSON.stringify({video: {sites: [
                            {key: 'smoke', name: 'Smoke', type: 3, api: '/spider/smoke/3'}
                          ]}}));
                        } else if (req.url.endsWith('/search')) {
                          res.end(JSON.stringify({list: [{vod_id: 'video', vod_name: JSON.parse(body).wd}]}));
                        } else res.end('{}');
                      });
                      server.listen();
                    };
                    """)
            try await checkGateway()
        }

        private static func checkGateway() async throws {
            let gateway = try SpiderGateway(address: "http://127.0.0.1:18746", token: "fixture-only")
            guard try await gateway.health().contains("Fixture") else { throw MediaError("网关协议检查失败") }
            let origin = gateway.base.appendingPathComponent("source.json")
            let catalog = try await MediaClient().subscription(at: origin)
            var library = Library()
            let feed = try library.install(catalog, name: "Gateway", url: origin)
            library.allowPlugins(true, for: feed.id)
            library.setSpiderGateway(gateway.id, for: [.site(feed.id, "jar")])
            guard let station = library.homeStation else { throw MediaError("没有网关测试站点") }
            let episode = Episode(
                name: "视频", value: "episode", pluginID: "gateway", flag: "main", gatewayRevision: station.revision)
            guard case .plugin(let channel) = try await gateway.resolve(at: station, episode: episode) else {
                throw MediaError("网关未返回本机代理线路")
            }
            defer { PlaybackRescue.stop(channel.url) }
            guard channel.headers.isEmpty, PlaybackRescue.owns(channel.url),
                !channel.url.absoluteString.contains(gateway.token)
            else { throw MediaError("网关配对令牌未隔离") }
            let (data, _) = try await URLSession.shared.data(from: channel.url)
            guard
                let path = String(decoding: data, as: UTF8.self).split(separator: "\n")
                    .first(where: { !$0.hasPrefix("#") }),
                let segment = URL(string: String(path), relativeTo: channel.url)?.absoluteURL,
                segment.port == channel.url.port
            else { throw MediaError("未在本机转发网关分片") }
            let (bytes, _) = try await URLSession.shared.data(from: segment)
            guard bytes == Data("no pairing data".utf8) else { throw MediaError("网关媒体分片收到未授权的凭据") }
        }

        private static func check(file: String, source: String) async throws {
            let url = URL(string: "https://scripts.invalid/")!.appendingPathComponent(file)
            guard let script = try ScriptImport(Data(source.utf8), origin: url) else {
                throw MediaError("未识别脚本测试文件 \(file)")
            }
            let client = MediaClient()
            let (catalog, update) = try await client.prepare(script, replacing: nil)
            do {
                var library = Library()
                let feed = try library.install(catalog, name: "Smoke", url: url, prepared: update)
                guard library.homeStation?.plugins == nil else { throw MediaError("脚本未确认就已启用") }
                library.allowPlugins(true, for: feed.id)
                guard let source = library.homeStation,
                    try await client.page(at: source, for: .search("Tide", 1)).movies.first?.name == "Tide"
                else { throw MediaError("脚本运行失败 \(file)") }
            } catch {
                await PluginVersions.shared.discard(update.version)
                throw error
            }
            await PluginVersions.shared.discard(update.version)
        }
    }
#endif
