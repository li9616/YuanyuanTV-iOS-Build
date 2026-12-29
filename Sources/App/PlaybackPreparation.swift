import Foundation
import Network
import TVCore

@MainActor
final class PlaybackNetwork {
    static let shared = PlaybackNetwork()
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { _ in }
        monitor.start(queue: DispatchQueue(label: "com.yuanyuan.tv.playback.network"))
    }

    var kind: PlaybackQuality.Network {
        let path = monitor.currentPath
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.wiredEthernet) { return .wired }
        return .other
    }

    var allowsPreparation: Bool {
        let path = monitor.currentPath
        let device = ProcessInfo.processInfo
        return path.status == .satisfied && !path.isConstrained && !path.isExpensive
            && !device.isLowPowerModeEnabled && device.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
}

extension PlaybackRoute {
    @MainActor var key: PlaybackQuality.Key? {
        station.map { .init($0, line: line.name, network: PlaybackNetwork.shared.kind) }
    }
}

struct PreparedStream: Sendable {
    let target: PlaybackTarget
    var playlist: (proxy: HLSProxy, url: URL)?
    var triedPlaylist = false

    @MainActor func release() {
        if let playlist { Task { await playlist.proxy.stop() } }
        if case .plugin(let channel) = target { PluginPlayback.release(channel.url) }
    }
}

// A detail view can own exactly one opening playlist. The player takes it once, including an in-flight load.
@MainActor
final class PlaybackPreparation {
    let key: StreamKey
    let prefetch: Bool
    let safe: Bool
    private var task: Task<PreparedStream, Error>?
    private var expiry: Task<Void, Never>?

    init?(
        route: PlaybackRoute, index: Int, resume: Double, client: MediaClient, tapped: Bool,
        allowsPreparation: @escaping @MainActor @Sendable () -> Bool = { PlaybackNetwork.shared.allowsPreparation }
    ) {
        guard let station = route.station, route.line.episodes.indices.contains(index) else { return nil }
        let line = route.line
        let listing = route.listing
        safe = station.canPrepare(line, index: index)
        guard tapped || (safe && allowsPreparation()) else { return nil }
        key = StreamKey(
            detail: .init(station: station, movie: listing.movie.id), line: line.name, episode: line.episodes[index])
        prefetch =
            safe
            && Opening.canPrefetch(
                live: false, drive: false, resume: resume, intro: PlaybackSkip.load(for: listing.id).opening)
        task = Task(priority: tapped ? .userInitiated : .utility) { [prefetch] in
            try Task.checkCancellation()
            let target = try await client.playback(for: route, index: index, intent: tapped ? .play : .prepare)
            var result = PreparedStream(target: target)
            if prefetch, !Task.isCancelled, case .media(let url, _) = target,
                url.pathExtension.lowercased() == "m3u8", allowsPreparation()
            {
                result.triedPlaylist = true
                let proxy = HLSProxy(headers: [:], prefetchVOD: true)
                do {
                    result.playlist = (proxy, try await proxy.start(url: url, patience: .adFiltering))
                } catch {
                    await proxy.stop()
                }
            }
            return result
        }
        if !tapped {
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                self?.cancel()
            }
        }
    }

    func matches(_ route: PlaybackRoute, index: Int, resume: Double) -> Bool {
        guard task != nil, let station = route.station, route.line.episodes.indices.contains(index) else {
            return false
        }
        let detail = DetailKey(station: station, movie: route.listing.movie.id)
        guard key == StreamKey(detail: detail, line: route.line.name, episode: route.line.episodes[index]) else {
            return false
        }
        let intro = PlaybackSkip.load(for: route.listing.id).opening
        let canPrefetch = safe && Opening.canPrefetch(live: false, drive: false, resume: resume, intro: intro)
        return prefetch == canPrefetch
    }

    func claim() {
        expiry?.cancel()
        expiry = nil
    }

    func take() async throws -> PreparedStream? {
        guard let task else { return nil }
        self.task = nil
        claim()
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func cancel() {
        claim()
        guard let task else { return }
        self.task = nil
        task.cancel()
        Task { (try? await task.value)?.release() }
    }
}
