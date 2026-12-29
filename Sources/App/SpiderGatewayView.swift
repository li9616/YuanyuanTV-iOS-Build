import SwiftUI

struct SpiderGatewayView: View {
    private struct Group: Identifiable, Sendable {
        struct Choice: Identifiable, Sendable {
            let id: Origin
            let name: String
            let api: String
            let connection: UUID?
        }

        let id: UUID
        let revision: UUID
        let name: String
        let sites: [Choice]
    }

    @EnvironmentObject private var store: AppStore
    @State private var address = ""
    @State private var token = ""
    @State private var savedID: UUID?
    @State private var installed = false
    @State private var groups: [Group] = []
    @State private var selected: Set<Origin> = []
    @State private var busy = true
    @State private var message: String?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                TextField("网关地址，如 http://192.168.1.20:9981", text: endpoint)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(savedID == nil ? "访问令牌" : "已保存在钥匙串，留空继续使用", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("测试连接") { run { try await connect(save: false) } }
                    .disabled(!hasCredentials)
            } header: {
                Text("连接安卓设备")
            } footer: {
                Text("在安卓端导入同一订阅，开启 Marco Movie 蜘蛛网关，再填写设备上显示的地址和令牌。HTTP 会明文传输令牌和请求，请只在可信局域网使用。")
            }

            Section {
                Button("保存并启用选中的 \(selected.count) 个站点") { run { try await connect(save: true) } }
                    .disabled(!hasCredentials || selected.isEmpty)
                if installed {
                    Button("停用网关并删除令牌", role: .destructive) { run { try await disconnect() } }
                }
                if busy { ProgressView() }
                if let message { Text(message).font(.callout) }
            } footer: {
                Text("勾选的站点会把站点标识、搜索词、筛选和影片编号交给网关，可能使用安卓端的网盘账号。网关离线时可取消勾选或停用，恢复本机处理。更新订阅或撤销信任后需重新选择。")
            }

            if !busy && groups.isEmpty {
                Text("暂无可选的 JAR 站点。请先到「设置 → 片源」添加并信任订阅。")
                    .foregroundStyle(.secondary)
            }
            ForEach(groups) { group in
                Section(group.name) {
                    ForEach(group.sites) { site in
                        Toggle(isOn: selection(site.id)) {
                            VStack(alignment: .leading) {
                                Text(site.name)
                                Text(site.api).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .disabled(busy)
        .scrollDismissesKeyboard(.interactively)
        .scrollContentBackground(.hidden)
        .cinemaBackground()
        .navigationTitle("安卓网关")
        .task {
            defer { busy = false }
            installed = store.library.feeds.contains { $0.gateway != nil }
            await reload()
            do {
                if let saved = try await SpiderGatewayVault.shared.read() {
                    address = saved.base.absoluteString
                    savedID = saved.id
                    installed = true
                    selected = Set(groups.flatMap(\.sites).filter { $0.connection == saved.id }.map(\.id))
                }
            } catch { message = error.localizedDescription }
        }
        .onDisappear { operation?.cancel() }
    }

    private var hasCredentials: Bool { !address.isEmpty && (savedID != nil || !token.isEmpty) }

    private var endpoint: Binding<String> {
        Binding {
            address
        } set: { value in
            guard address != value else { return }
            // Never reuse a saved token or site permissions at a newly typed address.
            address = value
            savedID = nil
            token = ""
            selected.removeAll()
            message = nil
        }
    }

    private func selection(_ id: Origin) -> Binding<Bool> {
        Binding {
            selected.contains(id)
        } set: { enabled in
            if enabled { selected.insert(id) } else { selected.remove(id) }
            message = nil
        }
    }

    private func reload() async {
        groups = await Self.choices(in: store.library)
    }

    private nonisolated static func choices(in library: Library) async -> [Group] {
        library.feeds.compactMap { feed in
            let sites = feed.stations(for: .vod).compactMap { station -> Group.Choice? in
                guard let api = SpiderGateway.className(for: station) else { return nil }
                return Group.Choice(id: station.id, name: station.name, api: api, connection: station.gatewayID)
            }
            guard !sites.isEmpty else { return nil }
            return Group(id: feed.id, revision: feed.revision, name: feed.name, sites: sites)
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        operation = Task {
            defer { busy = false }
            do { try await action() } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func validateSelection() throws {
        let current = groups.filter { group in
            store.library.feeds.contains { $0.id == group.id && $0.revision == group.revision }
        }
        guard !selected.isEmpty, selected.isSubset(of: Set(current.flatMap(\.sites).map(\.id))) else {
            throw MediaError("订阅已变更，请重新打开网关设置并选择站点。")
        }
    }

    private func connect(save: Bool) async throws {
        let previous = try await SpiderGatewayVault.shared.read()
        let gateway: SpiderGateway
        if token.isEmpty, let previous, savedID == previous.id, address == previous.base.absoluteString {
            let active = Set(groups.flatMap(\.sites).filter { $0.connection == previous.id }.map(\.id))
            if save, selected.isStrictSubset(of: active) {
                // Removing a route must work even when the old Android device is offline.
                try Task.checkCancellation()
                try validateSelection()
                store.change { $0.setSpiderGateway(previous.id, for: selected) }
                message = "已将 \(active.count - selected.count) 个站点恢复为本机处理。"
                await reload()
                return
            }
            gateway = previous
        } else {
            gateway = try SpiderGateway(address: address, token: token)
        }
        let status = try await gateway.health()
        try Task.checkCancellation()
        guard save else {
            message = status
            return
        }
        try validateSelection()
        try await SpiderGatewayVault.shared.save(gateway)
        do {
            try Task.checkCancellation()
            try validateSelection()
        } catch {
            try await SpiderGatewayVault.shared.save(previous)
            throw error
        }
        store.change { $0.setSpiderGateway(gateway.id, for: selected) }
        installed = true
        address = gateway.base.absoluteString
        savedID = gateway.id
        token = ""
        message = "\(status)，已启用 \(selected.count) 个站点。"
        await reload()
    }

    private func disconnect() async throws {
        store.change { $0.setSpiderGateway(nil, for: []) }
        savedID = nil
        selected.removeAll()
        token = ""
        await reload()
        try await SpiderGatewayVault.shared.save(nil)
        installed = false
        address = ""
        message = "已停用网关并删除访问令牌。"
    }
}
