import SwiftUI
import UniformTypeIdentifiers

struct SourcesView: View {
    @Environment(\.dismiss) private var dismiss
    private enum Field { case name, address }
    @FocusState private var field: Field?
    @EnvironmentObject private var store: AppStore
    @Binding var pane: Pane
    @State var kind: Feed.Kind
    @State private var expanded = Set<UUID>()
    @State private var adding = false
    @State private var address = ""
    @State private var name = ""
    @State private var showFiles = false
    @State private var pendingRemoval: Feed?
    @State private var pendingRestore: Feed?
    @State private var pendingPreset: FeedPreset?
    private struct ScriptRequest {
        let script: ScriptImport
        let address: URL
        let title: String
        let existing: Feed?
    }
    @State private var pendingScript: ScriptRequest?
    @State private var trust: (feed: Feed, choice: Origin?)?
    @State private var task: Task<Void, Never>?
    @State private var activity = ""
    @State private var message: String?
    @State private var failed = false
    @State private var destination: Pane?

    private var subscriptionForm: some View {
        let feeds = store.library.feeds.filter { $0.supports(kind) }
        let current = kind == .live ? store.library.liveStation : store.library.homeStation
        return Form {
            sourcePicker
            ForEach(feeds) { feed in
                feedSection(feed, current: current)
            }
            presets
            importSection(hasFeeds: !feeds.isEmpty)
            if kind == .vod {
                Section {
                    NavigationLink(value: Listing.sample) { Label("本机试播 · 潮汐之间", systemImage: "sailboat") }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: kind) {
            field = nil
            expanded.removeAll()
            adding = false
        }
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if field != nil {
                    Spacer()
                    Button("完成") { field = nil }
                }
            }
        }
        .onDisappear {
            field = nil
            task?.cancel()
        }
        .scrollContentBackground(.hidden)
        .clipped()
        .padding(.bottom, 6)
        .cinemaBackground()
        .navigationTitle("片源")
    }

