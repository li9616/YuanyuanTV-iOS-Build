import Foundation

@main enum MPVOpeningCheck {
    static func main() {
        func options(live: Bool = false, drive: Bool = false, _ input: MPVOpening.Input) -> [String: String] {
            Dictionary(uniqueKeysWithValues: MPVOpening(live: live, drive: drive, input: input).options)
        }
        let vod = options(.playlist)
        let live = options(live: true, .playlist)
        let drive = options(drive: true, .bytes("movie.MKV"))
        let unknown = options(.bytes("source"))
        for profile in [vod, live, drive, unknown] {
            precondition(profile["cache-pause-initial"] == "no" && profile["cache-pause"] == "yes")
            precondition(profile["vd-queue-enable"] == "no")
            precondition(profile["cache-secs"] == profile["demuxer-readahead-secs"])
            precondition(profile["hwdec"] == nil && profile["mute"] == nil)
        }
        precondition(vod["demuxer-max-bytes"] == "64MiB" && vod["demuxer-lavf-format"] == "hls")
        precondition(live["demuxer-max-bytes"] == "16MiB" && live["demuxer-lavf-analyzeduration"] == "1.5")
        precondition(live == options(live: true, drive: true, .playlist))
        precondition(drive["demuxer-max-bytes"] == "80MiB" && drive["stream-buffer-size"] == "256KiB")
        precondition(drive["demuxer"] == nil && unknown["stream-buffer-size"] == nil)
        for suffix in ["mp4", "mov", "m3u8", "webm", "unknown"] {
            let file = options(.bytes("possibly-wrong." + suffix))
            precondition(file["demuxer-lavf-format"] == nil && file["demuxer"] == nil)
        }

        var drops = MPVDropCounter()
        precondition(drops.sample(at: 0) == nil)
        drops.record("frame-drop-count", 0)
        precondition(drops.sample(at: 0) == 0)
        drops.record("frame-drop-count", 8)
        drops.record("decoder-frame-drop-count", 4)
        precondition(drops.sample(at: 0.95) == nil)
        precondition(drops.sample(at: 1) == 12)
        drops.record("frame-drop-count", .infinity)
        precondition(drops.sample(at: 2) == 4)
        drops.record("decoder-frame-drop-count", -1)
        precondition(drops.sample(at: 3) == nil)
        print("mpv opening profiles, container hints, drop counting and update limits passed")
    }
}
