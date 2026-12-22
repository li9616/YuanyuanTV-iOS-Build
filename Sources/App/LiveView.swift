import SwiftUI

struct LiveView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        let current = store.library.liveStation
        Group {
            if let current {
                LiveChannels(station: current)
                    .id(current.id).id(current.revision)
            } else {
                ContentUnavailableView {
                    Label("还没有直播频道", systemImage: "play.tv")
                } description: {
                    Text("添加含直播的订阅，或导入 M3U、分组 TXT 频道表。")
                } actions: {
                    NavigationLink("添加片源", value: LibraryPage.sources(.live))
                        .buttonStyle(.borderedProminent).foregroundStyle(.black)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .cinemaBackground()
        .navigationTitle("直播")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let current {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        ForEach(store.library.feeds.filter { $0.supports(.live) }) { feed in
                            Section(feed.name) {
                                ForEach(feed.stations(for: .live)) { station in
                                    Button {
                                        store.change { $0.selectLive(station.id) }
                                    } label: {
                                        if station.id == current.id {
                                            Label(station.name, systemImage: "checkmark")
                                        } else {
                                            Text(station.name)
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(current.name).lineLimit(1).frame(maxWidth: 110)
                            Image(systemName: "chevron.down").font(.caption.bold())
                        }
                    }
                    .accessibilityHint("切换直播列表")
                }
            }
        }
    }
}

struct LiveChannels: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let station: Station
    var startingAt: Movie?
    @State private var page: Page?
    @State private var problem: String?
    @State private var group = ""
    @State private var query = ""
    @State private var request = UUID()
    @State private var loaded: UUID?
    @State private var loading = false
    @State private var playing: LivePlayback?
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let page {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索频道", text: $query)
                        .focused($editing).autocorrectionDisabled().submitLabel(.search)
                        .onSubmit { editing = false }
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
                if !page.categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 8) {
                            filter("全部", id: "")
                            ForEach(page.categories, id: \.id) { filter($0.name, id: $0.id) }
                        }.padding(.horizontal, 16)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(.orange).padding(.horizontal)
                }
                channels(page.liveChannels(group: group, query: query))
            } else if let problem {
                Notice(title: "无法载入直播列表", message: problem) { request = UUID() }
                NavigationLink("切换直播订阅", value: LibraryPage.sources(.live))
                    .buttonStyle(.bordered)
            } else {
                ProgressView("读取频道列表…")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if loading {
                    ProgressView()
                } else {
                    Button {
                        request = UUID()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新直播列表")
                }
            }
        }
        .task(id: request) { [request] in await load(request) }
        .fullScreenCover(item: $playing, onDismiss: returnToList) { selection in
            selection.player(client: store.client)
        }
    }

    private func returnToList() {
        if startingAt != nil { dismiss() }
    }

    private func filter(_ title: String, id: String) -> some View {
        Button {
            editing = false
            group = id
        } label: {
            Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .foregroundStyle(group == id ? Color.black : Color.primary)
                .background(group == id ? Color.accentColor : .white.opacity(0.08), in: Capsule())
                .frame(minHeight: 48)
        }
        .accessibilityAddTraits(group == id ? .isSelected : [])
    }

    @ViewBuilder private func channels(_ rows: [Movie]) -> some View {
        if rows.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            List(rows.indices, id: \.self) { index in
                let channel = rows[index]
                let listing = Listing(origin: station.id, movie: channel)
                let saved = store.library.favorites.contains { $0.id == listing.id }
                Button {
                    editing = false
                    playing = LivePlayback(station: station, channels: rows, index: index)
                } label: {
                    HStack(spacing: 12) {
                        if channel.poster != nil {
                            Artwork(item: listing).frame(width: 58, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        } else {
                            Text(String(format: "%02d", index + 1))
                                .font(.subheadline.monospacedDigit().bold()).foregroundStyle(.mint)
                                .frame(minWidth: 40, minHeight: 40)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(channel.name).font(.headline)
                            HStack {
                                if !channel.remark.isEmpty { Text(channel.remark) }
                                if channel.lines.count > 1 { Text("\(channel.lines.count) 条线路") }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if saved { Image(systemName: "bookmark.fill").foregroundStyle(.mint) }
                        Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.mint)
                    }
                    .contentShape(Rectangle()).padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .swipeActions {
                    Button(saved ? "取消收藏" : "收藏") { store.change { $0.toggleFavorite(listing) } }
                        .tint(.teal)
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            .clipped()
            .padding(.bottom, 6)
            .scrollDismissesKeyboard(.immediately)
            .id(group).id(query)
        }
    }

    private func load(_ token: UUID) async {
        guard request == token, loaded != token, !Task.isCancelled else { return }
        loading = true
        defer { if token == request { loading = false } }
        problem = nil
        do {
            let result = try await channelsPage()
            try Task.checkCancellation()
            guard request == token else { return }
            if page == nil, let startingAt {
                if let index = result.liveIndex(for: startingAt) {
                    playing = LivePlayback(station: station, channels: result.movies, index: index)
                } else {
                    problem = "频道表有变化，请重新选择频道。"
                }
            }
            if !result.categories.contains(where: { $0.id == group }) { group = "" }
            page = result
            loaded = token
        } catch {
            guard !Task.isCancelled, token == request else { return }
            problem = error.localizedDescription
        }
    }

    private func channelsPage() async throws -> Page {
        let client = store.client
        do {
            return try await client.page(at: station, for: .home)
        } catch {
            try Task.checkCancellation()
            guard let service = store.library.liveService(for: station.id) else { throw error }
            guard service.plugins != nil else {
                throw MediaError("摸鱼儿的频道表依赖本机插件，请在片源中信任并启用。")
            }
            _ = try await client.page(at: service, for: .home)
            try Task.checkCancellation()
            do {
                return try await client.page(at: station, for: .home)
            } catch {
                try Task.checkCancellation()
                throw MediaError("摸鱼儿的本机直播服务尚未提供频道表。请重试，或单独切换直播订阅。")
            }
        }
    }
}

struct LivePlayback: Identifiable {
    let id = UUID()
    let station: Station
    let channels: [Movie]
    let index: Int

    @MainActor func player(client: MediaClient) -> PlayerScreen {
        PlayerScreen(
            title: station.name, lineName: "", queue: [], startIndex: index, resume: 0,
            station: station, liveChannels: channels,
            resolve: { position, route in
                guard channels.indices.contains(position), channels[position].lines.indices.contains(route) else {
                    throw MediaError("频道没有可用线路，请换台。")
                }
                return try await client.playback(
                    for: station.id, at: station, line: channels[position].lines[route], index: 0)
            }, progress: { _, _, _, _ in })
    }
}
