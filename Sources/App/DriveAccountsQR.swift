import CoreImage.CIFilterBuiltins
import Photos
import SwiftUI
import TVCore

struct DriveQRSignIn: View {
    let provider: DriveProvider
    let service: CloudDriveQRLogin.Drive
    @Environment(\.dismiss) private var dismiss
    @State private var login: CloudDriveQRLogin?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("重新获取二维码") { attempt += 1 }.buttonStyle(.borderedProminent)
                } else if let login {
                    DriveCode(drive: provider.rawValue, content: login.code, address: login.image)
                        .id(attempt)
                    ProgressView("等待确认…")
                } else {
                    ProgressView("正在获取登录码…")
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
        }
        .task(id: attempt) { await signIn() }
    }

    private func signIn() async {
        login = nil
        failure = nil
        do {
            let current = try await CloudDriveQRLogin.start(service)
            try Task.checkCancellation()
            login = current
            var retries = 0
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2))
                let status: CloudDriveQRLogin.Status
                do {
                    status = try await current.poll()
                    retries = 0
                } catch let error as URLError where error.code != .cancelled && retries < 5 {
                    // iOS can suspend the poll while the drive app confirms a scan on this same phone.
                    retries += 1
                    continue
                }
                try Task.checkCancellation()
                switch status {
                case .waiting: continue
                case .expired:
                    failure = "登录码已过期。"
                    return
                case .signedIn(let credentials):
                    try provider.update(credentials)
                    dismiss()
                    return
                }
            }
        } catch {
            if !Task.isCancelled { failure = "登录失败，请检查网络后重新获取二维码。" }
        }
    }
}

private struct DriveCode: View {
    let drive: String
    let content: String?
    let address: URL?
    @State private var picture: UIImage?
    @State private var failed = false
    @State private var notice: String?
    @State private var saved = false
    @Environment(\.openURL) private var openURL

    private var target: DriveAppLink? {
        if drive == "quark" || drive == "uc" {
            let expected = drive == "quark" ? "su.quark.cn" : "su.uc.cn"
            guard let content, let url = URL(string: content), url.scheme == "https",
                url.host == expected, url.user == nil, url.password == nil, url.port == nil
            else { return nil }
        }
        return DriveAppLink.target(drive: drive, page: content, pad: UIDevice.current.userInterfaceIdiom == .pad)
    }

    var body: some View {
        VStack(spacing: 16) {
            if let picture {
                Image(uiImage: picture).interpolation(.none).resizable().scaledToFit()
                    .padding(12).frame(width: 240, height: 240).background(
                        .white, in: RoundedRectangle(cornerRadius: 16)
                    )
                    .accessibilityLabel("网盘登录二维码")
                    .privacySensitive()
                Text("用网盘 App 扫码并核对登录设备。也可保存到相册，再在网盘 App 中选择这张图扫码。")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let target {
                    Button("打开\(target.app)") { open(target.urls[...]) }.buttonStyle(.borderedProminent)
                }
                Button(saved ? "已保存到相册" : "保存二维码到相册") { Task { await save(picture) } }
                    .buttonStyle(.bordered).disabled(saved)
            } else if failed {
                Text("二维码加载失败，请关闭后重试。").foregroundStyle(.orange)
            } else {
                ProgressView()
            }
            if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: 420)
        .task { await prepare() }
    }

    private func open(_ urls: ArraySlice<URL>) {
        guard let url = urls.first else {
            notice = "无法打开网盘 App，请使用扫码登录。"
            return
        }
        notice = nil
        openURL(url) { if !$0 { open(urls.dropFirst()) } }
    }

    private func prepare() async {
        if let content, !content.isEmpty, content.utf8.count <= 4096 {
            let generator = CIFilter.qrCodeGenerator()
            generator.message = Data(content.utf8)
            generator.correctionLevel = "M"
            if let qr = generator.outputImage {
                let pixels = qr.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
                let background = CIImage(color: .white).cropped(to: pixels.extent.insetBy(dx: -40, dy: -40))
                if let cg = CIContext().createCGImage(pixels.composited(over: background), from: background.extent) {
                    picture = UIImage(cgImage: cg)
                }
            }
        } else if drive == "baidu", let address, address.scheme == "https", address.host == "passport.baidu.com",
            address.user == nil, address.password == nil, address.port == nil
        {
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            if let (bytes, response) = try? await session.bytes(from: address),
                (response as? HTTPURLResponse)?.statusCode == 200,
                response.url?.host == address.host, response.url?.scheme == "https",
                response.expectedContentLength <= 1_048_576
            {
                do {
                    var data = Data()
                    for try await byte in bytes {
                        guard data.count < 1_048_576 else { throw URLError(.dataLengthExceedsMaximum) }
                        data.append(byte)
                    }
                    picture = UIImage(data: data)
                } catch { failed = true }
            }
        }
        failed = picture == nil
    }

    private func save(_ image: UIImage) async {
        guard Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") != nil else {
            notice = "请截屏保存二维码。"
            return
        }
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else {
            notice = "请允许添加照片，或截屏保存二维码。"
            return
        }
        do {
            try await Self.addToPhotos(image)
            saved = true
            notice = "完成登录后可从相册删除二维码。"
        } catch { notice = "保存失败，请截屏保存二维码。" }
    }

    nonisolated private static func addToPhotos(_ image: UIImage) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }
}

extension View {
    func pluginPrompts() -> some View { modifier(DrivePrompts()) }
}

private struct DrivePrompts: ViewModifier {
    @State private var visible = false
    private var signIn: PluginSignIn { .shared }
    private var access: DriveAccessPrompt { .shared }

    func body(content: Content) -> some View {
        let question = visible ? access.request : nil
        let prompt = visible ? signIn.prompt : nil
        content
            .onAppear {
                visible = true
                access.available = true
            }
            .onDisappear { visible = false }
            .sheet(
                item: Binding(
                    get: { prompt },
                    set: { value in
                        if value == nil, visible, prompt?.id == signIn.prompt?.id { signIn.dismiss() }
                    }
                )
            ) { code in
                NavigationStack {
                    ScrollView {
                        VStack(spacing: 20) {
                            Text("「\(code.source)」请求使用网盘账号。请确认片源可信后再扫码。")
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                if context.date >= code.expires {
                                    Text("登录码已过期，请关闭后重新播放。")
                                } else {
                                    DriveCode(drive: code.drive, content: code.content, address: code.image)
                                        .id(code.id)
                                }
                            }
                        }
                        .padding()
                    }
                    .navigationTitle(
                        "登录\(DriveProvider(rawValue: code.drive)?.name ?? (code.drive == "pan189" ? "天翼云盘" : "网盘"))"
                    )
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { signIn.dismiss() }
                        }
                    }
                }
            }
            .background {
                Color.clear.alert(
                    "允许「\(question?.name ?? "")」使用\(DriveKind.names(question?.drives ?? []))账号吗？",
                    isPresented: Binding(
                        get: { question != nil && prompt == nil },
                        set: { if !$0, visible, question?.id == access.request?.id { access.answer(nil) } }
                    ), presenting: question
                ) { _ in
                    Button("允许") { access.answer(true) }
                    Button("不允许", role: .cancel) { access.answer(false) }
                } message: { request in
                    Text("「\(request.source)」申请使用账号。选择允许后，此订阅内的脚本都可以使用该账号。可在「设置 → 网盘账号」中撤销。")
                }
            }
    }
}
