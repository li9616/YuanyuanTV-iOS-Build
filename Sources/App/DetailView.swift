import SwiftUI

private struct Playback: Identifiable {
    let id = UUID()
    let listing: Listing
    let revision: UUID?
    let line: Line
    let titles: [String]
    let index: Int
    let seconds: Double
}

struct DetailView: View {
    @EnvironmentObject private var store: AppStore
    let item: Listing
    @State private var alternate: Listing?
    @State private var detail: Listing?
    @State private var loadedRevision: UUID?
    @Environment(\.scenePhase) private var scenePhase
    @State private var request: UUID? = UUID()
    @State private var lineIndex = 0
    @State private var playback: Playback?
    @State private var switching = false
    @State private var expanded = false
    @State private var problem: String?

    private var chosen: Listing { alternate ?? item }
    private var revision: UUID? { store.library.station(chosen.origin)?.revision }
    private var displayed: Listing { loadedRevision == revision ? detail ?? chosen : chosen }
    private var isSaved: Bool { store.library.favorites.contains { $0.id == chosen.id } }
    private var played: Played? { store.library.history.first { $0.id == chosen.id } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let problem {
                    Notice(title: "暂时无法播放", message: problem) { request = UUID() }
                } else if let detail, loadedRevision == revision, detail.movie.lines.indices.contains(lineIndex) {
                    options(detail, detail.movie.lines[lineIndex])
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
        .navigationTitle("影片详情")
        .navigationBarTitleDisplayMode(.inline)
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
                alternate = match
                detail = nil
                expanded = false
                problem = nil
                request = UUID()
                switching = false
            }
        }
        .onChange(of: revision) { request = UUID() }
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
    private func options(_ listing: Listing, _ line: Line) -> some View {
        let saved = played
        let resumeIndex = saved?.index(in: line) ?? 0
        let offset = saved?.resume(in: line, at: resumeIndex) ?? 0
        if line.episodes.indices.contains(resumeIndex) {
            let first = line.episodes[offset > 0 ? resumeIndex : 0]
            let web = first.webPage?.absoluteString == first.value
            let title =
                offset > 0
                ? "续播 \(line.episodes[resumeIndex].name) · \(offset.playTime)"
                : (web ? "在应用内打开原站播放" : "立即播放")
            Button {
                start(listing, line, offset > 0 ? resumeIndex : 0)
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
                        Button(listing.movie.lines[i].name) { lineIndex = i }
                            .buttonStyle(.bordered).controlSize(.large)
                            .tint(i == lineIndex ? Color.accentColor : Color.secondary)
                            .accessibilityAddTraits(i == lineIndex ? .isSelected : [])
                    }
                }
            }
        }
        if line.episodes.count > 1 {
            Text("选集 · 共 \(line.episodes.count) 集").font(.headline)
            EpisodeList(titles: line.episodes.map(\.name), selected: saved?.index(in: line)) { index in
                start(listing, line, index)
            }
        }
    }

    private func start(_ listing: Listing, _ line: Line, _ index: Int) {
        guard loadedRevision == revision, store.library.isAvailable(listing.origin) else { return }
        playback = Playback(
            listing: listing, revision: revision, line: line, titles: line.episodes.map(\.name), index: index,
            seconds: played?.resume(in: line, at: index) ?? 0)
    }

    @MainActor
    private func fetch(_ token: UUID) async {
        problem = nil
        guard detail == nil || loadedRevision != revision else { return }
        detail = nil
        let station = store.library.station(chosen.origin)
        do {
            let loaded = try await store.client.details(for: chosen, at: station)
            guard token == request, station?.revision == revision, !Task.isCancelled else { return }
            lineIndex = loaded.movie.lines.firstIndex { $0.name == played?.line } ?? 0
            loadedRevision = station?.revision
            detail = loaded
        } catch {
            if token == request && !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}

private struct PlaybackView: View {
    @EnvironmentObject private var store: AppStore
    let active: Playback
    @State private var scoped: URL?

    var body: some View {
        PlayerScreen(
            title: active.listing.movie.name, lineName: active.line.name,
            queue: active.titles, startIndex: active.index, resume: active.seconds,
            station: store.library.station(active.listing.origin), listingID: active.listing.id,
            resolve: { index, _ in try await resolve(index) }
        ) {
            index, seconds, duration, finished in
            store.change(historyOnly: true) {
                $0.record(
                    active.listing, line: active.line, index: index, seconds: seconds,
                    duration: duration, finished: finished)
            }
        }
        .onDisappear {
            scoped?.stopAccessingSecurityScopedResource()
            scoped = nil
        }
    }

    @MainActor
    private func resolve(_ index: Int) async throws -> PlaybackTarget {
        let origin = active.listing.origin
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
            guard station?.revision == active.revision else { throw MediaError("订阅已更改，请重新打开影片。") }
            return try await store.client.playback(for: origin, at: station, line: active.line, index: index)
        }
    }
}

private struct SourceChoices: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let current: Listing
    let choose: (Listing) -> Void
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.library.stations.filter { $0.site != nil && $0.id != current.origin && $0.canSearch })
                    { station in
                        NavigationLink(station.name, value: station.id)
                    }
                } header: {
                    Text("用「\(current.movie.name)」搜索其他站点")
                }
            }
            .navigationTitle("切换片源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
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