    private var importForm: some View {
        subscriptionForm
            .confirmationDialog(
                "移除「\(pendingPreset?.name ?? "")」？",
                isPresented: Binding(get: { pendingPreset != nil }, set: { if !$0 { pendingPreset = nil } }),
                titleVisibility: .visible, presenting: pendingPreset
            ) { preset in
                Button("从片源列表移除", role: .destructive) { store.change { $0.hidePreset(preset) } }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("移除后可通过订阅地址重新添加。")
            }
            .alert(
                "信任「\(trust?.feed.name ?? "")」的插件？",
                isPresented: Binding(get: { trust != nil }, set: { if !$0 { trust = nil } }),
                presenting: trust
            ) { request in
                Button("信任并启用") {
                    let feed = request.feed
                    guard store.library.feeds.contains(where: { $0.id == feed.id && $0.revision == feed.revision })
                    else {
                        return
                    }
                    store.change {
                        $0.allowPlugins(true, for: feed.id)
                        if let choice = request.choice {
                            if kind == .live { $0.selectLive(choice) } else { $0.select(choice) }
                        }
                    }
                    if request.choice != nil { open(kind == .live ? .live : .home) }
                }
                Button("暂不启用", role: .cancel) {}
            } message: { request in
                let host = request.feed.catalog.plugins?.origin.host ?? "本地文件"
                Text("此订阅来自 \(host)。第三方插件会在本机运行，可能访问应用数据和已登录的网盘账号，播放分享时可能转存文件。只对信任的来源启用。更新订阅后需重新确认。")
            }
            .alert(
                "信任并启用「\(pendingScript?.title ?? "")」？",
                isPresented: Binding(get: { pendingScript != nil }, set: { if !$0 { pendingScript = nil } }),
                presenting: pendingScript
            ) { request in
                Button("信任并启用") { install(existing: request.existing, approved: request) }
                Button("取消", role: .cancel) {}
            } message: { request in
                let host = request.script.site.api.host ?? ""
                let action =
                    request.script.site.plugin == .catPawOpen
                    ? "读取站点列表时就会运行猫源脚本。" : "启用后可在本机运行脚本。"
                Text("\(action)来自 \(host) 的第三方代码可能访问应用数据和已登录的网盘账号。仅在信任该来源时继续。")
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.data]) { result in
                switch result {
                case .success(let url): install(file: url)
                case .failure(let error):
                    failed = true
                    message = error.localizedDescription
                }
            }
    }

    var body: some View {
        importForm
            .confirmationDialog(
                "恢复「\(pendingRestore?.name ?? "")」的上一版？",
                isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
                titleVisibility: .visible, presenting: pendingRestore
            ) { feed in
                Button("恢复上一版并启用原插件") { restore(feed) }
                Button("取消", role: .cancel) {}
            } message: { feed in
                let note = feed.previous?.manualPackage == nil ? "" : "此旧版尚未验证站点可用性。"
                Text("将恢复整份订阅和此前信任的插件，保留收藏与观看记录。未下载的旧版插件需要更新订阅后才能使用。\(note)")
            }
            .confirmationDialog(
                "删除「\(pendingRemoval?.name ?? "")」及其收藏和观看记录？",
                isPresented: Binding(
                    get: { pendingRemoval != nil },
                    set: { if !$0 { pendingRemoval = nil } }),
                titleVisibility: .visible, presenting: pendingRemoval
            ) { feed in
                Button("删除订阅和相关记录", role: .destructive) {
                    store.change { $0.removeFeed(feed.id) }
                    message = nil
                }
                Button("取消", role: .cancel) {}
            } message: { feed in
                if feed.supports(.vod) && feed.supports(.live) {
                    Text("这是共用订阅，会从点播和直播列表中一起移除。")
                }
            }
    }

    private var sourcePicker: some View {
        Section {
            Picker(
                "片源类型",
                selection: Binding(
                    get: { kind },
                    set: { newKind in
                        kind = newKind
                        message = nil
                        destination = nil
                    })
            ) {
                Text("点播").tag(Feed.Kind.vod)
                Text("直播").tag(Feed.Kind.live)
            }
            .pickerStyle(.segmented)
            .disabled(task != nil)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } footer: {
            Text("点播和直播可以选同一订阅，也可以分开选。")
        }
    }

    private func importSection(hasFeeds: Bool) -> some View {
        Section {
            if !hasFeeds {
                addFields
            } else {
                DisclosureGroup("添加订阅", isExpanded: $adding) { addFields }
            }
            importStatus
        } footer: {
            if adding || !hasFeeds {
                Text(
                    "支持 TVBox、JSON、XML、M3U 和分组 TXT，也可粘贴 Python、JavaScript 或猫源的 index.js、index.js.md5 地址。已有地址直接切换，获取新内容请用「更新订阅」。"
                )
                .contentShape(Rectangle())
                .onTapGesture { field = nil }
            }
        }
    }

    @ViewBuilder private var importStatus: some View {
        if task != nil {
            HStack {
                ProgressView().padding(.trailing, 4)
                Text(activity)
                Spacer()
                Button("取消") { self.task?.cancel() }
            }
        }
        if let message {
            Text(message).foregroundColor(failed ? Color.orange : Color.accentColor).font(.subheadline)
            if !failed, let destination {
                Button(destination == .live ? "去看直播" : "去主页查看") { open(destination) }
            }
        }
    }

    @ViewBuilder private var presets: some View {
        let options = store.library.availablePresets
        if !options.isEmpty {
            Section("内置订阅") {
                ForEach(options) { preset in
                    Button {
                        install(preset: preset)
                    } label: {
                        HStack {
                            Image(systemName: "arrow.down.circle")
                            Text(preset.name)
                            Spacer()
                            if preset == store.library.defaultPreset { Text("默认").font(.caption) }
                            Text("使用").font(.subheadline)
                        }
                        .contentShape(Rectangle())
                    }
                    .swipeActions {
                        Button("移除", role: .destructive) { pendingPreset = preset }
                    }
                }
            }
            .disabled(task != nil)
        }
    }

    @ViewBuilder private var addFields: some View {
        TextField("订阅名称（选填）", text: $name)
            .focused($field, equals: .name)
            .submitLabel(.next)
            .onSubmit { field = .address }
        TextField("https://…", text: $address)
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            .accessibilityLabel("订阅地址")
            .focused($field, equals: .address)
            .submitLabel(.done)
            .onSubmit { field = nil }
        if address.lowercased().hasPrefix("http://") {
            Text("HTTP 内容未经加密，请优先使用 HTTPS。").font(.footnote).foregroundStyle(.orange)
        }
        Button("添加订阅") { install() }
            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || task != nil)
        Button {
            field = nil
            showFiles = true
        } label: {
            Label("从文件导入订阅", systemImage: "doc.badge.plus")
        }
        .disabled(task != nil)
    }

    private func usesPlugins(_ feed: Feed) -> Bool {
        if kind == .vod { return feed.catalog.plugins != nil }
        guard let origin = feed.preferred(.live) else { return false }
        return store.library.liveService(for: origin) != nil
    }

    private func offerTrust(_ feed: Feed) {
        if feed.pluginsAllowed != true, usesPlugins(feed) { trust = (feed, nil) }
    }

    private func feedSection(_ feed: Feed, current: Station?) -> some View {
        let active = current?.id.feedID == feed.id
        let showing = expanded.contains(feed.id)
        let scope = kind == .vod ? "点播" : "直播"
        let count = kind == .vod ? feed.catalog.sites.count : feed.catalog.playlists.count
        let summary =
            kind == .vod ? "\(count) 个站点" : (count > 0 ? "\(count) 个频道表" : "\(feed.catalog.channels.count) 个频道")
        return Section {
            HStack {
                Button {
                    field = nil
                    store.change { $0.useFeed(feed.id, for: kind) }
                    message = nil
                    offerTrust(feed)
                } label: {
                    HStack {
                        Image(systemName: active ? "checkmark.circle.fill" : "circle")
                        VStack(alignment: .leading, spacing: 4) {
                            Text(feed.name).font(.headline).foregroundStyle(.primary)
                            Text(active ? "当前\(scope) · \(current?.name ?? "")" : "设为\(scope)源")
                                .font(.subheadline)
                        }
                        Spacer()
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("\(active ? "当前" : "使用")\(scope) \(feed.name)")
                Menu {
                    if feed.url != nil { Button("更新订阅") { install(existing: feed) } }
                    if feed.previous != nil { Button("恢复上一版") { pendingRestore = feed } }
                    if feed.previous != nil || (usesPlugins(feed) && feed.pluginsAllowed == true) {
                        Button("停止信任插件", role: .destructive) {
                            store.change { $0.allowPlugins(false, for: feed.id) }
                        }
                    }
                    Button("删除订阅", role: .destructive) { pendingRemoval = feed }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("管理\(feed.name)")
            }
            if feed.frozen == true {
                Text("已恢复上一版，仅使用本机保留的插件。更新订阅可重新检查新版。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if usesPlugins(feed) {
                if kind == .live {
                    Text("此频道表由摸鱼儿插件在本机提供，服务未启动时可单独切换直播订阅。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if feed.pluginsAllowed != true {
                    Button("信任并启用插件") { offerTrust(feed) }
                }
            }
            Button {
                field = nil
                if showing { expanded.remove(feed.id) } else { expanded.insert(feed.id) }
            } label: {
                HStack {
                    Text(summary)
                    Spacer()
                    Image(systemName: showing ? "chevron.up" : "chevron.down")
                }.contentShape(Rectangle())
            }
            .accessibilityIdentifier("\(showing ? "收起" : "展开") \(feed.name)")
            .accessibilityValue(showing ? "已展开" : "已收起")
            if showing {
                ForEach(feed.stations(for: kind)) { station in
                    stationRow(station, selected: station.id == current?.id)
                }
                if feed.catalog.skipped > 0 {
                    Text("已跳过 \(feed.catalog.skipped) 个不兼容或重复的项目。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .disabled(task != nil)
    }

    private func stationRow(_ station: Station, selected: Bool) -> some View {
        let isLive = station.site == nil
        let service = store.library.liveService(for: station.id) ?? station
        let locked = service.site?.plugin != nil && service.plugins == nil
        return Button {
            if locked, let feed = store.library.feeds.first(where: { $0.id == station.id.feedID }) {
                trust = (feed, station.id)
            } else if isLive {
                store.change { $0.selectLive(station.id) }
                open(.live)
            } else {
                store.change { $0.select(station.id) }
                open(.home)
            }
        } label: {
            HStack {
                if isLive { Image(systemName: "play.tv") }
                VStack(alignment: .leading, spacing: 3) {
                    Text(station.name).foregroundStyle(.primary)
                    if !locked, let status = searchStatus(station) {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let label = station.runtimeLabel {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                }
                if locked { Image(systemName: "lock").accessibilityLabel("插件未启用") }
                if selected { Image(systemName: "checkmark") }
            }
        }
        .accessibilityIdentifier(station.name)
    }

    private func searchStatus(_ station: Station) -> String? {
        switch SearchHealth.shared.lastSearch(at: station) {
        case .results: return "上次搜索有结果"
        case .empty: return "上次未搜到影片"
        case .failed: return "上次搜索失败，可重试"
        case .incompatible: return "上次搜索时插件与本机不兼容"
        case nil: return nil
        }
    }

    private func open(_ target: Pane) {
        dismiss()
        pane = target
    }

    @MainActor
    private func restore(_ feed: Feed) {
        guard task == nil else { return }
        field = nil
        message = nil
        destination = nil
        activity = "检查本机保留的插件…"
        task = Task {
            defer { task = nil }
            do {
                try await store.restore(feed)
                failed = false
                message = "已恢复「\(feed.name)」的上一版订阅和插件。"
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                message = error.localizedDescription
            }
        }
    }

    @MainActor
    private func install(
        existing: Feed? = nil, file: URL? = nil, preset: FeedPreset? = nil, approved: ScriptRequest? = nil
    ) {
        field = nil
        guard task == nil else { return }
        let customName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let remote = approved?.address ?? existing?.url ?? preset?.url ?? Catalog.webURL(address)
        message = nil
        if existing == nil, file == nil, let remote, let saved = store.library.feed(at: remote) {
            kind = saved.availableKind(kind)
            store.change { $0.useFeed(saved.id, for: kind) }
            offerTrust(saved)
            address = ""
            name = ""
            failed = false
            adding = false
            destination = kind == .live ? .live : .home
            message = "已切换到「\(saved.name)」。"
            return
        }
        activity = "读取订阅…"
        task = Task {
            defer { task = nil }
            var prepared: Feed.Update?
            do {
                let catalog: Subscription
                let fallback: String
                if let approved {
                    guard store.library.feed(at: approved.address)?.revision == existing?.revision else {
                        throw PluginVersionError.stale
                    }
                    activity = approved.script.site.plugin == .catPawOpen ? "读取猫源站点…" : "保存已确认的脚本…"
                    let result = try await store.client.prepare(approved.script, replacing: existing)
                    catalog = result.0
                    prepared = result.1
                    fallback = approved.title
                } else if let file {
                    catalog = try await Self.readFeed(file)
                    fallback = file.deletingPathExtension().lastPathComponent
                } else if let remote {
                    fallback = remote.host ?? "我的订阅"
                    switch try await store.client.readSubscription(at: remote) {
                    case .catalog(let result):
                        catalog = result
                    case .script(let script):
                        try Task.checkCancellation()
                        let title = existing?.name ?? preset?.name ?? (customName.isEmpty ? fallback : customName)
                        pendingScript = ScriptRequest(script: script, address: remote, title: title, existing: existing)
                        return
                    }
                } else {
                    throw MediaError("请填写完整的 HTTP 或 HTTPS 订阅地址。")
                }
                try Task.checkCancellation()
                let title =
                    approved?.title ?? existing?.name ?? preset?.name ?? (customName.isEmpty ? fallback : customName)
                if let existing, approved == nil {
                    activity = "检查新版插件并保留可用版本…"
                    prepared = try await store.client.prepare(catalog, replacing: existing)
                    try Task.checkCancellation()
                }
                var installed: Feed?
                try store.change {
                    let feed = try $0.install(
                        catalog, name: title, url: file == nil ? remote : nil, replacing: existing?.id, for: kind,
                        prepared: prepared)
                    if approved != nil { $0.allowPlugins(true, for: feed.id) }
                    installed = feed
                }
                if let feed = installed {
                    kind = feed.availableKind(kind)
                    if approved == nil { offerTrust(feed) }
                    let selected = kind == .vod ? store.library.homeStation : store.library.liveStation
                    destination = selected?.id.feedID == feed.id ? (kind == .live ? .live : .home) : nil
                }
                if existing == nil, preset == nil {
                    name = ""
                    address = ""
                    adding = false
                }
                failed = false
                message =
                    "「\(title)」已载入 \(catalog.summary)。"
                    + (catalog.skipped > 0 ? "跳过 \(catalog.skipped) 个不兼容或重复的项目。" : "")
            } catch {
                if let prepared { await PluginVersions.shared.discard(prepared.version) }
                if !Task.isCancelled {
                    failed = true
                    message = error.localizedDescription
                }
            }
        }
    }

    private nonisolated static func readFeed(_ url: URL) async throws -> Subscription {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: MediaClient.limit + 1) ?? Data()
        guard data.count <= MediaClient.limit else { throw MediaError("订阅文件不能超过 8 MB。") }
        return try Catalog.subscription(data, base: url)
    }
}

extension Subscription {
    fileprivate var summary: String {
        if !channels.isEmpty { return "\(channels.count) 个频道" }
        return "\(sites.count) 个点播站 · \(playlists.count) 个直播列表"
    }
}

struct OpenVideoView: View {
    @State private var address = ""
    @State private var name = ""
    @State private var showFiles = false
    @State private var selected: Listing?
    @State private var detail = false
    @State private var errorText: String?

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    DriveBrowser()
                } label: {
                    Label("浏览已登录的网盘", systemImage: "externaldrive.connected.to.line.below")
                }
                Button {
                    showFiles = true
                } label: {
                    Label("从「文件」选择视频", systemImage: "icloud.and.arrow.down")
                }
            } header: {
                Text("本机与网盘")
            } footer: {
                Text("可选 iCloud 云盘及已接入「文件」的网盘。部分服务会先下载原片。")
            }
            Section {
                TextField("片名（选填）", text: $name)
                TextField("https://…", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("视频直链")
                Button("打开视频") {
                    guard let url = Catalog.webURL(address) else {
                        errorText = "请填写有效的 HTTP 或 HTTPS 地址。"
                        return
                    }
                    let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let fallback = url.lastPathComponent.isEmpty ? "视频" : url.lastPathComponent
                    selected = .single(
                        .link, name: title.isEmpty ? fallback : title,
                        address: url.absoluteString, remark: "视频直链")
                    detail = true
                }
                .disabled(address.isEmpty)
            } header: {
                Text("播放地址")
            } footer: {
                Text("支持系统能播放的 MP4、MOV 和 HLS 等直链。网盘分享页请用对应网盘打开。完整地址会随收藏或观看历史保存在本机。")
            }
            if let errorText { Text(errorText).foregroundStyle(.orange) }
        }
        .navigationTitle("打开视频")
        .scrollContentBackground(.hidden)
        .cinemaBackground()
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .video]) { result in
            do {
                let url = try result.get()
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                let data = try url.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil, relativeTo: nil)
                selected = .single(
                    .file(data), name: url.deletingPathExtension().lastPathComponent,
                    address: url.lastPathComponent, remark: "文件与网盘")
                detail = true
            } catch { errorText = "无法读取视频，请检查网盘权限或将视频下载到「文件」后重试。" }
        }
        .navigationDestination(isPresented: $detail) {
            if let selected { DetailView(item: selected) }
        }
    }
}
