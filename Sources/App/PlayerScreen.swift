import AVFoundation
import Combine
import SwiftUI
import WebKit

import struct TVCore.Channel
import class TVCore.Diagnostics
import struct TVCore.MPVTrack
import struct TVCore.OpeningStart
import enum TVCore.PlayerEngine
import enum TVCore.Remux
import enum TVCore.SeekResume

extension PlayerEngine {
    func usesMPV(drive: Bool, live: Bool, airPlay: Bool) -> Bool {
        self == .mpv || (self == .automatic && drive && !live && !airPlay)
    }
}

@MainActor
struct PlayerScreen: View {
    private enum Phase {
        case loading(Opening.Stage)
        case playing, finished
        case failed(String)
        case web(URL)
    }

    private enum Panel { case episodes, skip }

    private enum OpeningFailure: String {
        case decoder = "视频解码失败，请切换播放内核或线路。"
        case source = "无法播放，请检查片源地址或切换线路。"
        case picture = "视频没有显示画面，已停止播放。请切换线路或重试。"
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var orientation: PlaybackOrientation
    @State private var layout = PlaybackLayout()
    @State private var index: Int
    @State private var lastAdvance: ContinuousClock.Instant?
    @State private var liveLine = 0
    @AppStorage("autoplayNext") private var autoplayNext = true
    @State private var offset: Double
    @State private var request: UUID? = UUID()
    @State private var phase = Phase.loading(.resolving)
    @State private var openingText = ""
    @State private var retryOpening = PassthroughSubject<(AVPlayerItem, OpeningFailure), Never>()
    @State private var firstPicture = Opening.Picture()
    @State private var seeking = false
    @State private var promptedStart = false
    @State private var openingPace: OpeningStart?
    @State private var openingBegan = ContinuousClock.now
    @State private var shortBuffer = false
    @State private var playbackStatus: AVPlayer.TimeControlStatus = .paused
    @State private var duration = 0.0
    @State private var speed: Float = 1
    @State private var audioTracks: AVMediaSelectionGroup?
    @State private var subtitles: AVMediaSelectionGroup?
    @State private var seeks = PlaybackSeeks()
    @State private var seekTask: Task<Void, Never>?
    @State private var panel: Panel?
    @State private var resumeAfterEditing = false
    @State private var skip: PlaybackSkip
    @AppStorage(PlayerEngine.key) private var engine = PlayerEngine.automatic
    @State private var automaticFallback: PlayerEngine?
    @State private var resumeChecked = false
    @State private var compatibility: CompatibilityPlayer?
    @State private var volume = 1.0
    @State private var foreground = false
    @State private var resumeAfterBackground = false
    @State private var pausedByViewer = false
    @State private var resumeBegan: ContinuousClock.Instant?
    @State private var recovery = Opening.Recovery.initial
    @State private var pendingReconnect = false
    @State private var directURL: URL?
    @State private var requestedAt = ContinuousClock.now
    @State private var missingPosition: Double?
    @State private var checkAfterSeek = false
    @State private var player: AVPlayer?
    @State private var fallback: URL?
    @State private var plugin: PluginPlayback?

    private let title: String
    private let lineName: String
    private let station: Station?
    private let listingID: Listing.ID?
    private let queue: [String]
    private let liveChannels: [Movie]
    private var isLive: Bool { !liveChannels.isEmpty }
    private let resolve: @MainActor @Sendable (Int, Int) async throws -> PlaybackTarget
    private let progress: (Int, Double, Double, Bool) -> Void

