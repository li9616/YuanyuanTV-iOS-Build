import SwiftUI
import TVCore

@main
struct YuanyuanTVApp: App {
    @UIApplicationDelegateAdaptor(PlaybackOrientation.self) private var playbackOrientation
    @StateObject private var store = AppStore()
    #if DEBUG && targetEnvironment(simulator)
        @State private var probe: PlaybackProbe.Presentation?
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                if store.ready {
                    RootView()
                        #if DEBUG && targetEnvironment(simulator)
                            .onAppear { PlaybackProbe.start($probe) }
                            .fullScreenCover(item: $probe) { $0.screen }
                        #endif
                } else {
                    Color.black.ignoresSafeArea().overlay { ProgressView("打开片库…") }
                }
            }
            .environmentObject(store)
            .environmentObject(playbackOrientation)
            .preferredColorScheme(.dark)
            .tint(.accentColor)
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var ready = false
    @Published private(set) var library = Library()
    @Published var warning: String?
    @Published private(set) var client = MediaClient()

    private var warming: Task<Void, Never>?
    @Published private(set) var accountSession = UUID()
    var preparation: PlaybackPreparation?

    private let location: URL
    private let files = DispatchQueue(label: "com.yuanyuan.tv.ios.library", qos: .userInitiated)
    private var canWrite = false
    private(set) var pendingWrites = 0
    private var background = UIBackgroundTaskIdentifier.invalid

    init(location: URL = URL.applicationSupportDirectory.appendingPathComponent("library.json")) {
        #if DEBUG && targetEnvironment(simulator)
            let location = NavigationFixture.location(for: location)
        #endif
        self.location = location
        self.client = makeClient()
        _ = PlaybackNetwork.shared
        WebSniff.install(WKWebSniffer())
        files.async {
            let result = Result { try Library.read(from: location) }
            DispatchQueue.main.async {
                switch result {
                case .success(let saved):
                    self.library = saved
                    self.canWrite = true
                    if location == URL.applicationSupportDirectory.appendingPathComponent("library.json") {
                        Task {
                            await PluginVersions.shared.removeOrphans(
                                keeping: saved.pluginVersions, libraryAt: location)
                        }
                    }
                    self.warmUp()
                case .failure:
                    self.warning = "本机片库读取失败。为保留原文件，本次打开的改动只在内存中生效。"
                }
                self.ready = true
            }
        }
    }

    func cancelPreparation() {
        preparation?.cancel()
        preparation = nil
    }

    func clearReadCaches() async {
        cancelPreparation()
        await client.clearMemory()
    }

    func accountsChanged() {
        cancelPreparation()
        accountSession = UUID()
        let old = client
        client = makeClient()
        Task { await old.clearMemory() }
        warmUp()
    }

    private func makeClient() -> MediaClient {
        var result = MediaClient()
        result.recoverPlugin = { [weak self] station in await self?.recover(station) }
        return result
    }

    func restore(_ feed: Feed, failed: Station? = nil) async throws {
        try Task.checkCancellation()
        try await PluginVersions.shared.verify(feed, failed: failed)
        try Task.checkCancellation()
        try change { try $0.restore(feed) }
    }

    private func recover(_ station: Station) async -> Station? {
        guard let feed = library.feeds.first(where: { $0.id == station.id.feedID && $0.revision == station.revision }),
            feed.previous != nil
        else { return nil }
        do {
            try await restore(feed, failed: station)
            warning = "「\(station.name)」插件与当前版本不兼容或副本已损坏。已恢复「\(feed.name)」上次可用的订阅和插件。"
            return library.station(station.id)
        } catch { return nil }
    }

    func warmUp() {
        warming?.cancel()
        warming = Task.detached(priority: .utility) { [library] in await library.warmPlugin() }
    }

    func change(historyOnly: Bool = false, _ update: (inout Library) throws -> Void) rethrows {
        var next = library
        try update(&next)
        let removed: Set<UUID> = historyOnly ? [] : library.pluginVersions.subtracting(next.pluginVersions)
        if !removed.isEmpty {
            Task { for version in removed { await PluginVersions.shared.retire(version) } }
        }
        if !historyOnly {
            let live = Set(next.feeds.map(\.revision))
            for feed in library.feeds where !live.contains(feed.revision) {
                if feed.pluginsAllowed == true, !removed.contains(feed.version) {
                    Task { await PluginVersions.shared.retire(feed.version, revision: feed.revision) }
                }
                SearchHealth.shared.remove(revision: feed.revision)
                PlaybackQuality.shared.remove(revision: feed.revision)
                if preparation?.key.detail.revision == feed.revision { cancelPreparation() }
                Task { [client] in
                    await client.detailCache.remove { $0.revision == feed.revision }
                    await client.streamCache.remove { $0.detail.revision == feed.revision }
                }
                let stale = library.stations.filter { $0.revision == feed.revision }.compactMap(\.homeKey)
                Task.detached(priority: .utility) {
                    for key in stale { AnswerCache.shared.remove(key) }
                }
            }
        }
        let restart =
            !historyOnly
            && (library.selection != next.selection
                || library.station(library.selection)?.revision != next.station(next.selection)?.revision)
        library = next
        if restart { warmUp() }
        guard canWrite else { return }
        if pendingWrites == 0 {
            background = UIApplication.shared.beginBackgroundTask(withName: "保存片库") { [weak self] in
                self?.endSaving()
            }
        }
        pendingWrites += 1
        // Keep progress updates and deletions in submission order, including the last write on backgrounding.
        files.async { [location, next] in
            let result = Result { try next.save(to: location, historyOnly: historyOnly) }
            if case .success = result, !removed.isEmpty {
                Task { for version in removed { await PluginVersions.shared.discard(version) } }
            }
            DispatchQueue.main.async {
                if case .failure = result { self.warning = "本机片库保存失败，请检查设备存储空间。" }
                self.pendingWrites -= 1
                if self.pendingWrites == 0 { self.endSaving() }
            }
        }
    }

    private func endSaving() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    func title(_ origin: Origin) -> String {
        switch origin {
        case .link: return "视频链接"
        case .file: return "文件与网盘"
        case .sample: return "本机短片"
        default: return library.station(origin)?.name ?? "原站点已失效"
        }
    }
}

