import SwiftUI

/// 설정 › NAS 업로드: 연결 화면으로 가는 줄, 자동 업로드·업로드 후 삭제 스위치, 지금 올리는 파일.
struct NASSettingsSection: View {
    @EnvironmentObject private var nasUploader: NASUploadManager
    @AppStorage(NASConnection.protocolKey) private var protocolRaw = NASProtocol.webdav.rawValue
    @AppStorage(NASConnection.serverKey) private var server = ""
    @AppStorage(NASConnection.shareKey) private var share = ""
    @AppStorage(NASConnection.autoUploadKey) private var autoUpload = false
    @AppStorage(NASConnection.deleteAfterUploadKey) private var deleteAfterUpload = false

    private var kind: NASProtocol { NASProtocol(rawValue: protocolRaw) ?? .webdav }

    var body: some View {
        Section {
            NavigationLink {
                NASConnectionPage()
            } label: {
                SettingsRow(
                    title: "NAS 연결",
                    subtitle: NASConnection.summary(kind: kind, server: server, share: share),
                    icon: "externaldrive.connected.to.line.below"
                )
            }
            Toggle("다운로드 완료 시 자동 업로드", isOn: $autoUpload)
            Toggle("업로드 후 폰에서 삭제", isOn: $deleteAfterUpload)
            if let current = nasUploader.currentFileURL {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("올리는 중: \(current.lastPathComponent)")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("취소", role: .destructive) { nasUploader.cancelCurrent() }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                    ProgressView(value: nasUploader.progress)
                    if !nasUploader.pending.isEmpty {
                        Text("대기 \(nasUploader.pending.count)개")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let failure = nasUploader.lastFailure {
                Text("마지막 실패 · \(failure)")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        } header: {
            Text("NAS 업로드")
        } footer: {
            Text(deleteAfterUpload
                 ? "서버가 업로드 성공을 확인한 파일만 폰에서 지웁니다. 파일 목록에서 왼쪽으로 밀어 'NAS에 올리기'로도 올릴 수 있습니다."
                 : "파일 목록에서 왼쪽으로 밀어 'NAS에 올리기'를 누르면 올립니다. 한 번에 한 파일씩 올립니다.")
        }
    }
}

/// 설정 › NAS 업로드 › NAS 연결.
struct NASConnectionPage: View {
    @AppStorage(NASConnection.protocolKey) private var protocolRaw = NASProtocol.webdav.rawValue
    @AppStorage(NASConnection.serverKey) private var server = ""
    @AppStorage(NASConnection.shareKey) private var share = ""
    @AppStorage(NASConnection.usernameKey) private var username = ""
    @AppStorage(NASConnection.remoteFolderKey) private var remoteFolder = ""
    @State private var password = ""
    @State private var didLoadPassword = false
    @State private var statusText = "아직 연결을 테스트하지 않았습니다."
    @State private var isTesting = false

    private var kind: NASProtocol { NASProtocol(rawValue: protocolRaw) ?? .webdav }

    var body: some View {
        List {
            Section {
                Picker("방식", selection: $protocolRaw) {
                    ForEach(NASProtocol.allCases) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(kind == .webdav
                     ? "Synology·QNAP 등의 WebDAV 서버에 HTTP로 올립니다."
                     : "Windows 공유 폴더나 NAS의 SMB 공유 폴더에 올립니다.")
            }
            Section("서버") {
                if kind == .webdav {
                    TextField("WebDAV 주소 (예: https://nas.local:5006/home)", text: $server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } else {
                    TextField("서버 주소 (예: 192.168.0.10)", text: $server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("공유 폴더 이름 (예: video)", text: $share)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                TextField("사용자 이름", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("암호", text: $password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { savePassword() }
            }
            Section {
                TextField("올릴 폴더 (예: /Download/영상)", text: $remoteFolder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("올릴 폴더")
            } footer: {
                Text(kind == .webdav
                     ? "WebDAV 주소 아래 경로입니다. 비워 두면 주소 바로 아래에 올리고, 없는 폴더는 올릴 때 만듭니다."
                     : "공유 폴더 안의 경로입니다. 비워 두면 공유 폴더 맨 위에 올리고, 없는 폴더는 올릴 때 만듭니다.")
            }
            Section {
                Button {
                    testConnection()
                } label: {
                    HStack {
                        if isTesting {
                            ProgressView()
                        } else {
                            Label("연결 테스트", systemImage: "checkmark.icloud")
                        }
                    }
                }
                .disabled(isTesting || server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("저장된 암호 지우기", role: .destructive) {
                    NASCredentialStore.deletePassword()
                    password = ""
                    statusText = "이 기기에 저장된 암호를 지웠습니다."
                }
                .font(.caption)
            } footer: {
                Text("암호는 이 기기의 키체인에만 저장됩니다. 연결 테스트에 성공하거나 이 화면을 나갈 때 저장합니다.")
            }
        }
        .navigationTitle("NAS 연결")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !didLoadPassword else { return }
            didLoadPassword = true
            password = NASConnection.storedPassword
        }
        .onDisappear { savePassword() }
    }

    /// 입력한 암호를 키체인에 둔다. 칸을 비웠으면 저장된 암호도 지운다.
    private func savePassword() {
        guard didLoadPassword else { return }
        if password.isEmpty {
            NASCredentialStore.deletePassword()
        } else if password != NASConnection.storedPassword {
            do {
                try NASCredentialStore.save(password: password)
            } catch {
                statusText = "암호를 키체인에 저장하지 못했습니다: \(error.localizedDescription)"
                AppDiagnostics.shared.log("NAS", "암호 저장 실패 \(error.localizedDescription)")
            }
        }
    }

    private func testConnection() {
        let configuration = NASConfiguration.saved(password: password)
        isTesting = true
        statusText = "\(configuration.kind.title) 서버에 연결하는 중…"
        AppDiagnostics.shared.log("NAS", "연결 테스트 시작 \(configuration.kind.title)")
        Task { @MainActor in
            do {
                try await NASTransfer.testConnection(configuration)
                savePassword()
                statusText = "연결 성공. 설정을 저장했습니다."
                AppDiagnostics.shared.log("NAS", "연결 테스트 성공 \(configuration.kind.title)")
            } catch {
                statusText = "연결 실패: \(error.localizedDescription)"
                AppDiagnostics.shared.log("NAS", "연결 테스트 실패 \(configuration.kind.title) error=\(error.localizedDescription)")
            }
            isTesting = false
        }
    }
}
