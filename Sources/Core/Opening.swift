import Foundation

struct Opening {
    struct DirectProbe {
        private var failures = 0
        private var retry: ContinuousClock.Instant?

        func allowed(at now: ContinuousClock.Instant = .now) -> Bool { retry.map { now >= $0 } ?? true }

        mutating func record(success: Bool, at now: ContinuousClock.Instant = .now) {
            failures = success ? 0 : failures + 1
            retry = failures >= 2 ? now + .seconds(600) : nil
        }
    }

    static func canPrefetch(live: Bool, drive: Bool, resume: Double, intro: Int) -> Bool {
        !live && !drive && resume == 0 && intro == 0
    }

    static func fastStart(live: Bool, drive: Bool, constrained: Bool, starts: Int, stalls: Int, failures: Int) -> Bool {
        !live && !drive && !constrained && starts >= 2 && stalls * 4 < starts && failures * 5 < starts
    }

    static func format(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mkv", "mka", "avi", "flv", "webm", "wmv", "ts", "m2ts", "m3u8", "mp4", "m4v", "mov"].contains(ext)
            ? ext : "other"
    }

    static func prefersMPV(name: String, drive: Bool, complexTracks: Bool = false, remembered: Bool? = nil) -> Bool {
        if let remembered { return remembered }
        return drive || complexTracks || ["mkv", "mka", "avi", "webm", "wmv", "m2ts"].contains(format(name))
    }

    struct Picture {
        enum Requirement {
            case audioOnly, video, driveVideo

            // A decoder can expose just the sound of an unsupported video.
            init(audioFile: Bool, videoTrack: Bool, drive: Bool = false) {
                self = audioFile && !videoTrack ? .audioOnly : (drive ? .driveVideo : .video)
            }
        }

        var requirement: Requirement?
        var displayed = false {
            didSet { if !displayed { rendered = false } }
        }
        var rendered = false {
            didSet { if rendered { missing = 0 } }
        }
        private var missing = 0

        var ready: Bool {
            switch requirement {
            case nil: return false
            case .audioOnly: return true
            case .video, .driveVideo: return displayed && rendered
            }
        }

        var waiting: Bool { requirement != nil && !ready }

        func permitsSound(active: Bool, seeking: Bool, external: Bool = false) -> Bool {
            active && !seeking && requirement != nil && (ready || external)
        }

        mutating func stalled(playing: Bool) -> Bool {
            guard waiting, playing else { return false }
            missing += 1
            return missing == 4
        }
    }

    enum Stage: String {
        case detail = "获取影片详情"
        case resolving = "获取播放地址"
        case preparing = "准备视频"
        case playlist = "获取播放列表"
        case switching = "切换备用播放方式"
        case reconnecting = "正在重新连接原线路"
        case buffering = "打开视频"
    }

    enum Recovery {
        case initial, reuse, refresh

        func next(canRefresh: Bool) -> Self? {
            switch self {
            case .initial: return .reuse
            case .reuse: return canRefresh ? .refresh : nil
            case .refresh: return nil
            }
        }
    }

    struct Connection {
        private(set) var attempt: Recovery
        private var stall = Opening(.buffering)
        private var steady = 0

        init(attempt: Recovery = .initial) { self.attempt = attempt }

        mutating func sample(waiting: Bool, playing: Bool, bytes: Int64, ahead: Double) -> Bool {
            // A single decoded frame after a reconnect must not allow an endless retry loop.
            steady = playing ? steady + 1 : 0
            if steady == 15 { attempt = .initial }
            guard waiting else {
                stall = Opening(.buffering)
                return false
            }
            return stall.stalled(active: true, bytes: bytes, buffered: ahead)
        }
    }

