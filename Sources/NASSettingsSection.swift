import SwiftUI

/// 설정 › 업로드. 지금은 기존 AList 연결 화면으로 가는 줄 하나만 있다(NAS 업로드로 바뀔 자리).
struct NASSettingsSection: View {
    @AppStorage(AListConnection.baseURLKey) private var alistBaseURL = ""

    var body: some View {
        Section {
            NavigationLink {
                AListSettingsPage()
            } label: {
                SettingsRow(title: String(localized: "AList 连接"), subtitle: AListConnection.summary(for: alistBaseURL), icon: "icloud.and.arrow.up")
            }
        } header: {
            Text("업로드")
        }
    }
}

/// AList 연결 정보. 설정 화면과 파일 탭이 같이 쓴다.
enum AListConnection {
    static let baseURLKey = "alistBaseURL"
    static let usernameKey = "alistUsername"
    static let targetDirectoryKey = "alistTargetDirectory"
    static let chooseDirectoryKey = "alistChooseDirectoryOnUpload"

    /// 이차 인증 코드는 저장하지 않고 앱이 켜져 있는 동안만 기억한다.
    static var otpCode = ""

    static var storedPassword: String { AListCredentialStore.loadPassword() ?? "" }

    /// 只报「能不能用」，不冒充登录态：本机没存地址就是未配置，存了地址也只说已配置，
    /// 有没有真的连上服务器只能由设置页里那次「测试连接并保存」说明。
    ///
    /// 手输的地址常常没有协议头，这里统一补 `http://` 再解析；已经有协议头的只认
    /// http / https，其它协议（file、ftp 等）一律当未配置，避免把非网页地址说成可用。
    /// 只展示 host(:port)，不显示账号、密码和路径。
    static func summary(for baseURL: String) -> String {
        let raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return String(localized: "未配置") }

        let candidate = raw.contains("://") ? raw : "http://\(raw)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return String(localized: "未配置")
        }

        // 只有真正不同于该协议的默认端口时才带出来，避免 https://host:443 这种噪音。
        let defaultPort = scheme == "https" ? 443 : 80
        if let port = url.port, port != defaultPort {
            // Foundation 对 IPv6 一般已经去掉方括号，但别赌：已带括号就原样用，避免 [[::1]]。
            let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            return String(localized: "已配置 · \(shownHost):\(String(port))")
        }
        return String(localized: "已配置 · \(host)")
    }
}

/// 설정 › AList 连接.
struct AListSettingsPage: View {
    @EnvironmentObject private var alistUploader: AListUploadManager
    @AppStorage(AListConnection.baseURLKey) private var alistBaseURL = ""
    @AppStorage(AListConnection.usernameKey) private var alistUsername = ""
    @AppStorage(AListConnection.targetDirectoryKey) private var alistTargetDirectory = "/"
    @AppStorage(AListConnection.chooseDirectoryKey) private var alistChooseDirectoryOnUpload = false
    @State private var alistPassword = ""
    @State private var alistOTPCode = AListConnection.otpCode
    @State private var alistSettingsStatus = String(localized: "尚未测试连接")
    @State private var isTestingAList = false
    @State private var showingDirectoryPicker = false

    private var effectiveAListPassword: String {
        alistPassword.isEmpty ? AListConnection.storedPassword : alistPassword
    }

