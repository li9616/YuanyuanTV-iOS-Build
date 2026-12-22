import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

enum ScriptHTTP {
    typealias Reply = (Data?, URLResponse?, Error?)
}
@main enum Check {
    static func main() throws {
        let target = "https://raw.githubusercontent.com/owner/repo/main/"
        let wrapped = "https://sample.example/" + target
        let field = "%E5%AD%90%E6%96%87%E4%BB%B6.js"
        let url = URL(string: wrapped + field)!
        let direct = URL(string: target + field)!
        func send(_ req: URLRequest) -> ScriptHTTP.Reply {
            if req.url == url {
                return (nil, nil, URLError(.secureConnectionFailed))
            }
            precondition(
                req.url == direct && req.value(forHTTPHeaderField: "Referer") == nil && !req.httpShouldHandleCookies)
            return (
                Data("var rule = {}".utf8),
                HTTPURLResponse(url: direct, statusCode: 200, httpVersion: nil, headerFields: nil), nil
            )
        }
        var req = URLRequest(url: url)
        req.setValue("https://sample.example/file", forHTTPHeaderField: "Referer")
        let reply = try ScriptHTTP.scriptRequest(req, send: send)
        precondition((reply.1 as? HTTPURLResponse)?.statusCode == 200)
        for key in ["Cookie", "Authorization", "X-Token"] {
            var privateReq = req
            privateReq.setValue("test", forHTTPHeaderField: key)
            let value = try ScriptHTTP.scriptRequest(privateReq) { r in
                precondition(r.url == url)
                return (nil, nil, URLError(.secureConnectionFailed))
            }
            precondition(value.2 != nil)
        }
        var post = req
        post.httpMethod = "POST"
        _ = try ScriptHTTP.scriptRequest(post) { request in
            precondition(request.url == url && request.httpMethod == "POST")
            return (nil, nil, URLError(.timedOut))
        }
        for suffix in ["?token=test", "#part"] {
            let protectedURL = URL(string: url.absoluteString + suffix)!
            _ = try ScriptHTTP.scriptRequest(URLRequest(url: protectedURL)) { r in
                precondition(r.url == protectedURL)
                return (nil, nil, URLError(.secureConnectionFailed))
            }
        }
        let ok = try ScriptHTTP.scriptRequest(req) { r in
            precondition(r.url == url)
            return (Data([42]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
        }
        precondition(ok.0 == Data([42]))
        print("JS public proxy fallback, Unicode, credentials, query, fragment and healthy origin passed")
    }
}
