import AVFoundation
import TVCore
import UIKit

/// One episode owns its local adapters. Nothing here belongs in the saved library.
@MainActor
final class PluginPlayback {
    private static var probes: [PlaybackQuality.Key: Opening.DirectProbe] = [:]
    private let probeKey: PlaybackQuality.Key?
    private let prefetchVOD: Bool
    private let channel: TVCore.Channel
    private let resolve: LinkRenewal.Resolve
    private let renewal: LinkRenewal
    private var source: URL
    private var resolved = false
    private(set) var hasNativeItem = false
    private var output: URL
    private var proxy: HLSProxy?
    let isPlaylist: Bool
    private let playlist: (url: URL, headers: [String: String])?
    private var retried = false
    private var stopped = false

    init(
        _ channel: TVCore.Channel, probeKey: PlaybackQuality.Key? = nil, prefetchVOD: Bool = false,
        prepared: (proxy: HLSProxy, url: URL)? = nil, resolve: @escaping LinkRenewal.Resolve
    ) {
        self.probeKey = probeKey
        self.prefetchVOD = prefetchVOD
        self.channel = channel
        self.resolve = resolve
        renewal = LinkRenewal(resolve: resolve)
        source = channel.url
        output = prepared?.url ?? channel.url
        proxy = prepared?.proxy
        isPlaylist = Opening.isPlaylistProxy(channel.url)
        playlist = Opening.upstreamPlaylist(channel.url, headers: channel.headers)
        PluginConversionAhead.playbackChanged(true)
    }

    var canSwitchPlaylist: Bool { proxy != nil && !retried && (playlist != nil || prefetchVOD) }
    var usingBackup: Bool { playlist != nil && retried }
    var complexTracks: Bool { !channel.subtitles.isEmpty }
    var quality: String? { channel.quality }
    var mediaName: String {
        if isHLS { return "video.m3u8" }
        if Opening.format(source.lastPathComponent) != "other" { return source.lastPathComponent }
        return channel.name
    }

    var isDrive: Bool {
        source.scheme == CloudStreams.scheme || CloudStreams.isDriveCopy(source)
            || CloudStreams.playlistHeaders(for: source) != nil || CloudFiles.isFile(channel.url)
            || (EmbeddedJarHost.isPluginProxy(source) && EmbeddedJarHost.proxyRoute(source) == "drive")
            || Opening.isDriveLine(channel.group)
    }

    func pictureRequirement(_ item: AVPlayerItem) async -> Opening.Picture.Requirement {
        let name = await CloudStreams.source(for: source)?.name ?? source.lastPathComponent
        return Self.pictureRequirement(item, name: name, drive: isDrive)
    }

    static func pictureRequirement(_ item: AVPlayerItem, name: String, drive: Bool = false)
        -> Opening.Picture.Requirement
    {
        let video = item.presentationSize.width > 0 || item.tracks.contains { $0.assetTrack?.mediaType == .video }
        return .init(audioFile: CloudFile.kind(of: name) == .audio, videoTrack: video, drive: drive)
    }

