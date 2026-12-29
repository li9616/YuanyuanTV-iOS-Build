import AVFoundation
import SwiftUI
import TVCore

/// Coalesce drop bursts into the existing position events without a second playback timer.
struct MPVDropCounter {
    private var output: UInt32?
    private var decoder: UInt32?
    private var nextSample = 0.0

    mutating func record(_ property: String, _ value: Double?) {
        let count = value.flatMap { UInt32(exactly: $0) }
        switch property {
        case "frame-drop-count": output = count
        case "decoder-frame-drop-count": decoder = count
        default: break
        }
    }

    mutating func sample(at now: Double) -> Int? {
        guard now >= nextSample, output != nil || decoder != nil else { return nil }
        nextSample = now + 1
        return Int(output ?? 0) + Int(decoder ?? 0)
    }
}

// A session owns one layer and one mpv core. A retired session cannot wake a new episode.
@MainActor
@Observable
final class CompatibilityPlayer {
    enum Input {
        case bytes(any RemuxSource, String)
        case playlist(URL)

        func close() async {
            if case .bytes(let source, _) = self { await source.close() }
        }
    }

    enum Event {
        case changed
        case restarted(Double?)
        case finished, failed
    }
    let layer = AVSampleBufferDisplayLayer()
    private let player: MPVPlayer
    private var stopped = false
    private var audioFile = false
    private var cached = false
    private var waitingForSeek = false
    private var sawSeek = false
    private var seekDestination: Double?
    @ObservationIgnored private var frameCutoff = 0.0
    private(set) var started = false
    private(set) var paused = false
    private(set) var muted = true
    #if DEBUG && targetEnvironment(simulator)
        private(set) var observedMute: Bool?
        func disableVideoForProbe() { player.setProperty("vid", "no") }
    #endif
    private(set) var tracks: [MPVTrack] = []
    private(set) var videoWidth: Int?
    private(set) var videoHeight: Int?
    private(set) var hdr: String?
    private(set) var hardwareDecoder: String?
    private(set) var droppedFrames: Int?
    @ObservationIgnored private var drops = MPVDropCounter()
    var videoCodec: String? { tracks.first { $0.kind == .video && $0.selected }?.format }
    var audioCodec: String? { tracks.first { $0.kind == .audio && $0.selected }?.format }
    private(set) var duration = 0.0
    @ObservationIgnored private(set) var position = 0.0
    @ObservationIgnored private(set) var buffered = 0.0
    @ObservationIgnored private var source: (any RemuxSource)?
    @ObservationIgnored var report: ((Event) -> Void)?

    init() {
        player = MPVPlayer(layer: layer)
        layer.videoGravity = .resizeAspect
    }

    var status: AVPlayer.TimeControlStatus {
        if paused { return .paused }
        return started && !cached && !waitingForSeek ? .playing : .waitingToPlayAtSpecifiedRate
    }

    var requirement: Opening.Picture.Requirement {
        .init(
            audioFile: audioFile && tracks.contains { $0.kind == .audio },
            videoTrack: tracks.contains { $0.kind == .video })
    }

    var receivedBytes: Int64? { source?.transfer?.received }
    var frameTime: Double { player.frameTime }
    private var hasVideo: Bool { tracks.contains { $0.kind == .video && $0.selected } }

    var hasPicture: Bool {
        guard started, !waitingForSeek, layer.superlayer != nil, !layer.bounds.isEmpty,
            layer.sampleBufferRenderer.status == .rendering, hasVideo
        else { return false }
        if #available(iOS 17.4, *), !layer.isReadyForDisplay { return false }
        // displayedPixelBuffer can be nil at nonzero rates. Check the actual video output instead.
        let stamp = frameTime
        return stamp > frameCutoff && CACurrentMediaTime() - stamp < 2
    }

