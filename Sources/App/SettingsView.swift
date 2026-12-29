import SwiftUI

import class TVCore.Diagnostics
import struct TVCore.LogEntry
import enum TVCore.PlayerEngine

struct EnginePicker: View {
    @Binding var engine: PlayerEngine

    var body: some View {
        Picker("播放内核", selection: $engine) {
            Text("自动").tag(PlayerEngine.automatic)
            Text("系统 · AVPlayer").tag(PlayerEngine.avPlayer)
            Text("兼容 · mpv").tag(PlayerEngine.mpv)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage(PlayerEngine.key) private var engine = PlayerEngine.automatic
    @AppStorage("autoplayNext") private var autoplayNext = true
    @State private var cacheBytes: Int?
    @State private var confirming = false
    @State private var clearing = false
    @State private var result: String?

    var body: some View {
        Form {
            Section("片源与账号") {
                NavigationLink(value: LibraryPage.sources(.vod)) {
                    LabeledContent {
                        Text("\(store.library.feeds.count) 个订阅")
                    } label: {
                        Label("片源", systemImage: "square.stack.3d.up.fill")
                    }
                }
                .accessibilityIdentifier("片源")
                NavigationLink {
                    SpiderGatewayView()
                } label: {
                    Label("安卓网关", systemImage: "network")
                }
                NavigationLink {
                    DriveAccountsView()
                } label: {
                    Label("网盘账号", systemImage: "person.crop.circle.badge.checkmark")
                }
                NavigationLink(value: LibraryPage.openVideo) {
                    Label("视频直链、文件与网盘", systemImage: "play.rectangle")
                }
            }
            Section {
                EnginePicker(engine: $engine)
                Toggle(isOn: $autoplayNext) { Label("自动播放下一集", systemImage: "forward.end.fill") }
                NavigationLink {
                    PlaybackTimings()
                } label: {
                    Label("播放耗时", systemImage: "stopwatch")
                }
            } header: {
                Text("播放")
            } footer: {
                Text("自动模式下，根据视频格式、线路表现和音轨选择内核。直播和隔空播放优先使用系统内核。手动选择后将固定使用所选内核。")
            }
            Section {
                Button {
                    confirming = true
                } label: {
                    LabeledContent {
                        if clearing {
                            ProgressView("清理中…")
                        } else {
                            Text(cacheBytes.map(size) ?? "计算中…")
                        }
                    } label: {
                        Label("清理缓存", systemImage: "trash")
                    }
                    .contentShape(Rectangle())
                }
                .disabled(clearing || cacheBytes == nil)
                .alert("清理缓存？", isPresented: $confirming) {
                    Button("清理", role: .destructive) { clear() }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("将清理海报、首页内容、搜索结果、影片详情和临时播放地址。订阅、网盘账号、收藏、历史记录和片头片尾设置都会保留。")
                }
            } header: {
                Text("存储")
            } footer: {
                Text(result ?? "显示海报和首页等缓存占用的磁盘空间。清理后首次打开可能需要重新加载。")
            }
            Section("关于") {
                LabeledContent("沅沅影视", value: version)
            }
        }
        .scrollContentBackground(.hidden)
        .clipped()
        .padding(.bottom, 6)
        .cinemaBackground()
        .navigationTitle("设置")
        .task {
            guard !clearing else { return }
            result = nil
            let bytes = await PosterLoader.shared.cacheSize()
            if !Task.isCancelled, !clearing { cacheBytes = bytes }
        }
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let release = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(release)（\(build)）"
    }

    private func size(_ bytes: Int) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func clear() {
        guard let before = cacheBytes, !clearing else { return }
        clearing = true
        Task {
            await store.clearReadCaches()
            let remaining = await PosterLoader.shared.clearCache()
            cacheBytes = remaining
            result =
                remaining > 0
                ? "仍有 \(size(remaining)) 缓存，可稍后再试。" : (before > 0 ? "已清理 \(size(before)) 缓存。" : "已清理内存缓存。")
            clearing = false
        }
    }
}

private struct PlaybackTimings: View {
    @State private var entries: [LogEntry] = []

    var body: some View {
        List(entries) { entry in
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.message).font(.subheadline.monospacedDigit())
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .overlay {
            if entries.isEmpty { ContentUnavailableView("本次使用还没有播放记录", systemImage: "stopwatch") }
        }
        .navigationTitle("播放耗时")
        .task {
            let log = await Diagnostics.shared.snapshot()
            entries = log.entries.filter { $0.category == "playback.timing" }.reversed()
        }
    }
}