    static func isPlaylistProxy(_ url: URL) -> Bool {
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
            url.pathComponents.count == 3, url.pathComponents[1] != "drive", url.lastPathComponent == "media",
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return false }
        let actions = items.filter { $0.name == "do" }
        return actions.count == 1 && actions[0].value == "m3u8"
    }

    static func isDriveLine(_ group: String) -> Bool {
        let group = group.lowercased().filter { !$0.isWhitespace }
        return group.hasPrefix("uc")
            || [
                "夸克", "夸父", "quark", "uc网盘", "优汐", "迅雷", "xunlei", "嘟嘟", "百度", "度盘", "baidu", "阿狸", "阿里", "aliyun",
                "115网盘", "115云盘", "123云盘", "123网盘", "天翼云盘", "光鸭云盘", "移动云盘",
            ].contains { group.contains($0) }
    }

    // The bridge encodes the signed URL once. Unknown plugin options still need its own proxy.
    static func upstreamPlaylist(_ url: URL, headers: [String: String]) -> (url: URL, headers: [String: String])? {
        guard isPlaylistProxy(url), url.user == nil, url.password == nil, url.fragment == nil,
            UUID(uuidString: url.pathComponents[1]) != nil,
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.percentEncodedPath == url.path, parts.percentEncodedQuery?.contains("+") == false,
            let items = parts.queryItems, Set(items.map(\.name)).count == items.count,
            items.allSatisfy({
                ["do", "url", "headers"].contains($0.name) && $0.value != nil
                    || $0 == URLQueryItem(name: "seg", value: "1")
            }),
            let raw = items.first(where: { $0.name == "url" })?.value,
            let target = Catalog.webURL(raw), target.absoluteString == raw, target.fragment == nil,
            target.pathExtension.lowercased() == "m3u8",
            let host = target.host?.lowercased(), host.contains("."),
            let suffix = host.split(separator: ".", omittingEmptySubsequences: false).last,
            !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isLetter }),
            suffix != "local", suffix != "localhost",
            let fields = playlistHeaders(items.first(where: { $0.name == "headers" })?.value, outer: headers)
        else { return nil }
        return (target, fields)
    }

    // The plugin stores form-encoded values in a Base64 "name:value;name:value" string.
    private static func playlistHeaders(_ encoded: String?, outer: [String: String]) -> [String: String]? {
        var fields = [String: String]()
        if let encoded {
            guard encoded.utf8.count <= 16_384, let data = Data(base64Encoded: encoded),
                let text = String(data: data, encoding: .utf8), !text.isEmpty
            else { return nil }
            for field in text.split(separator: ";", omittingEmptySubsequences: false) {
                let pair = field.split(separator: ":", maxSplits: 1)
                guard pair.count == 2,
                    let value = pair[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding,
                    fields.updateValue(value, forKey: pair[0].lowercased()) == nil
                else { return nil }
            }
        }
        for (name, value) in outer {
            if let previous = fields.updateValue(value, forKey: name.lowercased()), previous != value { return nil }
        }
        for (name, value) in fields {
            guard ["user-agent", "referer", "origin"].contains(name),
                value.rangeOfCharacter(from: .controlCharacters) == nil
            else { return nil }
            if name != "user-agent", Catalog.webURL(value) == nil || value.contains("?") { return nil }
        }
        return fields
    }

    static func bufferAhead(at position: Double, ranges: [Range<Double>]) -> Double {
        guard position.isFinite else { return 0 }
        var end = position
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound <= end else { break }
            if range.upperBound.isFinite { end = max(end, range.upperBound) }
        }
        return end - position
    }

    let stage: Stage
    private var elapsed = 0
    private var working = 0
    private var received: Int64 = 0
    private var ahead = 0.0
    private var idle = 0

    init(_ stage: Stage) { self.stage = stage }

    // Sample once per foreground second, including before AVPlayer reports readyToPlay.
    mutating func stalled(active: Bool, bytes: Int64, buffered: Double) -> Bool {
        guard active else { return false }
        idle = bytes > received || buffered > ahead ? 0 : idle + 1
        received = bytes
        ahead = buffered
        return idle >= 6
    }

    // Only foreground time counts. A first plugin conversion has a separate ceiling.
    mutating func tick(active: Bool, preparing: Bool = false, seconds: Int = 1) -> Bool {
        guard active else { return false }
        elapsed += seconds
        if !preparing { working += seconds }
        return elapsed >= 180 || working >= (stage == .buffering ? 25 : 30)
    }
}