    func start(
        _ input: Input, offset: Double, speed: Float, volume: Double, live: Bool = false, drive: Bool = false
    ) throws {
        player.onEvent = { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.handle(event) }
        }
        let container: MPVOpening.Input
        switch input {
        case .bytes(_, let name): container = .bytes(name)
        case .playlist: container = .playlist
        }
        do {
            try player.start(logLevel: "error", opening: MPVOpening(live: live, drive: drive, input: container))
        } catch {
            stop()
            Task { await input.close() }
            throw MediaError("兼容内核启动失败，请切换到系统内核。")
        }
        setSpeed(speed)
        setVolume(volume)
        for flag in ["pause", "paused-for-cache", "eof-reached"] { player.observe(flag, flag: true) }
        #if DEBUG && targetEnvironment(simulator)
            player.observe("mute", flag: true)
        #endif
        // Synchronous mpv reads during video output setup can deadlock the main thread.
        for value in [
            "duration", "time-pos", "demuxer-cache-time", "video-params/w", "video-params/h",
            "frame-drop-count", "decoder-frame-drop-count",
        ] { player.observe(value) }
        for name in ["track-list", "video-params/gamma", "hwdec-current"] { player.observeText(name) }
        switch input {
        case .bytes(let bytes, let name):
            audioFile = CloudFile.kind(of: name) == .audio
            source = bytes
            player.load(bytes, name: name, start: offset)
        case .playlist(let local):
            player.load(local, start: offset)
        }
    }

    private func handle(_ event: MPVPlayer.Event) {
        guard !stopped else { return }
        switch event {
        case .seek:
            sawSeek = true
            requireNewFrame()
            waitingForSeek = true
        case .playbackRestart:
            guard !waitingForSeek || sawSeek else { return }
            sawSeek = false
            waitingForSeek = false
            started = true
            cached = false
            let destination = seekDestination
            seekDestination = nil
            report?(.restarted(destination))
            return
        case .property("video-params/w", let value):
            videoWidth = value.flatMap { $0 > 0 ? Int(exactly: $0) : nil }
            return
        case .property("video-params/h", let value):
            videoHeight = value.flatMap { $0 > 0 ? Int(exactly: $0) : nil }
            return
        case .property(let name, let value) where name == "frame-drop-count" || name == "decoder-frame-drop-count":
            drops.record(name, value)
            return
        case .property(let name, let value):
            guard let value, value.isFinite else { return }
            switch name {
            case "pause": paused = value == 1
            case "paused-for-cache": cached = value == 1
            #if DEBUG && targetEnvironment(simulator)
                case "mute":
                    observedMute = value == 1
                    return
            #endif
            case "duration": duration = max(0, value)
            case "time-pos":
                position = max(0, value)
                if let count = drops.sample(at: CACurrentMediaTime()), hasVideo, count != droppedFrames {
                    droppedFrames = count
                }
                return
            case "demuxer-cache-time":
                buffered = max(0, value)
                return
            case "eof-reached" where value == 1 && started && !waitingForSeek:
                report?(.finished)
                return
            default: return
            }
        case .text("track-list", let json):
            tracks = MPVTrack.list(json)
            if !hasVideo { droppedFrames = nil }
            if !muted, !hasVideo, requirement != .audioOnly { requireNewFrame() }
        case .text("video-params/gamma", let value):
            switch value?.lowercased() {
            case "pq": hdr = "HDR · PQ"
            case "hlg": hdr = "HDR · HLG"
            default: hdr = nil
            }
            return
        case .text("hwdec-current", let value):
            hardwareDecoder = value == "no" || value?.isEmpty == true ? nil : value
            return
        case .endFile(let reason, let error):
            if error != nil { report?(.failed) } else if reason == 0 { report?(.finished) }
            return
        case .shutdown:
            report?(.failed)
            return
        default: return
        }
        report?(.changed)
    }

    func setMuted(_ value: Bool) {
        guard muted != value else { return }
        muted = value
        player.setProperty("mute", value ? "yes" : "no")
    }

    func requireNewFrame() {
        setMuted(true)
        frameCutoff = CACurrentMediaTime()
    }

    func setPaused(_ value: Bool) {
        paused = value
        player.paused = value
    }

    func setSpeed(_ speed: Float) { player.setProperty("speed", String(speed)) }
    func setVolume(_ volume: Double) { player.setProperty("volume", String(Int((volume * 100).rounded()))) }
    func selectAudio(_ id: Int) { player.setProperty("aid", String(id)) }
    func selectSubtitle(_ id: Int?) { player.setProperty("sid", id.map(String.init) ?? "no") }

    func seek(to seconds: Double) {
        requireNewFrame()
        waitingForSeek = true
        seekDestination = seconds
        sawSeek = false
        player.seek(seconds, relative: false)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        report = nil
        setMuted(true)
        player.stop()
        source = nil
    }
}

struct CompatibilitySurface: UIViewRepresentable {
    let session: CompatibilityPlayer
    let framing: PlayerFraming

    final class Surface: UIView {
        weak var session: CompatibilityPlayer?

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let session, session.layer.superlayer === layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            session.layer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isUserInteractionEnabled = false
        view.session = session
        session.layer.videoGravity = framing.gravity
        view.clipsToBounds = true
        view.layer.addSublayer(session.layer)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if session.layer.videoGravity != framing.gravity { session.layer.videoGravity = framing.gravity }
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        if let session = view.session, session.layer.superlayer === view.layer {
            session.requireNewFrame()
            session.layer.removeFromSuperlayer()
        }
        view.session = nil
    }
}
