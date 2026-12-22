// Compiled inside the pinned TVCore package alongside its QuickJS transport.
import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension ScriptHTTP {
    // Only public module and rule downloads may move to another host.
    static func scriptRequest(_ request: URLRequest, send: (URLRequest) throws -> Reply) throws -> Reply {
        guard request.httpMethod == "GET", let url = request.url, url.password == nil,
            ["js", "mjs"].contains(url.pathExtension.lowercased()),
            let file = GitHubMirrors.gitHubFile(url),
            (request.allHTTPHeaderFields ?? [:]).keys.allSatisfy({
                ["user-agent", "accept", "accept-language", "referer", "origin"].contains($0.lowercased())
            })
        else { return try send(request) }

        var first = request
        first.timeoutInterval = min(request.timeoutInterval, GitHubMirrors.patience)
        let original = try send(first)
        func usable(_ reply: Reply) -> Bool {
            guard let http = reply.1 as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                http.mimeType != "text/html", let data = reply.0
            else { return false }
            return !data.isEmpty
        }
        if usable(original) || (original.2 as? URLError)?.code == .cancelled { return original }
        if url == file && original.2.map(GitHubMirrors.unreachable) != true { return original }
        for candidate in [file] + GitHubMirrors.mirrors(of: file) where candidate != url {
            var retry = URLRequest(url: candidate, timeoutInterval: first.timeoutInterval)
            retry.httpShouldHandleCookies = false
            let response = try send(retry)
            if usable(response) || (response.2 as? URLError)?.code == .cancelled { return response }
            if candidate == file && response.2.map(GitHubMirrors.unreachable) != true { break }
        }
        return original
    }
}
