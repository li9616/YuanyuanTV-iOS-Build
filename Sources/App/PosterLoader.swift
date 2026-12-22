// Adapted from jo32/tvbox-silicon App/GlassKit.swift (GPL-3.0-only).
import ImageIO
import SwiftUI
import TVCore

actor PosterLoader {
    static let shared = PosterLoader()

    private struct Pending {
        let task: Task<UIImage, Error>
        var consumers: Set<UUID>
    }

    private let images = NSCache<NSString, UIImage>()
    private var pending: [String: Pending] = [:]
    private let http: HTTPClient

    func cacheSize() -> Int {
        MediaCache.shared.summary().bytes
    }

    func clearCache() -> Int {
        for entry in pending.values { entry.task.cancel() }
        pending.removeAll()
        images.removeAllObjects()
        MediaCache.shared.clear()
        return cacheSize()
    }

    init() {
        images.countLimit = 96
        images.totalCostLimit = 48 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        http = HTTPClient(session: URLSession(configuration: configuration))
    }

    func image(_ resource: PosterResource) async throws -> UIImage {
        try Task.checkCancellation()
        let key = resource.cacheKey
        if let image = images.object(forKey: key as NSString) { return image }
        let consumer = UUID()
        let task: Task<UIImage, Error>
        if var waiting = pending[key], !waiting.task.isCancelled {
            waiting.consumers.insert(consumer)
            task = waiting.task
            pending[key] = waiting
        } else {
            let ticket = MediaCache.shared.ticket()
            let started = Task { try await fetch(resource, key: key, ticket: ticket) }
            pending[key] = Pending(task: started, consumers: [consumer])
            task = started
        }
        defer { release(key: key, consumer: consumer) }
        return try await withTaskCancellationHandler(
            operation: {
                try Task.checkCancellation()
                let image = try await task.value
                try Task.checkCancellation()
                if !task.isCancelled, let bitmap = image.cgImage {
                    images.setObject(image, forKey: key as NSString, cost: bitmap.bytesPerRow * bitmap.height)
                }
                return image
            },
            onCancel: {
                Task { await self.release(key: key, consumer: consumer) }
            })
    }

    private func release(key: String, consumer: UUID) {
        guard var waiting = pending[key], waiting.consumers.remove(consumer) != nil else { return }
        if waiting.consumers.isEmpty {
            waiting.task.cancel()
            pending[key] = nil
        } else {
            pending[key] = waiting
        }
    }

    private func fetch(_ resource: PosterResource, key: String, ticket: MediaCache.Ticket) async throws -> UIImage {
        try Task.checkCancellation()
        let disk = MediaCache.shared
        let url = resource.url
        let inline = PosterResource.isInline(url)
        if !inline, let data = disk.data(for: key, kind: .artwork), let image = decode(data) { return image }
        let data: Data
        if let bytes = try await SpiderProxy.data(for: url) {
            data = bytes
        } else {
            guard inline || Catalog.webURL(url.absoluteString) != nil else { throw URLError(.badURL) }
            var headers = resource.headers
            if !headers.keys.contains(where: { $0.lowercased() == "user-agent" }) {
                headers["User-Agent"] =
                    "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
            }
            do {
                data = try await http.get(url, headers: headers, limit: MediaClient.limit).0
            } catch {
                try Task.checkCancellation()
                guard EmbeddedJarHost.isPluginProxy(url) else { throw error }
                let recovered = try await EmbeddedJarHost.shared.recoverProxy(url)
                try Task.checkCancellation()
                data = try await http.get(recovered, headers: headers, limit: MediaClient.limit).0
            }
        }
        try Task.checkCancellation()
        guard let image = decode(data) else { throw URLError(.cannotDecodeContentData) }
        if !inline { disk.store(data, for: key, kind: .artwork, ttl: 30 * 86400, ticket: ticket) }
        return image
    }

    private func decode(_ data: Data) -> UIImage? {
        guard data.count <= MediaClient.limit,
            let source = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 720,
                    kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image)
    }
}
