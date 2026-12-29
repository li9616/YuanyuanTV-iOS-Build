#if DEBUG && targetEnvironment(simulator)
    import AVFoundation
    import Combine
    import UIKit
    import SwiftUI
    import TVCore
    import VideoToolbox

    private final class ChartFixture: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url,
                url.path.hasSuffix("/movie_hot_gaia/items") || url.path.hasSuffix("/tv_hot/items")
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            // The first TV page must not have to wait for a hung relay to time out.
            if url.path.hasSuffix("/tv_hot/items"), url.host != "m.douban.com" { return }
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["x-yingxia-proxy": "test"])!
            let json = #"{"subject_collection_items":[{"id":"123","title":"Tide","type":"movie"}]}"#
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @MainActor
    enum PlaybackProbe {
        private static var stage = "start"
        static let seekRequest = PassthroughSubject<Double, Never>()

        struct Presentation: Identifiable {
            let id = UUID()
            let screen: PlayerScreen
        }

        private static var opened: ContinuousClock.Instant?

        private static var positions: [Double] = []

        static func beganPlaying(at seconds: Double) {
            guard let opened else { return }
            positions.append(seconds)
            report("selected to playing \(opened.duration(to: .now))")
            self.opened = nil
        }

        private static var started = false

        static func start(_ presentation: Binding<Presentation?>) {
            guard !started else { return }
            started = true
            // Presenting the full-screen player cancels tasks attached to the underlying view.
            Task { await run(presentation) }
        }

        private static func run(_ presentation: Binding<Presentation?>) async {
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-testPluginWarmUp") {
                do {
                    try await checkWarmUp()
                    report("WARM PASS")
                } catch { report("FAIL \(stage) \(error.localizedDescription)") }
                return
            }
            if arguments.contains("-testCachedHome") {
                do {
                    try await checkRestart()
                    report("RESTART PASS")
                } catch { report("FAIL \(stage) \(error.localizedDescription)") }
                return
            }
            guard arguments.contains("-testLocalPlugins") else { return }
            do {
                try await checkLibraryWrites()
                try checkEpisodeLayout()
                let client = MediaClient()
                stage = "import"
                let document = try await client.subscription(at: URL(string: "http://127.0.0.1:18746/source.json")!)
                var library = Library()
                try library.install(document, name: "Test", url: nil)
                guard let feed = library.feeds.first, document.sites.count == 6 else {
                    throw MediaError("missing sites")
                }
                library.allowPlugins(true, for: feed.id)
                guard let live = library.stations.first(where: { $0.site == nil }) else {
                    throw MediaError("missing playlist")
                }
                stage = "live playlist"
                let playlist = try await client.page(at: live, for: .home)
                guard let video = playlist.movies.first, video.name == "Tide",
                    let line = video.lines.first,
                    case .plugin(let channel) = try await client.playback(for: live.id, at: live, line: line, index: 0),
                    channel.headers["User-Agent"] == "LocalVideo", channel.url.path == "/Tide.mp4"
                else { throw MediaError("incorrect playlist headers or relative URL") }
                report(stage)
                stage = "index"
                guard let index = library.station(.site(feed.id, "index")) else { throw MediaError("missing index") }
                var cards = [Movie]()
                try await client.loadHome(at: index, force: true) { cards = $0.page.movies }
                guard cards.count == 2, cards.first?.name == "潮汐 三体", cards.last?.folder == true else {
                    throw MediaError("missing title without ID or folder")
                }
                report(stage)
                stage = "cross-site"
                let started = ContinuousClock.now
                var fast: Movie?
                var order = [String]()
                var hits = Set<String>()
                var failed = Set<String>()
                await client.search("  潮汐 三體  ", in: library.searchSources(for: index)) { station, movies, error in
                    order.append(station.name)
                    if let error {
                        if error.contains("503") {
                            failed.insert(station.name)
                        } else {
                            report("error \(station.name) \(error)")
                        }
                    } else if station.name == "Pan", let folder = movies.first {
                        fast = folder
                        report("fast folder \(started.duration(to: .now))")
                    } else if movies.first?.name == "Tide" {
                        hits.insert(station.name)
                    }
                }
                guard hits == ["Java", "JavaScript"], failed == ["Broken"] else {
                    throw MediaError("unexpected matches \(hits) and failures \(failed)")
                }
                guard let fast, let pan = library.station(.site(feed.id, "fast")),
                    let ready = order.firstIndex(of: "Pan"), let slow = order.firstIndex(of: "Slow"), ready < slow,
                    try await client.page(at: pan, for: .category(fast.id, 1)).movies.first?.id
                        == "https://drive.uc.cn/s/test"
                else { throw MediaError("direct result blocked or wrong folder \(order)") }
                report(stage)
                stage = "plugin verification notice"
                guard let jar = library.station(.site(feed.id, "jar")) else { throw MediaError("missing test JAR") }
                do {
                    _ = try await client.searchPage(at: jar, keyword: "pending", number: 1)
                    throw MediaError("verification notice became a search hit")
                } catch  where error.localizedDescription.contains("插件验证") {}
                guard await client.recentSearch.page(at: jar, keyword: "pending") == nil else {
                    throw MediaError("cached a verification notice")
                }
                report(stage)
                stage = "repeat search"
                let repeated = ContinuousClock.now
                var replayed = Set<String>()
                let previous = library.searchSources(for: index).filter {
                    ["Pan", "Java", "JavaScript"].contains($0.name)
                }
                await client.search("潮汐 三体", in: previous) { site, movies, error in
                    if error == nil && !movies.isEmpty { replayed.insert(site.name) }
                }
                guard replayed == ["Pan", "Java", "JavaScript"] else { throw MediaError("missing repeat matches") }
                report("repeat search \(repeated.duration(to: .now))")
                try await checkSearchWindow(client: client, pan: pan)
                try await checkJarSearch(client: client)
                try await checkFanHome()
                try await checkSharedPoster()
                let proxy = URL(string: "http://127.0.0.1:18746/test/media?do=m3u8&seg=1")!
                try await checkFrame(TVCore.Channel(name: "Tide", url: proxy), name: "HLS", selected: .now)
                let countURL = URL(string: "http://127.0.0.1:18746/playlist-count")!
                let (count, _) = try await URLSession.shared.data(from: countURL)
                guard count == Data("1".utf8) else { throw MediaError("repeated HLS playlist fetch") }
                report("HLS playlist fetched once")
                try await checkPreparation(client)
                let sample = try await prepareSample(offlineAudio: arguments.contains("-offlineAudio"))
                try await checkDriveRetry(sample)
                try await checkUnsupportedVideo()
                try await checkSearchLayout(document, playlist: playlist, sample: sample)
                // A restored VOD home opens on launch too. Keep it off the JAR being warmed.
                library.select(.site(feed.id, "slow"))
                library.select(live.id)
                library.toggleFavorite(Listing(origin: live.id, movie: video))
                library.record(
                    .sample, line: Listing.sample.movie.lines[0], index: 0, seconds: 8, duration: 24, finished: false)
                try library.save(to: testLibrary)
                for station in library.stations where ["jar", "js"].contains(station.site?.key ?? "") {
                    stage = station.name + " home"
                    var page: Page?
                    try await client.loadHome(at: station, force: true) { page = $0.page }
                    guard page?.categories.first?.id == "films", let card = page?.movies.first, card.name == "Tide"
                    else {
                        throw MediaError("missing home")
                    }
                    stage = station.name + " poster"
                    try await checkPoster(card)
                    report(stage)
                    stage = station.name + " category"
                    let category = try await client.page(
                        at: station, for: .category("films", 1), filters: ["year": "2026"])
                    guard category.movies.count == 1 else { throw MediaError("missing category") }
                    stage = station.name + " search"
                    let search = try await client.page(at: station, for: .search("Tide", 1))
                    guard let movie = search.movies.first else { throw MediaError("missing search result") }
                    stage = station.name + " detail"
                    let item = try await client.details(for: Listing(origin: station.id, movie: movie), at: station)
                    let detailID = station.site?.plugin == .jar ? "share" : "video"
                    guard item.movie.id == "share", item.movie.lines.count == 2, let line = item.movie.lines.last,
                        line.episodes.count == 2,
                        item.movie.lines.flatMap(\.episodes).allSatisfy({ $0.videoID == detailID })
                    else { throw MediaError("incorrect episode groups") }
                    if let site = station.site, site.plugin == .jar {
                        // Clear the spider's previous detail. A recreated spider needs the share ID to reopen it.
                        let source = try station.pluginClient()
                        let reset = try await EmbeddedJarHost.shared.request(
                            site: source.site, jarURL: site.api, params: ["ids": "other"], http: source.http,
                            configurationOrigin: source.origin)
                        guard reset["list"]?.array?.isEmpty == true else { throw MediaError("stale JAR detail") }
                    }
                    stage = station.name + " resolve"
                    let selected = ContinuousClock.now
                    let target = try await client.playback(for: station.id, at: station, line: line, index: 1)
                    report("\(station.name) link \(selected.duration(to: .now))")
                    guard case .plugin(let channel) = target, channel.headers["X-Player"] == "LocalVideo",
                        channel.url.lastPathComponent == "Tide.mp4"
                    else { throw MediaError("incorrect playback target") }
                    try await checkFrame(channel, name: station.name, selected: selected)
                }
                try await checkPluginPlaylists(presentation)
                try await checkMissingPicture(presentation)
                try await checkPictureLoss(presentation)
                try await checkCompatibility(sample, presentation)
                try await checkPlayerScreen(
                    client: client, library: library, sample: sample, presentation: presentation)
                stage = "Python, CatPawOpen and gateway"
                try await ScriptHostsProbe.run()
                report(stage)
                report("PASS")
            } catch { report("FAIL \(stage) \(error.localizedDescription)") }
        }

        private static func checkLibraryWrites() async throws {
            stage = "ordered library writes"
            let url = URL.documentsDirectory.appendingPathComponent("save-test-\(UUID()).json")
            let store = AppStore(location: url)
            for _ in 0..<500 where !store.ready { try await Task.sleep(for: .milliseconds(10)) }
            guard store.ready, store.warning == nil else { throw MediaError("library not ready") }
            let line = Listing.sample.movie.lines[0]
            for position in 1...12 {
                store.change(historyOnly: true) {
                    $0.record(.sample, line: line, index: 0, seconds: Double(position), duration: 24, finished: false)
                }
            }
            store.change {
                $0.forget()
                $0.toggleFavorite(.sample)
            }
            for _ in 0..<500 where store.pendingWrites > 0 { try await Task.sleep(for: .milliseconds(10)) }
            let restored = try Library.read(from: url)
            guard store.pendingWrites == 0, store.warning == nil, restored.history.isEmpty,
                restored.favorites == [.sample]
            else { throw MediaError("stale save overwrote the library") }
            report(stage)
        }

        private static func prepareSample(offlineAudio: Bool) async throws -> URL {
            stage = "preview clip"
            guard let sample = Bundle.main.url(forResource: "Tide", withExtension: "mp4") else {
                throw MediaError("missing preview clip")
            }
            guard offlineAudio else { return sample }
            // Codemagic's virtual audio output can block AVPlayer before the first video frame.
            stage = "offline audio"
            let asset = AVURLAsset(url: sample)
            guard let audio = try await asset.loadTracks(withMediaType: .audio).first else {
                throw MediaError("missing audio track")
            }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            guard reader.canAdd(output) else { throw MediaError("cannot decode audio") }
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? MediaError("audio reader failed") }
            var samples = 0
            while let buffer = output.copyNextSampleBuffer() { samples += CMSampleBufferGetNumSamples(buffer) }
            guard reader.status == .completed, abs(samples - 24 * 44100) <= 2048 else {
                throw reader.error ?? MediaError("incomplete audio \(samples)")
            }
            report("offline audio decoded \(samples)")

            stage = "video track export"
            let movie = AVMutableComposition()
            guard let video = try await asset.loadTracks(withMediaType: .video).first,
                let track = movie.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw MediaError("missing video track") }
            try track.insertTimeRange(try await video.load(.timeRange), of: video, at: .zero)
            let clip = URL.documentsDirectory.appendingPathComponent("Tide-video.mp4")
            if FileManager.default.fileExists(atPath: clip.path) { try FileManager.default.removeItem(at: clip) }
            guard let session = AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough) else {
                throw MediaError("cannot export video")
            }
            session.outputURL = clip
            session.outputFileType = .mp4
            await session.export()
            guard session.status == .completed else { throw session.error ?? MediaError("video export failed") }
            return clip
        }

        private static func checkFanHome() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ChartFixture.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let client = MediaClient(session: session)
            for key in ["fan-home", "fan-first"] {
                stage = "chart fallback \(key)"
                let json = """
                    {"spider":"http://127.0.0.1:18746/local.jar","sites":[
                    {"key":"\(key)","name":"Index","type":3,"api":"csp_LocalVideo","indexs":1},
                    {"key":"jar","name":"Java","type":3,"api":"csp_LocalVideo"}]}
                    """
                var document = try Catalog.subscription(Data(json.utf8), base: FeedPreset.fan.url)
                // Exercise the real iOS plugin error path using a local test spider in place of DouDouGuard.
                document.sites[0].publicCharts = true
                var library = Library()
                let feed = try library.install(document, name: "Test", url: FeedPreset.fan.url)
                library.allowPlugins(true, for: feed.id)
                guard let station = library.homeStation else { throw MediaError("missing index") }
                var updates = [StationHome]()
                try await client.loadHome(at: station, force: true) { updates.append($0) }
                if key == "fan-first" {
                    guard updates.first?.page.categories.first?.id == "films",
                        updates.first?.page.movies.isEmpty == true, updates.first?.category == ""
                    else { throw MediaError("JAR categories did not precede recommendations") }
                }
                let home = updates.last
                guard home?.page.movies.first?.name == "Tide", home?.page.categories == Category.charts,
                    home?.category == Category.charts[0].id, library.searchSources(for: station).first?.name == "Java"
                else { throw MediaError("missing fallback chart or original search") }
                report(stage)
            }
            stage = "public chart preview and reuse"
            AnswerCache.shared.remove(MediaClient.movieChartKey)
            defer { AnswerCache.shared.remove(MediaClient.movieChartKey) }
            for (preset, api) in [(FeedPreset.wang, "csp_NewDouBanGuard"), (.fish, "csp_PianDan")] {
                let json = """
                    {"spider":"./site.jar","sites":[{"key":"Douban","type":3,"api":"\(api)","indexs":1}]}
                    """
                let document = try Catalog.subscription(Data(json.utf8), base: preset.url)
                var library = Library()
                let feed = try library.install(document, name: preset.name, url: preset.url)
                library.allowPlugins(true, for: feed.id)
                guard let station = library.homeStation else { throw MediaError("missing public chart") }
                var updates = [StationHome]()
                try await client.loadHome(at: station, force: false) { updates.append($0) }
                let first = Category.charts[0].id
                guard updates.map({ $0.page.movies.count }) == (preset == .wang ? [0, 1] : [1]),
                    updates.allSatisfy({ $0.page.categories == Category.charts && $0.category == first }),
                    updates.last?.page.movies.first?.name == "Tide"
                else { throw MediaError("chart preview or cache reuse failed") }
                updates.removeAll()
                try await client.loadHome(at: station, force: true, keepingVisible: true) { updates.append($0) }
                guard updates.count == 1, updates.first?.page.movies.first?.name == "Tide" else {
                    throw MediaError("refresh replaced the visible grid before completion")
                }
            }
            let started = ContinuousClock.now
            let rows = try await DoubanCatalog.items(.television, session: session)
            guard rows.first?.title == "Tide", started.duration(to: .now) < .seconds(4) else {
                throw MediaError("slow relay blocked the public chart")
            }
            report(stage)
        }

        private static func driveChannel(_ sample: URL, path: String) throws -> TVCore.Channel {
            let size = try sample.resourceValues(forKeys: [.fileSizeKey]).fileSize!
            let file = CloudStreams.Source(
                url: URL(string: "http://127.0.0.1:18746/\(path)")!, headers: ["X-Player": "LocalVideo"],
                length: size, name: "Tide.mp4")
            return TVCore.Channel(name: "Tide", group: "优汐", url: CloudStreams.register(file) { nil })
        }

        private static func checkDriveRetry(_ sample: URL) async throws {
            stage = "drive front index"
            let fixture = CloudStreams.Source(
                url: URL(string: "http://127.0.0.1:18746/test/drive/front.mp4")!,
                headers: [:], length: 8 << 20, name: "front.mp4")
            let front = CloudStreams.register(fixture) { nil }
            defer { CloudStreams.stop(front) }
            guard !(await CloudStreams.needsRemux(front)) else { throw MediaError("unexpected remux") }

            stage = "drive compatibility"
            let size = try sample.resourceValues(forKeys: [.fileSizeKey]).fileSize!
            let channel = try driveChannel(sample, path: "Tide.mp4")
            let adapter = PluginPlayback(channel) { nil }
            defer { adapter.stop() }
            let first = try await adapter.prepare()
            guard (first.asset as? AVURLAsset)?.url == channel.url,
                await adapter.pictureRequirement(first) == .driveVideo,
                !(await adapter.needsVideoRepair(first)),
                let replacement = try await adapter.retry(nil, decoding: true),
                let url = (replacement.asset as? AVURLAsset)?.url, Remux.isRemuxed(url),
                try await adapter.retry(nil, decoding: true) == nil
            else { throw MediaError("incorrect drive retry") }
            try await checkFrame(replacement, name: "drive compatibility", selected: .now)
            stage = "drive remux handoff"
            // This fixture fits in one chunk. Switching from AVPlayer to Remux must reuse that download.
            guard let received = adapter.receivedBytes, received > 0, received <= Int64(size) else {
                throw MediaError("drive bytes fetched twice during native retry")
            }
            let input = try await adapter.prepareCompatibility(reusing: true)
            guard case .bytes(let file, let name) = input, name == "Tide.mp4", !Remux.isRemuxed(url) else {
                throw MediaError("missing drive source after handoff")
            }
            // Let the old remux thread exit before checking that the cached header is still readable.
            try await Task.sleep(for: .milliseconds(300))
            let header = try await file.read(at: 0, count: 8)
            let after = adapter.receivedBytes
            await input.close()
            // Closing the retiring mpv input cannot invalidate the AVPlayer session's cache.
            guard let resumed = await CloudStreams.remuxSource(for: channel.url),
                try await resumed.read(at: 0, count: 8) == header, adapter.receivedBytes == after,
                header.suffix(4) == Data("ftyp".utf8), received == after
            else {
                throw MediaError("drive header fetched twice during handoff")
            }
            report(stage)
            adapter.stop()
            guard !Remux.isRemuxed(url) else { throw MediaError("leaked drive adapter") }
            let firstChunk = Int64(ProcessInfo.processInfo.arguments.contains("-cloudChunk1MiB") ? 1 : 2) << 20
            try await waitForPlayer("drive front index received", seconds: 5) {
                guard let bytes = CloudStreams.transfer(for: front)?.received, bytes <= firstChunk else {
                    throw MediaError("unexpected drive range for front index")
                }
                return bytes == firstChunk
            }
        }

        private static func checkUnsupportedVideo() async throws {
            stage = "drive AVC3"
            let url = URL(string: "http://127.0.0.1:18746/remux-avc3.mp4")!
            let adapter = PluginPlayback(TVCore.Channel(name: "AVC3", group: "夸父", url: url)) { nil }
            defer { adapter.stop() }
            let item = try await adapter.prepare()
            guard let track = try await item.asset.loadTracks(withMediaType: .video).first else {
                throw MediaError("missing AVC3 video")
            }
            let supported = try await track.load(.isPlayable)
            let repair = await adapter.needsVideoRepair(item)
            guard repair != supported else { throw MediaError("wrong AVC3 playback path") }
            if repair {
                guard let next = try await adapter.retry(nil, decoding: true),
                    let master = (next.asset as? AVURLAsset)?.url, Remux.isRemuxed(master)
                else { throw MediaError("missing AVC3 rescue") }
                let (data, _) = try await URLSession.shared.data(from: master)
                let playlist = String(decoding: data, as: UTF8.self)
                guard playlist.contains("avc1."), playlist.contains("RESOLUTION=320x180") else {
                    throw MediaError("missing AVC1 picture after rescue")
                }
            }
            report("drive AVC3 \(repair ? "repackaged" : "native")")

            stage = "drive HEVC"
            let hls = URL(string: "http://127.0.0.1:18746/remux-hevc-ts.m3u8")!
            let stream = PluginPlayback(TVCore.Channel(name: "HEVC", group: "优汐", url: hls)) { nil }
            defer { stream.stop() }
            let first = try await stream.prepare()
            guard await stream.pictureRequirement(first) == .driveVideo,
                await stream.needsVideoRepair(first),
                let next = try await stream.retry(nil, decoding: true),
                let master = (next.asset as? AVURLAsset)?.url, Remux.isSegmented(master)
            else { throw MediaError("missing HEVC rescue") }
            let (data, _) = try await URLSession.shared.data(from: master)
            let playlist = String(decoding: data, as: UTF8.self)
            // The simulator converts this 8-bit picture to AVC when HEVC hardware decoding is unavailable.
            let codec = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? "hvc1." : "avc1."
            guard playlist.contains(codec), playlist.contains("RESOLUTION=320x180"), playlist.contains("\n0.m3u8\n")
            else {
                throw MediaError("missing \(codec) picture after HEVC rescue: \(playlist)")
            }
            let video = master.deletingLastPathComponent().appending(path: "0.m3u8")
            try await checkFrame(AVPlayerItem(url: video), name: "drive HEVC", selected: .now)
            report("drive HEVC output \(codec)")
            report("drive HEVC repackaged")
        }

        private static func checkMissingPicture(_ presentation: Binding<Presentation?>) async throws {
            stage = "missing drive picture"
            let previous = PlayerEngine.current
            PlayerEngine.current = .avPlayer
            defer { PlayerEngine.current = previous }
            let url = URL(string: "http://127.0.0.1:18746/test/drive/delayed.mp4")!
            let channel = TVCore.Channel(name: "Tide", url: url)
            let screen = PlayerScreen(
                title: "Tide", lineName: "Drive", queue: ["1"], startIndex: 0, resume: 0,
                resolve: { _, _ in .plugin(channel) }, progress: { _, _, _, _ in })
            presentation.wrappedValue = Presentation(screen: screen)
            defer { presentation.wrappedValue = nil }
            for _ in 0..<200 where playerSurface?.video.player == nil { try await Task.sleep(for: .milliseconds(25)) }
            guard let surface = playerSurface, let player = surface.video.player, let first = player.currentItem,
                !surface.video.isReadyForDisplay, player.isMuted
            else { throw MediaError("could not simulate missing picture") }
            // Withhold the first display signal but keep the video-only simulator clip's clock running.
            surface.readiness = nil
            var advanced = false
            for _ in 0..<250 {
                try await Task.sleep(for: .milliseconds(100))
                if player.currentItem === first {
                    guard player.isMuted else { throw MediaError("sound without drive picture") }
                    if player.currentTime().seconds > 0.5 { advanced = true }
                } else if let current = player.currentItem, let local = (current.asset as? AVURLAsset)?.url,
                    Remux.isRemuxed(local), playerSurface?.video.player === player,
                    playerSurface?.video.isReadyForDisplay == true, player.timeControlStatus == .playing,
                    !player.isMuted
                {
                    guard advanced else { throw MediaError("drive clock never started") }
                    report("drive missing picture recovered")
                    presentation.wrappedValue = nil
                    for _ in 0..<40 where playerSurface != nil { try await Task.sleep(for: .milliseconds(50)) }
                    return
                }
            }
            throw MediaError("drive picture did not recover")
        }

        private static func waitForPlayer(_ name: String, seconds: Int = 12, until ready: () throws -> Bool)
            async throws
        {
            stage = name
            for _ in 0..<(seconds * 20) {
                if try ready() {
                    report(name)
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            if let mpv = compatibility {
                report(
                    "mpv started=\(mpv.started) tracks=\(mpv.tracks.count) position=\(mpv.position) display=\(mpv.hasPicture) renderer=\(mpv.layer.sampleBufferRenderer.status.rawValue) muted=\(mpv.muted)"
                )
            }
            throw MediaError("timeout: \(name)")
        }

        private static func checkPictureLoss(_ presentation: Binding<Presentation?>) async throws {
            let previous = PlayerEngine.current
            PlayerEngine.current = .automatic
            defer {
                presentation.wrappedValue = nil
                PlayerEngine.current = previous
            }
            // Exercise native-to-mpv recovery on an ordinary plugin video.
            let channel = TVCore.Channel(
                name: "Tide", url: URL(string: "http://127.0.0.1:18746/Tide.mp4")!,
                headers: ["X-Player": "LocalVideo"])
            var opens = 0
            let screen = PlayerScreen(
                title: "Tide", lineName: "高清", queue: ["1"], startIndex: 0, resume: 0,
                resolve: { _, _ in
                    opens += 1
                    return .plugin(channel)
                }, progress: { _, _, _, _ in })
            presentation.wrappedValue = Presentation(screen: screen)
            try await waitForPlayer("native first frame") {
                playerSurface?.video.isReadyForDisplay == true && playerSurface?.video.player?.isMuted == false
            }
            guard let original = playerSurface?.video.player else { throw MediaError("no layer") }
            seekRequest.send(5)
            guard original.isMuted else { throw MediaError("native seek left sound on") }
            try await waitForPlayer("native seek frame") {
                !original.isMuted && playerSurface?.video.isReadyForDisplay == true
                    && (4.5...8).contains(original.currentTime().seconds)
            }
            let interruptedAt = original.currentTime().seconds
            NotificationCenter.default.post(
                name: AVPlayerItem.failedToPlayToEndTimeNotification, object: original.currentItem)
            try await waitForPlayer("native reconnect without plugin replay") {
                guard let replacement = playerSurface?.video.player, replacement !== original,
                    playerSurface?.video.isReadyForDisplay == true, !replacement.isMuted
                else { return false }
                guard opens == 1, original.isMuted, original.currentItem == nil,
                    abs(replacement.currentTime().seconds - interruptedAt) < 2
                else { throw MediaError("reconnect repeated resolution or lost position") }
                return true
            }
            let log = await Diagnostics.shared.snapshot()
            guard log.entries.contains(where: { $0.category == "playback.timing" && $0.message.contains("重连总计") })
            else { throw MediaError("missing reconnect timing") }
            guard let surface = playerSurface, let player = surface.video.player else { throw MediaError("no layer") }
            let time = player.currentTime().seconds
            // Lose the actual display while the player clock is running, after opening has completed.
            surface.video.player = nil
            try await waitForPlayer("native lost picture muted", seconds: 2) { player.isMuted }
            try await waitForPlayer("automatic mpv recovery") {
                guard player.isMuted else { throw MediaError("detached player emitted sound") }
                guard let mpv = compatibility else { return false }
                if !mpv.muted && !mpv.hasPicture { throw MediaError("mpv started without a frame") }
                guard !mpv.muted, mpv.observedMute == false else { return false }
                guard player.currentItem == nil, player.rate == 0, opens == 1 else {
                    throw MediaError("lost resume point or more than one active player")
                }
                return abs(mpv.position - time) < 3
            }
            guard let mpv = compatibility else { throw MediaError("missing second engine") }
            let beforeSeek = CACurrentMediaTime()
            seekRequest.send(12)
            guard mpv.muted else { throw MediaError("mpv seek left sound on") }
            try await waitForPlayer("mpv seek frame") {
                if !mpv.muted && mpv.frameTime <= beforeSeek { throw MediaError("old frame after mpv seek") }
                return !mpv.muted && mpv.observedMute == false && mpv.hasPicture && (11.5...15).contains(mpv.position)
            }
            mpv.layer.removeFromSuperlayer()
            try await waitForPlayer("mpv lost picture muted", seconds: 2) { mpv.muted && mpv.observedMute == true }
            try await waitForPlayer("picture failure stopped") {
                guard mpv.muted, player.isMuted, opens == 1 else { throw MediaError("unbounded recovery") }
                return compatibility == nil && playerSurface == nil
            }
            presentation.wrappedValue = nil
            try await Task.sleep(for: .milliseconds(550))
        }

        private static func checkCompatibility(_ sample: URL, _ presentation: Binding<Presentation?>) async throws {
            stage = "automatic drive engine"
            guard PlayerEngine.automatic.usesMPV(drive: true, live: false, airPlay: false),
                !PlayerEngine.automatic.usesMPV(drive: true, live: false, airPlay: true),
                !PlayerEngine.automatic.usesMPV(drive: true, live: true, airPlay: false),
                !PlayerEngine.automatic.usesMPV(drive: false, live: false, airPlay: false),
                !PlayerEngine.avPlayer.usesMPV(drive: true, live: false, airPlay: false),
                PlayerEngine.mpv.usesMPV(drive: false, live: false, airPlay: false)
            else { throw MediaError("incorrect player selection") }
            let previous = PlayerEngine.current
            defer {
                presentation.wrappedValue = nil
                PlayerEngine.current = previous
            }
            for drive in [true, false] {
                PlayerEngine.current = drive ? .automatic : .mpv
                let channel: TVCore.Channel
                if drive {
                    channel = try driveChannel(sample, path: "Tide.mp4")
                } else {
                    channel = TVCore.Channel(
                        name: "Tide", url: URL(string: "http://127.0.0.1:18746/live/tide.m3u8")!,
                        headers: ["User-Agent": "LocalVideo"])
                }
                var opens = 0
                let screen = PlayerScreen(
                    title: "Tide", lineName: "mpv", queue: ["1"], startIndex: 0, resume: 0,
                    resolve: { _, _ in
                        opens += 1
                        return .plugin(channel)
                    }, progress: { _, _, _, _ in })
                presentation.wrappedValue = Presentation(screen: screen)
                try await waitForPlayer(drive ? "mpv drive frame" : "mpv HLS frame", seconds: 22) {
                    guard playerSurface == nil else { throw MediaError("unexpected native player before mpv") }
                    guard let mpv = compatibility else { return false }
                    if !mpv.muted && !mpv.hasPicture { throw MediaError("mpv sound before frame") }
                    guard mpv.hasPicture, !mpv.muted, mpv.observedMute == false, mpv.position > 0.15 else {
                        return false
                    }
                    guard mpv.frameTime > 0 else { throw MediaError("mpv never submitted a video sample") }
                    return true
                }
                let previousSession = compatibility
                if drive {
                    previousSession?.layer.removeFromSuperlayer()
                    try await waitForPlayer("automatic drive native recovery", seconds: 20) {
                        guard opens == 1 else { throw MediaError("drive requested again during recovery") }
                        return compatibility == nil && previousSession?.muted == true
                            && playerSurface?.video.isReadyForDisplay == true
                            && playerSurface?.video.player?.isMuted == false
                    }
                }
                presentation.wrappedValue = nil
                try await waitForPlayer("mpv session released", seconds: 3) {
                    previousSession?.muted == true && compatibility == nil && playerSurface == nil
                }
            }

            guard let movie = Bundle.main.url(forResource: "Tide", withExtension: "mp4") else {
                throw MediaError("missing audio and video clip")
            }
            let screen = PlayerScreen(
                title: "Tide", lineName: "mpv", queue: ["1"], startIndex: 0, resume: 0,
                resolve: { _, _ in .media(movie) }, progress: { _, _, _, _ in })
            presentation.wrappedValue = Presentation(screen: screen)
            try await waitForPlayer("mpv audio and video") {
                guard let mpv = compatibility else { return false }
                if !mpv.muted && !mpv.hasPicture { throw MediaError("mpv sound before picture") }
                return mpv.hasPicture && mpv.observedMute == false && mpv.position > 0.25
                    && mpv.tracks.contains { $0.kind == .audio && $0.selected }
            }
            guard let mpv = compatibility else { throw MediaError("missing audio session") }
            let position = mpv.position
            mpv.disableVideoForProbe()
            try await waitForPlayer("mpv audio without video muted", seconds: 3) {
                guard !mpv.tracks.contains(where: { $0.kind == .video && $0.selected }) else { return false }
                guard mpv.muted else { throw MediaError("video track lost while sound was enabled") }
                return mpv.observedMute == true && mpv.position > position + 0.3
                    && mpv.tracks.contains { $0.kind == .audio && $0.selected }
            }
            try await waitForPlayer("mpv audio without video stopped") {
                guard mpv.muted, mpv.observedMute == true else { throw MediaError("sound resumed without video") }
                return compatibility == nil
            }
            presentation.wrappedValue = nil
            try await Task.sleep(for: .milliseconds(550))
        }

        private static func checkFrame(
            _ channel: TVCore.Channel, name: String, selected: ContinuousClock.Instant
        ) async throws {
            stage = name + " player"
            let adapter = PluginPlayback(channel) { (channel.url, channel.headers) }
            defer { adapter.stop() }
            let playerItem = try await adapter.prepare()
            report("\(name) prepared \(selected.duration(to: .now))")
            try await checkFrame(playerItem, name: name, selected: selected)
        }

        private static func checkFrame(
            _ playerItem: AVPlayerItem, name: String, selected: ContinuousClock.Instant
        ) async throws {
            let player = AVPlayer(playerItem: playerItem)
            let video = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            playerItem.add(video)
            player.isMuted = true
            player.play()
            defer { player.pause() }
            for _ in 0..<200 {
                try await Task.sleep(for: .milliseconds(100))
                if let error = playerItem.error { throw error }
                let time = player.currentTime()
                if time.seconds > 0.2,
                    let frame = video.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil),
                    CVPixelBufferGetWidth(frame) > 0
                {
                    stage = name + " frame"
                    break
                }
            }
            guard stage.hasSuffix(" frame") else { throw MediaError("no video frame") }
            report("\(name) decoded \(selected.duration(to: .now))")
            report(stage)
        }

        private static func checkPluginPlaylists(_ presentation: Binding<Presentation?>) async throws {
            stage = "plugin playlists"
            HostRedirects.shared.update([HostRedirect(pattern: "video.example", target: "127.0.0.1")])
            defer { HostRedirects.shared.update([]) }
            func channel(_ name: String) -> TVCore.Channel {
                let upstream = "http://video.example:18746/hls/\(name)/index.m3u8?sign=a%2Bb+c%3D&k=1&k=2"
                let url = upstream.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
                var wrapped = "http://127.0.0.1:18746/\(UUID().uuidString)/media?do=m3u8&url=\(url)"
                let fields = "User-Agent:Tide;Referer:https%3A%2F%2Fwatch.example%2F;Origin:https%3A%2F%2Fwatch.example"
                let protected = name == "guarded" || name == "refused" || name == "stall"
                wrapped += protected ? "&headers=" + Data(fields.utf8).base64EncodedString() : "&seg=1"
                return TVCore.Channel(
                    name: name, url: URL(string: wrapped)!,
                    headers: protected ? ["Origin": "https://watch.example"] : [:])
            }
            func counts() async throws -> [String: Int] {
                let url = URL(string: "http://127.0.0.1:18746/hls-count")!
                let (data, _) = try await URLSession.shared.data(from: url)
                return try JSONDecoder().decode([String: Int].self, from: data)
            }

            let cancelled = PluginPlayback(channel("cancel")) { nil }
            let pending = Task { try await cancelled.prepare() }
            for _ in 0..<50 {
                if try await counts()["cancel/index.m3u8"] == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            pending.cancel()
            cancelled.stop()
            do {
                _ = try await pending.value
                throw MediaError("cancelled playlist returned a player")
            } catch is CancellationError {}
            for name in ["plain", "guarded", "retry", "refused", "html"] {
                try await checkFrame(channel(name), name: "HLS \(name)", selected: .now)
            }

            stage = "stalled opening"
            let stalled = channel("stall")
            let screen = PlayerScreen(
                title: "Tide", lineName: "HLS", queue: ["1"], startIndex: 0, resume: 0,
                resolve: { _, _ in .plugin(stalled) }, progress: { _, _, _, _ in })
            let start = ContinuousClock.now
            presentation.wrappedValue = Presentation(screen: screen)
            defer { presentation.wrappedValue = nil }
            for _ in 0..<150 {
                if let layer = playerSurface?.video, !layer.isReadyForDisplay, layer.player?.isMuted == false {
                    throw MediaError("sound before picture")
                }
                if playerSurface?.video.isReadyForDisplay == true,
                    playerSurface?.video.player?.timeControlStatus == .playing,
                    playerSurface?.video.player?.isMuted == false
                {
                    let hits = try await counts()
                    report("HLS requests \(hits)")
                    for name in ["cancel", "plain", "guarded", "retry", "refused", "html", "stall"] {
                        let fallback = ["refused", "html", "stall"].contains(name)
                        guard hits[name + "/index.m3u8"] == (name == "retry" ? 2 : 1),
                            hits[name + "/plugin", default: 0] == (fallback ? 1 : 0)
                        else { throw MediaError("unexpected playlist fetches for \(name)") }
                    }
                    guard hits["guarded/stream.m3u8"] == 1, hits["stall/Opening.ts"] != nil else {
                        throw MediaError("missing child playlist or stalled media request")
                    }
                    report("HLS recovered frame \(start.duration(to: .now))")
                    presentation.wrappedValue = nil
                    for _ in 0..<40 where playerSurface != nil { try await Task.sleep(for: .milliseconds(50)) }
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw MediaError("no visible frame after stalled first segment")
        }

        private static func checkPreparation(_ client: MediaClient) async throws {
            stage = "current episode preparation"
            let api = URL(string: "http://127.0.0.1:18746/prepare")!
            let station = Station(
                id: .site(UUID(), "prepare"), revision: UUID(), name: "Test",
                site: Site(key: "prepare", name: "Test", api: api, type: 4), channels: [])
            let line = Line(
                name: "VOD",
                episodes: [
                    Episode(name: "第1集", value: "current"), Episode(name: "第2集", value: "next"),
                ])
            let movie = Movie(id: "prepare", name: "Tide", remark: "", summary: "", lines: [line])
            let route = PlaybackRoute(
                listing: Listing(origin: station.id, movie: movie), station: station, lineIndex: 0, manual: false)
            guard
                PlaybackPreparation(
                    route: route, index: 0, resume: 0, client: client, tapped: false, allowsPreparation: { false }
                ) == nil,
                let ready = PlaybackPreparation(
                    route: route, index: 0, resume: 0, client: client, tapped: false, allowsPreparation: { true }),
                ready.matches(route, index: 0, resume: 0), !ready.matches(route, index: 1, resume: 0)
            else { throw MediaError("unexpected episode prepared or prewarming unavailable") }
            defer { ready.cancel() }
            func counts() async throws -> [String: Int] {
                let (data, _) = try await URLSession.shared.data(
                    from: api.deletingLastPathComponent().appendingPathComponent("hls-count"))
                return try JSONDecoder().decode([String: Int].self, from: data)
            }
            for _ in 0..<50 {
                if try await counts()["prepare/0.ts"] != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let before = try await counts()
            guard before["prepare/0.ts"] == 1, before["prepare/1.ts"] == nil, before["prepare/next"] == nil,
                let result = try await ready.take(), case .media(let url, _) = result.target,
                let local = result.playlist,
                try await ready.take() == nil
            else { throw MediaError("wrong speculative window or duplicate preparation") }
            let adapter = PluginPlayback(Channel(name: "Tide", url: url), prefetchVOD: true, prepared: local) { nil }
            defer { adapter.stop() }
            let item = try await adapter.prepare()
            guard (item.asset as? AVURLAsset)?.url == local.url,
                case .playlist(let reused) = try await adapter.prepareCompatibility(reusing: true), reused == local.url,
                (try await adapter.prepare().asset as? AVURLAsset)?.url == local.url
            else { throw MediaError("engine switch discarded the playlist") }
            let (data, _) = try await URLSession.shared.data(from: local.url)
            let entries = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") }
            guard entries.count == 5, let first = URL(string: String(entries[0]), relativeTo: local.url)?.absoluteURL,
                local.proxy.serves(first), !(try await URLSession.shared.data(from: first).0.isEmpty)
            else { throw MediaError("opening segment not served by prepared proxy") }
            for _ in 0..<50 {
                let hits = try await counts()
                if hits["prepare/1.ts"] == 1, hits["prepare/2.ts"] == 1 {
                    guard hits["prepare/current"] == 1, hits["prepare/current.m3u8"] == 1, hits["prepare/0.ts"] == 1,
                        hits["prepare/3.ts"] == nil, hits["prepare/4.ts"] == nil, hits["prepare/next"] == nil
                    else { throw MediaError("extra episode or duplicate opening requests") }
                    report("current episode prepared once, adapter reused")
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw MediaError("missing VOD segment read-ahead")
        }

        private static func checkEpisodeLayout() throws {
            stage = "episode layout"
            func height(_ names: [String], width: CGFloat) -> CGFloat {
                let view = EpisodeList(groups: EpisodeGroups(names), selected: nil) { _ in }
                let host = UIHostingController(rootView: view)
                return host.sizeThatFits(in: CGSize(width: width, height: 2000)).height
            }
            let long = String(repeating: "第十二集 海边的归途 2160p 中文字幕 ", count: 4)
            let one = height(["1"], width: 320)
            let short = height(["1", "2", "3"], width: 320)
            let portrait = height([long], width: 320)
            let landscape = height([long], width: 720)
            guard one > 0, one == short, portrait > one * 1.5, portrait > landscape,
                height(["1", long, "2"], width: 320) >= portrait + short * 2
            else { throw MediaError("long episode clipped or overlapping") }
            report("episode layout short=\(short) portrait=\(portrait) landscape=\(landscape)")
        }

        private static var playerSurface: PlayerSurface.Surface? { surface(PlayerSurface.Surface.self) }

        private static var compatibility: CompatibilityPlayer? { surface(CompatibilitySurface.Surface.self)?.session }

        private static func surface<T: UIView>(_ type: T.Type) -> T? {
            func find(_ view: UIView) -> T? {
                if let surface = view as? T { return surface }
                for child in view.subviews {
                    if let surface = find(child) { return surface }
                }
                return nil
            }
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for window in scene.windows {
                    if let surface = find(window) { return surface }
                }
            }
            return nil
        }

        private static func checkSearchLayout(_ document: Subscription, playlist: Page, sample: URL) async throws {
            stage = "search layout"
            guard
                let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .flatMap(\.windows).first(where: \.isKeyWindow),
                let parent = window.rootViewController
            else { throw MediaError("missing application window") }
            func capture(_ view: some View, _ name: String, width: CGFloat, height: CGFloat) async throws {
                guard window.windowScene?.activationState == .foregroundActive else {
                    throw MediaError("inactive preview window")
                }
                // A separate SwiftUI root does not inherit the app's scene phase.
                let host = UIHostingController(
                    rootView: view.environment(\.scenePhase, .active).preferredColorScheme(.dark).tint(.mint))
                host.overrideUserInterfaceStyle = .dark
                host.safeAreaRegions = []
                parent.addChild(host)
                host.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
                parent.view.addSubview(host.view)
                host.didMove(toParent: parent)
                defer {
                    host.willMove(toParent: nil)
                    host.view.removeFromSuperview()
                    host.removeFromParent()
                }
                if name.hasPrefix("player-") {
                    let start = ContinuousClock.now
                    for tick in 0..<300 {
                        let layer = playerSurface?.video
                        let player = layer?.player
                        if let error = player?.currentItem?.error ?? player?.error { throw error }
                        if layer?.isReadyForDisplay == true, player?.timeControlStatus == .playing,
                            player?.isMuted == false
                        {
                            break
                        }
                        if tick == 50 {
                            let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map {
                                $0.portType.rawValue
                            }
                            let reason = player?.reasonForWaitingToPlay?.rawValue ?? "none"
                            report("\(name) display=\(layer?.isReadyForDisplay == true) wait=\(reason) audio=\(ports)")
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard let layer = playerSurface?.video, layer.isReadyForDisplay,
                        layer.player?.timeControlStatus == .playing, layer.player?.isMuted == false
                    else { throw MediaError("missing active \(name) controls") }
                    if name == "player-landscape" {
                        guard let player = layer.player, let item = player.currentItem,
                            (item.asset as? AVURLAsset)?.url.scheme == CloudStreams.scheme,
                            (7...14).contains(player.currentTime().seconds)
                        else { throw MediaError("wrong drive resume position") }
                        let (data, _) = try await URLSession.shared.data(
                            from: URL(string: "http://127.0.0.1:18746/hls-count")!)
                        let hits = try JSONDecoder().decode([String: Int].self, from: data)
                        guard hits["drive-start"] == 1 else { throw MediaError("duplicate first drive range") }
                        report("drive resumed with one opening range")
                    }
                    report("\(name) first frame \(start.duration(to: .now))")
                    report("\(name) playing")
                }
                try await Task.sleep(for: .milliseconds(350))
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                guard let data = image.pngData(), data.count > 5000 else { throw MediaError("empty \(name)") }
                try data.write(to: URL.documentsDirectory.appendingPathComponent(name + ".png"))
            }
            var results = SearchResults()
            let feed = UUID()
            for n in 1...14 {
                let source = Station(
                    id: .site(feed, "\(n)"), revision: feed, name: n == 2 ? "家庭影院高清剧集专栏" : "片源 \(n)",
                    site: nil, channels: [])
                let movies = (1...(n == 3 ? 1 : 4)).map { i in
                    Movie(id: "\(i)", name: "潮汐之间 · 第 \(i) 季", remark: "全 12 集", summary: "", lines: [])
                }
                results.receive(source, movies: movies, error: nil)
            }
            let store = AppStore(location: URL.documentsDirectory.appendingPathComponent("layout-\(UUID()).json"))
            for _ in 0..<500 where !store.ready { try await Task.sleep(for: .milliseconds(10)) }
            guard store.ready, store.warning == nil else { throw MediaError("preview library not ready") }
            func columns() -> some View {
                SearchColumns(results: .constant(results)).environmentObject(store)
                    .padding(.horizontal, 12).cinemaBackground()
            }
            try await capture(columns(), "search-320", width: 320, height: 490)
            results.selected = results.groups[1].station.id
            try await capture(columns(), "search-740", width: 740, height: 280)
            results.selected = results.groups[2].station.id
            let tabs = TabView(selection: .constant(Pane.search)) {
                Color.clear.tabItem { Label("主页", systemImage: "house.fill") }.tag(Pane.home)
                NavigationStack { columns() }
                    .tabItem { Label("搜索", systemImage: "magnifyingglass") }.tag(Pane.search)
                Color.clear.tabItem { Label("直播", systemImage: "play.tv.fill") }.tag(Pane.live)
                Color.clear.tabItem { Label("设置", systemImage: "gearshape.fill") }.tag(Pane.settings)
            }
            try await capture(tabs, "search-tabs", width: 375, height: 540)
            let editor = SkipEditor(
                skip: .constant(PlaybackSkip(opening: 60, ending: 90)), position: 60, duration: 2700)
            try await capture(editor.background(Color.black), "skip", width: 375, height: 440)
            report(stage)
            stage = "player layout"
            var episodes = (1...115).map { "第\($0)集" }
            episodes[52] += " 海岸边的灯塔与最后一班渡船 · 国语中文字幕"
            func playback(drive: Bool = false) -> some View {
                PlayerScreen(
                    title: "潮汐之间", lineName: "高清线路", queue: episodes, startIndex: 52, resume: drive ? 12 : 0,
                    resolve: { _, _ in
                        if drive { return .plugin(try driveChannel(sample, path: "drive.mp4")) }
                        return .media(sample)
                    }, progress: { _, _, _, _ in }
                )
                .environmentObject(PlaybackOrientation())
                .environmentObject(store)
            }
            try await capture(playback(), "player-portrait", width: 320, height: 568)
            do {
                let previous = PlayerEngine.current
                PlayerEngine.current = .avPlayer
                defer { PlayerEngine.current = previous }
                try await capture(playback(drive: true), "player-landscape", width: 667, height: 320)
            }
            report(stage)
            stage = "live and settings"
            let unnamed = Line(name: "线路", episodes: [.init(name: "频道", value: "https://video.example/channel")])
            let localID = Origin.channels(UUID())
            let local = Station(id: localID, revision: UUID(), name: "直播", site: nil, channels: [])
            guard
                case .plugin(let stream) = try await store.client.playback(
                    for: localID, at: local, line: unnamed, index: 0
                ), stream.url.lastPathComponent == "channel", stream.headers.isEmpty
            else { throw MediaError("live fallback unavailable without headers") }
            guard let list = document.playlists.first, playlist.movies.count == 7,
                playlist.movies[1].lines.count == 2
            else { throw MediaError("missing live channels or routes") }
            let liveFeed = Subscription(playlists: [.init(name: "家庭直播", url: list.url, userAgent: list.userAgent)])
            try store.change {
                try $0.install(liveFeed, name: "家庭", url: nil)
                $0.record(
                    .sample, line: Listing.sample.movie.lines[0], index: 0, seconds: 8, duration: 24, finished: false)
            }
            guard let live = store.library.liveStation else { throw MediaError("missing live station") }
            let saved = Listing(origin: live.id, movie: playlist.movies[1])
            store.change { $0.toggleFavorite(saved) }
            let previews: [(Pane, String)] = [(.home, "home"), (.live, "live"), (.settings, "settings")]
            for (pane, name) in previews {
                try await capture(RootView(pane: pane).environmentObject(store), name, width: 375, height: 760)
            }
            let selection = LivePlayback(station: live, channels: playlist.movies, index: 1)
            let player = selection.player(client: store.client).environmentObject(store)
                .environmentObject(PlaybackOrientation())
            try await capture(player, "player-live", width: 375, height: 760)
            guard store.library.history.map(\.id) == [Listing.sample.id],
                let favorite = store.library.favorites.first,
                favorite.movie.lines.isEmpty,
                try await store.client.details(for: favorite, at: live).movie.lines.count == 2
            else { throw MediaError("live playback affected history or lost favorite routes") }
            report(stage)
        }

        private static func checkJarSearch(client: MediaClient) async throws {
            stage = "30 JAR stations"
            let sites = (0..<30).map {
                [
                    "key": $0 < 6 ? "busy-\($0)" : "source-\($0)", "name": "Station \($0)", "type": 3,
                    "api": "csp_LocalVideo",
                ] as [String: Any]
            }
            let parsers = [["name": "fixture", "type": 1, "url": "https://example.invalid/"] as [String: Any]]
            let data = try JSONSerialization.data(
                withJSONObject: ["spider": "./local.jar", "sites": sites, "parses": parsers])
            let address = URL(string: "http://127.0.0.1:18746/multi.json")!
            let document = try Catalog.subscription(data, base: address)
            var library = Library()
            try library.install(document, name: "Multi", url: address)
            guard let feed = library.feeds.first else { throw MediaError("missing JAR feed") }
            library.allowPlugins(true, for: feed.id)
            let stations = library.stations
            let start = ContinuousClock.now
            var results = Set<Origin>()
            var match: Listing?
            let search = Task {
                await client.search("Tide", in: stations) { station, movies, error in
                    guard error == nil, let movie = movies.first, movie.name == "Tide" else { return }
                    results.insert(station.id)
                    if match == nil { match = Listing(origin: station.id, movie: movie) }
                }
            }
            defer { search.cancel() }
            while match == nil && start.duration(to: .now) < .seconds(20) {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard let match, let hit = library.station(match.origin), hit.site?.key.hasPrefix("source-") == true
            else { throw MediaError("fast JAR waited for blocked sites") }
            report("first uncached JAR \(start.duration(to: .now))")
            guard try hit.pluginClient().parses.isEmpty,
                try hit.pluginClient(forPlayback: true).parses.map(\.name) == ["fixture"]
            else { throw MediaError("missing playback parser or unnecessary work during search") }
            let detail = try await client.details(for: match, at: hit)
            guard let line = detail.movie.lines.last,
                case .plugin(let channel) = try await client.playback(for: hit.id, at: hit, line: line, index: 1),
                channel.url.lastPathComponent == "Tide.mp4", results.isDisjoint(with: stations.prefix(6).map(\.id))
            else { throw MediaError("detail or playback queued behind slow searches") }
            report("episode link during search \(start.duration(to: .now))")
            await search.value
            guard results.count == 30, let first = stations.first,
                try await client.searchPage(at: first, keyword: "Tide", number: 2).movies.count == 1
            else { throw MediaError("JAR results \(results.count)/30 or missing second page") }
            report("\(stage) \(start.duration(to: .now))")
        }

        private static func checkPlayerScreen(
            client: MediaClient, library: Library, sample: URL, presentation: Binding<Presentation?>
        ) async throws {
            var steady = OpeningStart()
            var burst = OpeningStart()
            for second in 0...2 {
                let now = Double(second)
                let fast = steady.update(loaded: now * 2, now: now)
                let slow = burst.update(loaded: second == 0 ? 0 : 3 + now / 4, now: now)
                guard fast == (second == 2), !slow else { throw MediaError("unsafe short buffer") }
            }
            stage = "player screen"
            guard
                let station = library.stations.first(where: { $0.site?.key == "jar" }),
                let movie = try await client.searchPage(at: station, keyword: "Tide", number: 1).movies.first,
                let line = try await client.details(for: Listing(origin: station.id, movie: movie), at: station).movie
                    .lines.last
            else { throw MediaError("missing playback screen or episodes") }
            let id = Listing.ID(origin: station.id, movie: movie.id)
            PlaybackSkip(opening: 9, ending: 10).save(for: id)
            defer { PlaybackSkip().save(for: id) }
            var completed = [Int]()
            var requested = [Int]()
            var ends = [Double]()
            var displayed = Set<Int>()
            var firstPlayer: AVPlayer?
            var selectedAt = ContinuousClock.now
            let screen = PlayerScreen(
                title: movie.name, lineName: line.name,
                queue: line.episodes.map(\.name), startIndex: 0, resume: 1, station: station, listingID: id,
                resolve: { index, _ in
                    guard index == completed.count, index == requested.count else {
                        throw MediaError("duplicate or premature episode request")
                    }
                    requested.append(index)
                    selectedAt = .now
                    opened = selectedAt
                    if index == 0 { return .media(sample) }
                    return try await client.playback(for: station.id, at: station, line: line, index: index)
                },
                progress: { index, seconds, _, finished in
                    if finished {
                        completed.append(index)
                        ends.append(seconds)
                    }
                }
            )
            presentation.wrappedValue = Presentation(screen: screen)
            defer { presentation.wrappedValue = nil }
            for _ in 0..<350 {
                if positions.count == completed.count + 1, !displayed.contains(completed.count),
                    playerSurface?.video.isReadyForDisplay == true, let player = playerSurface?.video.player,
                    !player.isMuted
                {
                    if completed.isEmpty {
                        firstPlayer = player
                    } else {
                        guard let firstPlayer, firstPlayer !== player, firstPlayer.isMuted,
                            firstPlayer.currentItem == nil, firstPlayer.rate == 0
                        else { throw MediaError("old episode still active") }
                    }
                    displayed.insert(completed.count)
                    report("player frame \(completed.count + 1) \(selectedAt.duration(to: .now))")
                }
                if completed.count >= 2 {
                    report("skip positions \(positions) ends \(ends)")
                    guard displayed == [0, 1] else { throw MediaError("missing visible episode frame") }
                    guard completed == [0, 1], positions.count == 2,
                        positions.allSatisfy({ (8.5...11).contains($0) }),
                        ends.allSatisfy({ (13.5...14.5).contains($0) })
                    else { throw MediaError("wrong skip boundaries or duplicate completion") }
                    report("player screen episode 2 playing")
                    guard requested == [0, 1] else { throw MediaError("unexpected episode request order") }
                    report("next episode resolved only after completion")
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw MediaError("second episode never advanced in PlayerScreen")
        }

        private static func checkWarmUp() async throws {
            stage = "startup from playlist"
            let saved = try Library.read(from: URL.applicationSupportDirectory.appendingPathComponent("library.json"))
            guard saved.homeStation?.site?.key == "slow", case .playlist? = saved.liveStation?.id,
                saved.warmUpCandidates.contains(where: { $0.site?.key == "jar" })
            else { throw MediaError("expected plain home, live playlist and a trusted JAR") }
            let started = ContinuousClock.now
            for _ in 0..<300 {
                if PluginPreparation.runtimeReady {
                    let log = await Diagnostics.shared.snapshot()
                    if log.entries.contains(where: { $0.category == "jar.warm" && $0.message.hasPrefix("opened") }) {
                        report("automatic warm-up \(started.duration(to: .now))")
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let diagnostics = await Diagnostics.shared.snapshot()
            let attempted = diagnostics.entries.contains { $0.category == "jar.warm" }
            throw MediaError("JAR startup missing, ready=\(PluginPreparation.runtimeReady), attempted=\(attempted)")
        }

        private static let testLibrary = URL.documentsDirectory.appendingPathComponent("test-library.json")

        private static func checkSearchWindow(client: MediaClient, pan: Station) async throws {
            stage = "search window"
            let url = URL(string: "http://127.0.0.1:18746/slow")!
            let feed = UUID()
            let slow = (0..<31).map { n in
                let key = "slow-\(n)"
                let site = Site(key: key, name: key, api: url, type: 1)
                return Station(id: .site(feed, key), revision: feed, name: key, site: site, channels: [])
            }
            let start = ContinuousClock.now
            var order = [Origin]()
            let query = Task {
                await client.search("潮汐 三体", in: slow + [pan]) { station, _, _ in
                    order.append(station.id)
                }
            }
            for _ in 0..<100 {
                if !order.isEmpty { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            query.cancel()
            await query.value
            guard order == [pan.id] else { throw MediaError("cached hit delayed or stale callback") }
            report("cached hit with 31 slow sources and stop \(start.duration(to: .now))")
            stage = "deferred poster"
            let api = url.deletingLastPathComponent().appendingPathComponent("delayed-cover")
            let site = Site(key: "cover", name: "Cover", api: api, type: 1)
            let station = Station(id: .site(feed, site.key), revision: feed, name: site.name, site: site, channels: [])
            let started = ContinuousClock.now
            let page = try await client.searchPage(at: station, keyword: "Tide", number: 1)
            guard page.movies.first?.name == "Tide", page.movies.first?.poster == nil else {
                throw MediaError("title waited for its poster")
            }
            report("title before poster \(started.duration(to: .now))")
            let filled = try await client.fillingPosters(page, site: site)
            guard filled.movies.first?.poster?.lastPathComponent == "cover.jpg" else {
                throw MediaError("missing supplemental poster")
            }
            report("supplemented poster \(started.duration(to: .now))")
            stage = "deferred home poster"
            let homeStart = ContinuousClock.now
            var pages = [Page]()
            try await client.loadHome(at: station, force: true) { home in
                pages.append(home.page)
                report("home update \(pages.count) \(homeStart.duration(to: .now))")
            }
            guard pages == [page, filled] else { throw MediaError("home waited for poster or lost the update") }
            pages.removeAll()
            try await client.loadHome(at: station, force: false) { pages.append($0.page) }
            guard pages.count == 1, pages.first?.movies.first?.poster?.lastPathComponent == "cover.jpg" else {
                throw MediaError("home did not cache the finished posters")
            }
            report(stage)
        }

        private static func checkSharedPoster() async throws {
            stage = "shared poster cancellation"
            let url = URL(string: "http://127.0.0.1:18746/shared-cover.jpg?\(UUID())")!
            let resource = PosterResource(url: url)
            let leaving = Task { try await PosterLoader.shared.image(resource) }
            let visible = Task { try await PosterLoader.shared.image(resource) }
            try await Task.sleep(for: .milliseconds(50))
            leaving.cancel()
            guard case .failure = await leaving.result, try await visible.value.size.width > 0 else {
                throw MediaError("a cancelled poster interrupted another view")
            }
            report(stage)
        }

        private static func checkPoster(_ card: Movie) async throws {
            guard let url = card.poster, let headers = card.posterHeaders,
                headers["Referer"] == "https://poster.example/", headers["User-Agent"] == "LocalPoster"
            else { throw MediaError("lost poster headers") }
            let image = try await PosterLoader.shared.image(PosterResource(url: url, headers: headers))
            guard image.size.width > 0, max(image.size.width, image.size.height) <= 720 else {
                throw MediaError("invalid thumbnail")
            }
        }

        private static func checkRestart() async throws {
            stage = "offline restart"
            let library = try Library.read(from: testLibrary)
            let client = MediaClient()
            let start = ContinuousClock.now
            var restored = 0
            for station in library.stations where ["index", "jar", "js"].contains(station.site?.key ?? "") {
                var pages = [Page]()
                try await client.loadHome(at: station, force: false) { pages.append($0.page) }
                guard pages.count == 1, let card = pages.first?.movies.first else {
                    throw MediaError("missing cached home")
                }
                try await checkPoster(card)
                restored += 1
            }
            guard restored == 3, !PluginPreparation.runtimeReady else { throw MediaError("started plugins on restart") }
            report("offline restart \(start.duration(to: .now))")
            stage = "failed refresh"
            guard let broken = library.stations.first(where: { $0.site?.key == "broken" }) else {
                throw MediaError("missing test station")
            }
            let saved = StationHome(page: Page(movies: [Listing.sample.movie], categories: [], hasMore: false))
            await broken.saveHome(saved, ticket: MediaCache.shared.ticket())
            var received = [Page]()
            var failed = false
            do { try await client.loadHome(at: broken, force: true) { received.append($0.page) } } catch {
                failed = true
            }
            let retained = await broken.cachedHome()
            guard failed, received.count == 1, retained?.value.page.movies.first?.name == Listing.sample.movie.name
            else {
                throw MediaError("refresh discarded the last successful page")
            }
            report(stage)
            stage = "clear cached media"
            let before = await PosterLoader.shared.cacheSize()
            let remaining = await PosterLoader.shared.clearCache()
            let restoredLibrary = try Library.read(from: testLibrary)
            guard before > 0, remaining == 0, await broken.cachedHome() == nil,
                restoredLibrary.liveStation?.id == library.liveStation?.id,
                restoredLibrary.favorites.count == 1, restoredLibrary.history.first?.seconds == 8
            else { throw MediaError("cache not cleared or saved library affected") }
            report("\(stage) \(before) -> \(remaining)")
        }

        static func report(_ result: String) {
            let file = URL.documentsDirectory.appendingPathComponent("playback-test.txt")
            try? FileManager.default.createDirectory(at: .documentsDirectory, withIntermediateDirectories: true)
            let log = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try? (log + result + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
    }
#endif