    func needsVideoRepair(_ item: AVPlayerItem) async -> Bool {
        guard isDrive, !retried, !Remux.isRemuxed(output) else { return false }
        let hasVideo = item.presentationSize.width > 0 || item.tracks.contains { $0.assetTrack?.mediaType == .video }
        if isHLS {
            // Only inspect the segment header if AVPlayer didn't find a video track.
            guard !hasVideo else { return false }
            return await HLSPicture.hevcInTransportStream(output, headers: playbackHeaders)
        }
        guard output == source, ContainerRescue.handles(source),
            let tracks = try? await item.asset.loadTracks(withMediaType: .video)
        else { return false }
        // AVPlayer can report ready with only the audio track when a drive video codec is
        // unsupported. Do not wait for four more picture samples before repackaging it.
        if tracks.isEmpty {
            guard !hasVideo, let audio = try? await item.asset.loadTracks(withMediaType: .audio), !audio.isEmpty,
                CloudFile.kind(of: await CloudStreams.source(for: source)?.name ?? source.lastPathComponent) != .audio
            else { return false }
            return true
        }
        var refused = [String]()
        for track in tracks {
            guard (try? await track.load(.isPlayable)) == false,
                let formats = try? await track.load(.formatDescriptions), !formats.isEmpty
            else { return false }
            for format in formats {
                let code = CMFormatDescriptionGetMediaSubType(format)
                refused.append(
                    String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self))
            }
        }
        return Remux.showsPicture(refused)
    }

    var isHLS: Bool {
        isPlaylist || output.pathExtension.lowercased() == "m3u8" || CloudStreams.playlistHeaders(for: source) != nil
    }

    func prepare() async throws -> AVPlayerItem {
        defer { if stopped || Task.isCancelled { stop() } }
        try checkActive()
        if let proxy, proxy.serves(output) { return try makeItem() }
        // The native adapter reuses the opening response. Leave the JVM listener idle until needed.
        if let playlist {
            if let local = try await startPlaylist(playlist.url, headers: playlist.headers) {
                output = local
                return try makeItem()
            }
            retried = true
            return try await originalPlaylist()
        }
        if isPlaylist { return try await originalPlaylist() }
        try await resolveSource()
        output = try await prepareSource()
        try checkActive()
        return try makeItem()
    }

    func resolveSource() async throws {
        defer { if stopped || Task.isCancelled { stop() } }
        try checkActive()
        guard !resolved, !isPlaylist else { return }
        let host = EmbeddedJarHost.shared
        source = try await host.recoverProxy(source)
        if CloudFiles.isFile(source) { source = try await CloudFiles.prepare(source) }
        try checkActive()
        if EmbeddedJarHost.isPluginProxy(source),
            probeKey.flatMap({ Self.probes[$0] })?.allowed() != false
        {
            let media = await host.directMedia(source, opening: true)
            try checkActive()
            if let probeKey {
                if Self.probes.count >= 128, Self.probes[probeKey] == nil { Self.probes.removeAll() }
                Self.probes[probeKey, default: .init()].record(success: media != nil)
            }
            if let media {
                let address = source
                source = CloudStreams.register(media, renewal: renewal.renewal(length: media.length, name: media.name))
                {
                    await host.directMedia(address)
                }
            }
        }
        try checkActive()
        resolved = true
    }

    func prepareCompatibility(reusing: Bool) async throws -> CompatibilityPlayer.Input {
        hasNativeItem = false
        defer { if stopped || Task.isCancelled { stop() } }
        try checkActive()
        if let proxy, proxy.serves(output) { return .playlist(output) }
        if reusing {
            // Stopping the remuxer normally clears the very same drive cache mpv is about to read.
            if let bytes = Remux.handOff(output) {
                output = source
                let name = await CloudStreams.source(for: source)?.name ?? source.lastPathComponent
                if source.scheme == CloudStreams.scheme { return .bytes(SharedRemuxSource(bytes), name) }
                return .bytes(bytes, name)
            }
            if let proxy {
                self.proxy = nil
                await proxy.stop()
                try checkActive()
            }
            if output != source {
                Self.release(output)
                output = source
            }
        }
        if let playlist, let local = try await startPlaylist(playlist.url, headers: playlist.headers) {
            output = local
            return .playlist(local)
        }
        if isPlaylist {
            source = try await EmbeddedJarHost.shared.recoverProxy(source)
        } else if !reusing {
            try await resolveSource()
        }
        try checkActive()
        output = source
        let name = await CloudStreams.source(for: source)?.name ?? source.lastPathComponent
        if let bytes = await CloudStreams.remuxSource(for: source) {
            // The episode owns this cache. A retiring mpv must not clear it under AVPlayer.
            return .bytes(SharedRemuxSource(bytes), name)
        }
        guard Catalog.webURL(source.absoluteString) != nil else {
            throw MediaError("兼容内核无法读取这条线路，请切换到系统内核。")
        }
        if isHLS || HLSProxy.isLoopbackPlaylist(source) {
            // mpv's HTTP reader only sees the local playlist. The proxy owns all upstream headers.
            guard let local = try await startPlaylist(source, headers: playbackHeaders) else {
                throw MediaError("兼容内核无法打开播放列表，请重试或切换线路。")
            }
            output = local
            await proxy?.renewsLive(with: resolve)
            return .playlist(local)
        }
        let fresh = renewal.renewal(length: nil, name: name)
        let bytes = try await Remux.httpSource(source, headers: headers, renewal: fresh)
        return .bytes(bytes, name)
    }

    private func originalPlaylist() async throws -> AVPlayerItem {
        source = try await EmbeddedJarHost.shared.recoverProxy(source)
        try checkActive()
        output = source
        return try makeItem(mimeType: MediaSniff.Kind.hlsPlaylist.mimeType)
    }

    private func startPlaylist(_ url: URL, headers: [String: String]) async throws -> URL? {
        let adapter = HLSProxy(headers: headers, prefetchVOD: prefetchVOD && !isDrive)
        proxy = adapter
        do {
            let local = try await adapter.start(url: url, patience: .adFiltering)
            try checkActive()
            return local
        } catch {
            proxy = nil
            await adapter.stop()
            try checkActive()
            return nil
        }
    }

    private func prepareSource() async throws -> URL {
        if Remux.isRemuxed(source) { return source }
        if source.scheme == CloudStreams.scheme, await CloudStreams.needsRemux(source),
            let bytes = await CloudStreams.remuxSource(for: source)
        {
            return try await remux(bytes)
        }
        guard Catalog.webURL(source.absoluteString) != nil else { return source }
        let fresh = renewal.renewal(length: nil, name: source.lastPathComponent)
        if Remux.handles(name: source.lastPathComponent) || DiscImage.handles(name: source.lastPathComponent) {
            let bytes: any RemuxSource
            do {
                bytes = try await Remux.httpSource(source, headers: channel.headers, renewal: fresh)
            } catch is Remux.NoByteRanges {
                if FLVLive.names(source) {
                    do {
                        return try await FLVLive.open(source, headers: channel.headers, renew: resolve)
                    } catch is FLVLive.NotFLV { return source }
                }
                return try await PlaybackRescue.open(source, headers: headers, trouble: .ignoredRange).url
            }
            return try await remux(bytes)
        }
        if Remux.hidesName(source), !EmbeddedJarHost.isPluginProxy(source),
            let bytes = await Remux.sniffedSource(source, headers: channel.headers, renewal: fresh)
        {
            return try await remux(bytes)
        }
        let ext = source.pathExtension.lowercased()
        if ext == "mpd", let master = await ContainerRescue.dashManifest(source, headers: channel.headers) {
            return master
        }
        if HLSProxy.isLoopbackPlaylist(source)
            || ext == "m3u8" && (prefetchVOD || !headers.isEmpty) && CloudStreams.playlistHeaders(for: source) == nil
        {
            if let local = try await startPlaylist(source, headers: headers) {
                await proxy?.renewsLive(with: resolve)
                return local
            }
        }
        return source
    }

    private func remux(_ bytes: any RemuxSource) async throws -> URL {
        if stopped || Task.isCancelled {
            await bytes.close()
            throw CancellationError()
        }
        Remux.screenCaptured = UIApplication.shared.connectedScenes.contains {
            ($0 as? UIWindowScene)?.traitCollection.sceneCaptureState == .active
        }
        let video = SubtitleMatch.episode(channel.name) == nil ? source.lastPathComponent : channel.name
        let subtitles = SubtitleMatch.candidates(channel.subtitles, video: video)
        return try await Remux.open(bytes, subtitles: Array(subtitles.prefix(8)), headers: channel.headers)
    }

    private var headers: [String: String] {
        channel.headers.merging(CloudStreams.playlistHeaders(for: source) ?? [:]) { $1 }
    }

    private var playbackHeaders: [String: String] {
        // Never forward upstream credentials to a local adapter. The plugin listener rejects Origin.
        if output != source { return [:] }
        return isPlaylist ? headers.filter { ["user-agent", "referer"].contains($0.key.lowercased()) } : headers
    }

    private func makeItem(mimeType: String? = nil) throws -> AVPlayerItem {
        let asset: AVURLAsset
        if let registered = CloudStreams.asset(for: output) ?? CENCStreams.asset(for: output)
            ?? DashStreams.asset(for: output) ?? LiveRepair.asset(for: output)
        {
            asset = registered
        } else {
            guard Catalog.webURL(output.absoluteString) != nil else { throw MediaError("这条线路没有可用的媒体流，请换一条线路。") }
            let fields = playbackHeaders
            var options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": fields]
            if let agent = fields.first(where: { $0.key.lowercased() == "user-agent" })?.value, !agent.isEmpty {
                options[AVURLAssetHTTPUserAgentKey] = agent
            }
            if let hint = mimeType ?? MediaTypeHint.mimeType(for: output) {
                options[AVURLAssetOverrideMIMETypeKey] = hint
            }
            let url = output == source && !isPlaylist && fields.isEmpty ? HostRedirects.shared.rewrite(output) : output
            assert(output == source || fields.isEmpty)
            asset = AVURLAsset(url: url, options: options)
        }
        let item = AVPlayerItem(asset: asset)
        hasNativeItem = true
        if output.scheme == CENCStreams.scheme {
            item.preferredForwardBufferDuration = CENCStreams.forwardBufferDuration
        }
        return item
    }

    func reconnect() throws -> AVPlayerItem {
        try checkActive()
        return try makeItem(mimeType: isPlaylist && output == source ? MediaSniff.Kind.hlsPlaylist.mimeType : nil)
    }

    /// Only an opening failure may replace the item. A failed retry returns control to the viewer.
    func retry(_ error: Error?, decoding: Bool = false) async throws -> AVPlayerItem? {
        guard !retried else { return nil }
        try checkActive()
        retried = true
        defer { if stopped || Task.isCancelled { stop() } }
        var hint: String?
        let code = (error as? AVError)?.code
        let repackage = decoding || code == .decodeFailed || code == .decoderNotFound
        if repackage, isHLS, !Remux.isRemuxed(output) {
            output = try await HLSRemux.open(output, headers: playbackHeaders)
        } else if let proxy {
            self.proxy = nil
            await proxy.stop()
            try checkActive()
            if playlist != nil { return try await originalPlaylist() }
            output = source
        } else if isPlaylist {
            return nil
        } else if output == source, ContainerRescue.handles(source) {
            if PlaybackRescue.trouble(error) == .ignoredRange, Catalog.webURL(source.absoluteString) != nil {
                output = try await PlaybackRescue.open(source, headers: headers, trouble: .ignoredRange).url
            } else if repackage || ContainerRescue.refusedContainer(error) {
                let fresh = renewal.renewal(length: nil, name: source.lastPathComponent)
                switch await ContainerRescue.plan(
                    for: source, headers: headers, hinted: repackage || MediaTypeHint.mimeType(for: source) != nil,
                    renewal: fresh)
                {
                case .dash(let url), .live(let url): output = url
                case .repackage(let bytes): output = try await remux(bytes)
                case .mimeType(let mime):
                    MediaTypeHint.set(mime, for: source)
                    hint = mime
                case .webPage: throw MediaError("片源返回了网页，请切换播放线路。")
                case .nothing: return nil
                }
            } else {
                return nil
            }
        } else {
            return nil
        }
        try checkActive()
        return try makeItem(mimeType: hint)
    }

    var receivedBytes: Int64? {
        proxy?.stats.snapshot.received ?? CloudStreams.transfer(for: source)?.received
            ?? Remux.transfer(for: output)?.received
    }

    func setDuration(_ seconds: Double) {
        if source.scheme == CloudStreams.scheme { CloudStreams.setDuration(seconds, for: source) }
    }

    func setPosition(_ seconds: Double) {
        if source.scheme == CENCStreams.scheme { CENCStreams.updatePosition(for: source, seconds: seconds) }
    }

    private func checkActive() throws {
        if stopped || Task.isCancelled { throw CancellationError() }
    }

    static func release(_ url: URL) {
        if PlaybackRescue.owns(url) { PlaybackRescue.stop(url) } else if Remux.isRemuxed(url) { Remux.stop(url) }
        CloudStreams.stop(url)
        CENCStreams.stop(url)
    }

    func stop() {
        if !stopped { PluginConversionAhead.playbackChanged(false) }
        stopped = true
        if let proxy {
            self.proxy = nil
            Task { await proxy.stop() }
        }
        if source != output { Self.release(output) }
        Self.release(source)
    }
}