enum Pane: Hashable {
    case home, search, live, settings
}

enum LibraryPage: Hashable {
    case saved
    case sources(Feed.Kind)
    case openVideo
}

struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @State var pane = Pane.home

    var body: some View {
        TabView(selection: $pane) {
            stack(HomeView(pane: $pane))
                .tabItem { Label("主页", systemImage: "house.fill") }.tag(Pane.home)
            stack(SearchView())
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }.tag(Pane.search)
            stack(LiveView())
                .tabItem { Label("直播", systemImage: "play.tv.fill") }.tag(Pane.live)
            stack(SettingsView())
                .tabItem { Label("设置", systemImage: "gearshape.fill") }.tag(Pane.settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Task { await store.clearReadCaches() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            store.cancelPreparation()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            store.warmUp()
        }
        .pluginPrompts()
        .onReceive(NotificationCenter.default.publisher(for: CloudFiles.drivesChanged).receive(on: RunLoop.main)) { _ in
            store.accountsChanged()
        }
        .alert(
            "片库提示",
            isPresented: Binding(
                get: { store.warning != nil }, set: { if !$0 { store.warning = nil } }
            )
        ) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(store.warning ?? "")
        }
    }

    private func stack(_ root: some View) -> some View {
        NavigationStack {
            root
                .navigationDestination(for: Listing.self) { CatalogDestination(item: $0) }
                .navigationDestination(for: LibraryPage.self) { page in
                    switch page {
                    case .saved: SavedView()
                    case .sources(let kind): SourcesView(pane: $pane, kind: kind)
                    case .openVideo: OpenVideoView()
                    }
                }
        }
        .toolbarBackground(Color(white: 0.035), for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
    }
}

