import XCTest

@testable import YuanyuanTV

final class ScriptImportTests: XCTestCase {
    private let origin = URL(string: "https://example.org/box/config.json")!
    private let bundle = URL(string: "https://example.org/box/index.js?token=a%2Bb")!
    private let scriptBytes = Data("const catServerFactory = () => ({});".utf8)

    func testScriptsTakePrecedenceOverTheSharedJarAndRequireTrust() throws {
        let data = Data(
            """
            {"spider":"./shared.jar","sites":[
              {"key":"py","type":3,"api":"./spider.py?token=a%2Bb"},
              {"key":"legacy","type":3,"api":"py_book","ext":"../legacy.py?extend=books"},
              {"key":"node","type":3,"api":"./index.js","catPawOpen":"/spider/cat/3"},
              {"key":"js","type":3,"api":"./main.mjs"},
              {"key":"jar","type":3,"api":"csp_Example"},
              {"key":"bad","type":3,"api":"py_bad","ext":"file:///bad.py"},
              {"key":"bad2","type":3,"api":"./index.js","catPawOpen":"https://elsewhere.example"},
              {"key":"bad3","type":3,"api":"./index.js","catPawOpen":"/spider/%2e%2e/private"},
              {"key":"bad4","type":3,"api":"./private.yxpy"}]}
            """.utf8)
        let result = try Catalog.subscription(data, base: origin)
        XCTAssertEqual(result.sites.map(\.plugin), [.python, .python, .catPawOpen, .javascript, .jar])
        XCTAssertEqual(result.sites[0].api.absoluteString, "https://example.org/box/spider.py?token=a%2Bb")
        XCTAssertEqual(result.sites[1].api.absoluteString, "https://example.org/legacy.py?extend=books")
        XCTAssertEqual(result.sites[2].api.lastPathComponent, "index.js")
        XCTAssertEqual(result.skipped, 4)
        var library = Library()
        let feed = try library.install(result, name: "脚本", url: origin)
        XCTAssertFalse(library.stations.contains(where: \.canSearch))
        library.allowPlugins(true, for: feed.id)
        XCTAssertTrue(library.stations.allSatisfy(\.canSearch))
        _ = try library.install(result, name: "脚本", url: origin, replacing: feed.id)
        XCTAssertFalse(library.stations.contains(where: \.canSearch))
    }

    func testRecognizesChecksumAndKeepsTheSignedAddress() throws {
        let link = URL(string: "https://example.org/box/index.js.md5?token=a%2Bb")!
        let request = try XCTUnwrap(ScriptImport(Data("0123456789ABCDEF0123456789ABCDEF\n".utf8), origin: link))
        XCTAssertEqual(request.site.api, bundle)
        XCTAssertEqual(request.site.pluginMD5, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(request.site.plugin, .catPawOpen)
        XCTAssertNil(request.bytes)
        XCTAssertThrowsError(try ScriptImport(Data("not a checksum".utf8), origin: link))
        XCTAssertNil(try ScriptImport(Data(#"{"sites":[]}"#.utf8), origin: bundle))
        XCTAssertNil(try ScriptImport(scriptBytes, origin: URL(fileURLWithPath: "/tmp/index.js")))
        #if canImport(CryptoKit)
            XCTAssertThrowsError(try PluginVersions.validate(scriptBytes, for: request.site))
        #endif
    }

    func testStandalonePythonAndJavaScriptNeedNoDirectoryExecution() async throws {
        for (name, body, kind) in [
            ("spider.py", "class Spider: pass", Site.Plugin.python),
            ("spider.mjs", "export default { detail() {} }", Site.Plugin.javascript),
        ] {
            let address = origin.deletingLastPathComponent().appendingPathComponent(name)
            let bytes = Data(body.utf8)
            let request = try XCTUnwrap(ScriptImport(bytes, origin: address))
            let result = try await request.approvedCatalog(bytes) {
                XCTFail("Standalone scripts cannot enumerate a CatPawOpen directory")
                return Data()
            }
            XCTAssertEqual(result.sites.first?.plugin, kind)
            XCTAssertEqual(result.sites.first?.api, address)
            XCTAssertThrowsError(try PluginVersions.validate(Data("<html>".utf8), for: request.site))
        }
    }

    func testCatPawDirectoryCannotSwitchBundlesAndFirstInstallPinsItsBytes() async throws {
        let request = try XCTUnwrap(ScriptImport(scriptBytes, origin: bundle))
        let switched = Data(#"{"sites":[{"key":"cat","type":3,"api":"./other.js","catPawOpen":"/spider/x/3"}]}"#.utf8)
        do {
            _ = try await request.approvedCatalog(scriptBytes) { switched }
            XCTFail("A directory must not silently enable another script")
        } catch PluginVersionError.invalid {}
        let document = Data(
            """
            {"sites":[
              {"key":"a","type":3,"api":"\(bundle.absoluteString)","catPawOpen":"/spider/a/3"},
              {"key":"b","type":3,"api":"\(bundle.absoluteString)","catPawOpen":"/spider/b/3"}]}
            """.utf8)
        let catalog = try await request.approvedCatalog(scriptBytes) { document }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let versions = PluginVersions(directory: directory) { data in String(data.count) }
        let update = try await versions.stage(request, bytes: scriptBytes, catalog: catalog, replacing: nil)
        var library = Library()
        let feed = try library.install(catalog, name: "猫源", url: bundle, prepared: update)
        XCTAssertThrowsError(try library.install(catalog, name: "重复", url: bundle, prepared: update))
        library.allowPlugins(true, for: feed.id)
        let reloaded = PluginVersions(directory: directory) { data in String(data.count) }
        for site in catalog.sites {
            let data = try await reloaded.data(for: site, version: feed.version) {
                throw URLError(.notConnectedToInternet)
            }
            XCTAssertEqual(data, scriptBytes)
        }
    }
}
