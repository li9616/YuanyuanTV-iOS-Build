import SwiftUI

private struct Playback: Identifiable {
    let id = UUID()
    let index: Int
    let seconds: Double
    let clicked: ContinuousClock.Instant
    let route: PlaybackRoute
    let preparation: PlaybackPreparation?
}

struct DetailView: View {
    @EnvironmentObject private var store: AppStore
    let item: Listing
    @State private var alternate: Listing?
    @State private var detail: PlaybackRoute?
    @Environment(\.scenePhase) private var scenePhase
    @State private var request: UUID? = UUID()
    @State private var originalDrive = false
    @State private var reversed = false
    @State private var playback: Playback?
    @State private var switching = false
    @State private var expanded = false
    @State private var problem: String?

    private var chosen: Listing { alternate ?? item }
    private var revision: UUID? { store.library.station(chosen.origin)?.revision }
    private var loadedRevision: UUID? { detail?.station?.revision }
    private var displayed: Listing { loadedRevision == revision ? detail?.listing ?? chosen : chosen }
    private var isSaved: Bool { store.library.favorites.contains { $0.id == chosen.id } }
    private var played: Played? { store.library.history.first { $0.id == chosen.id } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let problem {
                    Notice(title: "暂时无法播放", message: problem) { request = UUID() }
                } else if let detail, loadedRevision == revision {
                    options(detail)
                } else {
                    if let station = store.library.station(chosen.origin), station.site?.plugin == .jar {
                        PluginProgress(station: station)
                    } else {
                        VStack(spacing: 10) {
                            ProgressView("获取详情…")
                            LoadingSpeed()
                        }
                        .frame(maxWidth: .infinity).padding()
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .cinemaBackground()
        .accessibilityHidden(playback != nil)
        .navigationTitle("影片详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(playback == nil ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if store.library.stations.contains(where: { $0.site != nil && $0.id != chosen.origin && $0.canSearch })
                {
                    Button("换源") { switching = true }
                }
                Button {
                    store.change { $0.toggleFavorite(displayed) }
                } label: {
                    Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                }
                .accessibilityLabel(isSaved ? "取消收藏" : "收藏")
                .disabled(!isSaved && !store.library.isAvailable(chosen.origin))
            }
        }
        .sheet(isPresented: $switching) {
            SourceChoices(current: displayed) { match in
                store.cancelPreparation()
                alternate = match
                originalDrive = false
                detail = nil
                expanded = false
                problem = nil
                request = UUID()
                switching = false
            }
        }
        .onChange(of: revision) { reload() }
        .onChange(of: store.accountSession) { reload() }
        .onDisappear {
            if store.preparation?.key.detail.movie == chosen.movie.id { store.cancelPreparation() }
        }
        .task(id: request) {
            if let request { await fetch(request) }
        }
        .task(id: request) {
            guard let token = request else { return }
            var opening = Opening(.detail)
            while request == token, detail == nil || loadedRevision != revision {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard request == token, detail == nil, problem == nil else { return }
                let station = store.library.station(chosen.origin)
                if opening.tick(
                    active: scenePhase == .active && !waitingForDriveLogin,
                    preparing: station?.preparingPlugin == true)
                {
                    request = nil
                    problem = "获取影片详情超时，请重试或换源。"
                }
            }
        }
        .fullScreenCover(item: $playback) { active in
            PlaybackView(active: active)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            if displayed.origin == .sample {
                Cover(item: displayed, aspect: 16.0 / 9.0)
                heading
            } else {
                HStack(alignment: .top, spacing: 18) {
                    Cover(item: displayed).frame(width: 108)
                    heading
                }
            }
            if !displayed.movie.summary.isEmpty {
                Text(displayed.movie.summary).font(.subheadline).foregroundStyle(.secondary)
                    .lineSpacing(4).lineLimit(expanded ? nil : 4)
                if displayed.movie.summary.count > 80 {
                    Button(expanded ? "收起介绍" : "展开介绍") { expanded.toggle() }.font(.subheadline)
                }
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(displayed.movie.name).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
            Text(store.title(displayed.origin)).font(.subheadline.weight(.medium)).foregroundStyle(Color.accentColor)
            if !displayed.movie.remark.isEmpty && displayed.movie.remark != store.title(displayed.origin) {
                Text(displayed.movie.remark).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func options(_ route: PlaybackRoute) -> some View {
        let listing = route.listing
        let line = route.line
        let startAt = route.startingPoint(played)
        if let index = startAt.index {
            let first = line.episodes[index]
            let web = first.webPage?.absoluteString == first.value
            let title =
                startAt.seconds > 0
                ? "续播 \(first.name) · \(startAt.seconds.playTime)"
                : (web ? "在应用内打开原站播放" : "立即播放")
            Button {
                start(route, index, seconds: startAt.seconds)
            } label: {
                Label(title, systemImage: "play.fill").font(.headline)
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 24)
            }
            .buttonStyle(.borderedProminent).foregroundStyle(.black).controlSize(.large)
            if web {
                Text("网页线路由原站提供，部分视频需登录或开通会员。可在播放器下方切换剧集。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        if listing.movie.lines.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(listing.movie.lines.indices, id: \.self) { i in
                        let option = listing.movie.lines[i]
                        Button {
                            select(route.selecting(i, manual: true))
                        } label: {
                            VStack(spacing: 3) {
                                Text(option.name).font(.subheadline.weight(.semibold))
                                if let station = route.station,
                                    let stats = PlaybackQuality.shared.entry(
                                        .init(station, line: option.name, network: PlaybackNetwork.shared.kind))
                                {
                                    Text(stats.summary).font(.caption2)
                                }
                            }
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .tint(i == route.lineIndex ? Color.accentColor : Color.secondary)
                        .accessibilityAddTraits(i == route.lineIndex ? .isSelected : [])
                    }
                }
            }
        }
        if line.episodes.first.map(DriveDetail.isPublic) == true {
            Button("读取原站线路") {
                originalDrive = true
                reload()
            }
            .frame(minHeight: 44)
        }
        if line.episodes.count > 1 {
            HStack {
                Text("选集 · 共 \(line.episodes.count) 集").font(.headline)
                Spacer()
                EpisodeOrder(reversed: $reversed)
            }
            EpisodeList(groups: route.groups, selected: startAt.selected, reversed: reversed) { index in
                start(route, index, seconds: startAt.index == index ? startAt.seconds : 0)
            }
        }
    }

    private func reload() {
        store.cancelPreparation()
        detail = nil
        problem = nil
        request = UUID()
    }

    private func select(_ active: PlaybackRoute) {
        detail = active
        guard scenePhase == .active, playback == nil else { return }
        let startAt = active.startingPoint(played)
        guard let index = startAt.index else { return store.cancelPreparation() }
        guard store.preparation?.matches(active, index: index, resume: startAt.seconds) != true else { return }
        store.cancelPreparation()
        store.preparation = PlaybackPreparation(
            route: active, index: index, resume: startAt.seconds, client: store.client, tapped: false)
    }

    private func start(_ active: PlaybackRoute, _ index: Int, seconds: Double) {
        let clicked = ContinuousClock.now
        guard playback == nil, active.station?.revision == revision, store.library.isAvailable(active.listing.origin),
            active.line.episodes.indices.contains(index)
        else { return }
        if store.preparation?.matches(active, index: index, resume: seconds) != true {
            store.cancelPreparation()
        }
        let ready =
            store.preparation
            ?? PlaybackPreparation(
                route: active, index: index, resume: seconds, client: store.client, tapped: true)
        ready?.claim()
        store.preparation = nil
        playback = Playback(
            index: index, seconds: seconds, clicked: clicked, route: active, preparation: ready)
    }

    @MainActor
    private func show(_ loaded: Listing, station: Station?, token: UUID) {
        guard token == request, station?.revision == revision, !Task.isCancelled,
            loaded.origin == chosen.origin, !loaded.movie.lines.isEmpty
        else { return }
        let manual = detail.flatMap {
            $0.manual && loaded.movie.lines.indices.contains($0.lineIndex) ? $0.lineIndex : nil
        }
        let index =
            manual
            ?? PlaybackQuality.shared.preferred(
                loaded.movie.lines, at: station, network: PlaybackNetwork.shared.kind, history: played?.line)
        select(PlaybackRoute(listing: loaded, station: station, lineIndex: index, manual: manual != nil))
    }

    @MainActor
    private func fetch(_ token: UUID) async {
        problem = nil
        guard detail == nil || loadedRevision != revision else { return }
        detail = nil
        let station = store.library.station(chosen.origin)
        do {
            let loaded: Listing
            if originalDrive {
                loaded = try await store.client.details(for: chosen, at: station)
            } else {
                loaded = try await store.client.driveDetails(for: chosen, at: station) { partial in
                    show(partial, station: station, token: token)
                }
            }
            show(loaded, station: station, token: token)
        } catch {
            if token == request && !Task.isCancelled && detail == nil { problem = error.localizedDescription }
        }
    }

}

private struct PlaybackView: View {
    @EnvironmentObject private var store: AppStore
    let active: Playback
    @State private var scoped: URL?

    var body: some View {
        let route = active.route
        PlayerScreen(
            title: route.listing.movie.name, lineName: route.line.name,
            queue: route.groups.titles, startIndex: active.index, resume: active.seconds,
            station: route.station, listingID: route.listing.id,
            route: route, clicked: active.clicked, preparation: active.preparation,
            resolve: { index, _ in try await resolve(index) }, progress: { _, _, _, _ in }
        )
        .onDisappear {
            active.preparation?.cancel()
            scoped?.stopAccessingSecurityScopedResource()
            scoped = nil
        }
    }

    @MainActor
    private func resolve(_ index: Int) async throws -> PlaybackTarget {
        let origin = active.route.listing.origin
        switch origin {
        case .sample:
            guard let url = Bundle.main.url(forResource: "Tide", withExtension: "mp4") else {
                throw MediaError("安装包缺少试播短片。")
            }
            return .media(url)
        case .file(let bookmark):
            if let scoped { return .media(scoped) }
            var stale = false
            guard
                let url = try? URL(
                    resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil,
                    bookmarkDataIsStale: &stale),
                !stale, url.isFileURL
            else { throw MediaError("文件授权已失效，请在「文件」中重新选择视频。") }
            if url.startAccessingSecurityScopedResource() {
                scoped = url
            } else if !FileManager.default.isReadableFile(atPath: url.path) {
                throw MediaError("无法读取视频，请在「文件」中重新选择，或先下载到本机。")
            }
            return .media(url)
        default:
            let station = store.library.station(origin)
            guard station?.revision == active.route.station?.revision else { throw MediaError("订阅已更改，请重新打开影片。") }
            return try await store.client.playback(for: origin, at: station, line: active.route.line, index: index)
        }
    }
}

struct SourceChoices: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let current: Listing
    var feedID: UUID? = nil
    var close: (() -> Void)? = nil
    let choose: (Listing) -> Void
    var body: some View {
        NavigationStack {
            List {
                ForEach(store.library.feeds.filter { feedID == nil || $0.id == feedID }) { feed in
                    let stations = feed.stations(for: .vod).filter { $0.id != current.origin && $0.canSearch }
                    if !stations.isEmpty {
                        Section(feed.name) {
                            ForEach(stations) { station in
                                NavigationLink(station.name, value: station.id)
                            }
                        }
                    }
                }
            }
            .navigationTitle("换源 · \(current.movie.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { if let close { close() } else { dismiss() } }
                }
            }
            .navigationDestination(for: Origin.self) { origin in
                results(origin, folder: nil).navigationTitle(store.title(origin))
            }
            .navigationDestination(for: Listing.self) { item in
                results(item.origin, folder: item.movie.id).navigationTitle(item.movie.name)
            }
        }
    }

    @ViewBuilder
    private func results(_ origin: Origin, folder: String?) -> some View {
        if let station = store.library.station(origin), station.canSearch {
            ScrollView {
                BrowseStation(
                    station: station, keyword: folder == nil ? current.movie.name : "",
                    folder: folder, choose: choose
                ).id(station.revision).padding()
            }.cinemaBackground()
        } else {
            Text("站点已更改，请重新选择。")
        }
    }
}
