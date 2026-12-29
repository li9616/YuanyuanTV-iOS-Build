import AVFoundation
import AVKit
import Combine
import SwiftUI

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    let framing: PlayerFraming
    let pictureInPicture: PictureInPicture
    let displayChanged: (Bool) -> Void

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var video: AVPlayerLayer { layer as! AVPlayerLayer }
        var readiness: AnyCancellable?
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.video.videoGravity = framing.gravity
        view.isUserInteractionEnabled = false
        view.video.player = player
        Task { @MainActor [weak view] in
            guard let view, view.video.player === player else { return }
            pictureInPicture.attach(view.video)
        }
        view.readiness = view.video.publisher(for: \.isReadyForDisplay)
            .combineLatest(view.video.publisher(for: \.player))
            .receive(on: DispatchQueue.main)
            .sink { [weak view] _ in
                guard let view else { return }
                displayChanged(view.video.player === player && view.video.isReadyForDisplay)
            }
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if view.video.videoGravity != framing.gravity { view.video.videoGravity = framing.gravity }
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.readiness = nil
        view.video.player = nil
    }
}

struct PlayerRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemMint
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

@MainActor
struct PlayerControls<Header: View, Next: View, Tools: View>: View {
    let position: () -> Double
    let buffered: () -> Double
    let holdSpeed: (Float?, Bool) -> Void
    let volume: Double
    let setVolume: (Double) -> Void
    let timeline: PlaybackTimeline?
    let target: Double?
    let paused: Bool
    let wide: Bool
    let header: Header
    let next: Next
    let tools: Tools
    let togglePlayback: () -> Void
    let seek: (Double) -> Void

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = true
    @State private var interaction = 0
    @State private var drag: PlaybackDrag?
    @State private var barTarget: Double?
    @State private var level: PlaybackLevel?
    @State private var amount = 0.0
    @State private var brightnessBeforePlayback: CGFloat?
    @State private var boost: HoldSpeed?
    @GestureState private var dragging = false
    @GestureState private var holding: HoldSpeed?

    private var current: Double {
        let seconds = target ?? position()
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var preview: Double? { barTarget ?? drag?.target }

    private var countdown: Int? {
        visible && !paused && !dragging && boost == nil && !voiceOver && target == nil && scenePhase == .active
            ? interaction : nil
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(taps(width: proxy.size.width))
                    .simultaneousGesture(swipe(size: proxy.size))
                    .simultaneousGesture(hold)
                    .accessibilityLabel(visible ? "隐藏播放控制" : "显示播放控制")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { visible.toggle() }
                if visible {
                    header
                        .background(
                            LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
                                .allowsHitTesting(false)
                        )
                        .frame(maxHeight: .infinity, alignment: .top)
                    transport
                        .background(
                            LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                                .allowsHitTesting(false)
                        )
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                if boost != nil || level != nil || (preview != nil && timeline != nil) {
                    feedback
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
                        .allowsHitTesting(false)
                }
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: visible)
        .onChange(of: dragging) { if !dragging { clearDrag() } }
        .onChange(of: holding) {
            setBoost(!paused && timeline != nil && scenePhase == .active && !voiceOver ? holding : nil)
        }
        .onChange(of: wide) {
            resetGesture()
            reveal()
        }
        .onChange(of: paused) {
            if paused { setBoost(nil) }
            reveal()
        }
        .onChange(of: voiceOver) { if voiceOver { reveal() } }
        .onChange(of: scenePhase) {
            if scenePhase != .active { resetGesture() }
            if scenePhase == .background { restoreBrightness() }
        }
        .onDisappear {
            resetGesture()
            restoreBrightness()
        }
        .task(id: countdown) {
            guard countdown != nil else { return }
            #if DEBUG && targetEnvironment(simulator)
                // XCTest can take longer than the countdown to synthesize an edge tap.
                if ProcessInfo.processInfo.arguments.contains("-testNavigation") { return }
            #endif
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            if !Task.isCancelled { visible = false }
        }
    }

    @ViewBuilder private var feedback: some View {
        if let boost {
            VStack(spacing: 4) {
                Label(String(format: "%g×", boost.rate), systemImage: boost.locked ? "lock.fill" : "forward.fill")
                    .foregroundStyle(Color.accentColor)
                Text(boost.locked ? "松手锁定倍速" : "左右调速 · 上滑锁定").font(.caption)
            }
        } else if let level {
            let icon =
                switch level {
                case .brightness: "sun.max.fill"
                case .volume: amount == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill"
                }
            Label("\(Int((amount * 100).rounded()))%", systemImage: icon)
        } else if let preview, let timeline {
            VStack(spacing: 4) {
                Text("\(preview.playTime) / \(timeline.duration.playTime)")
                let delta = (preview - (drag?.start ?? current)).rounded()
                Text("\(delta < 0 ? "快退" : "快进") \(abs(delta).playTime)")
                    .font(.caption.monospacedDigit()).foregroundStyle(Color.accentColor)
            }
        }
    }

    private func reveal() {
        visible = true
        interaction += 1
    }

    private func restoreBrightness() {
        guard let original = brightnessBeforePlayback else { return }
        UIApplication.shared.appWindowScene?.screen.brightness = original
        brightnessBeforePlayback = nil
    }

    private func clearDrag() {
        barTarget = nil
        drag = nil
        level = nil
    }

    private func setBoost(_ value: HoldSpeed?) {
        guard value != boost else { return }
        boost = value
        holdSpeed(value?.rate, false)
    }

    private func resetGesture() {
        clearDrag()
        setBoost(nil)
    }

    private func taps(width: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2).exclusively(before: SpatialTapGesture())
            .onEnded { tap in
                switch tap {
                case .first(let doubleTap):
                    let fraction = Double(doubleTap.location.x / max(1, width))
                    if let destination = timeline?.doubleTap(from: current, fraction: fraction) {
                        seek(destination)
                    } else {
                        togglePlayback()
                    }
                    reveal()
                case .second:
                    visible.toggle()
                }
            }
    }

