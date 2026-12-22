import SwiftUI
import TVCore

struct HomeView: View {
    @EnvironmentObject private var store: AppStore
    @Binding var pane: Pane
    @State private var defaultError: String?
    @State private var retry = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                HStack {
                    Image("Mark").resizable().scaledToFit().frame(width: 34, height: 34)
                        .accessibilityHidden(true)
                    Text("沅沅影视").font(.title2.bold())
                    Spacer()
                    NavigationLink(value: LibraryPage.sources(.vod)) {
                        Image(systemName: "plus.circle").font(.title2).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("添加片源")
                }
                if let preset = store.library.defaultPreset {
                    if let defaultError {
                        Notice(title: "暂时无法读取\(preset.name)", message: defaultError) { retry += 1 }
                    } else {
                        ProgressView("读取\(preset.name)…").frame(maxWidth: .infinity)
                    }
                }
                if store.library.feeds.isEmpty {
                    sample
                    ViewThatFits(in: .horizontal) {
                        HStack { shortcuts }
                        VStack { shortcuts }
                    }
                }
                recent
                if let station = store.library.homeStation {
                    if station.site?.plugin != nil, station.plugins == nil {
                        NavigationLink(value: LibraryPage.sources(.vod)) {
                            Label("在片源中信任并启用插件", systemImage: "lock.shield")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    } else {
                        BrowseStation(station: station)
                            .id(station.id).id(station.revision)
                    }
                } else if let live = store.library.liveStation {
                    Button {
                        pane = .live
                    } label: {
                        Label("观看直播 · \(live.name)", systemImage: "play.tv.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
            .frame(maxWidth: 1060)
            .frame(maxWidth: .infinity)
        }
        .clipped()
        .padding(.bottom, 6)
        .cinemaBackground()
        .toolbar(.hidden, for: .navigationBar)
        .task(id: retry) {
            guard let preset = store.library.defaultPreset, store.warning == nil else { return }
            #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-test") }) { return }
            #endif
            defaultError = nil
            do {
                let catalog = try await store.client.subscription(at: preset.url)
                guard !Task.isCancelled, store.library.defaultPreset == preset else { return }
                try store.change { try $0.install(catalog, name: preset.name, url: preset.url) }
            } catch {
                if !Task.isCancelled { defaultError = error.localizedDescription }
            }
        }
    }

    private var sample: some View {
        NavigationLink(value: Listing.sample) {
            Color.clear.aspectRatio(1.72, contentMode: .fit)
                .overlay { Artwork(item: .sample) }
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.83)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("潮汐之间").font(.title.bold())
                        Label("本机试播 · 00:24", systemImage: "play.fill").font(.subheadline.bold())
                    }
                    .padding(18)
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var shortcuts: some View {
        NavigationLink(value: LibraryPage.sources(.vod)) {
            Label("添加订阅", systemImage: "plus").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).foregroundStyle(.black).controlSize(.large)
        NavigationLink(value: LibraryPage.openVideo) {
            Label("打开视频", systemImage: "play.rectangle").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered).controlSize(.large)
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink(value: LibraryPage.saved) {
                HStack {
                    Text("继续观看").font(.title3.bold())
                    Spacer()
                    Text("收藏与历史").font(.subheadline)
                    Image(systemName: "chevron.right").font(.caption.bold())
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收藏与历史")
            if !store.library.history.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(store.library.history.prefix(8)) { played in
                            NavigationLink(value: played.listing) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Cover(item: played.listing, aspect: 1.65)
                                        .overlay(alignment: .bottom) {
                                            if played.duration > 0 {
                                                ProgressView(value: played.fraction).padding(.horizontal, 9)
                                            }
                                        }
                                    Text(played.listing.movie.name).font(.subheadline.bold()).lineLimit(1)
                                    Text(played.finished ? "已看完" : "\(played.episode) · \(played.seconds.playTime)")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(width: 156, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

struct StationPicker: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        Menu {
            let selected = store.library.homeStation?.id
            ForEach(store.library.feeds.filter { $0.supports(.vod) }) { feed in
                Section(feed.name) {
                    ForEach(feed.stations(for: .vod)) { station in
                        Button {
                            store.change { $0.select(station.id) }
                        } label: {
                            if station.id == selected {
                                Label(station.name, systemImage: "checkmark")
                            } else {
                                Text(station.name)
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up")
                Text(store.library.homeStation?.name ?? "选择站点")
                    .font(.headline).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
            }
            .frame(minHeight: 44)
        }
        .accessibilityHint("切换站点")
    }
}

struct SearchView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        let home = store.library.homeStation
        let station = home ?? store.library.liveStation
        SearchContent(station: station, sources: station.map { store.library.searchSources(for: $0) } ?? [])
            .toolbar {
                if home != nil {
                    ToolbarItem(placement: .topBarTrailing) { StationPicker().frame(maxWidth: 190) }
                }
            }
    }
}

private struct SearchContent: View {
    let station: Station?
    let sources: [Station]
    @AppStorage(RecentKeywords.key) private var history = RecentKeywords()
    @FocusState private var editing: Bool
    @State private var confirmClear = false
    @State private var text = ""
    @State private var keyword = ""
    @State private var searchID = UUID()
    @State private var onlyCurrent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let station {
                let grouped = !sources.isEmpty && (!onlyCurrent || !station.canSearch)
                if !station.canSearch && sources.isEmpty {
                    ScrollView {
                        Text(
                            station.site?.plugin != nil && station.plugins == nil
                                ? "请先在「设置 → 片源」信任并启用这个订阅。"
                                : "此订阅没有可搜索的站点。"
                        ).foregroundStyle(.secondary)
                        recentSearches(canSearch: false)
                    }
                } else {
                    searchField
                    if station.canSearch, !sources.isEmpty, sources.count > 1 || station.site == nil {
                        Picker("搜索范围", selection: $onlyCurrent) {
                            Text("本订阅 · \(sources.count) 站").tag(false)
                            Text(station.site == nil ? "当前频道表" : "当前站点").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    if keyword.isEmpty {
                        ScrollView {
                            if history.terms.isEmpty {
                                Text(grouped ? "输入片名后按搜索，结果会按站点陆续显示。" : "输入片名或频道名后按搜索。")
                                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            recentSearches(canSearch: true)
                        }
                    } else if grouped && (sources.count > 1 || station.id != sources.first?.id) {
                        FeedSearch(sources: sources, keyword: keyword)
                            .id(station.id).id(station.revision).id(searchID)
                    } else {
                        ScrollView { BrowseStation(station: station, keyword: keyword) }
                            .id(station.id).id(station.revision).id(searchID)
                    }
                }
            } else {
                ScrollView {
                    ContentUnavailableView {
                        Label("还没有片源", systemImage: "film")
                    } description: {
                        Text("添加订阅后，就能在这里搜索影片和频道。")
                    } actions: {
                        NavigationLink("添加订阅", value: LibraryPage.sources(.vod))
                            .buttonStyle(.borderedProminent).foregroundStyle(.black)
                    }
                    recentSearches(canSearch: false)
                }
            }
        }
        .padding(.horizontal, 12)
        .scrollDismissesKeyboard(.immediately)
        .cinemaBackground()
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: text) { if text.isEmpty { keyword = "" } }
        .onChange(of: station?.id) { onlyCurrent = false }
        .onDisappear { editing = false }
    }

    private var searchField: some View {
        HStack {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("片名或频道名", text: $text)
                    .focused($editing).submitLabel(.search)
                    .onSubmit { submit(text) }
                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("清除搜索词")
                }
            }
            .padding(.leading, 10).frame(minHeight: 44)
            .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            Button("搜索") { submit(text) }.frame(minWidth: 44, minHeight: 44)
        }
    }

    @ViewBuilder private func recentSearches(canSearch: Bool) -> some View {
        if !history.terms.isEmpty {
            VStack(spacing: 2) {
                HStack {
                    Text("搜索记录").font(.headline)
                    Spacer()
                    Button("清空") { confirmClear = true }
                        .frame(minWidth: 44, minHeight: 44)
                        .confirmationDialog("清空本机搜索记录？", isPresented: $confirmClear, titleVisibility: .visible) {
                            Button("清空搜索记录", role: .destructive) { history.remove() }
                            Button("取消", role: .cancel) {}
                        }
                }
                ForEach(history.terms, id: \.self) { term in
                    HStack {
                        Button {
                            submit(term)
                        } label: {
                            Label(term, systemImage: "clock.arrow.circlepath")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(!canSearch)
                        Button {
                            history.remove(term)
                        } label: {
                            Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("删除搜索记录 \(term)")
                    }
                }
            }
        }
    }

    private func submit(_ value: String) {
        editing = false
        keyword = value.trimmingCharacters(in: .whitespacesAndNewlines)
        text = keyword
        history.remember(keyword)
        searchID = UUID()
    }
}

struct BrowseStation: View {
    @EnvironmentObject private var store: AppStore
    let station: Station
    var keyword = ""
    var folder: String?
    var choose: ((Listing) -> Void)?
    @State private var choices: [String: String] = [:]
    @State private var categories: [Category] = []
    @State private var selected = ""
    @State private var pageNumber = 1
    @State private var movies: [Movie] = []
    @State private var more = false
    @State private var fetching = false
    @State private var error: String?
    @State private var request = UUID()
    @State private var loaded: UUID?
    @State private var forceHome = false
    @State private var browsingHome = true

    private var isHome: Bool {
        folder == nil && keyword.isEmpty && browsingHome && pageNumber == 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if folder == nil && keyword.isEmpty {
                HStack {
                    StationPicker()
                    Spacer()
                    Button {
                        reload(refreshHome: true)
                    } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                    }
                    .disabled(fetching)
                    .accessibilityLabel("刷新首页")
                }
            }
            if station.site?.push == true, station.plugins != nil, keyword.isEmpty, folder == nil {
                PushLink(station: station)
            }
            if keyword.isEmpty, !categories.isEmpty { filters }
            if !movies.isEmpty {
                MovieGrid(
                    station: station, movies: movies, choose: choose, supplementPosters: !isHome || !selected.isEmpty
                )
                .id(selected).id(choices)
            }
            if fetching {
                if movies.isEmpty {
                    PluginProgress(station: station)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            } else if let error {
                Notice(title: movies.isEmpty ? "加载失败" : "更新失败，已保留原有内容", message: error) {
                    request = UUID()
                }
            } else if movies.isEmpty {
                Text(
                    keyword.isEmpty && station.site?.searchable == true ? "本站可在「搜索」里输入片名查询。" : "这里暂时没有内容，试试其他站点、分类或关键词。"
                )
                .foregroundStyle(.secondary).padding(.vertical)
            } else if more {
                Button("加载更多") {
                    forceHome = false
                    pageNumber += 1
                    request = UUID()
                }
                .buttonStyle(.bordered).controlSize(.large).frame(maxWidth: .infinity)
            }
        }
        .task(id: request) { [request] in await load(request) }
    }

    private func reload(refreshHome: Bool = false) {
        pageNumber = 1
        forceHome = refreshHome
        browsingHome = refreshHome || selected.isEmpty
        if !refreshHome { movies.removeAll() }
        error = nil
        fetching = true
        more = false
        request = UUID()
    }

    @ViewBuilder private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
                let options = categories == Category.charts ? categories : [Category(id: "", name: "全部")] + categories
                ForEach(options, id: \.id) { option in
                    Button {
                        guard selected != option.id || error != nil else { return }
                        selected = option.id
                        choices = option.initialChoices
                        reload()
                    } label: {
                        Text(option.name).font(.subheadline.bold())
                            .foregroundColor(selected == option.id ? .black : .primary)
                            .padding(.horizontal, 16).frame(minHeight: 36)
                            .background(
                                selected == option.id ? Color.accentColor : Color.white.opacity(0.09),
                                in: Capsule()
                            )
                            .padding(.vertical, 4)
                    }
                    .accessibilityAddTraits(selected == option.id ? .isSelected : [])
                }
            }
        }
        if let active = categories.first(where: { $0.id == selected })?.filters, !active.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack {
                    ForEach(active, id: \.key) { filter in
                        Menu {
                            ForEach(filter.options, id: \.value) { option in
                                Button(option.name) {
                                    choices[filter.key] = option.value
                                    reload()
                                }
                            }
                        } label: {
                            let name = filter.options.first { $0.value == choices[filter.key] }?.name ?? "全部"
                            Label("\(filter.name) · \(name)", systemImage: "chevron.down")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func load(_ token: UUID) async {
        guard token == request, loaded != token, !Task.isCancelled else { return }
        error = nil
        fetching = true
        defer { if token == request { fetching = false } }
        do {
            if isHome {
                try await store.client.loadHome(at: station, force: forceHome, keepingVisible: !movies.isEmpty) {
                    result in
                    guard token == request, !Task.isCancelled else { return }
                    categories = result.page.categories
                    selected = result.category
                    choices = result.filters
                    movies = result.page.movies
                    more = result.page.hasMore
                }
                guard token == request, !Task.isCancelled else { return }
                loaded = token
                forceHome = false
                return
            }
            let page: Page
            if !keyword.isEmpty {
                page = try await store.client.searchPage(at: station, keyword: keyword, number: pageNumber)
            } else {
                page = try await store.client.page(
                    at: station, for: .category(folder ?? selected, pageNumber), filters: choices)
            }
            guard token == request, !Task.isCancelled else { return }
            let ids: Set<String> = pageNumber == 1 ? [] : Set(movies.map(\.id))
            let fresh = page.movies.filter { !ids.contains($0.id) && (choose == nil || $0.action == nil) }
            if pageNumber == 1 { movies = fresh } else { movies += fresh }
            more = page.hasMore && !fresh.isEmpty
            loaded = token
        } catch {
            if token == request && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

struct SavedView: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage("showHistory") private var showHistory = true
    @State private var confirm = false

    var body: some View {
        List {
            Picker("记录类型", selection: $showHistory) {
                Text("观看历史").tag(true)
                Text("我的收藏").tag(false)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            if showHistory {
                ForEach(store.library.history) { entry in
                    NavigationLink(value: entry.listing) { MediaRow(item: entry.listing, played: entry) }
                        .accessibilityIdentifier(entry.listing.movie.name)
                        .swipeActions {
                            Button("删除", role: .destructive) { store.change(historyOnly: true) { $0.forget(entry.id) } }
                        }
                }
            } else {
                ForEach(store.library.favorites) { item in
                    NavigationLink(value: item) { MediaRow(item: item) }
                        .accessibilityIdentifier(item.movie.name)
                        .swipeActions {
                            Button("取消收藏", role: .destructive) { store.change { $0.toggleFavorite(item) } }
                        }
                }
            }
            if showHistory ? store.library.history.isEmpty : store.library.favorites.isEmpty {
                Text(showHistory ? "播放后可以在这里接着看。" : "点影片详情页的书签，或在直播列表向左滑动频道即可收藏。")
                    .foregroundStyle(.secondary).listRowBackground(Color.clear)
            }
        }
        .scrollContentBackground(.hidden)
        .cinemaBackground()
        .navigationTitle("收藏与历史")
        .toolbar {
            if showHistory && !store.library.history.isEmpty {
                Button("清空") { confirm = true }
                    .confirmationDialog("清空本机全部观看历史？", isPresented: $confirm, titleVisibility: .visible) {
                        Button("清空历史", role: .destructive) { store.change(historyOnly: true) { $0.forget() } }
                        Button("取消", role: .cancel) {}
                    }
            }
        }
    }
}
