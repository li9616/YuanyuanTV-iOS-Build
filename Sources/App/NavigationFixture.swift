#if DEBUG && targetEnvironment(simulator)
    import Foundation

    enum NavigationFixture {
        static func location(for original: URL) -> URL {
            let arguments = ProcessInfo.processInfo.arguments
            guard arguments.contains("-testNavigation") else { return original }
            let file = original.deletingLastPathComponent().appendingPathComponent("navigation-test.json")
            if arguments.contains("-restoreNavigation") { return file }
            do {
                var library = Library()
                let api = URL(string: "http://127.0.0.1:18746/navigation")!
                let live = URL(string: "http://127.0.0.1:18746/local.m3u")!
                // PlaybackProbe exports this before the UI tests when the simulator has no audio output.
                let clip = URL.documentsDirectory.appendingPathComponent("Tide-video.mp4")
                var sample = Origin.sample
                if arguments.contains("-testVideoOnlySample"), FileManager.default.isReadableFile(atPath: clip.path) {
                    sample = .file(
                        try clip.bookmarkData(
                            options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil))
                }
                let episodes = (1...3).map { Episode(name: "第\($0)集", value: String($0)) }
                let line = Line(name: "本机短片", episodes: episodes)
                for name in ["甲", "乙"] {
                    let site = Site(key: name, name: name + "剧场", api: api, type: 4)
                    let list = Subscription.Playlist(name: name + "频道", url: live, userAgent: "LocalVideo")
                    try library.install(Subscription(sites: [site], playlists: [list]), name: "订阅" + name, url: nil)
                    let movie = Movie(
                        id: name, name: "本机短片" + name, poster: nil, remark: "本机短片", summary: "", lines: [line])
                    let video = Listing(origin: sample, movie: movie)
                    if name == "甲" { library.toggleFavorite(video) }
                    library.record(video, line: line, index: 0, seconds: 8, duration: 24, finished: false)
                }
                library.useFeed(library.feeds[0].id, for: .vod)
                library.useFeed(library.feeds[0].id, for: .live)
                try library.save(to: file)
            } catch {
                fatalError("Cannot set up navigation test: \(error)")
            }
            return file
        }
    }
#endif
