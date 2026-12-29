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
    func usesMPV(
        drive: Bool, live: Bool, airPlay: Bool, name: String = "", complexTracks: Bool = false,
        remembered: Bool? = nil
    ) -> Bool {
        self == .mpv
            || (self == .automatic && !live && !airPlay
                && Opening.prefersMPV(name: name, drive: drive, complexTracks: complexTracks, remembered: remembered))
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

    private enum Panel { case episodes, skip, sources, lines, tools, information }

    private enum OpeningFailure: String {
        case decoder = "视频解码失败，请切换播放内核或线路。"
        case source = "无法播放，请检查片源地址或切换线路。"
        case picture = "视频没有显示画面，已停止播放。请切换线路或重试。"
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var orientation: PlaybackOrientation
    @EnvironmentObject private var store: AppStore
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
    @State private var addressIntent = MediaClient.PlaybackIntent.play
    @State private var pendingReconnect = false
    @State private var directURL: URL?
    @State private var requestedAt: ContinuousClock.Instant
    @State private var clickedAt: ContinuousClock.Instant
    @State private var routeBegan: ContinuousClock.Instant
    @State private var firstFrameSeconds: Double?
    @State private var resolveSeconds: Double?
    @State private var openingKey: PlaybackQuality.Key?
    @State private var attemptedLines = Set<Int>()
    @State private var audioActive = false
    @State private var route: PlaybackRoute?
    @State private var preparation: PlaybackPreparation?
    @State private var reversed = false
    @State private var cancelAdvance = false
    @State private var sourceTask: Task<Void, Never>?
    @State private var sourceIssue: String?
    @State private var sourceFeed: UUID?
    @State private var pendingRoute: PlaybackRoute?
    @State private var nativeMedia = PlayerMedia()
    @State private var mediaRevision = 0
    @State private var framing = PlayerFraming.fit
    @StateObject private var pictureInPicture = PictureInPicture()
    @State private var missingPosition: Double?
    @State private var checkAfterSeek = false
    @State private var player: AVPlayer?
    @State private var fallback: URL?
    @State private var plugin: PluginPlayback?

    private let initialTitle: String
    private let initialLine: String
    private let initialStation: Station?
    private let initialID: Listing.ID?
    private var title: String { route?.listing.movie.name ?? initialTitle }
    private var lineName: String { route?.line.name ?? initialLine }
    private var station: Station? { route?.station ?? initialStation }
    private var listingID: Listing.ID? { route?.listing.id ?? initialID }
    private let initialGroups: EpisodeGroups
    private var groups: EpisodeGroups { route?.groups ?? initialGroups }
    private var queue: [String] { groups.titles }
    private let liveChannels: [Movie]
    private var isLive: Bool { !liveChannels.isEmpty }
    private let resolve: @MainActor @Sendable (Int, Int) async throws -> PlaybackTarget
    private let progress: (Int, Double, Double, Bool) -> Void

    init(
        title: String, lineName: String, queue: [String], startIndex: Int, resume: Double, station: Station? = nil,
        listingID: Listing.ID? = nil, liveChannels: [Movie] = [],
        route: PlaybackRoute? = nil, clicked: ContinuousClock.Instant? = nil, preparation: PlaybackPreparation? = nil,
        resolve: @escaping @MainActor @Sendable (Int, Int) async throws -> PlaybackTarget,
        progress: @escaping (Int, Double, Double, Bool) -> Void
    ) {
        initialTitle = title
        initialLine = lineName
        initialStation = station
        initialID = listingID
        _route = State(initialValue: route)
        _preparation = State(initialValue: preparation)
        let now = clicked ?? .now
        _requestedAt = State(initialValue: now)
        _clickedAt = State(initialValue: now)
        _routeBegan = State(initialValue: now)
        _skip = State(initialValue: listingID.map { PlaybackSkip.load(for: $0) } ?? PlaybackSkip())
        let titles = liveChannels.isEmpty ? queue : liveChannels.map(\.name)
        initialGroups = route?.groups ?? EpisodeGroups(titles, live: !liveChannels.isEmpty)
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
            let split = wide && UIDevice.current.userInterfaceIdiom == .pad && width >= 960 && layout.forcedWide == nil
            let videoWidth = split ? width - min(390, width * 0.36) : width
            let videoHeight = wide ? height : portraitHeight(width: width, height: height)
            let stack = split ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            ZStack(alignment: wide ? .trailing : .bottom) {
                stack {
                    picture(wide: wide && !split, windowIsWide: windowIsWide, split: split)
                        .frame(width: videoWidth, height: videoHeight)
                        .clipped()
                        .overlay(alignment: .topTrailing) {
                            if layout.isLocked { unlockButton }
                        }
                    if !wide || split {
                        PlayerDetails(
                            title: title, source: source, route: route, media: media.summary,
                            groups: groups, index: index, reversed: $reversed, choose: choose,
                            sources: showSources, lines: { panel = .lines }, information: { panel = .information }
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
                            height: wide ? height : min(panel == .sources ? 620 : 480, height * 0.75)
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
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .interactiveDismissDisabled(layout.isLocked || panel != nil)
        .alert("无法切换站源", isPresented: Binding(get: { sourceIssue != nil }, set: { if !$0 { sourceIssue = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(sourceIssue ?? "")
        }
        .sensoryFeedback(.selection, trigger: index)
        .onChange(of: skip) {
            if let listingID { skip.save(for: listingID) }
        }
        .onChange(of: layout) { orientation.update(layout) }
        .onChange(of: speed) { applySpeed(speed) }
        .onChange(of: engine) {
            guard !replacingItem else { return }
            if player != nil || compatibility != nil {
                select(index, reuseEngine: true)
            } else if case .failed = phase {
                select(index)
            }
        }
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
            if firstPicture.waiting, player?.isExternalPlaybackActive != true, !pictureInPicture.active,
                seeks.target == nil
            {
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
        .onChange(of: scenePhase, initial: true) { _, state in updateActivity(state) }
        .onChange(of: pictureInPicture.active) {
            if !pictureInPicture.active, player != nil { invalidateFrame() }
            updateActivity(scenePhase)
        }
        .onDisappear {
            orientation.restore()
            stop()
        }
    }

    private func updateActivity(_ state: ScenePhase) {
        foreground = state == .active || pictureInPicture.active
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

    private var media: PlayerMedia {
        guard let compatibility else { return nativeMedia }
        return PlayerMedia(
            width: compatibility.videoWidth, height: compatibility.videoHeight, video: compatibility.videoCodec,
            audio: compatibility.audioCodec, hdr: compatibility.hdr, hardware: compatibility.hardwareDecoder,
            drops: compatibility.droppedFrames)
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

    private func picture(wide: Bool, windowIsWide: Bool, split: Bool) -> some View {
        ZStack {
            if let player, let item = player.currentItem {
                PlayerSurface(player: player, framing: framing, pictureInPicture: pictureInPicture) { ready in
                    guard player === self.player, player.currentItem === item else { return }
                    firstPicture.displayed = ready
                    if !ready, firstPicture.waiting, !player.isExternalPlaybackActive, !pictureInPicture.active {
                        losePicture()
                    }
                }
                .modifier(framing)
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
                    if pictureInPicture.active, case .playing = phase, panel != .skip,
                        !seeking, seeks.target == nil, status != .waitingToPlayAtSpecifiedRate
                    {
                        pausedByViewer = status == .paused
                    }
                    if status == .playing { completeOpening() }
                }
            } else if let compatibility {
                CompatibilitySurface(session: compatibility, framing: framing)
                    .modifier(framing)
                    .onAppear {
                        pictureInPicture.attach(compatibility) { playing in
                            pausedByViewer = !playing
                            setPaused(!playing)
                        } skip: { seconds in
                            guard let timeline else { return }
                            seek(max(0, min(timeline.duration, position + seconds)))
                        }
                    }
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
                        rotateButton(windowIsWide: windowIsWide, split: split)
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
                        .task(id: mediaRevision) {
                            let metadata = await PlayerMedia.native(item)
                            guard !Task.isCancelled, self.player?.currentItem === item else { return }
                            nativeMedia = metadata
                        }
                        .onReceive(events(AVPlayerItem.mediaSelectionDidChangeNotification)) { change in
                            if change.object as? AVPlayerItem === item { mediaRevision &+= 1 }
                        }
                        .onReceive(
                            item.publisher(for: \.presentationSize, options: [.new])
                                .removeDuplicates().receive(on: DispatchQueue.main)
                        ) { _ in
                            if self.player?.currentItem === item { mediaRevision &+= 1 }
                        }
                        .onReceive(item.publisher(for: \.duration).receive(on: DispatchQueue.main)) { time in
                            guard self.player?.currentItem === item else { return }
                            updateDuration(time.seconds, item: item)
                        }
                }
                if !layout.isLocked {
                    PlayerControls(
                        position: { position }, buffered: { buffered },
                        holdSpeed: { rate, locked in
                            if locked, let rate { speed = rate }
                            applySpeed(rate ?? speed)
                        },
                        volume: volume, setVolume: setVolume,
                        timeline: timeline, target: seeks.target,
                        paused: playbackStatus == .paused, wide: wide,
                        header: header(wide: wide, windowIsWide: windowIsWide),
                        next: nextButton,
                        tools: tools(wide: wide, windowIsWide: windowIsWide, split: split),
                        togglePlayback: togglePlayback, seek: seek
                    )
                    .id(request)
                }
                if let timeline, autoplayNext, !cancelAdvance, groups.next(after: index) != nil,
                    playbackStatus == .playing, !layout.isLocked, !pictureInPicture.active, seeks.target == nil
                {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        if let remaining = timeline.countdown(at: position, rate: speed) {
                            Button {
                                cancelAdvance = true
                            } label: {
                                Text("\(remaining) 秒后连播 · 取消").font(.footnote.bold())
                                    .padding(.horizontal, 12).frame(minHeight: 44)
                                    .background(.black.opacity(0.72), in: Capsule())
                            }
                            .accessibilityLabel("取消本次自动连播")
                        }
                    }
                    .padding(.trailing, 12)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if playbackStatus == .waitingToPlayAtSpecifiedRate || seeks.target != nil
                    || (firstPicture.waiting && playbackStatus == .playing && player?.isExternalPlaybackActive != true)
                {
                    BufferingNotice(
                        session: plugin, item: player?.currentItem, compatibility: compatibility,
                        target: seeks.target, waitingForPicture: firstPicture.waiting
                    ) {
                        let destination = seeks.target
                        select(index, reconnect: .reuse)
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
                    HStack(spacing: 12) {
                        if route?.station != nil {
                            Button("切换线路") { panel = .lines }.frame(minHeight: 44)
                        }
                        if case .loading = phase, canRetryLoading {
                            Button("重试") {
                                if player != nil || compatibility != nil {
                                    select(index, reconnect: .reuse)
                                } else {
                                    select(index)
                                }
                            }
                            .frame(minHeight: 44)
                        }
                        Spacer(minLength: 0)
                        if wide {
                            nextButton
                            episodePickerButton
                        }
                        rotateButton(windowIsWide: windowIsWide, split: split)
                    }
                    .font(.subheadline.bold())
                    .padding(.horizontal, 12)
                }
                .background {
                    if let listing = route?.listing {
                        Color.black.overlay { Artwork(item: listing).blur(radius: 8).opacity(0.32) }
                            .clipped().accessibilityHidden(true)
                    } else {
                        Color.black
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(!layout.isLocked && panel == nil)
        .accessibilityHidden(layout.isLocked)
    }

    // retry() still owns the adapter until the replacement item is ready.
    private var replacingItem: Bool {
        if player != nil, case .loading(let stage) = phase { return stage == .switching || stage == .preparing }
        return false
    }

    private var canRetryLoading: Bool {
        if replacingItem { return false }
        if player != nil || compatibility != nil { return true }
        if let route, let station { return station.canPrepare(route.line, index: index) }
        return station == nil || isLive
    }

    @ViewBuilder private var message: some View {
        switch phase {
        case .loading(let stage):
            VStack(spacing: 5) {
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
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(stage == .buffering ? openingText : stage.rawValue)
                        .font(.subheadline.weight(.semibold)).lineLimit(2)
                }
                if stage == .buffering && !openingText.hasPrefix("已缓冲") {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        let ahead = max(0, buffered - position)
                        if ahead > 0 {
                            Text(String(format: "已缓冲 %.1f 秒", ahead)).font(.footnote.monospacedDigit())
                        }
                    }
                }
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
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                    if queue.indices.contains(index), queue[index] != title {
                        Text(queue[index]).font(.caption).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !media.badge.isEmpty {
                    ViewThatFits {
                        Text(media.badge).font(.caption.bold()).fixedSize()
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(.black.opacity(0.42), in: Capsule())
                        Color.clear.frame(width: 0, height: 0)
                    }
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
            if case .playing = phase {
                if player != nil { PlayerRoutePicker().frame(width: 44, height: 44) }
                if pictureInPicture.possible || pictureInPicture.active {
                    Button {
                        pictureInPicture.toggle()
                    } label: {
                        Image(systemName: pictureInPicture.active ? "pip.exit" : "pip.enter")
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(pictureInPicture.active ? "退出画中画" : "画中画")
                }
            }
            if case .web = phase {
                EmptyView()
            } else {
                Button {
                    panel = .tools
                } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("播放内核")
                .accessibilityValue(activeEngineName)
                .accessibilityHint("播放设置、音轨、字幕和播放信息")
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
            Section("音轨和字幕") {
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
            }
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

    private func rotateButton(windowIsWide: Bool, split: Bool) -> some View {
        let wide = !split && layout.isWide(windowIsWide: windowIsWide)
        let label = split ? "全屏播放" : (wide ? "切换竖屏" : "切换横屏")
        return Button {
            layout.toggleLandscape(windowIsWide: windowIsWide, split: split)
        } label: {
            if layout.forcedWide != nil {
                Text("自动").font(.subheadline.bold()).frame(width: 44, height: 44).contentShape(Rectangle())
            } else {
                Image(systemName: wide ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .accessibilityLabel(layout.forcedWide != nil ? "恢复自动旋转" : label)
    }

    @ViewBuilder private var nextButton: some View {
        if let next = groups.next(after: index) {
            Button {
                if let lastAdvance, lastAdvance.duration(to: .now) < .milliseconds(600) { return }
                select(next)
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

    private func tools(wide: Bool, windowIsWide: Bool, split: Bool) -> some View {
        HStack(spacing: wide ? 6 : 2) {
            if timeline != nil {
                Menu {
                    Picker("播放速度", selection: $speed) {
                        ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.25, 2.5, 2.75, 3], id: \.self) { rate in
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
                if route?.station != nil {
                    Button {
                        panel = .lines
                    } label: {
                        Text("换源").font(.subheadline.bold()).frame(minWidth: 48, minHeight: 44)
                    }
                }
                episodePickerButton
            }
            rotateButton(windowIsWide: windowIsWide, split: split)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func panelTitle(_ panel: Panel) -> String {
        switch panel {
        case .episodes:
            if pendingRoute != nil { return "请选择对应剧集" }
            return isLive ? "直播 · 共 \(queue.count) 台" : "选集 · 共 \(queue.count) 集"
        case .skip: return "片头片尾"
        case .sources: return "换源"
        case .lines: return "站源与线路"
        case .tools: return "播放设置"
        case .information: return "播放信息"
        }
    }

    @ViewBuilder private func drawer(_ panel: Panel) -> some View {
        if panel == .sources, let route {
            if sourceTask != nil {
                VStack(spacing: 18) {
                    ProgressView("获取影片详情…")
                    Button("取消", action: closePanel).frame(minHeight: 44)
                }
            } else {
                SourceChoices(current: route.listing, feedID: sourceFeed, close: closePanel, choose: changeSource)
            }
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text(panelTitle(panel)).font(.headline)
                    Spacer()
                    if panel == .episodes, !isLive { EpisodeOrder(reversed: $reversed) }
                    Button("完成", action: closePanel).frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal)
                Divider()
                switch panel {
                case .episodes:
                    if let pending = pendingRoute {
                        Text("\(pending.station?.name ?? "") · \(pending.line.name) · 未确认同集，从头播放")
                            .font(.footnote).foregroundStyle(.secondary).padding(.top, 8)
                        EpisodePicker(groups: pending.groups, index: nil, reversed: reversed) {
                            select($0, changingTo: pending, sameEpisode: false)
                        }
                    } else {
                        EpisodePicker(groups: groups, index: index, reversed: reversed, choose: choose)
                    }
                case .skip:
                    SkipEditor(skip: $skip, position: position, duration: duration)
                case .lines:
                    if let route, let station { lineChoices(route, station: station) }
                case .tools: settings
                case .information:
                    PlayerInformation(
                        engine: activeEngineName, source: source, media: media, quality: plugin?.quality,
                        resolution: resolveSeconds, firstFrame: firstFrameSeconds,
                        item: player?.currentItem, ahead: { max(0, buffered - position) })
                case .sources: EmptyView()
                }
            }
        }
    }

    private var settings: some View {
        List {
            Section("播放内核") {
                EnginePicker(engine: $engine).disabled(replacingItem)
                if case .playing = phase {
                    LabeledContent("当前内核", value: activeEngineName)
                    Button("播放信息") { panel = .information }
                }
            }
            if case .playing = phase {
                Section("画面与播放") {
                    Picker("画面比例", selection: $framing) {
                        ForEach(PlayerFraming.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if !isLive {
                        Button(action: editSkip) {
                            LabeledContent(
                                "片头片尾", value: "\(Double(skip.opening).playTime) · \(Double(skip.ending).playTime)")
                        }
                        .disabled(!canEdit)
                        Toggle("播完自动播放下一集", isOn: $autoplayNext)
                    }
                }
                if let item = player?.currentItem, audioTracks != nil || subtitles != nil {
                    Section("音轨和字幕") {
                        if let audioTracks { trackPicker("音轨", group: audioTracks, item: item) }
                        if let subtitles { trackPicker("字幕", group: subtitles, item: item) }
                    }
                }
                if let compatibility { compatibilityTracks(compatibility) }
            }
            if route?.station != nil {
                Button("站源与线路") { panel = .lines }
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func lineChoices(_ route: PlaybackRoute, station: Station) -> some View {
        let lines = route.listing.movie.lines
        let network = PlaybackNetwork.shared.kind
        let ranking = PlaybackQuality.shared.ranked(lines, at: station, network: network)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(station.name).font(.subheadline.bold()).lineLimit(2)
                    Spacer()
                    Button("切换订阅或站源") { showSources(nil) }.frame(minHeight: 44)
                }
                Divider()
                ForEach(ranking, id: \.self) { i in
                    let line = lines[i]
                    let key = PlaybackQuality.Key(station, line: line.name, network: network)
                    let history = PlaybackQuality.shared.entry(key)
                    Button {
                        let selected = route.selecting(i, manual: true)
                        if i == route.lineIndex {
                            self.route = selected
                            closePanel()
                        } else {
                            changeRoute(selected)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(line.name.isEmpty ? "线路 \(i + 1)" : line.name).font(.headline)
                                Text(history?.summary ?? "共 \(line.episodes.count) 集")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if i == route.lineIndex {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            } else if i == ranking.first, let history, history.score > 0 {
                                Text("推荐").font(.caption.bold()).foregroundStyle(Color.accentColor)
                            }
                        }
                        .frame(minHeight: 48).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(i == route.lineIndex ? .isSelected : [])
                }
            }
            .padding(16)
        }
    }

    private func showSources(_ feed: UUID?) {
        sourceFeed = feed
        panel = .sources
    }

    private func changeSource(_ listing: Listing) {
        guard let station = store.library.station(listing.origin), sourceTask == nil else { return }
        let clicked = ContinuousClock.now
        sourceTask = Task { @MainActor in
            do {
                let loaded = try await store.client.details(for: listing, at: station)
                try Task.checkCancellation()
                guard store.library.station(listing.origin)?.revision == station.revision else {
                    throw MediaError("订阅已更改，请重新选择站点。")
                }
                let lines = loaded.movie.lines
                let ranked = PlaybackQuality.shared.ranked(lines, at: station, network: PlaybackNetwork.shared.kind)
                guard let first = ranked.first else { throw MediaError("没有可用线路。") }
                let match = ranked.first { queue.indices.contains(index) && lines[$0].match(queue[index]) != nil }
                var movie = loaded.movie
                if movie.summary.isEmpty { movie.summary = route?.listing.movie.summary ?? "" }
                sourceTask = nil
                changeRoute(
                    PlaybackRoute(
                        listing: Listing(origin: loaded.origin, movie: movie), station: station,
                        lineIndex: match ?? first, manual: true), clicked: clicked)
            } catch {
                guard !Task.isCancelled else { return }
                sourceTask = nil
                sourceIssue = error.localizedDescription
            }
        }
    }

    private func changeRoute(_ replacement: PlaybackRoute, clicked: ContinuousClock.Instant = .now) {
        if queue.indices.contains(index), route?.line.match(queue[index]) == index,
            let next = replacement.line.match(queue[index])
        {
            select(next, changingTo: replacement, clicked: clicked)
        } else {
            pendingRoute = replacement
            panel = .episodes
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
        sourceTask?.cancel()
        sourceTask = nil
        pendingRoute = nil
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
        if !isLive, autoplayNext, !cancelAdvance, let next = groups.next(after: index) {
            select(next)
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
        _ next: Int, recovering: PlayerEngine? = nil, reconnect: Opening.Recovery = .initial,
        reuseEngine: Bool = false, changingTo replacement: PlaybackRoute? = nil, sameEpisode: Bool = true,
        automaticLine: Bool = false, clicked: ContinuousClock.Instant = .now
    ) {
        let titles = replacement?.groups.titles ?? queue
        guard titles.indices.contains(next) else { return }
        let reuse = reuseEngine || recovering != nil || reconnect == .reuse
        let seekingTo = reuse || (replacement != nil && sameEpisode) ? seeks.target : nil
        stop(keepingSource: reuse, keepAudio: true)
        if let replacement {
            route = replacement
            skip = PlaybackSkip.load(for: replacement.listing.id)
            if !sameEpisode { offset = 0 }
        } else if next != index {
            offset = 0
            liveLine = 0
        }
        if let seekingTo { offset = seekingTo }
        lastAdvance = next != index && replacement == nil ? .now : nil
        addressIntent = replacement == nil && next == index && !reuse ? .refresh : .play
        index = next
        pausedByViewer = false
        recovery = reconnect
        requestedAt = clicked
        if recovering == nil && reconnect == .initial {
            if !automaticLine {
                clickedAt = clicked
                attemptedLines.removeAll()
            }
            routeBegan = clicked
            firstFrameSeconds = nil
            resolveSeconds = nil
            if !reuseEngine && !automaticLine { cancelAdvance = false }
        }
        if reconnect == .initial { automaticFallback = recovering }
        if !reuse { fallback = nil }
        phase = .loading(reconnect == .reuse ? .reconnecting : reuse ? .switching : .resolving)
        request = UUID()
    }

    private func record(_ event: PlaybackQuality.Event) {
        if let openingKey {
            PlaybackQuality.shared.record(openingKey, event, format: Opening.format(mediaName))
        }
    }

    private var mediaName: String {
        plugin?.mediaName ?? directURL?.lastPathComponent ?? ""
    }

    private var isDrive: Bool {
        plugin?.isDrive == true || Opening.isDriveLine(lineName)
    }

    private var useCompatibility: Bool {
        let history = openingKey.flatMap { PlaybackQuality.shared.entry($0) }
        let format = Opening.format(mediaName)
        let remembered = format != "other" && history?.format == format ? history?.mpv : nil
        return (automaticFallback ?? engine).usesMPV(
            drive: isDrive, live: isLive, airPlay: airPlayActive, name: mediaName,
            complexTracks: plugin?.complexTracks == true, remembered: remembered)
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
                external: player?.isExternalPlaybackActive == true || (player != nil && pictureInPicture.active))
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
        if recovery == .initial {
            firstFrameSeconds = clickedAt.duration(to: .now) / .seconds(1)
            measure("起播总计", since: clickedAt)
            record(.started(routeBegan.duration(to: .now) / .seconds(1), mpv: compatibility != nil))
        } else {
            measure("重连总计", since: requestedAt)
            record(.recovered)
        }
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
                if active.isExternalPlaybackActive || pictureInPicture.active || requirement == .audioOnly {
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
            pictureInPicture.update(duration: timeline?.duration ?? 0, rate: speed)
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
            item.preferredForwardBufferDuration = isDrive ? OpeningStart.buffer : 1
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
            (shortBuffer && ahead >= item.preferredForwardBufferDuration)
                || (plugin?.isPlaylist == true && ahead >= OpeningStart.buffer)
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
        var inStall = false
        var began = openingBegan
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard request == token else { return }
            if case .playing = phase {
                let active = foreground && !pausedByViewer && !seeking && seeks.target == nil && panel != .skip
                let waiting =
                    active && playbackStatus == .waitingToPlayAtSpecifiedRate
                    && (plugin != nil || directURL?.isFileURL == false)
                if waiting && !inStall {
                    inStall = true
                    record(.stall)
                } else if inStall && active && playbackStatus == .playing && firstPicture.ready {
                    inStall = false
                    record(.recovered)
                }
                let stalled = connection.sample(
                    waiting: waiting, playing: active && playbackStatus == .playing && firstPicture.ready,
                    bytes: waiting ? compatibility?.receivedBytes ?? plugin?.receivedBytes ?? 0 : 0,
                    ahead: waiting ? max(0, buffered - position) : 0)
                if recovery != connection.attempt { recovery = connection.attempt }
                if stalled { return reconnect() }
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
                fail("\(text)超时，请重试或切换线路。")
                return
            }
        }
    }

    private func checkMissingPicture() {
        let running = compatibility?.status ?? player?.timeControlStatus
        guard foreground, !seeking, seeks.target == nil, player?.isExternalPlaybackActive != true,
            player == nil || !pictureInPicture.active,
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
        guard engine == .automatic, automaticFallback == nil, plugin != nil || directURL != nil, request != nil else {
            return false
        }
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

    private var resolver: @MainActor @Sendable (MediaClient.PlaybackIntent) async throws -> PlaybackTarget {
        guard let route, let station = route.station else {
            return { [resolve, index, liveLine] _ in try await resolve(index, liveLine) }
        }
        return { [store, index] intent in
            guard store.library.station(station.id)?.revision == station.revision else {
                throw MediaError("订阅已更改，请重新打开影片。")
            }
            return try await store.client.playback(for: route, index: index, intent: intent)
        }
    }

    private func play(_ currentRequest: UUID) async {
        guard queue.indices.contains(index) else { return fail("没有可播放的剧集。") }
        openingKey = route?.key
        if let route { attemptedLines.insert(route.lineIndex) }
        do {
            // The retained session owns the proxy, signing headers and any existing drive operation.
            if let plugin { return try await playPlugin(plugin, token: currentRequest, reusing: true) }
            if let directURL { return try await playMedia(directURL, token: currentRequest) }
            let resolve = resolver
            var prepared: PreparedStream?
            if let preparation {
                self.preparation = nil
                do {
                    prepared = try await preparation.take()
                } catch {
                    try Task.checkCancellation()
                    guard preparation.safe else { throw error }
                }
            }
            if Task.isCancelled || request != currentRequest {
                prepared?.release()
                return
            }
            if let route, let station = route.station, store.library.station(station.id)?.revision != station.revision {
                prepared?.release()
                throw MediaError("订阅已更改，请重新打开影片。")
            }
            let target: PlaybackTarget
            if let prepared {
                target = prepared.target
            } else {
                target = try await resolve(addressIntent)
            }
            guard !Task.isCancelled, request == currentRequest else {
                if let prepared {
                    prepared.release()
                } else if case .plugin(let channel) = target {
                    PluginPlayback.release(channel.url)
                }
                return
            }
            resolveSeconds = requestedAt.duration(to: .now) / .seconds(1)
            measure("解析地址", since: requestedAt)
            openingBegan = .now
            switch target {
            case .web(let page):
                deactivateAudio()
                phase = .web(page)
            case .media(let stream, let page):
                directURL = stream
                fallback = page
                try await playMedia(stream, token: currentRequest, prepared: prepared)
            case .plugin(let channel):
                let session = PluginPlayback(channel, probeKey: openingKey, prefetchVOD: canPrefetch) {
                    guard case .plugin(let fresh) = try? await resolve(.refresh) else { return nil }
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

    private var canPrefetch: Bool {
        PlaybackNetwork.shared.allowsPreparation
            && Opening.canPrefetch(live: isLive, drive: isDrive, resume: offset, intro: skip.opening)
    }

    private func playMedia(_ stream: URL, token: UUID, prepared: PreparedStream? = nil) async throws {
        let hls = stream.pathExtension.lowercased() == "m3u8"
        let warm = prepared?.playlist != nil || (canPrefetch && hls && prepared?.triedPlaylist != true)
        if stream.isFileURL {
            if useCompatibility {
                return try startCompatibility(.bytes(Remux.fileSource(stream), stream.lastPathComponent))
            }
        } else if warm || useCompatibility {
            let adapter = PluginPlayback(
                Channel(name: title, url: stream), prefetchVOD: warm, prepared: prepared?.playlist
            ) { nil }
            plugin = adapter
            return try await playPlugin(adapter, token: token)
        }
        try await startNative(AVPlayerItem(url: stream))
    }

    private func playPlugin(_ session: PluginPlayback, token: UUID, reusing: Bool = false) async throws {
        if !reusing {
            phase = .loading(session.isHLS ? .playlist : .preparing)
            try await session.resolveSource()
            guard !Task.isCancelled, request == token else { return }
        }
        if useCompatibility {
            return try await prepareCompatibility(session, token: token, reusing: reusing)
        }
        if reusing && session.hasNativeItem { return try await startNative(session.reconnect()) }
        let item = try await session.prepare()
        guard !Task.isCancelled, request == token else {
            session.stop()
            return
        }
        if useCompatibility { return try await prepareCompatibility(session, token: token, reusing: true) }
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

    private func deactivateAudio() {
        guard audioActive else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        audioActive = false
    }

    private func activateAudio() throws {
        guard !audioActive else { return }
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .moviePlayback)
        try audio.setActive(true)
        audioActive = true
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
            guard useCompatibility else {
                await input.close()
                guard !Task.isCancelled, request == token else { return }
                return try await playPlugin(adapter, token: token, reusing: true)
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
        try session.start(input, offset: offset, speed: speed, volume: volume, live: isLive, drive: isDrive)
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
        let initial =
            offset == 0 && skip.opening == 0 && speed == 1 && recovery == .initial
            && directURL?.isFileURL != true && item.preferredForwardBufferDuration == 0
        if isLive && item.preferredForwardBufferDuration == 0 {
            item.preferredForwardBufferDuration = 3
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        } else if initial, let openingKey, let history = PlaybackQuality.shared.entry(openingKey),
            Opening.fastStart(
                live: isLive, drive: isDrive, constrained: !PlaybackNetwork.shared.allowsPreparation,
                starts: history.starts, stalls: history.stalls, failures: history.failures)
        {
            item.preferredForwardBufferDuration = 1
            shortBuffer = true
        }
        openingPace = initial && !isLive && !shortBuffer ? OpeningStart() : nil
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
        if let route {
            store.change(historyOnly: true) {
                $0.record(
                    route.listing, line: route.line, index: index, seconds: position, duration: duration,
                    finished: finished)
            }
        } else {
            progress(index, position, duration.isFinite && duration > 0 ? duration : 0, finished)
        }
    }

    private func fail(_ message: String) {
        measure("播放失败")
        if let route, let station, route.line.episodes.indices.contains(index) {
            let key = StreamKey(
                detail: DetailKey(station: station, movie: route.listing.movie.id),
                line: route.line.name, episode: route.line.episodes[index])
            Task { [client = store.client] in await client.streamCache.remove { $0 == key } }
        }
        #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-testLocalPlugins") {
                PlaybackProbe.report("player error \(message)")
            }
        #endif
        record(.failed)
        if let route, let station = route.station, !route.manual, !isLive,
            store.library.station(station.id)?.revision == station.revision,
            attemptedLines.count < 2, queue.indices.contains(index), route.line.match(queue[index]) == index,
            let backup = station.backup(
                for: queue[index], lines: route.listing.movie.lines,
                ranked: PlaybackQuality.shared.ranked(
                    route.listing.movie.lines, at: station, network: PlaybackNetwork.shared.kind),
                excluding: attemptedLines)
        {
            select(backup.episode, changingTo: route.selecting(backup.line, manual: false), automaticLine: true)
            return
        }
        layout.unlock()
        stop()
        phase = .failed(message)
    }

    private func stop(keepingSource: Bool = false, keepAudio: Bool = false) {
        sourceTask?.cancel()
        sourceTask = nil
        preparation?.cancel()
        preparation = nil
        pendingRoute = nil
        pictureInPicture.detach()
        nativeMedia = PlayerMedia()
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
        }
        if !keepAudio { deactivateAudio() }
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
