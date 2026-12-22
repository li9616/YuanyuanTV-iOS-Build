import Foundation
import XCTest

@testable import YuanyuanTV

final class PanSearchTests: XCTestCase {
    func testDriveFoldersPreserveThePluginsDetailIDs() throws {
        let raw = """
            {"code":0,"data":{"merged_by_type":{
                "quark":[{"url":"https://pan.quark.cn/s/test","note":"电影","images":["https://img.example/a.jpg"]},
                         {"url":"https://pan.quark.cn/s/test","note":"重复"},
                         {"url":"https://pan.quark.cn.bad.example/fake","note":"错误"}],
                "uc":[{"url":"https://drive.uc.cn/s/test","note":"测试"}],
                "baidu":[{"url":"https://pan.baidu.com/s/test?pwd=a%2Bb","note":"短片"}],
                "aliyun":[{"url":"https://www.alipan.com/s/test","note":"片段","images":null}]
            }}}
            """
        let page = try PanSearch.page(Data(raw.utf8), keyword: "短片")
        XCTAssertEqual(page.movies.count, 4)
        XCTAssertTrue(page.movies.allSatisfy { $0.folder == true })
        XCTAssertEqual(page.movies.first?.poster?.host, "img.example")
        let items = try page.movies.map { try XCTUnwrap(PanSearch.folder($0.id)) }
        XCTAssertEqual(items.flatMap(\.movies).map(\.name), ["电影", "测试", "短片", "片段"])
        XCTAssertEqual(items[2].movies.first?.id, "https://pan.baidu.com/s/test?pwd=a%2Bb")
        XCTAssertNil(try PanSearch.folder("ordinary"))
        XCTAssertThrowsError(try PanSearch.page(Data("{}".utf8), keyword: "空"))
    }

    func testKeywordAndScopeMatchTheDeclaredSearchServer() throws {
        let base = URL(string: "https://media.example/box/")!
        let url = try PanSearch.request("潮汐+A & 片", base: base)
        XCTAssertEqual(url.path, "/box/api/search")
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first?.value, "潮汐+A & 片")
        XCTAssertEqual(items?.last?.value, "quark,uc,baidu,aliyun")
        XCTAssertThrowsError(try PanSearch.request("片", base: URL(string: "file:///tmp/")!))
    }
}
