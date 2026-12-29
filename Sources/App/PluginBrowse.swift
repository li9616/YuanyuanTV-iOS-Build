import SwiftUI
import TVCore

@MainActor
var waitingForDriveLogin: Bool {
    PluginSignIn.shared.prompt != nil || DriveAccessPrompt.shared.request != nil
}

extension Station {
    var preparingPlugin: Bool {
        guard let progress = pluginProgress else { return false }
        switch progress.stage {
        case .checking, .downloading, .verifying, .preparing, .queued, .reusing, .converting: return true
        default: return false
        }
    }
}

struct CatalogDestination: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage(RecentKeywords.key) private var history = RecentKeywords()
    @State private var recorded = false
    let item: Listing

    var body: some View {
        if let station = store.library.station(item.origin) {
            if station.site == nil {
                LiveChannels(station: station, startingAt: item.movie)
                    .id(station.revision).navigationTitle(station.name).navigationBarTitleDisplayMode(.inline)
                    .cinemaBackground()
            } else if station.site?.plugin != nil && station.plugins == nil {
                Text("请先在「设置 → 片源」信任此订阅，才能运行插件。")
            } else if station.usesSpiderGateway, item.movie.action != nil {
                Text("该站点已交给安卓网关，请在安卓端配置。")
            } else if let action = item.movie.action {
                PluginSetting(station: station, action: action).navigationTitle(item.movie.name)
            } else if item.movie.folder == true {
                ScrollView { BrowseStation(station: station, folder: item.movie.id).padding() }
                    .navigationTitle(item.movie.name).cinemaBackground()
            } else if station.site?.indexOnly == true {
                FeedSearch(sources: store.library.searchSources(for: station), keyword: item.movie.name)
                    .id(station.revision).padding(.horizontal, 12)
                    .navigationTitle(item.movie.name).navigationBarTitleDisplayMode(.inline).cinemaBackground()
                    .onAppear {
                        guard !recorded else { return }
                        recorded = true
                        history.remember(item.movie.name)
                    }
            } else {
                DetailView(item: item)
            }
        } else {
            DetailView(item: item)
        }
    }
}

struct PushLink: View {
    let station: Station
    @State private var address = ""

    var body: some View {
        TextField("粘贴网盘分享链接", text: $address)
            .textFieldStyle(.roundedBorder)
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        if let url = Catalog.webURL(address) {
            let movie = Movie(id: url.absoluteString, name: url.host ?? "网盘分享", remark: "", summary: "", lines: [])
            NavigationLink("打开分享", value: Listing(origin: station.id, movie: movie))
                .buttonStyle(.borderedProminent)
        }
    }
}

struct PluginProgress: View {
    let station: Station

    var body: some View {
        VStack(spacing: 10) {
            if station.usesSpiderGateway {
                ProgressView("正在通过安卓网关读取\(station.name)…")
            } else if station.plugins != nil {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let progress = station.pluginProgress
                    ProgressView(value: progress?.fraction) { Text(status(progress)) }
                    if let progress, let detail = detail(progress) {
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                ProgressView("加载中…")
            }
            LoadingSpeed()
        }.padding().frame(maxWidth: .infinity)
    }

    private func status(_ progress: PluginPreparation.Snapshot?) -> String {
        guard let progress else { return "正在读取\(station.name)…" }
        if progress.host?.isEmpty == false { return "正在等待站点响应…" }
        switch progress.stage {
        case .checking: return "正在检查本机插件…"
        case .verifying: return "正在校验插件…"
        case .queued:
            if station.site?.plugin == .jar, !PluginPreparation.runtimeReady { return "正在启动 Java 运行环境…" }
            return "正在等待其他站点完成…"
        case .downloading: return "正在下载插件…"
        case .preparing: return "正在启动站点…"
        case .reusing: return "正在使用本机插件…"
        case .converting: return "正在转换插件…"
        case .loading: return "正在读取\(station.name)…"
        @unknown default: return "加载中…"
        }
    }

    private func detail(_ progress: PluginPreparation.Snapshot) -> String? {
        if progress.stage == .downloading, progress.received > 0 {
            let received = ByteCountFormatter.string(fromByteCount: progress.received, countStyle: .file)
            guard let expected = progress.expected, expected > 0 else { return "已下载 \(received)" }
            return "\(received) / \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))"
        }
        if progress.converted > 0 || progress.reused > 0 {
            return "已转换 \(progress.converted) 个类 · 已复用 \(progress.reused) 个类"
        }
        return progress.stage == .converting ? "首次转换完成后会保存在本机。" : nil
    }
}

struct FeedSearch: View {
    @EnvironmentObject private var store: AppStore
    let sources: [Station]
    let keyword: String
    @State private var results = SearchResults()
    @State private var showFailures = false
    @State private var run: UUID? = UUID()
    @State private var fullRetryToken: UUID?

