import CoreImage
import SwiftUI
import TVCore

struct PluginCodeLink: View {
    let image: Data
    @State private var link: URL?

    var body: some View {
        Group {
            if let link { Link("打开二维码链接（\(link.host ?? "")）", destination: link) }
        }
        .task(id: image) { link = await Self.decode(image) }
    }

    nonisolated private static func decode(_ data: Data) async -> URL? {
        guard let image = CIImage(data: data),
            let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: nil)
        else { return nil }
        for case let code as CIQRCodeFeature in detector.features(in: image) {
            if let text = code.messageString, let address = Catalog.webURL(text) { return address }
        }
        return nil
    }
}

struct PluginSetting: View {
    @Environment(\.dismiss) private var dismiss
    let station: Station
    let action: String
    @State private var screen = PluginScreen()
    @State private var typed: [Int: String] = [:]
    @State private var busy = false
    @State private var notice: String?
    @State private var client: TVCore.CatalogClient?
    @State private var task: Task<Void, Never>?

    var body: some View {
        ScrollView {
            if let window = screen.windows.last {
                PluginWindowView(window: window, typed: $typed, layers: screen.windows.count, send: send)
                    .id(window.id).disabled(busy)
            }
            VStack(spacing: 16) {
                if busy { ProgressView() }
                if let notice { Text(notice).textSelection(.enabled) }
                ForEach(screen.links.filter { Catalog.webURL($0.absoluteString) != nil }, id: \.self) { link in
                    Link("打开 \(link.host ?? "链接")", destination: link)
                }
                if let text = screen.clipboard {
                    Button("复制插件提供的内容") { UIPasteboard.general.string = text }
                }
                if screen.windows.isEmpty {
                    Button("执行「\(action)」") { send(nil) }
                        .buttonStyle(.borderedProminent).disabled(busy)
                }
            }.padding()
        }
        .cinemaBackground()
        .task {
            do {
                client = try station.pluginClient()
                notice = "此操作由「\(station.name)」的插件提供。确认后执行。"
            } catch { notice = error.localizedDescription }
        }
        .task(id: screen.windows.last?.id) {
            guard let window = screen.windows.last else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                if !busy { await deliver(PluginEvent(window: window.id, kind: .poll)) }
            }
        }
        .onDisappear {
            task?.cancel()
            if let client, let window = screen.windows.last {
                Task { _ = try? await client.pluginWindow(PluginEvent(window: window.id, kind: .closeAll)) }
            }
        }
    }

    private func send(_ event: PluginEvent?) {
        guard !busy else { return }
        var input = event
        for (field, text) in typed where input?.values[field] == nil { input?.values[field] = .text(text) }
        task = Task { await deliver(input) }
    }

    @MainActor
    private func deliver(_ event: PluginEvent?) async {
        guard let client, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let next: PluginScreen
            if let event {
                next = try await client.pluginWindow(event)
            } else {
                next = try await client.runAction(action)
            }
            try Task.checkCancellation()
            if screen.windows.last?.id != next.windows.last?.id { typed = [:] }
            screen = next
            let messages = [next.error, next.message].compactMap { $0 } + next.notices
            notice = messages.isEmpty ? nil : messages.joined(separator: "\n")
            if next.windows.isEmpty && notice == nil && next.links.isEmpty && next.clipboard == nil {
                if event != nil { dismiss() } else { notice = "操作已结束，插件没有返回消息。" }
            }
        } catch is CancellationError {
        } catch { notice = error.localizedDescription }
    }
}

extension UIApplication {
    var appWindowScene: UIWindowScene? {
        let scenes = connectedScenes.compactMap { $0 as? UIWindowScene }.filter {
            $0.session.role == .windowApplication
        }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}
