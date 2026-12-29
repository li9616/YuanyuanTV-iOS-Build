import SwiftUI
import TVCore

@MainActor
struct DriveBrowser: View {
    @State private var drives: [CloudFilesDrive] = []

    var body: some View {
        List {
            Section {
                ForEach(drives) { drive in
                    NavigationLink {
                        DriveFolder(drive: drive, folder: drive.root, title: drive.name)
                    } label: {
                        Label(drive.name, systemImage: "externaldrive.connected.to.line.below")
                    }
                }
                if drives.isEmpty {
                    Text("暂无支持浏览的已登录网盘。").foregroundStyle(.secondary)
                }
            } footer: {
                Text("仅在打开文件夹时读取目录。点选文件后开始播放，个人网盘文件不会加入观看历史。")
            }
            Section {
                NavigationLink {
                    DriveAccountsView()
                } label: {
                    Label("网盘账号", systemImage: "person.crop.circle")
                }
            }
        }
        .navigationTitle("我的网盘")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .cinemaBackground()
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: CloudFiles.drivesChanged).receive(on: RunLoop.main)) { _ in
            reload()
        }
    }

    private func reload() {
        drives = CloudFiles.drives().filter {
            switch $0 {
            case .alist, .local: false
            default: true
            }
        }
    }
}

@MainActor
private struct DriveFolder: View {
    let drive: CloudFilesDrive
    let folder: String
    let title: String
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: AppStore
    @State private var session: UUID?
    @State private var files: [CloudFile] = []
    @State private var selected: CloudFile?
    @State private var page = 1
    @State private var loading = true
    @State private var hasMore = false
    @State private var failed = false

    private var valid: Bool {
        session == store.accountSession && CloudFiles.drives().contains(drive)
    }

    var body: some View {
        List {
            ForEach(files) { file in
                if file.isFolder {
                    NavigationLink {
                        DriveFolder(drive: drive, folder: file.id, title: file.name)
                    } label: {
                        Label(file.name, systemImage: "folder")
                    }
                } else if drive.plays(file) {
                    Button {
                        if valid { selected = file }
                    } label: {
                        Label(file.name, systemImage: file.kind == .audio ? "music.note" : "play.circle")
                    }
                } else {
                    Label(file.name, systemImage: "doc").foregroundStyle(.secondary)
                }
            }
            if loading {
                ProgressView("正在读取目录…").frame(maxWidth: .infinity)
            } else if failed {
                Notice(title: "无法读取目录", message: "请检查网络和网盘登录状态。") { loading = true }
            } else if hasMore {
                Button("加载更多") { loading = true }
            } else if files.isEmpty {
                Text("此文件夹为空。").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .cinemaBackground()
        .task(id: loading) {
            guard loading else { return }
            if session == nil { session = store.accountSession }
            do {
                guard valid else {
                    dismiss()
                    return
                }
                let batch = try await CloudFiles.browserPage(drive, folder: folder, number: page)
                try Task.checkCancellation()
                guard valid else {
                    dismiss()
                    return
                }
                var seen = Set(files.map(\.id))
                files.append(contentsOf: batch.files.filter { !$0.id.isEmpty && seen.insert($0.id).inserted })
                hasMore = batch.hasMore
                page += 1
                failed = false
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            loading = false
        }
        .onChange(of: store.accountSession) {
            guard session != nil, !valid else { return }
            selected = nil
            files = []
            dismiss()
        }
        .fullScreenCover(item: $selected) { file in
            PlayerScreen(
                title: file.name, lineName: drive.name, queue: [file.name], startIndex: 0, resume: 0,
                resolve: { _, _ in
                    try Task.checkCancellation()
                    guard valid, drive.plays(file) else {
                        throw MediaError("网盘账号或文件已失效，请重新打开目录。")
                    }
                    // Only construct a file handle. Both player engines resolve it once in PluginPlayback.
                    return .plugin(
                        CloudFiles.channel(
                            file, in: drive, folder: folder, folderName: title,
                            subtitles: CloudFiles.subtitles(files, in: drive)))
                },
                progress: { _, _, _, _ in })
        }
    }
}