    var body: some View {
        let done = results.finished.count == sources.count
        VStack(alignment: .leading, spacing: 8) {
            if sources.isEmpty {
                Text("订阅中没有已启用的搜索站点，请在「设置 → 片源」检查订阅。")
            } else if !done || !results.failures.isEmpty {
                HStack {
                    if !done {
                        ProgressView(
                            "已查 \(results.finished.count)/\(sources.count) 站，\(results.groups.count) 站有结果",
                            value: Double(results.finished.count), total: Double(sources.count)
                        )
                        .font(.caption)
                    } else {
                        Text("\(results.groups.count) 站有结果").font(.subheadline)
                        Spacer()
                    }
                    if !results.failures.isEmpty {
                        Button("\(results.failures.count) 站失败") { showFailures = true }
                            .font(.footnote).frame(minHeight: 44)
                    }
                    if !done {
                        Button(run == nil ? "继续" : "停止") { run = run == nil ? UUID() : nil }
                            .buttonStyle(.bordered)
                    }
                }
            }
            if !results.groups.isEmpty {
                SearchColumns(results: $results)
            } else if !done && run != nil {
                LoadingSpeed()
            } else if done && !sources.isEmpty {
                Text(results.failures.count == sources.count ? "所有站点查询失败。" : "没有找到「\(keyword)」。")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $showFailures) {
            NavigationStack {
                List {
                    Button("重试失败站点") {
                        showFailures = false
                        results.retryFailures()
                        let token = UUID()
                        fullRetryToken = token
                        run = token
                    }.disabled(!done && run != nil)
                    ForEach(results.failures, id: \.station.id) { failure in
                        Text("\(failure.station.name) · \(failure.reason)")
                    }
                }
                .navigationTitle("查询失败").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showFailures = false } }
            }
        }
        .task(id: run) {
            guard let token = run else { return }
            let pending = sources.filter { !results.finished.contains($0.id) }
            let window: MediaClient.SearchWindow = fullRetryToken == token ? .full : .aggregate
            await store.client.search(keyword, in: pending, window: window) { source, movies, error in
                guard run == token, !Task.isCancelled else { return }
                results.receive(source, movies: movies, error: error)
            }
            if fullRetryToken == token { fullRetryToken = nil }
        }
    }

}

struct SearchColumns: View {
    @Binding var results: SearchResults

    var body: some View {
        GeometryReader { geometry in
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 4) {
                    stationButton("全部", id: nil)
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(results.groups, id: \.station.id) { group in
                                stationButton(group.station.name, id: group.station.id)
                            }
                        }
                    }
                }
                .frame(width: min(168, max(76, geometry.size.width * 0.255)))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(results.visible, id: \.station.id) { group in
                            Text(group.station.name).font(.headline)
                            MovieGrid(station: group.station, movies: group.movies)
                        }
                    }
                    .padding(.bottom)
                }
                .id(results.selected)
            }
        }
        // The two columns scroll independently, so neither can determine the tab bar's background.
        .clipped()
        .padding(.bottom, 6)
        .toolbarBackground(Color(white: 0.035), for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
    }

    private func stationButton(_ name: String, id: Origin?) -> some View {
        let active = results.selected == id
        return Button {
            results.selected = id
        } label: {
            Text(name).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                .padding(6).frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(active ? Color.black : Color.primary)
                .background(active ? Color.accentColor : .white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
