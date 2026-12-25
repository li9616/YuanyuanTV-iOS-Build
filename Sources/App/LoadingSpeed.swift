import AVFoundation
import Darwin
import SwiftUI

struct BufferingNotice: View {
    let session: PluginPlayback?
    let item: AVPlayerItem?
    let compatibility: CompatibilityPlayer?
    let target: Double?
    let waitingForPicture: Bool
    let reconnect: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var slow = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(spacing: 4) {
                if slow {
                    Text(target == nil ? "缓冲时间较长" : "跳转时间较长").font(.footnote)
                } else if waitingForPicture && target == nil {
                    ProgressView("正在恢复画面…")
                } else {
                    ProgressView(target.map { "跳转至 \($0.playTime)" } ?? "缓冲中…")
                }
                LoadingSpeed(session: session, item: item, compatibility: compatibility)
            }
            .allowsHitTesting(false)
            if slow {
                Button("重新连接", action: reconnect).frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
        .opacity(visible || target != nil ? 1 : 0)
        .task(id: scenePhase) {
            visible = false
            slow = false
            guard scenePhase == .active else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            visible = true
            do { try await Task.sleep(for: .milliseconds(9650)) } catch { return }
            slow = true
        }
    }
}

struct LoadingSpeed: View {
    var session: PluginPlayback? = nil
    var item: AVPlayerItem? = nil
    var compatibility: CompatibilityPlayer? = nil
    @State private var label = "测速中…"

    var body: some View {
        Text(label)
            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            .task(id: item.map(ObjectIdentifier.init)) {
                var speed = DownloadSpeed()
                while !Task.isCancelled {
                    var video = compatibility?.receivedBytes ?? session?.receivedBytes
                    if video == nil, let item {
                        // accessLog() can wait on AVPlayer's queue while a large stream opens.
                        video = await withCheckedContinuation { result in
                            DispatchQueue.global(qos: .utility).async {
                                assert(!Thread.isMainThread)
                                result.resume(returning: item.accessLog()?.events.last?.numberOfBytesTransferred)
                            }
                        }
                        guard !Task.isCancelled else { return }
                    }
                    let measured = video.flatMap { $0 >= 0 ? $0 : nil }
                    if let bytes = measured ?? Self.networkBytes() {
                        let rate = speed.sample(bytes: bytes, video: measured != nil) ?? "—"
                        label = (measured == nil ? "设备下载 " : "视频下载 ") + rate
                    } else {
                        label = "暂时无法测速"
                    }
                    do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                }
            }
    }

    // Before the player has a stream, only the device's physical interfaces have counters.
    private static func networkBytes() -> Int64? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var total: Int64?
        var next = list
        while let node = next {
            let entry = node.pointee
            next = entry.ifa_next
            guard entry.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = entry.ifa_data else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            total = (total ?? 0) + Int64(data.assumingMemoryBound(to: if_data.self).pointee.ifi_ibytes)
        }
        return total
    }
}
