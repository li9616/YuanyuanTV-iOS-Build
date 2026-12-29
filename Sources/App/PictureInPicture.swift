import AVKit
import Combine

/// Owns the PiP controller for the current rendering layer. Starting PiP is always a user action.
@MainActor
final class PictureInPicture: NSObject, ObservableObject, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate
{
    @Published private(set) var possible = false
    @Published private(set) var active = false
    private var controller: AVPictureInPictureController?
    private var observation: NSKeyValueObservation?
    private weak var session: CompatibilityPlayer?
    private var timebase: CMTimebase?
    private var play: ((Bool) -> Void)?
    private var skip: ((Double) -> Void)?
    private var rate: Float = 1

    // AVKit may synchronously ask about a sample buffer on a non-main thread.
    private final class Status: @unchecked Sendable {
        let lock = NSLock()
        var paused = true
        var duration = 0.0
    }
    private nonisolated let status = Status()

    func attach(_ layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        detach()
        install(.init(playerLayer: layer))
    }

    func attach(_ session: CompatibilityPlayer, play: @escaping (Bool) -> Void, skip: @escaping (Double) -> Void) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        detach()
        self.session = session
        self.play = play
        self.skip = skip
        install(.init(sampleBufferDisplayLayer: session.layer, playbackDelegate: self))
    }

    private func install(_ source: AVPictureInPictureController.ContentSource) {
        let pip = AVPictureInPictureController(contentSource: source)
        controller = pip
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        observation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] pip, _ in
            Task { @MainActor [weak self] in
                guard let self, controller === pip else { return }
                possible = pip.isPictureInPicturePossible
            }
        }
    }

    func update(duration: Double, rate: Float) {
        guard let session else { return }
        self.rate = rate
        let changed = status.lock.withLock {
            let changed = status.paused != session.paused || status.duration != duration
            status.paused = session.paused
            status.duration = duration
            return changed
        }
        if changed { controller?.invalidatePlaybackState() }
        syncTimebase()
    }

    func toggle() {
        guard let controller else { return }
        if active {
            controller.stopPictureInPicture()
        } else if controller.isPictureInPicturePossible {
            if let session {
                var clock: CMTimebase?
                CMTimebaseCreateWithSourceClock(
                    allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &clock)
                guard let clock else { return }
                timebase = clock
                syncTimebase(force: true)
                session.layer.controlTimebase = clock
            }
            active = true
            controller.startPictureInPicture()
        }
    }

    private func syncTimebase(force: Bool = false) {
        guard let session, let timebase else { return }
        let speed = session.status == .playing ? Double(rate) : 0
        guard
            force || CMTimebaseGetRate(timebase) != speed
                || abs(CMTimebaseGetTime(timebase).seconds - session.position) > 0.75
        else { return }
        CMTimebaseSetRateAndAnchorTime(
            timebase, rate: speed, anchorTime: CMTime(seconds: session.position, preferredTimescale: 600),
            immediateSourceTime: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    private func ended() {
        if timebase != nil { session?.layer.controlTimebase = nil }
        timebase = nil
        active = false
    }

    func detach() {
        observation = nil
        controller?.delegate = nil
        if active { controller?.stopPictureInPicture() }
        ended()
        controller = nil
        session = nil
        possible = false
        play = nil
        skip = nil
    }

    private nonisolated func finish(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self, self.controller === controller else { return }
            self.ended()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        finish(controller)
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
    ) {
        finish(controller)
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor [weak self] in completionHandler(self?.controller === controller) }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.controller === controller else { return }
            self.play?(playing)
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController)
        -> CMTimeRange
    {
        let duration = status.lock.withLock { status.duration }
        guard duration > 0 else { return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
        return CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        status.lock.withLock { status.paused }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, skipByInterval interval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor [weak self] in
            defer { completionHandler() }
            guard let self, self.controller === controller, interval.seconds.isFinite else { return }
            self.skip?(interval.seconds)
        }
    }
}