    private var hold: some Gesture {
        // GestureState also resets on cancellation, including an interrupted touch.
        LongPressGesture(minimumDuration: 0.42, maximumDistance: 10)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($holding) { value, active, _ in
                if case .second(true, let drag) = value {
                    active = HoldSpeed(
                        horizontal: Double(drag?.translation.width ?? 0),
                        vertical: Double(drag?.translation.height ?? 0))
                }
            }
            .onEnded { value in
                guard case .second(true, let drag?) = value, boost != nil, !paused, !voiceOver,
                    scenePhase == .active
                else { return }
                let final = HoldSpeed(
                    horizontal: Double(drag.translation.width), vertical: Double(drag.translation.height))
                if final.locked {
                    boost = nil
                    holdSpeed(final.rate, true)
                    reveal()
                }
            }
    }

    private func swipe(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard holding == nil, boost == nil, barTarget == nil else { return }
                let dx = Double(value.translation.width)
                let dy = Double(value.translation.height)
                if drag == nil {
                    // Lock the direction and the initial value for the entire touch.
                    drag = PlaybackDrag(start: current, horizontal: dx, vertical: dy)
                    if abs(dy) >= abs(dx) {
                        if value.startLocation.x < size.width / 2 {
                            if let screen = UIApplication.shared.appWindowScene?.screen {
                                if brightnessBeforePlayback == nil { brightnessBeforePlayback = screen.brightness }
                                level = .brightness(Double(screen.brightness))
                            }
                        } else {
                            level = .volume(volume)
                        }
                    }
                }
                if let level, let value = level.adjusted(vertical: dy, height: Double(size.height)) {
                    amount = value
                    switch level {
                    case .brightness: UIApplication.shared.appWindowScene?.screen.brightness = CGFloat(value)
                    case .volume: setVolume(value)
                    }
                } else if let timeline {
                    drag?.update(timeline: timeline, horizontal: dx, width: Double(size.width))
                }
            }
            .onEnded { _ in
                if let destination = drag?.target, timeline != nil { seek(destination) }
                clearDrag()
            }
    }

    private var transport: some View {
        VStack(spacing: 0) {
            if let timeline {
                TimelineView(.animation(minimumInterval: 0.25, paused: paused || scenePhase != .active)) { _ in
                    scrubber(timeline, seconds: preview ?? current)
                }
            }
            HStack(spacing: 4) {
                Button {
                    togglePlayback()
                    reveal()
                } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .font(.title3).frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(paused ? "播放" : "暂停")
                if wide { next }
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    HStack(spacing: 4) {
                        Text((preview ?? current).playTime)
                        if let timeline {
                            Text("/ \(timeline.duration.playTime)").foregroundStyle(.white.opacity(0.72))
                        }
                    }
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.72)
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: 0)
                tools
            }
            .padding(.horizontal, 6)
        }
    }

    private func scrubber(_ timeline: PlaybackTimeline, seconds: Double) -> some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let played = CGFloat(max(0, min(seconds / timeline.duration, 1))) * width
            let end = buffered()
            let loaded = end.isFinite ? CGFloat(max(0, min(end / timeline.duration, 1))) * width : 0
            let diameter: CGFloat = barTarget == nil ? 11 : 17
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.23))
                Capsule().fill(.white.opacity(0.45)).frame(width: loaded)
                Capsule().fill(Color.accentColor).frame(width: played)
            }
            .frame(height: barTarget == nil ? 3 : 5)
            .overlay(alignment: .leading) {
                Circle().fill(.white).frame(width: diameter, height: diameter)
                    .shadow(color: .black.opacity(0.36), radius: 2)
                    .offset(x: played - diameter / 2)
            }
            .frame(height: 44)
            .animation(
                paused || dragging || target != nil || reduceMotion ? nil : .linear(duration: 0.25),
                value: played
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { value in
                        barTarget = timeline.position(fraction: Double(value.location.x / width))
                    }
                    .onEnded { value in
                        if barTarget != nil { seek(timeline.position(fraction: Double(value.location.x / width))) }
                        clearDrag()
                    }
            )
        }
        .frame(height: 44)
        .padding(.horizontal, 18)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(seconds.playTime)，共 \(timeline.duration.playTime)")
        .accessibilityAdjustableAction { direction in
            let delta: Double = direction == .increment ? 10 : -10
            seek(max(0, min(timeline.duration, current + delta)))
            reveal()
        }
    }
}
