import Foundation
import XCTest

@testable import YuanyuanTV

final class SubscriptionDecoderTests: XCTestCase {
    private func decode(_ text: String) throws -> Data {
        try SubscriptionDecoder.decode(Data(text.utf8))
    }

    func testPlainListsAndLinksStayIntact() throws {
        for text in [
            "<?xml version=\"1.0\"?><rss><list><video><name>演示</name></video></list></rss>",
            "#EXTM3U\n#EXTINF:-1,演示\nhttps://video.example/test?key=abcdefgh**x",
            "家庭,#genre#\r\n演示,https://video.example/path?t=1234\r\n",
            #"{"url":"https://video.example/a?sig=Zz123abc**cd&foo=%2B"}"#,
        ] {
            XCTAssertEqual(try decode(text), Data(text.utf8))
        }
    }

    func testImageWrappedPayloadHandlesCommentsAndQuotedControls() throws {
        let body = """
            // 片源信息
            {
              "name": "测试\t频道\r\n二\u{1F}",
              /* 多行
                 注释 */ "url": "https://media.example/path/*ok*/?v=1//2",
              "note": "a\\"//b\\\\", // 尾注
              "sites": []
            }
            """
        let headers: [[UInt8]] = [
            [0xff, 0xd8, 0xff, 0xe0, 0xff, 0xd9],
            [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a],
            [],
        ]
        for header in headers {
            let payload = Data(body.utf8).base64EncodedString(options: [.lineLength64Characters])
            let transport = Data(header) + Data(("tEsT0001**" + payload).utf8)
            let data = try SubscriptionDecoder.decode(transport)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["name"] as? String, "测试\t频道\r\n二\u{1F}")
            XCTAssertEqual(object["url"] as? String, "https://media.example/path/*ok*/?v=1//2")
            XCTAssertEqual(object["note"] as? String, "a\"//b\\")
        }
    }

    func testReportsWebPagesAndMalformedEnvelopes() {
        for html in ["\u{FEFF} \n<!DOCTYPE HTML><html>登录</html>", "<HTML lang=\"zh\"><head></head></HTML>"] {
            XCTAssertThrowsError(try decode(html)) { error in
                XCTAssertTrue(error is MediaError)
                XCTAssertTrue(error.localizedDescription.contains("网页"))
            }
        }
        for text in ["zZ009988**!!!", "2423abcd", "2423ZZ2324", "{\"sites\":[]/*oops"] {
            XCTAssertThrowsError(try decode(text)) { XCTAssertTrue($0 is MediaError) }
        }
        XCTAssertThrowsError(try SubscriptionDecoder.decode(Data([0xff, 0xd8, 0xff])))
    }

    func testTextPreambleWithBase64AndPlainPlaylistWithStars() throws {
        let object = Data(#"{"sites":[]}"#.utf8)
        let wrapped = "50 4B 03 04 | PK\nMyFeed88**" + object.base64EncodedString()
        XCTAssertEqual(try decode(wrapped), object)
        let playlist = "家庭,https://host.example/ABCDEF12**music"
        XCTAssertEqual(try decode(playlist), Data(playlist.utf8))
    }

    func testTVBoxCBCEnvelope() throws {
        // Generated independently with OpenSSL using a mixed-case ASCII header and a 13-byte IV.
        let fixture = "2423546573744b6579232419afb0b4439be79853dd0787ff3df15b41624331323334353637383930"
        let wrapped = Data(("A1b2C3d4**" + Data((" \n" + fixture + "\n").utf8).base64EncodedString()).utf8)
        #if canImport(CommonCrypto)
            let expected = Data(#"{"sites":[]}"#.utf8)
            XCTAssertEqual(try decode(fixture), expected)
            XCTAssertEqual(try SubscriptionDecoder.decode(wrapped), expected)
        #else
            XCTAssertThrowsError(try SubscriptionDecoder.decode(wrapped)) { error in
                XCTAssertTrue(error is MediaError)
                XCTAssertTrue(error.localizedDescription.contains("2423"))
            }
        #endif
    }
}