    var body: some View {
        List {
            Section("AList 连接") {
                TextField("AList 地址，例如 https://alist.example.com", text: $alistBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("AList 用户名", text: $alistUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("AList 密码", text: $alistPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("二步验证码（如启用）", text: $alistOTPCode)
                    .keyboardType(.numberPad)
                    .onChange(of: alistOTPCode) { value in AListConnection.otpCode = value }
                Toggle("上传时选择目录", isOn: $alistChooseDirectoryOnUpload)
                Button {
                    showingDirectoryPicker = true
                } label: {
                    HStack {
                        Label("固定上传目录", systemImage: "folder")
                        Spacer()
                        Text(alistTargetDirectory.isEmpty ? "/" : alistTargetDirectory)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                HStack {
                    Button {
                        testAListConnection()
                    } label: {
                        if isTestingAList { ProgressView() }
                        else { Label("测试连接并保存", systemImage: "checkmark.icloud") }
                    }
                    .disabled(isTestingAList || alistBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || alistUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || effectiveAListPassword.isEmpty)
                    Spacer()
                    Button("清除密码", role: .destructive) {
                        AListCredentialStore.deletePassword()
                        alistPassword = ""
                        alistSettingsStatus = String(localized: "已清除本机保存的密码")
                    }
                    .font(.caption)
                }
                Text(alistSettingsStatus)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("AList 连接")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if alistPassword.isEmpty { alistPassword = AListConnection.storedPassword }
        }
        .sheet(isPresented: $showingDirectoryPicker) {
            AListDirectoryPicker(
                uploader: alistUploader,
                initialPath: alistTargetDirectory.isEmpty ? "/" : alistTargetDirectory,
                onSelect: { path in
                    alistTargetDirectory = path.isEmpty ? "/" : path
                    showingDirectoryPicker = false
                },
                onCancel: { showingDirectoryPicker = false }
            )
        }
    }

    private func testAListConnection() {
        let password = effectiveAListPassword
        guard !password.isEmpty else {
            alistSettingsStatus = String(localized: "密码为空：请重新输入，或检查本机钥匙串中是否保存了密码。")
            return
        }
        isTestingAList = true
        alistSettingsStatus = String(localized: "正在连接 AList…")
        Task {
            do {
                try await alistUploader.testConnection(
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: password,
                    otpCode: alistOTPCode
                )
                try AListCredentialStore.save(password: password)
                await MainActor.run {
                    alistPassword = password
                    alistSettingsStatus = String(localized: "连接成功，账号密码已安全保存")
                }
            } catch {
                await MainActor.run { alistSettingsStatus = String(localized: "连接失败：\(error.localizedDescription)") }
            }
            await MainActor.run { isTestingAList = false }
        }
    }
}

/// AList 폴더 고르기. 설정의 '고정 업로드 폴더'와 파일 탭의 '업로드할 때 폴더 고르기'가 같이 쓴다.
struct AListDirectoryPicker: View {
    @ObservedObject var uploader: AListUploadManager
    let initialPath: String
    let onSelect: (String) -> Void
    let onCancel: () -> Void
    @AppStorage(AListConnection.baseURLKey) private var alistBaseURL = ""
    @AppStorage(AListConnection.usernameKey) private var alistUsername = ""
    @State private var directoryPath = "/"
    @State private var directories: [AListDirectory] = []
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var didStart = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: "folder.fill").foregroundStyle(.blue)
                        Text(directoryPath)
                            .font(.subheadline)
                            .lineLimit(2)
                        Spacer()
                        Button("选择此目录") { onSelect(directoryPath) }
                            .buttonStyle(.borderedProminent)
                            .disabled(isLoading)
                    }
                }
                if directoryPath != "/" {
                    Button {
                        let parts = directoryPath.split(separator: "/")
                        directoryPath = parts.count <= 1 ? "/" : "/" + parts.dropLast().joined(separator: "/")
                        loadDirectories()
                    } label: {
                        Label("返回上一级", systemImage: "arrow.up.left")
                    }
                }
                Section("文件夹") {
                    if isLoading {
                        HStack { Spacer(); ProgressView("正在读取目录…"); Spacer() }
                    } else if let errorText {
                        Text(errorText).font(.caption).foregroundStyle(.red)
                    } else if directories.isEmpty {
                        Text("此目录下没有子文件夹").foregroundStyle(.secondary)
                    } else {
                        ForEach(directories) { directory in
                            Button {
                                directoryPath = directoryPath == "/" ? "/\(directory.name)" : directoryPath + "/\(directory.name)"
                                loadDirectories()
                            } label: {
                                Label(directory.name, systemImage: "folder")
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择 AList 上传目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { loadDirectories() } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(isLoading)
                }
            }
            .task {
                guard !didStart else { return }
                didStart = true
                directoryPath = initialPath.isEmpty ? "/" : initialPath
                loadDirectories()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func loadDirectories() {
        let password = AListConnection.storedPassword
        guard !alistBaseURL.isEmpty, !alistUsername.isEmpty, !password.isEmpty else {
            errorText = String(localized: "请先在设置中配置并测试 AList 登录。")
            return
        }
        errorText = nil
        isLoading = true
        let path = directoryPath
        Task {
            do {
                let result = try await uploader.listDirectories(
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: password,
                    otpCode: AListConnection.otpCode,
                    directory: path
                )
                directories = result
            } catch {
                errorText = String(localized: "读取 AList 目录失败：\(error.localizedDescription)")
            }
            isLoading = false
        }
    }
}