    init(
        title: String, lineName: String, queue: [String], startIndex: Int, resume: Double, station: Station? = nil,
        listingID: Listing.ID? = nil, liveChannels: [Movie] = [],
        resolve: @escaping @MainActor @Sendable (Int, Int) async throws -> PlaybackTarget,
        progress: @escaping (Int, Double, Double, Bool) -> Void
    ) {
        self.title = title
        self.lineName = lineName
        self.station = station
        self.listingID = listingID
        _skip = State(initialValue: listingID.map { PlaybackSkip.load(for: $0) } ?? PlaybackSkip())
        let titles = liveChannels.isEmpty ? queue : liveChannels.map(\.name)
        self.queue = titles
        self.liveChannels = liveChannels
        self.resolve = resolve
        self.progress = progress
        _index = State(initialValue: titles.indices.contains(startIndex) ? startIndex : 0)
        _offset = State(
            initialValue: liveChannels.isEmpty && queue.indices.contains(startIndex) && resume.isFinite
                ? max(0, resume) : 0)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let windowIsWide = size.width > size.height
            let wide = layout.isWide(windowIsWide: windowIsWide)
            let rotate = layout.needsRotation(windowIsWide: windowIsWide)
            let width = rotate ? size.height : size.width
            let height = rotate ? size.width : size.height
            let videoHeight = wide ? height : portraitHeight(width: width, height: height)
            ZStack(alignment: wide ? .trailing : .bottom) {
                VStack(spacing: 0) {
                    picture(wide: wide, windowIsWide: windowIsWide)
                        .frame(width: width, height: videoHeight)
                        .overlay(alignment: .topTrailing) {
                            if layout.isLocked { unlockButton }
                        }
                    if !wide {
                        PlayerDetails(
                            title: title, source: source, queue: queue, index: index, skip: skip,
                            canEdit: canEdit, isLive: isLive, choose: choose, edit: editSkip
                        )
                        .disabled(layout.isLocked)
                        .accessibilityHidden(layout.isLocked)
                    }
                }
                .accessibilityHidden(panel != nil)
                if let panel {
                    Color.black.opacity(0.38)
                        .onTapGesture { closePanel() }
                        .accessibilityHidden(true)
                    drawer(panel)
                        .frame(
                            width: wide ? min(400, width * 0.74) : width,
                            height: wide ? height : min(420, height * 0.75)
                        )
                        .background(Color(uiColor: .secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .accessibilityAction(.escape) { closePanel() }
                }
            }
            .frame(width: width, height: height)
            .rotationEffect(.degrees(rotate ? (windowIsWide ? -90 : 90) : 0))
            .position(x: size.width / 2, y: size.height / 2)
            .persistentSystemOverlays(wide && UIDevice.current.userInterfaceIdiom == .phone ? .hidden : .automatic)
        }
        .interactiveDismissDisabled(layout.isLocked || panel != nil)
        .sensoryFeedback(.selection, trigger: index)
        .onChange(of: skip) {
            if let listingID { skip.save(for: listingID) }
        }
        .onChange(of: layout) { orientation.update(layout) }
        .onChange(of: speed) { applySpeed(speed) }
        .onChange(of: engine) { select(index) }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(.mint)
        .pluginPrompts()
        .task(id: request) {
            if let request { await play(request) }
        }
        .task(id: request) {
            if let request { await watchOpening(request) }
        }
        #if DEBUG && targetEnvironment(simulator)
            .onReceive(PlaybackProbe.seekRequest) { seek($0) }
        #endif
        .onReceive(Timer.publish(every: 8, on: .main, in: .common).autoconnect()) { _ in
            if playbackStatus == .playing { save() }
        }
        .onReceive(events(AVAudioSession.routeChangeNotification)) { _ in
            if compatibility != nil, playbackStatus != .paused, airPlayActive { switchToSystemPlayer() }
        }
        .onReceive(events(AVPlayerItem.didPlayToEndTimeNotification)) { note in
            guard let item = note.object as? AVPlayerItem, item === player?.currentItem else { return }
            if firstPicture.waiting, player?.isExternalPlaybackActive != true, seeks.target == nil {
                retryOpening.send((item, .picture))
                return
            }
            if let target = seeks.target, let timeline, target < timeline.duration { return }
            finish()
        }
        .onReceive(events(AVPlayerItem.failedToPlayToEndTimeNotification)) { note in
            guard let item = note.object as? AVPlayerItem, item === player?.currentItem else { return }
            let reason = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            mute()
            retryOpening.send((item, Self.isDecodeError(reason ?? item.error) ? .decoder : .source))
        }
        .onChange(of: scenePhase, initial: true) { _, state in
            foreground = state == .active
            if !foreground {
                if state == .background {
                    invalidateFrame()
                    if compatibility != nil { firstPicture.displayed = false }
                    resumeBegan = nil
                    resumeAfterEditing = false
                    resumeAfterBackground = !pausedByViewer && panel != .skip
                    setPaused(true)
                    save()
                    if compatibility == nil { cancelSeek() }
                } else {
                    mute()
                }
            } else {
                defer { resumeAfterBackground = false }
                if pendingReconnect, !pausedByViewer, panel != .skip {
                    reconnect()
                } else if case .loading(.buffering) = phase, !seeking {
                    if player?.currentItem?.status == .readyToPlay || compatibility != nil { setPaused(false) }
                } else if resumeAfterBackground, case .playing = phase, panel != .skip {
                    resumeBegan = .now
                    try? AVAudioSession.sharedInstance().setActive(true)
                    setPaused(false)
                }
            }
        }
        .onDisappear {
            orientation.restore()
            stop()
        }
    }

    private var source: String {
        if isLive {
            let group = liveChannels[index].remark
            return group.isEmpty ? "直播" : "直播 · \(group)"
        }
        return [station?.name, lineName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var activeEngineName: String {
        if case .playing = phase { return compatibility == nil ? "AVPlayer" : "mpv" }
        return engine.title
    }

    private func portraitHeight(width: CGFloat, height: CGFloat) -> CGFloat {
        if case .web = phase { return height * 0.68 }
        return min(width * 9 / 16, height * 0.58)
    }

    private var timeline: PlaybackTimeline? {
        isLive ? nil : PlaybackTimeline(duration: duration, end: skip.end(duration: duration))
    }

    private var canEdit: Bool {
        if case .playing = phase { return PlaybackSkip.limit(for: duration) > 0 && seeks.target == nil }
        return false
    }

    private func picture(wide: Bool, windowIsWide: Bool) -> some View {
        ZStack {
            if let player, let item = player.currentItem {
                PlayerSurface(player: player) { ready in
                    guard player === self.player, player.currentItem === item else { return }
                    firstPicture.displayed = ready
                    if !ready, firstPicture.waiting, !player.isExternalPlaybackActive { losePicture() }
                }
                .task(id: foreground) { if foreground { await monitorPicture(item, on: player) } }
                .onReceive(
                    player.publisher(for: \.isExternalPlaybackActive, options: [.new]).receive(on: DispatchQueue.main)
                ) { external in
                    guard player === self.player, player.currentItem === item,
                        player.isExternalPlaybackActive == external
                    else { return }
                    invalidateFrame()
                    completeOpening()
                }
                .task(id: firstPicture.requirement == .driveVideo) {
                    guard firstPicture.requirement == .driveVideo, !player.isExternalPlaybackActive,
                        let plugin, await plugin.needsVideoRepair(item), !Task.isCancelled,
                        player.currentItem === item, case .loading(.buffering) = phase,
                        firstPicture.waiting, !player.isExternalPlaybackActive
                    else { return }
                    retryOpening.send((item, .picture))
                }
                .id(ObjectIdentifier(item))
                .ignoresSafeArea(edges: wide ? .all : [])
                .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
                    guard player === self.player, player.currentItem === item, player.timeControlStatus == status
                    else { return }
                    if playbackStatus != status { playbackStatus = status }
                    if status == .playing { completeOpening() }
                }
            } else if let compatibility {
                CompatibilitySurface(session: compatibility)
                    .id(ObjectIdentifier(compatibility))
                    .ignoresSafeArea(edges: wide ? .all : [])
                    .task(id: foreground) { if foreground { await monitorCompatibility(compatibility) } }
            }
            switch phase {
            case .web(let url):
                VStack(spacing: 0) {
                    header(wide: wide, windowIsWide: windowIsWide)
                    WebPlayer(url: url).id(url)
                    HStack {
                        Link("用浏览器打开", destination: url).font(.subheadline)
                        Spacer()
                        if wide {
                            nextButton
                            episodePickerButton
                        }
                        rotateButton(windowIsWide: windowIsWide)
                    }
                    .padding(.horizontal)
                }
            case .playing:
                if let player, let item = player.currentItem {
                    Color.clear
                        .allowsHitTesting(false)
                        .task(id: ObjectIdentifier(item)) {
                            let captions = try? await item.asset.loadMediaSelectionGroup(for: .legible)
                            let audio = try? await item.asset.loadMediaSelectionGroup(for: .audible)
                            guard !Task.isCancelled, self.player?.currentItem === item else { return }
                            subtitles = captions
                            if let audio, audio.options.count > 1 { audioTracks = audio }
                        }
                        .onReceive(item.publisher(for: \.duration).receive(on: DispatchQueue.main)) { time in
                            guard self.player?.currentItem === item else { return }
                            updateDuration(time.seconds, item: item)
                        }
                }
                if !layout.isLocked {
                    PlayerControls(
                        position: { position }, buffered: { buffered },
                        holdSpeed: { applySpeed($0 ? 2 : speed) },
                        volume: volume, setVolume: setVolume,
                        timeline: timeline, target: seeks.target,
                        paused: playbackStatus == .paused, wide: wide,
                        header: header(wide: wide, windowIsWide: windowIsWide),
                        next: nextButton,
                        tools: tools(wide: wide, windowIsWide: windowIsWide),
                        togglePlayback: togglePlayback, seek: seek
                    )
                    .id(request)
                }
                if playbackStatus == .waitingToPlayAtSpecifiedRate || seeks.target != nil
                    || (firstPicture.waiting && playbackStatus == .playing && player?.isExternalPlaybackActive != true)
                {
                    BufferingNotice(
                        session: plugin, item: player?.currentItem, compatibility: compatibility,
                        target: seeks.target, waitingForPicture: firstPicture.waiting
                    ) {
                        let destination = seeks.target
                        select(index)
                        if let destination { offset = destination }
                    }
                    .id(request)
                }
            default:
                VStack(spacing: 0) {
                    header(wide: wide, windowIsWide: windowIsWide)
                    Spacer(minLength: 0)
                    message
                    Spacer(minLength: 0)
                    HStack {
                        Spacer()
                        if wide {
                            nextButton
                            episodePickerButton
                        }
                        rotateButton(windowIsWide: windowIsWide)
                    }
                    .padding(.horizontal, 8)
                }
                .background(.black.opacity(firstPicture.displayed && firstPicture.waiting ? 0.6 : 1))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(!layout.isLocked && panel == nil)
        .accessibilityHidden(layout.isLocked)
    }

    @ViewBuilder private var message: some View {
        switch phase {
        case .loading(let stage):
            VStack(spacing: 8) {
                if lastAdvance != nil, recovery == .initial, automaticFallback == nil, queue.indices.contains(index) {
                    Text("正在切换到 \(queue[index])").font(.headline).lineLimit(1)
                }
                if stage == .buffering, let item = player?.currentItem {
                    Color.clear.frame(height: 0)
                        .onReceive(
                            item.publisher(for: \.loadedTimeRanges, options: [.new])
                                .throttle(for: .milliseconds(150), scheduler: DispatchQueue.main, latest: true)
                        ) { _ in
                            if player?.currentItem === item { checkBuffer() }
                        }
                }
                ProgressView("\(stage == .buffering ? openingText : stage.rawValue)…")
                LoadingSpeed(session: plugin, item: player?.currentItem, compatibility: compatibility)
                    .id(stage.rawValue)
            }
        case .failed(let reason):
            ScrollView {
                Text(reason).font(.subheadline).multilineTextAlignment(.center)
                HStack {
                    if let fallback {
                        Button("在原站播放") { phase = .web(fallback) }.buttonStyle(.bordered)
                    }
                    if !queue.isEmpty {
                        Button("重试") { select(index) }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.horizontal)
        case .finished:
            Button {
                select(index)
            } label: {
                Label("重新播放", systemImage: "arrow.counterclockwise").frame(minHeight: 44)
            }
        default: EmptyView()
        }
    }

    private var unlockButton: some View {
        Button {
            layout.unlock()
        } label: {
            Label("解锁", systemImage: "lock.fill")
                .font(.subheadline.bold())
                .padding(.horizontal, 15)
                .frame(minHeight: 44)
                .background(.black.opacity(0.72), in: Capsule())
        }
        .accessibilityLabel("解除播放锁定")
        .padding(10)
    }

    private func header(wide: Bool, windowIsWide: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down").frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭播放器")
            if wide {
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                if queue.indices.contains(index) {
                    Text(queue[index]).font(.subheadline).lineLimit(1).foregroundStyle(.mint)
                        .layoutPriority(1)
                }
            }
            Spacer(minLength: 0)
            if isLive, liveChannels[index].lines.count > 1 {
                Menu {
                    ForEach(liveChannels[index].lines.indices, id: \.self) { number in
                        Button {
                            if number != liveLine {
                                liveLine = number
                                select(index)
                            }
                        } label: {
                            if liveLine == number {
                                Label("线路 \(number + 1)", systemImage: "checkmark")
                            } else {
                                Text("线路 \(number + 1)")
                            }
                        }
                    }
                } label: {
                    Text("线路 \(liveLine + 1)").font(.subheadline.bold()).frame(minHeight: 44)
                }
                .accessibilityHint("切换直播线路")
            }
            if case .playing = phase, let item = player?.currentItem {
                if audioTracks != nil || subtitles != nil {
                    Menu {
                        if let audioTracks { trackPicker("音轨", group: audioTracks, item: item) }
                        if let subtitles { trackPicker("字幕", group: subtitles, item: item) }
                    } label: {
                        Image(systemName: "captions.bubble").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("音轨和字幕")
                }
                PlayerRoutePicker().frame(width: 44, height: 44)
            }
            if case .playing = phase, let compatibility {
                compatibilityTracks(compatibility)
            }
            if case .web = phase {
                EmptyView()
            } else {
                Menu {
                    EnginePicker(engine: $engine)
                    if case .playing = phase {
                        Text(compatibility == nil ? "当前使用 AVPlayer" : "当前使用 mpv")
                    }
                } label: {
                    Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("播放内核")
                .accessibilityValue(activeEngineName)
            }
            if allowsLock {
                Button {
                    layout.lock(windowIsWide: windowIsWide)
                } label: {
                    Image(systemName: "lock.open").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("锁定播放")
                .accessibilityHint("锁定当前方向和触摸操作，点解锁恢复")
            }
            if wide {
                TimelineView(.everyMinute) { context in
                    Text(context.date, style: .time)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .fixedSize()
                        .accessibilityLabel("系统时间")
                        .accessibilityValue(Text(context.date, style: .time))
                }
                .padding(.trailing, 6)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
    }

    @ViewBuilder private func compatibilityTracks(_ session: CompatibilityPlayer) -> some View {
        let audio = session.tracks.filter { $0.kind == .audio }
        let captions = session.tracks.filter { $0.kind == .sub }
        if audio.count > 1 || !captions.isEmpty {
            Menu {
                if audio.count > 1 {
                    Picker(
                        "音轨",
                        selection: Binding(
                            get: { audio.first(where: \.selected)?.id ?? -1 }, set: { session.selectAudio($0) })
                    ) {
                        ForEach(Array(zip(audio, MPVTrack.names(audio))), id: \.0.id) { track, title in
                            Text(title).tag(track.id)
                        }
                    }
                }
                if !captions.isEmpty {
                    Picker(
                        "字幕",
                        selection: Binding(
                            get: { captions.first(where: \.selected)?.id }, set: { session.selectSubtitle($0) })
                    ) {
                        Text("关闭").tag(nil as Int?)
                        ForEach(Array(zip(captions, MPVTrack.names(captions))), id: \.0.id) { track, title in
                            Text(title).tag(Optional(track.id))
                        }
                    }
                }
            } label: {
                Image(systemName: "captions.bubble").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("音轨和字幕")
        }
    }

    private func trackPicker(_ name: String, group: AVMediaSelectionGroup, item: AVPlayerItem) -> some View {
        let selection = Binding(
            get: { item.currentMediaSelection.selectedMediaOption(in: group) },
            set: { item.select($0, in: group) })
        return Picker(name, selection: selection) {
            if group.allowsEmptySelection {
                Text("关闭").tag(nil as AVMediaSelectionOption?)
            }
            ForEach(group.options, id: \.self) { option in
                Text(option.displayName).tag(Optional(option))
            }
        }
    }

    private func rotateButton(windowIsWide: Bool) -> some View {
        let wide = layout.isWide(windowIsWide: windowIsWide)
        return Button {
            layout.toggleLandscape(windowIsWide: windowIsWide)
        } label: {
            if layout.forcedWide != nil {
                Text("自动").font(.subheadline.bold()).frame(width: 44, height: 44).contentShape(Rectangle())
            } else {
                Image(systemName: wide ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .accessibilityLabel(layout.forcedWide != nil ? "恢复自动旋转" : (wide ? "切换竖屏" : "切换横屏"))
    }

    @ViewBuilder private var nextButton: some View {
        if index + 1 < queue.count {
            Button {
                if let lastAdvance, lastAdvance.duration(to: .now) < .milliseconds(600) { return }
                select(index + 1)
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.title2).frame(width: 56, height: 52)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(isLive ? "下一台" : "下一集")
        }
    }

    @ViewBuilder private var episodePickerButton: some View {
        if queue.count > 1 {
            Button {
                panel = .episodes
            } label: {
                Text(isLive ? "频道" : "选集").font(.subheadline.bold()).frame(minWidth: 48, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
    }

    private func tools(wide: Bool, windowIsWide: Bool) -> some View {
        HStack(spacing: wide ? 6 : 2) {
            if timeline != nil {
                Menu {
                    Picker("播放速度", selection: $speed) {
                        ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                            Text(String(format: "%g×", rate)).tag(rate)
                        }
                    }
                } label: {
                    Text(speed == 1 ? "倍速" : String(format: "%g×", speed))
                        .font(.subheadline.bold()).frame(minWidth: 50, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("播放速度")
                .accessibilityValue(String(format: "%g 倍", speed))
            }
            if wide {
                if timeline != nil {
                    Button(action: editSkip) {
                        Text("片头片尾").font(.subheadline.bold()).frame(minWidth: 74, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(!canEdit)
                }
                episodePickerButton
            }
            rotateButton(windowIsWide: windowIsWide)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func drawer(_ panel: Panel) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(isLive ? "直播 · 共 \(queue.count) 台" : panel == .episodes ? "选集 · 共 \(queue.count) 集" : "片头片尾").font(
                    .headline)
                Spacer()
                Button("完成", action: closePanel).frame(minWidth: 44, minHeight: 44)
            }
            .padding(.horizontal)
            Divider()
            switch panel {
            case .episodes:
                EpisodePicker(queue: queue, index: index, choose: choose)
            case .skip:
                SkipEditor(skip: $skip, position: position, duration: duration)
            }
        }
    }

    private func choose(_ next: Int) {
        panel = nil
        if next != index { select(next) }
    }

    private func editSkip() {
        guard canEdit else { return }
        resumeAfterEditing = playbackStatus != .paused
        setPaused(true)
        panel = .skip
    }

    private func closePanel() {
        let editing = panel == .skip
        panel = nil
        if editing { closeSkipEditor() }
    }

    private var position: Double {
        let seconds = compatibility?.position ?? player?.currentTime().seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var buffered: Double {
        if let compatibility { return compatibility.buffered }
        guard let item = player?.currentItem else { return 0 }
        return position + bufferAhead(item)
    }

    private func setVolume(_ level: Double) {
        volume = min(1, max(0, level))
        player?.volume = Float(volume)
        compatibility?.setVolume(volume)
    }

    private func applySpeed(_ rate: Float) {
        compatibility?.setSpeed(rate)
        guard let player else { return }
        player.defaultRate = rate
        if player.timeControlStatus != .paused { player.rate = rate }
    }

    private func setPaused(_ paused: Bool) {
        if !paused, pendingReconnect { return reconnect() }
        if !paused, compatibility != nil, airPlayActive, switchToSystemPlayer() { return }
        if paused {
            player?.pause()
        } else if let player, let item = player.currentItem, item.status == .readyToPlay,
            !item.isPlaybackBufferEmpty, !isLive, duration > 0,
            SeekResume.shouldPlay(ahead: bufferAhead(item), remaining: duration - position)
        {
            player.playImmediately(atRate: speed)
        } else {
            player?.play()
        }
        compatibility?.setPaused(paused)
    }

    private func togglePlayback() {
        if playbackStatus != .paused {
            pausedByViewer = true
            resumeBegan = nil
            setPaused(true)
        } else if let timeline, position >= timeline.duration, seeks.target == nil {
            finish()
        } else if foreground {
            pausedByViewer = false
            setPaused(false)
        }
    }

    private func seek(_ seconds: Double) {
        guard foreground, !layout.isLocked, panel == nil, case .playing = phase,
            let timeline, seconds <= timeline.duration, seeks.request(seconds)
        else { return }
        invalidateFrame()
        if let compatibility {
            seekCompatibility(compatibility, to: seconds)
            return
        }
        guard let player, let item = player.currentItem else { return cancelSeek() }
        seekTask = Task { @MainActor in
            while !Task.isCancelled, self.player === player, player.currentItem === item, let target = seeks.target {
                let tolerance = CMTime(seconds: 0.3, preferredTimescale: 600)
                let moved = await player.seek(
                    to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance)
                guard !Task.isCancelled, self.player === player, player.currentItem === item else { return }
                if seeks.completed(target) == nil, moved {
                    if target >= timeline.duration, player.timeControlStatus != .paused, foreground {
                        finish()
                    } else {
                        checkAfterSeek = true
                        save(afterSeek: true)
                    }
                }
            }
        }
    }

    private func seekCompatibility(_ session: CompatibilityPlayer, to seconds: Double) {
        seeking = true
        session.seek(to: seconds)
        seekTask?.cancel()
        seekTask = Task { @MainActor in
            var secondsLeft = 20
            while compatibility === session, seeking {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard foreground else { continue }
                secondsLeft -= 1
                if secondsLeft == 0 { return fail("跳转超时，请重试或切换线路。") }
            }
        }
    }

    private func cancelSeek() {
        seekTask?.cancel()
        seekTask = nil
        if seeks.target != nil {
            player?.currentItem?.cancelPendingSeeks()
            seeks = PlaybackSeeks()
        }
    }

    private var allowsLock: Bool {
        switch phase {
        case .playing, .web: return true
        default: return false
        }
    }

    private func events(_ name: Notification.Name) -> some Publisher<Notification, Never> {
        NotificationCenter.default.publisher(for: name).receive(on: DispatchQueue.main)
    }

    private func finish() {
        guard case .playing = phase else { return }
        mute()
        save(finished: true)
        phase = .finished
        offset = 0
        if !isLive, autoplayNext, index + 1 < queue.count {
            select(index + 1)
        } else {
            layout.unlock()
            stop()
        }
    }

    private func closeSkipEditor() {
        defer { resumeAfterEditing = false }
        guard case .playing = phase else { return }
        let end = skip.end(duration: duration)
        player?.currentItem?.forwardPlaybackEndTime =
            end.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .invalid
        guard resumeAfterEditing, foreground else { return }
        if let end, position >= end { finish() } else { setPaused(false) }
    }

    private func reconnect() {
        guard request != nil else { return }
        guard foreground, !pausedByViewer, panel != .skip else {
            pendingReconnect = true
            return
        }
        guard let attempt = recovery.next(canRefresh: directURL != nil),
            plugin != nil || directURL?.isFileURL == false
        else { return fail(OpeningFailure.source.rawValue) }
        let destination = seeks.target
        measure(attempt == .reuse ? "开始原线路重连" : "开始刷新播放地址")
        select(index, reconnect: attempt)
        if let destination { offset = destination }
    }

    private func select(
        _ next: Int, recovering: PlayerEngine? = nil, reconnect: Opening.Recovery = .initial
    ) {
        guard queue.indices.contains(next) else { return }
        stop(keepingSource: recovering != nil || reconnect == .reuse)
        pausedByViewer = false
        recovery = reconnect
        requestedAt = .now
        if next != index {
            lastAdvance = .now
            offset = 0
            liveLine = 0
        } else {
            lastAdvance = nil
        }
        index = next
        if reconnect == .initial { automaticFallback = recovering }
        if reconnect != .reuse { fallback = nil }
        phase = .loading(reconnect == .reuse ? .reconnecting : recovering != nil ? .switching : .resolving)
        request = UUID()
    }

    private func measure(_ stage: String, since start: ContinuousClock.Instant? = nil) {
        let elapsed = start.map { " \(Int($0.duration(to: .now) / .milliseconds(1))) ms" } ?? ""
        let ahead = max(0, buffered - position)
        let name = compatibility != nil ? "mpv" : player != nil ? "AVPlayer" : engine.title
        let seconds = String(format: "%.1f", ahead)
        Diagnostics.shared.record(.info, "playback.timing", "\(name) · \(stage)\(elapsed) · 缓冲 \(seconds) 秒")
    }

    private func mute() {
        if player?.isMuted == false { player?.isMuted = true }
        compatibility?.setMuted(true)
    }

    private func invalidateFrame() {
        mute()
        if player != nil { checkAfterSeek = true }
        compatibility?.requireNewFrame()
        firstPicture.rendered = false
    }

    private func losePicture() {
        if case .playing = phase, missingPosition == nil, seeks.target == nil {
            missingPosition = position
        }
        invalidateFrame()
    }

    private func completeOpening() {
        guard request != nil,
            firstPicture.permitsSound(
                active: foreground, seeking: seeking || seeks.target != nil,
                external: player?.isExternalPlaybackActive == true)
        else { return }
        switch phase {
        case .loading(.buffering), .playing: break
        default: return
        }
        if let player {
            guard player.currentItem?.status == .readyToPlay, player.timeControlStatus == .playing else { return }
            if player.isMuted { player.isMuted = false }
        } else if let compatibility, compatibility.status == .playing {
            compatibility.setMuted(false)
        } else {
            return
        }
        if missingPosition != nil { missingPosition = nil }
        if let resumeBegan {
            measure("前台恢复", since: resumeBegan)
            self.resumeBegan = nil
        }
        guard case .loading(.buffering) = phase else { return }
        measure("首帧等待", since: openingBegan)
        measure(recovery == .initial ? "起播总计" : "重连总计", since: requestedAt)
        if shortBuffer { player?.currentItem?.preferredForwardBufferDuration = 0 }
        openingPace = nil
        #if DEBUG && targetEnvironment(simulator)
            PlaybackProbe.beganPlaying(at: position)
        #endif
        phase = .playing
    }

    private func monitorPicture(_ item: AVPlayerItem, on active: AVPlayer) async {
        var probe: AVPlayerItemVideoOutput?
        defer { if let probe { item.remove(probe) } }
        var missed = 0
        while !Task.isCancelled, player === active, active.currentItem === item {
            if foreground, !seeking, seeks.target == nil, active.timeControlStatus == .playing,
                item.status == .readyToPlay, let requirement = firstPicture.requirement
            {
                if active.isExternalPlaybackActive || requirement == .audioOnly {
                    completeOpening()
                } else if firstPicture.displayed {
                    // The layer may be ready with no video frames. A seek also leaves the old frame visible.
                    let flowing = item.tracks.contains { $0.isEnabled && $0.currentVideoFrameRate > 0 }
                    var frame = flowing && !checkAfterSeek
                    if !frame {
                        if probe == nil {
                            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
                            item.add(output)
                            probe = output
                        }
                        let now = item.currentTime()
                        if let probe, probe.hasNewPixelBuffer(forItemTime: now) {
                            frame = probe.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) != nil
                        }
                    }
                    if frame {
                        if flowing, let output = probe {
                            item.remove(output)
                            probe = nil
                        }
                        missed = 0
                        if checkAfterSeek { checkAfterSeek = false }
                        if !firstPicture.rendered { firstPicture.rendered = true }
                        completeOpening()
                    } else if firstPicture.rendered {
                        // Allow a sample boundary during a rendition change.
                        missed += 1
                        if missed >= 2 { losePicture() }
                    }
                }
            } else {
                missed = 0
            }
            let delay =
                foreground && !firstPicture.ready
                    && (active.timeControlStatus != .paused || firstPicture.requirement == nil) ? 75 : 400
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
        }
    }

    private func monitorCompatibility(_ session: CompatibilityPlayer) async {
        while !Task.isCancelled, compatibility === session {
            if foreground, session.status == .playing, !seeking, seeks.target == nil {
                if firstPicture.requirement != .audioOnly {
                    let displayed = session.hasPicture
                    if displayed {
                        if !firstPicture.displayed { firstPicture.displayed = true }
                        if !firstPicture.rendered { firstPicture.rendered = true }
                    } else if firstPicture.displayed || !session.muted {
                        firstPicture.displayed = false
                        losePicture()
                    }
                }
                completeOpening()
                if case .playing = phase, let end = skip.end(duration: duration), session.position >= end {
                    finish()
                    return
                }
            }
            let delay = foreground && !firstPicture.ready ? 75 : 250
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
        }
    }

    private func bufferAhead(_ item: AVPlayerItem) -> Double {
        let ranges = item.loadedTimeRanges.compactMap { value -> Range<Double>? in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = range.end.seconds
            return start.isFinite && end.isFinite && start < end ? start..<end : nil
        }
        return Opening.bufferAhead(at: item.currentTime().seconds, ranges: ranges)
    }

    @discardableResult
    private func checkBuffer(samplePace: Bool = false) -> Double {
        guard case .loading(.buffering) = phase, !seeking, let player, let item = player.currentItem,
            item.status == .readyToPlay || openingPace != nil || plugin?.isPlaylist == true
        else { return 0 }
        let ahead = bufferAhead(item)
        // Request a smaller buffer only after two steady samples, then restore automatic sizing.
        if samplePace, !shortBuffer, foreground, speed == 1,
            openingPace?.update(loaded: ahead, now: openingBegan.duration(to: .now) / .seconds(1)) == true
        {
            shortBuffer = true
            item.preferredForwardBufferDuration = OpeningStart.buffer
        }
        if player.timeControlStatus == .playing, firstPicture.waiting {
            openingText = "等待视频画面"
        } else if ahead > 0 || item.status == .readyToPlay {
            let text = ahead > 0 ? String(format: "已缓冲 %.1f 秒，正在起播", ahead) : "等待视频数据"
            if text != openingText { openingText = text }
        }
        guard item.status == .readyToPlay, firstPicture.requirement != nil else { return ahead }
        // A playlist can become ready before its first segment has arrived.
        if !promptedStart, foreground, player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
            player.reasonForWaitingToPlay == .toMinimizeStalls, !item.isPlaybackBufferEmpty,
            item.duration.seconds.isFinite, item.duration.seconds > 0,
            ((plugin?.isPlaylist == true || shortBuffer) && ahead >= 2)
                || (!isLive && offset > 0 && speed == 1
                    && SeekResume.shouldPlay(
                        ahead: ahead, remaining: item.duration.seconds - item.currentTime().seconds))
        {
            promptedStart = true
            player.playImmediately(atRate: speed)
        }
        return ahead
    }

    private func watchOpening(_ token: UUID) async {
        var opening = Opening(.resolving)
        var connection = Opening.Connection(attempt: recovery)
        var began = openingBegan
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard request == token else { return }
            if case .playing = phase {
                let active = foreground && !pausedByViewer && !seeking && seeks.target == nil && panel != .skip
                let waiting =
                    active && playbackStatus == .waitingToPlayAtSpecifiedRate
                    && (plugin != nil || directURL?.isFileURL == false)
                let stalled = connection.sample(
                    waiting: waiting, playing: active && playbackStatus == .playing && firstPicture.ready,
                    bytes: waiting ? compatibility?.receivedBytes ?? plugin?.receivedBytes ?? 0 : 0,
                    ahead: waiting ? max(0, buffered - position) : 0)
                if recovery != connection.attempt { recovery = connection.attempt }
                if stalled, recovery.next(canRefresh: directURL != nil) != nil { return reconnect() }
                checkMissingPicture()
                continue
            }
            guard case .loading(let stage) = phase else { return }
            if opening.stage != stage || began != openingBegan {
                opening = Opening(stage)
                began = openingBegan
            }
            if stage == .buffering {
                let ahead = checkBuffer(samplePace: true)
                checkMissingPicture()
                guard request == token, case .loading(.buffering) = phase else { continue }
                if let plugin, plugin.canSwitchPlaylist, let item = player?.currentItem,
                    player?.timeControlStatus != .playing,
                    opening.stalled(
                        active: foreground && !seeking, bytes: plugin.receivedBytes ?? 0, buffered: ahead)
                {
                    retryOpening.send((item, .source))
                }
            }
            #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("-testLocalPlugins") {
                    PlaybackProbe.report(
                        "opening \(stage) item=\(player?.currentItem?.status.rawValue ?? -1) player=\(player?.timeControlStatus.rawValue ?? -1) scene=\(scenePhase)"
                    )
                }
            #endif
            if opening.tick(
                active: foreground && !waitingForDriveLogin,
                preparing: stage == .resolving && station?.preparingPlugin == true)
            {
                if recovery == .reuse, directURL != nil { return reconnect() }
                let text = stage == .buffering ? openingText : stage.rawValue
                fail("\(text)超时，请重试或返回详情页切换线路。")
                return
            }
        }
    }

    private func checkMissingPicture() {
        let running = compatibility?.status ?? player?.timeControlStatus
        guard foreground, !seeking, seeks.target == nil, player?.isExternalPlaybackActive != true,
            firstPicture.stalled(playing: running == .playing)
        else { return }
        if let item = player?.currentItem {
            retryOpening.send((item, .picture))
        } else if compatibility != nil, !switchToSystemPlayer() {
            fail(OpeningFailure.picture.rawValue)
        }
    }

    private static func isDecodeError(_ error: Error?) -> Bool {
        guard let code = (error as? AVError)?.code else { return false }
        return code == .decodeFailed || code == .decoderNotFound || code == .decoderTemporarilyUnavailable
    }

    private var airPlayActive: Bool {
        player?.isExternalPlaybackActive == true
            || AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    @discardableResult
    private func switchToSystemPlayer() -> Bool {
        guard engine == .automatic, automaticFallback == nil, plugin != nil, request != nil else { return false }
        select(index, recovering: .avPlayer)
        return true
    }

    private func nativeFailure(_ issue: OpeningFailure) {
        if issue != .source, engine == .automatic, automaticFallback == nil, !airPlayActive {
            select(index, recovering: .mpv)
        } else {
            fail(issue.rawValue)
        }
    }

    private func play(_ currentRequest: UUID) async {
        guard queue.indices.contains(index) else { return fail("没有可播放的剧集。") }
        do {
            // Repeating a plugin play request may create another transfer in the user's drive.
            if recovery == .reuse || automaticFallback != nil, let plugin {
                return try await playPlugin(plugin, token: currentRequest)
            }
            if recovery == .reuse, let directURL {
                return try await startNative(AVPlayerItem(url: directURL))
            }
            let target = try await resolve(index, liveLine)
            guard !Task.isCancelled, request == currentRequest else {
                if case .plugin(let channel) = target { PluginPlayback.release(channel.url) }
                return
            }
            measure("解析地址", since: requestedAt)
            openingBegan = .now
            switch target {
            case .web(let page):
                phase = .web(page)
                return
            case .media(let stream, let page):
                directURL = stream
                fallback = page
                let drive = !stream.isFileURL && Opening.isDriveLine(lineName)
                if (automaticFallback ?? engine).usesMPV(drive: drive, live: isLive, airPlay: airPlayActive) {
                    if stream.isFileURL {
                        let bytes = try Remux.fileSource(stream)
                        return try startCompatibility(.bytes(bytes, stream.lastPathComponent))
                    }
                    let session = PluginPlayback(Channel(name: title, url: stream)) { nil }
                    plugin = session
                    return try await prepareCompatibility(session, token: currentRequest)
                }
                try await startNative(AVPlayerItem(url: stream))
            case .plugin(let channel):
                let session = PluginPlayback(channel) { [resolve, index, liveLine] in
                    guard case .plugin(let fresh) = try? await resolve(index, liveLine) else { return nil }
                    return (fresh.url, fresh.headers)
                }
                plugin = session
                try await playPlugin(session, token: currentRequest)
            }
        } catch {
            guard !Task.isCancelled, request == currentRequest else { return }
            fail((error as? LocalizedError)?.errorDescription ?? "暂时无法开始播放，请重试。")
        }
    }

    private func playPlugin(_ session: PluginPlayback, token: UUID) async throws {
        if automaticFallback == nil, recovery != .reuse {
            phase = .loading(session.isPlaylist ? .playlist : .preparing)
            // A generic plugin proxy may only become a drive stream after resolution.
            try await session.resolveSource()
            guard !Task.isCancelled, request == token else { return }
        }
        let drive = session.isDrive || Opening.isDriveLine(lineName)
        if (automaticFallback ?? engine).usesMPV(drive: drive, live: isLive, airPlay: airPlayActive) {
            return try await prepareCompatibility(
                session, token: token, reusing: recovery == .reuse || automaticFallback == .mpv)
        }
        if recovery == .reuse { return try await startNative(session.reconnect()) }
        let item = try await session.prepare()
        guard !Task.isCancelled, request == token else {
            session.stop()
            return
        }
        try await startNative(item)
    }

    private func startNative(_ item: AVPlayerItem) async throws {
        measure("准备视频", since: recovery == .reuse || automaticFallback != nil ? requestedAt : openingBegan)
        beginBuffering(item)
        let activePlayer = AVPlayer(playerItem: item)
        activePlayer.isMuted = true
        activePlayer.volume = Float(volume)
        activePlayer.defaultRate = speed
        player = activePlayer
        try activateAudio()
        try await observe(item, on: activePlayer)
    }

    private func activateAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .moviePlayback)
        try audio.setActive(true)
    }

    private func prepareCompatibility(_ adapter: PluginPlayback, token: UUID, reusing: Bool = false) async throws {
        phase = .loading(automaticFallback != nil ? .switching : .preparing)
        do {
            let input = try await adapter.prepareCompatibility(reusing: reusing)
            guard !Task.isCancelled, request == token else {
                await input.close()
                adapter.stop()
                return
            }
            try startCompatibility(input)
            if airPlayActive { switchToSystemPlayer() }
        } catch {
            guard !Task.isCancelled, request == token else { return }
            if !switchToSystemPlayer() { throw error }
        }
    }

    private func startCompatibility(_ input: CompatibilityPlayer.Input) throws {
        measure("准备视频", since: recovery == .reuse || automaticFallback != nil ? requestedAt : openingBegan)
        let session = CompatibilityPlayer()
        firstPicture = Opening.Picture()
        resumeChecked = false
        compatibility = session
        openingBegan = .now
        openingText = automaticFallback == .mpv ? "正在用 mpv 恢复画面" : "正在用 mpv 打开视频"
        phase = .loading(.buffering)
        do { try activateAudio() } catch {
            Task { await input.close() }
            throw error
        }
        session.report = { [weak session] event in
            guard let session, compatibility === session else { return }
            receive(event, from: session)
        }
        try session.start(input, offset: offset, speed: speed, volume: volume)
        if !foreground { session.setPaused(true) }
    }

    private func receive(_ event: CompatibilityPlayer.Event, from session: CompatibilityPlayer) {
        playbackStatus = session.status
        firstPicture.requirement = session.requirement
        if session.duration > 0, session.duration != duration {
            duration = session.duration
            plugin?.setDuration(duration)
        }
        switch event {
        case .failed:
            if case .playing = phase { return reconnect() }
            if recovery == .reuse, directURL != nil { return reconnect() }
            if case .loading = phase, switchToSystemPlayer() { return }
            return fail("兼容内核无法播放此视频，已停止。请检查线路或切换内核。")
        case .finished:
            guard !seeking else { return }
            if case .playing = phase, firstPicture.ready {
                finish()
            } else if !switchToSystemPlayer() {
                fail(OpeningFailure.picture.rawValue)
            }
            return
        case .restarted(let destination):
            if let destination {
                seekTask?.cancel()
                seeking = false
                if let next = seeks.completed(destination) { return seekCompatibility(session, to: next) }
                save(afterSeek: true)
            }
        case .changed: break
        }
        if session.started, !resumeChecked, duration > 0, !isLive, case .loading = phase {
            resumeChecked = true
            let desired = skip.start(resume: offset, duration: duration)
            if desired != offset {
                openingText = desired > 0 ? "跳过片头" : "恢复播放进度"
                invalidateFrame()
                return seekCompatibility(session, to: desired)
            }
        }
        if session.started, firstPicture.waiting, !seeking, case .loading = phase { openingText = "等待视频画面" }
    }

    private func beginBuffering(_ item: AVPlayerItem) {
        firstPicture = Opening.Picture()
        promptedStart = false
        shortBuffer = false
        duration = 0
        let playlist = plugin?.isHLS ?? ((item.asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m3u8")
        openingPace =
            !isLive && (playlist || plugin?.isDrive == true) && offset == 0 && skip.opening == 0
            ? OpeningStart() : nil
        openingBegan = .now
        _ = openingPace?.update(loaded: 0, now: 0)
        if plugin?.canSwitchPlaylist == true {
            openingText = "已获取播放列表，等待视频数据"
        } else if plugin?.usingBackup == true {
            openingText = "正在用备用方式打开视频"
        } else {
            openingText = playlist ? "等待片源响应" : Opening.Stage.buffering.rawValue
        }
        phase = .loading(.buffering)
    }

    private func updateDuration(_ seconds: Double, item: AVPlayerItem) {
        guard seconds.isFinite, seconds > 0, seconds != duration else { return }
        duration = seconds
        plugin?.setDuration(seconds)
        item.forwardPlaybackEndTime =
            skip.end(duration: seconds).map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .invalid
    }

    private func observe(_ item: AVPlayerItem, on activePlayer: AVPlayer) async throws {
        var item = item
        while !Task.isCancelled {
            // Ask for the saved keyframe before the player buffers the beginning of the file.
            let early = skip.earlyResume(offset, exact: recovery != .initial)
            if let early {
                openingText = "恢复播放进度"
                activePlayer.seek(
                    to: CMTime(seconds: early.seconds, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: early.tolerance, preferredTimescale: 600),
                    toleranceAfter: .zero, completionHandler: { _ in })
            } else if offset == 0, skip.opening == 0, foreground {
                activePlayer.play()
            }
            let current = item
            let stalled = retryOpening.filter { $0.0 === current }.map { (AVPlayerItem.Status.failed, $0.1) }
            for await (status, issue) in current.publisher(for: \.status, options: [.initial, .new]).removeDuplicates()
                .map({ ($0, OpeningFailure.source) })
                .merge(with: stalled)
                .buffer(size: 2, prefetch: .byRequest, whenFull: .dropOldest).values
            {
                guard !Task.isCancelled, player === activePlayer, activePlayer.currentItem === current else { return }
                if status == .failed {
                    if issue == .picture && (firstPicture.ready || activePlayer.isExternalPlaybackActive) { continue }
                    let reason: OpeningFailure = Self.isDecodeError(item.error) ? .decoder : issue
                    mute()
                    if reason == .source {
                        if case .playing = phase { return reconnect() }
                        if recovery == .reuse, directURL != nil { return reconnect() }
                    }
                    activePlayer.pause()
                    guard case .loading = phase, let plugin else { return nativeFailure(reason) }
                    phase = .loading(plugin.canSwitchPlaylist || reason != .source ? .switching : .preparing)
                    let replacement: AVPlayerItem?
                    do {
                        replacement = try await plugin.retry(item.error, decoding: reason != .source)
                    } catch {
                        guard !Task.isCancelled, player === activePlayer else { return }
                        if reason != .source { return nativeFailure(reason) }
                        throw error
                    }
                    guard !Task.isCancelled, player === activePlayer else { return }
                    guard let next = replacement else { return nativeFailure(reason) }
                    item = next
                    beginBuffering(next)
                    activePlayer.replaceCurrentItem(with: next)
                    break
                }
                guard status == .readyToPlay else { continue }
                let requirement: Opening.Picture.Requirement
                if let plugin {
                    requirement = await plugin.pictureRequirement(item)
                } else {
                    let name = (item.asset as? AVURLAsset)?.url.lastPathComponent ?? ""
                    requirement = PluginPlayback.pictureRequirement(item, name: name)
                }
                guard !Task.isCancelled, player === activePlayer, activePlayer.currentItem === item else { return }
                let duration = item.duration.seconds
                updateDuration(duration, item: item)
                let start = skip.start(resume: offset, duration: duration)
                let landed = early?.landed(at: activePlayer.currentTime().seconds, target: start) == true
                if early != nil, !duration.isFinite || duration <= 0 {
                    item.cancelPendingSeeks()
                } else if !landed, start > 0 || early != nil {
                    let intro = start > 0 && start == Double(skip.opening)
                    openingText = intro ? "跳过片头" : "恢复播放进度"
                    seeking = true
                    let tolerance = CMTime(
                        seconds: start == offset ? early?.tolerance ?? 0 : 0, preferredTimescale: 600)
                    let restored = await activePlayer.seek(
                        to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: tolerance,
                        toleranceAfter: .zero)
                    guard !Task.isCancelled, player === activePlayer, activePlayer.currentItem === item else { return }
                    seeking = false
                    if item.status == .failed { continue }
                    if !restored && !intro { return fail("恢复播放进度失败，请重试。") }
                }
                firstPicture.requirement = requirement
                openingText = "等待视频数据"
                if foreground, case .loading(.buffering) = phase {
                    if item.isPlaybackBufferEmpty {
                        activePlayer.play()
                    } else {
                        activePlayer.playImmediately(atRate: speed)
                    }
                    completeOpening()
                }
            }
        }
    }

    private func save(finished: Bool = false, afterSeek: Bool = false) {
        guard !isLive, case .playing = phase, finished || seeks.target == nil,
            player?.currentItem != nil || compatibility != nil
        else { return }
        let position = afterSeek || finished ? self.position : (missingPosition ?? self.position)
        guard position.isFinite, position >= 0, position > 0 || finished || afterSeek else { return }
        if !finished && !afterSeek && position == offset { return }
        plugin?.setPosition(position)
        offset = position
        progress(index, position, duration.isFinite && duration > 0 ? duration : 0, finished)
    }

    private func fail(_ message: String) {
        measure("播放失败")
        #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-testLocalPlugins") {
                PlaybackProbe.report("player error \(message)")
            }
        #endif
        layout.unlock()
        stop()
        phase = .failed(message)
    }

    private func stop(keepingSource: Bool = false) {
        mute()
        save()
        cancelSeek()
        request = nil
        panel = nil
        resumeAfterEditing = false
        resumeAfterBackground = false
        pendingReconnect = false
        resumeBegan = nil
        seeking = false
        checkAfterSeek = false
        missingPosition = nil
        playbackStatus = .paused
        duration = 0
        audioTracks = nil
        subtitles = nil
        firstPicture = Opening.Picture()
        if player != nil || compatibility != nil {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            compatibility?.stop()
            compatibility = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        if !keepingSource {
            directURL = nil
            plugin?.stop()
            plugin = nil
        }
    }
}

private struct WebPlayer: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.pauseAllMediaPlayback()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = action.request.url, let frame = action.targetFrame,
                Catalog.webURL(url.absoluteString) != nil || (!frame.isMainFrame && url.absoluteString == "about:blank")
            else { return decisionHandler(.cancel) }
            decisionHandler(.allow)
        }
    }
}
