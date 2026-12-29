import SwiftUI
import TVCore
import WebKit

// Mirrors the drive types exposed by tvbox-silicon's CloudDriveView on iOS.
enum DriveProvider: String, Identifiable, CaseIterable {
    case quark, uc, baidu, aliyun, pan115, tianyi, pan123, guangya, yun139, xunlei

    var id: String { rawValue }
    var name: String {
        switch self {
        case .quark: "夸克网盘"
        case .uc: "UC 网盘"
        case .baidu: "百度网盘"
        case .aliyun: "阿里云盘"
        case .pan115: "115 网盘"
        case .tianyi: "天翼云盘"
        case .pan123: "123 云盘"
        case .guangya: "光鸭云盘"
        case .yun139: "中国移动云盘"
        case .xunlei: "迅雷"
        }
    }

    func signedIn(_ accounts: CloudDriveAccounts) -> Bool {
        let value: String?
        switch self {
        case .quark: value = accounts.quarkCookie
        case .uc: value = accounts.ucCookie.isEmpty ? accounts.ucToken : accounts.ucCookie
        case .baidu: value = accounts.baiduCookie
        case .aliyun: value = accounts.token
        case .pan115: value = accounts.pan115Cookie
        case .tianyi: value = accounts.tianyiToken
        case .pan123: value = accounts.pan123Token
        case .guangya: value = accounts.guangya?.refreshToken
        case .yun139: value = accounts.yun139Authorization
        case .xunlei: value = accounts.xunlei?.refreshToken
        }
        return value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Read the latest record just before writing so a simultaneous plugin sign-in is preserved.
    func update(_ login: CloudDriveQRLogin.Credentials?) throws {
        var accounts = try CloudDriveAccounts.load()
        switch self {
        case .quark:
            accounts.quarkCookie = login?.cookie ?? ""
            accounts.quarkServiceTicket = login?.serviceTicket
        case .uc:
            accounts.ucCookie = login?.cookie ?? ""
            accounts.ucToken = ""
        case .baidu: accounts.baiduCookie = login?.cookie
        case .aliyun: accounts.token = login?.refreshToken ?? ""
        case .pan115: accounts.pan115Cookie = login?.cookie
        case .tianyi: accounts.tianyiToken = login?.accessToken
        case .pan123: accounts.pan123Token = login?.accessToken
        case .guangya:
            accounts.guangya = login.map {
                GuangyaAccount(accessToken: $0.accessToken ?? "", refreshToken: $0.refreshToken ?? "")
            }
        case .yun139: accounts.yun139Authorization = nil
        case .xunlei: accounts.xunlei = nil
        }
        if login != nil {
            guard signedIn(accounts), self != .quark || accounts.quarkServiceTicket?.isEmpty == false else {
                throw MediaError("网盘未返回完整的登录信息，请重新扫码。")
            }
        }
        try accounts.save()
        if login == nil {
            if self == .baidu { EmbeddedJarHost.forgetPluginSignIns(["mybd_cookie"]) }
            if self == .aliyun { EmbeddedJarHost.forgetPluginSignIns(["ali_user", "ali_oauth", "ali_info"]) }
        }
    }
}

struct DriveAccountsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var signedIn = Set<DriveProvider>()
    @State private var grants: [DriveGrant] = []
    @State private var login: DriveProvider?
    @State private var removing: DriveProvider?
    @State private var failure: String?