extension View {
    func cinemaBackground() -> some View {
        background(
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.13, blue: 0.16), Color(white: 0.035)],
                startPoint: .top, endPoint: .center
            ).ignoresSafeArea()
        )
    }
}

struct Notice: View {
    let title: String
    let message: String
    var actionTitle = "重试"
    let action: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(title).font(.headline)
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(actionTitle, action: action).buttonStyle(.bordered).controlSize(.large)
        }
        .padding(.vertical, 36)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
    }
}

struct Artwork: View {
    let item: Listing
    @State private var cover: (PosterResource, UIImage)?

    private var resource: PosterResource? {
        item.movie.poster.map { PosterResource(url: $0, headers: item.movie.posterHeaders ?? [:]) }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.10, green: 0.27, blue: 0.31), Color(white: 0.09)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            if item.origin == .sample {
                Image("Tide").resizable().scaledToFill()
            } else if let cover, cover.0 == resource {
                Image(uiImage: cover.1).resizable().scaledToFill()
            } else {
                Image("Mark").resizable().scaledToFit().frame(width: 44).opacity(0.82)
            }
        }
        .task(id: resource) {
            guard let resource, let image = try? await PosterLoader.shared.image(resource), !Task.isCancelled else {
                return
            }
            cover = (resource, image)
        }
        .accessibilityHidden(true)
    }
}

struct Cover: View {
    let item: Listing
    var aspect: CGFloat = 0.7

    var body: some View {
        Color.clear.aspectRatio(aspect, contentMode: .fit)
            .overlay { Artwork(item: item) }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct MovieGrid: View {
    @EnvironmentObject private var store: AppStore
    let station: Station
    let movies: [Movie]
    var choose: ((Listing) -> Void)?
    var supplementPosters = true
    @State private var supplemented = [String: Movie]()

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 100, maximum: 176), spacing: 12, alignment: .top)],
            spacing: 18
        ) {
            ForEach(movies, id: \.id) { movie in
                let item = Listing(
                    origin: station.id, movie: movie.poster == nil ? supplemented[movie.id] ?? movie : movie)
                let card = VStack(alignment: .leading, spacing: 6) {
                    Cover(item: item)
                    Text(item.movie.name).font(.subheadline.weight(.semibold))
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    if !item.movie.remark.isEmpty {
                        Text(item.movie.remark).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let choose, item.movie.folder != true {
                    Button {
                        choose(item)
                    } label: {
                        card
                    }.buttonStyle(.plain)
                } else {
                    NavigationLink(value: item) { card }.buttonStyle(.plain)
                }
            }
        }
        .task(id: supplementPosters ? movies.last?.id : nil) {
            guard supplementPosters, let site = station.site, site.type == 0 || site.type == 1 else { return }
            let missing = movies.filter { $0.poster == nil && supplemented[$0.id] == nil }
            guard !missing.isEmpty else { return }
            let page = Page(movies: missing, categories: [], hasMore: false)
            guard let filled = try? await store.client.fillingPosters(page, site: site, station: station),
                !Task.isCancelled
            else {
                return
            }
            supplemented.merge(filled.movies.compactMap { $0.poster == nil ? nil : ($0.id, $0) }) { _, new in new }
        }
    }
}

struct MediaRow: View {
    @EnvironmentObject private var store: AppStore
    let item: Listing
    var played: Played?

    var body: some View {
        HStack(spacing: 14) {
            Cover(item: item, aspect: 1.4).frame(width: 94)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.movie.name).font(.headline)
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                if let played {
                    Text("\(played.episode) · \(played.finished ? "已看完" : played.seconds.playTime)")
                        .font(.subheadline)
                    if played.duration > 0 { ProgressView(value: played.fraction) }
                }
                Text(store.title(item.origin)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}