    var body: some View {
        Form {
            Section {
                ForEach(DriveProvider.allCases) { drive in
                    let saved = signedIn.contains(drive)
                    HStack {
                        Label(drive.name, systemImage: saved ? "checkmark.icloud.fill" : "icloud")
                        Spacer()
                        if saved {
                            Button("退出登录", role: .destructive) { removing = drive }
                                .accessibilityLabel("退出\(drive.name)")
                        } else {
                            Button("登录") { login = drive }.accessibilityLabel("登录\(drive.name)")
                        }
                    }
                }
            } footer: {
                Text("登录信息保存在本机钥匙串。你运行的 JAR 插件可以使用已登录的网盘，部分线路会转存文件。请只使用可信的订阅和插件。")
            }

            if !grants.isEmpty {
                Section {
                    ForEach(grants) { grant in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(grant.name)
                                if !grant.allowed.isEmpty {
                                    Text("允许使用\(DriveKind.names(Array(grant.allowed)))").font(.caption)
                                }
                                if !grant.denied.isEmpty {
                                    Text("已拒绝\(DriveKind.names(Array(grant.denied)))").font(.caption)
                                }
                            }
                            Spacer()
                            Button("撤销") {
                                Task {
                                    await DriveAccess.shared.revoke(config: grant.config)
                                    store.accountsChanged()
                                }
                            }.accessibilityLabel("撤销\(grant.name)的授权设置")
                        }
                    }
                } header: {
                    Text("脚本订阅授权")
                } footer: {
                    Text("撤销后，脚本下次申请使用网盘时会重新询问。此处的授权设置不适用于 JAR 插件。")
                }
            }
            if let failure {
                Section {
                    Text(failure).foregroundStyle(.orange)
                    Button("重试") { reload() }
                }
            }
        }
        .navigationTitle("网盘账号")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .cinemaBackground()
        .task {
            reload()
            grants = await DriveAccess.shared.grants()
        }
        .onReceive(NotificationCenter.default.publisher(for: CloudFiles.drivesChanged).receive(on: RunLoop.main)) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: DriveAccess.changed).receive(on: RunLoop.main)) { _ in
            Task { grants = await DriveAccess.shared.grants() }
        }
        .confirmationDialog(
            "退出\(removing?.name ?? "")？",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { drive in
            Button("退出登录", role: .destructive) {
                do {
                    try drive.update(nil)
                    reload()
                } catch { failure = "未能清除本机登录信息，请重试。" }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("退出后，再次使用这条网盘线路可能需要登录。")
        }
        .sheet(item: $login, onDismiss: reload) { drive in
            NavigationStack {
                Group {
                    if let service = CloudDriveQRLogin.Drive(rawValue: drive.rawValue) {
                        DriveQRSignIn(provider: drive, service: service)
                    } else if drive == .yun139 {
                        MobileCloudSignIn()
                    } else if drive == .xunlei {
                        XunleiLogin()
                    }
                }
                .navigationTitle("登录\(drive.name)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { login = nil } }
                }
            }
        }
    }

    private func reload() {
        do {
            let accounts = try CloudDriveAccounts.load()
            signedIn = Set(DriveProvider.allCases.filter { $0.signedIn(accounts) })
            failure = nil
        } catch { failure = "暂时无法读取钥匙串，请解锁设备后重试。" }
    }
}

private struct XunleiLogin: View {
    @Environment(\.dismiss) private var dismiss
    @State private var mobile = ""
    @State private var code = ""
    @State private var challenge: XunleiSignIn.Challenge?
    @State private var busy = false
    @State private var failure: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                TextField("中国大陆手机号", text: $mobile)
                    .keyboardType(.phonePad).textContentType(.telephoneNumber)
                    .disabled(challenge != nil)
                if challenge != nil {
                    TextField("短信验证码", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                    Button("修改手机号或重新获取") {
                        challenge = nil
                        code = ""
                        failure = nil
                    }
                }
                if let failure { Text(failure).foregroundStyle(.orange) }
                if busy {
                    ProgressView()
                } else {
                    Button(challenge == nil ? "获取短信验证码" : "确认登录") {
                        busy = true
                        task = Task { await submit() }
                    }
                    .disabled(challenge == nil ? XunleiSignIn.normalized(mobile) == nil : code.isEmpty)
                }
            } footer: {
                Text("手机号和验证码用于向迅雷申请登录。")
            }
        }
        .disabled(busy)
        .onDisappear { task?.cancel() }
    }

    private func submit() async {
        defer { busy = false }
        failure = nil
        do {
            if let challenge {
                let result = try await XunleiSignIn.signIn(challenge, code: code)
                try Task.checkCancellation()
                var accounts = try CloudDriveAccounts.load()
                accounts.xunlei = result
                try accounts.save()
                dismiss()
            } else {
                challenge = try await XunleiSignIn.sendCode(to: mobile)
            }
        } catch {
            if !Task.isCancelled { failure = "迅雷登录失败，请检查手机号、验证码和网络后重试。" }
        }
    }
}

private struct MobileCloudSignIn: View {
    @Environment(\.dismiss) private var dismiss
    @State private var browser: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.ignoresViewportScaleLimits = true
        return WKWebView(frame: .zero, configuration: config)
    }()
    @State private var failure: String?

    var body: some View {
        VStack {
            Text("请在中国移动云盘官网登录，完成后点「保存登录」。").font(.footnote)
            OfficialDrivePage(browser: browser)
            if let failure { Text(failure).font(.footnote).foregroundStyle(.orange) }
            Button("保存登录") { Task { await save() } }.buttonStyle(.borderedProminent)
        }
        .padding(.vertical)
    }

    private func save() async {
        let service = WebSignIn.yun139
        guard browser.url?.scheme == "https", let host = browser.url?.host,
            service.storage?.hosts.contains(host) == true
        else {
            failure = "请先完成登录并返回移动云盘主页。"
            return
        }
        let cookies = await browser.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard let result = service.result(cookies: cookies) else {
            failure = "未找到有效登录，请确认已进入移动云盘主页。"
            return
        }
        do {
            _ = try CloudDriveAccounts.load()
            try await service.save(result)
            dismiss()
        } catch { failure = "登录信息未能保存，请重试。" }
    }
}

private struct OfficialDrivePage: UIViewRepresentable {
    let browser: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        browser.customUserAgent = WebSignIn.yun139.userAgent
        browser.load(URLRequest(url: WebSignIn.yun139.page))
        return browser
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
