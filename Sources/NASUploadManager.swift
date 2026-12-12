import Foundation
import Security
import SwiftUI
import UIKit
import AMSMB2

// MARK: - 연결 정보

/// NAS 에 올리는 방식: WebDAV(HTTP) 또는 SMB(윈도 공유 폴더·NAS 공유).
enum NASProtocol: String, CaseIterable, Identifiable {
    case webdav
    case smb

    var id: String { rawValue }

    var title: String {
        switch self {
        case .webdav: return "WebDAV"
        case .smb: return "SMB"
        }
    }
}

/// NAS 연결 설정의 저장 키. 설정 화면·파일 탭·업로드 관리자가 같이 쓴다.
enum NASConnection {
    static let protocolKey = "nasProtocol"
    static let serverKey = "nasServer"
    static let shareKey = "nasShare"
    static let usernameKey = "nasUsername"
    static let remoteFolderKey = "nasRemoteFolder"
    /// 켜면 다운로드가 끝난 파일을 바로 NAS 대기열에 넣는다(기본 꺼짐).
    static let autoUploadKey = "nasAutoUpload"
    /// 켜면 서버가 업로드 성공을 확인한 뒤 폰의 원본을 지운다(기본 꺼짐).
    static let deleteAfterUploadKey = "nasDeleteAfterUpload"

    static var storedPassword: String { NASCredentialStore.loadPassword() ?? "" }

    /// 저장된 값만으로 업로드를 시작할 수 있는지(서버 주소·공유 이름 형식까지 본다).
    static var isConfigured: Bool {
        (try? NASConfiguration.saved().validate()) != nil
    }

    /// 설정 목록에 보여 줄 한 줄 요약. 계정·암호는 보여 주지 않는다.
    static func summary(kind: NASProtocol, server: String, share: String) -> String {
        let raw = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "설정 안 됨" }
        let host: String
        switch kind {
        case .webdav:
            host = URL(string: raw)?.host ?? raw
        case .smb:
            host = SMBUploader.hostPart(of: raw) ?? raw
        }
        let shareName = share.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .smb, !shareName.isEmpty {
            return "\(kind.title) · \(host)/\(shareName)"
        }
        return "\(kind.title) · \(host)"
    }
}

/// NAS 암호는 이 기기의 키체인에만 둔다(백업·다른 기기로 넘어가지 않는다).
enum NASCredentialStore {
    private static let service = "app.personal.hlsdownloader.nas"
    private static let account = "nas-password"

    static func save(password: String) throws {
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
        }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
        }
    }

    static func loadPassword() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deletePassword() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// 업로드 한 번에 쓰는 연결 정보 묶음. 설정 화면의 '연결 테스트'는 아직 저장 안 한 암호로도 만든다.
struct NASConfiguration {
    let kind: NASProtocol
    let server: String
    let share: String
    let username: String
    let password: String
    let remoteFolder: String

    /// 저장된 설정으로 만든다. password 를 주면 키체인 대신 그 값을 쓴다.
    static func saved(password: String? = nil) -> NASConfiguration {
        let defaults = UserDefaults.standard
        return NASConfiguration(
            kind: NASProtocol(rawValue: defaults.string(forKey: NASConnection.protocolKey) ?? "") ?? .webdav,
            server: defaults.string(forKey: NASConnection.serverKey) ?? "",
            share: defaults.string(forKey: NASConnection.shareKey) ?? "",
            username: defaults.string(forKey: NASConnection.usernameKey) ?? "",
            password: password ?? NASConnection.storedPassword,
            remoteFolder: defaults.string(forKey: NASConnection.remoteFolderKey) ?? ""
        )
    }

    var trimmedServer: String { server.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedShare: String { share.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ ").union(.whitespacesAndNewlines)) }
    var trimmedUsername: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 올릴 폴더를 한 단계씩 나눈 것. 비어 있으면 서버(공유)의 맨 위에 올린다.
    var folderComponents: [String] {
        remoteFolder
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    func validate() throws {
        guard !trimmedServer.isEmpty else { throw NASUploadError.serverMissing }
        switch kind {
        case .webdav:
            _ = try WebDAVUploader.baseURL(for: self)
        case .smb:
            _ = try SMBUploader.serverURL(for: self)
            guard !trimmedShare.isEmpty else { throw NASUploadError.shareMissing }
        }
    }
}

enum NASUploadError: LocalizedError {
    case serverMissing
    case invalidWebDAVAddress
    case invalidSMBAddress
    case shareMissing
    case fileUnavailable
    case unauthorized(Int)
    case http(Int, String)
    case invalidResponse
    case sizeMismatch

    var errorDescription: String? {
        switch self {
        case .serverMissing: return "서버 주소가 비어 있습니다."
        case .invalidWebDAVAddress: return "WebDAV 주소는 http:// 또는 https:// 로 시작하는 전체 주소여야 합니다."
        case .invalidSMBAddress: return "SMB 서버 주소가 올바르지 않습니다. 예: 192.168.0.10 또는 nas.local"
        case .shareMissing: return "SMB 공유 폴더 이름이 비어 있습니다."
        case .fileUnavailable: return "폰에 있는 파일을 찾을 수 없거나 읽을 수 없습니다."
        case .unauthorized(let code): return "로그인 실패(HTTP \(code)): 사용자 이름과 암호를 확인하세요."
        case .http(let code, let step): return "\(step) 실패(HTTP \(code))"
        case .invalidResponse: return "서버 응답을 알아볼 수 없습니다."
        case .sizeMismatch: return "서버에 올라간 파일 크기가 폰의 파일과 다릅니다. 다시 올려 주세요."
        }
    }
}

// MARK: - 실제 전송

/// 전송 한 번의 진행률을 0~1 로 알린다. 너무 잦은 알림은 걸러서 보낸다.
typealias NASProgressHandler = @Sendable (Double) -> Void

/// 진행률을 0.5% 단위로만 넘겨 화면 갱신이 수만 번 일어나지 않게 한다.
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastReported = -1.0
    private let handler: NASProgressHandler

    init(_ handler: @escaping NASProgressHandler) {
        self.handler = handler
    }

    func report(_ fraction: Double) {
        let value = min(1, max(0, fraction))
        lock.lock()
        let shouldSend = value >= 1 || value - lastReported >= 0.005
        if shouldSend { lastReported = value }
        lock.unlock()
        if shouldSend { handler(value) }
    }
}

/// SMB 전송은 Swift 작업 취소를 모르므로, 진행 콜백에서 이 표시를 보고 멈춘다.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

enum NASTransfer {
    /// 서버에 접속·로그인만 해 본다. 폴더를 만들거나 파일을 올리지는 않는다.
    static func testConnection(_ configuration: NASConfiguration) async throws {
        try configuration.validate()
        switch configuration.kind {
        case .webdav: try await WebDAVUploader.test(configuration)
        case .smb: try await SMBUploader.test(configuration)
        }
    }

    /// 파일 하나를 올린다. 서버가 성공을 확인했을 때만 정상 반환한다.
    static func upload(
        fileURL: URL,
        configuration: NASConfiguration,
        progress: @escaping NASProgressHandler
    ) async throws {
        try configuration.validate()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            throw NASUploadError.fileUnavailable
        }
        let throttle = ProgressThrottle(progress)
        switch configuration.kind {
        case .webdav:
            try await WebDAVUploader.upload(fileURL: fileURL, configuration: configuration, throttle: throttle)
        case .smb:
            try await SMBUploader.upload(fileURL: fileURL, fileSize: size, configuration: configuration, throttle: throttle)
        }
    }
}

// MARK: WebDAV

/// 업로드 진행률과 로그인 요청(Basic/Digest)을 처리하는 세션 위임 객체.
private final class WebDAVSessionDelegate: NSObject, URLSessionTaskDelegate {
    private let credential: URLCredential?
    private let throttle: ProgressThrottle?

    init(credential: URLCredential?, throttle: ProgressThrottle?) {
        self.credential = credential
        self.throttle = throttle
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        throttle?.report(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        let isLogin = method == NSURLAuthenticationMethodHTTPBasic
            || method == NSURLAuthenticationMethodHTTPDigest
            || method == NSURLAuthenticationMethodNTLM
        // 한 번 틀리면 다시 묻지 않고 401 을 그대로 돌려받아 사용자에게 알린다.
        if isLogin, let credential, challenge.previousFailureCount == 0 {
            completionHandler(.useCredential, credential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

enum WebDAVUploader {
    /// 경로 한 단계에 쓸 수 있는 글자(나머지는 % 인코딩).
    private static let segmentAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$&'()*+,;=:@")

    /// 설정에 적은 WebDAV 주소. 항상 '/'로 끝나게 맞춘다.
    static func baseURL(for configuration: NASConfiguration) throws -> URL {
        var raw = configuration.trimmedServer
        // iOS 16 의 URL(string:)은 한글·공백이 든 주소를 받지 않으므로 그때만 인코딩해서 다시 읽는다.
        if URL(string: raw) == nil, let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) {
            raw = encoded
        }
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw NASUploadError.invalidWebDAVAddress
        }
        if raw.hasSuffix("/") { return url }
        guard let withSlash = URL(string: raw + "/") else { throw NASUploadError.invalidWebDAVAddress }
        return withSlash
    }

    private static func encode(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? segment
    }

    /// 기본 주소 아래로 폴더 단계를 붙인 주소. 폴더는 '/'로 끝낸다.
    private static func url(base: URL, components: [String], isFolder: Bool) -> URL? {
        guard !components.isEmpty else { return base }
        let tail = components.map(encode).joined(separator: "/") + (isFolder ? "/" : "")
        return URL(string: base.absoluteString + tail)
    }

    private static func credential(_ configuration: NASConfiguration) -> URLCredential? {
        guard !configuration.trimmedUsername.isEmpty else { return nil }
        return URLCredential(user: configuration.trimmedUsername, password: configuration.password, persistence: .forSession)
    }

    private static func request(_ url: URL, method: String, configuration: NASConfiguration, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        // 파일 본문을 두 번 보내지 않도록 Basic 인증을 처음부터 붙인다. 서버가 Digest 를 원하면 위임 객체가 다시 답한다.
        if !configuration.trimmedUsername.isEmpty {
            let token = Data("\(configuration.trimmedUsername):\(configuration.password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func makeSession(_ configuration: NASConfiguration, throttle: ProgressThrottle?) -> URLSession {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = 120
        sessionConfiguration.timeoutIntervalForResource = 24 * 60 * 60
        sessionConfiguration.httpMaximumConnectionsPerHost = 1
        let delegate = WebDAVSessionDelegate(credential: credential(configuration), throttle: throttle)
        return URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
    }

    private static func statusCode(_ response: URLResponse) throws -> Int {
        guard let http = response as? HTTPURLResponse else { throw NASUploadError.invalidResponse }
        return http.statusCode
    }

    static func test(_ configuration: NASConfiguration) async throws {
        let base = try baseURL(for: configuration)
        let session = makeSession(configuration, throttle: nil)
        defer { session.finishTasksAndInvalidate() }
        var probe = request(base, method: "PROPFIND", configuration: configuration, timeout: 20)
        probe.setValue("0", forHTTPHeaderField: "Depth")
        let (_, response) = try await session.data(for: probe)
        let code = try statusCode(response)
        if code == 401 || code == 403 { throw NASUploadError.unauthorized(code) }
        guard (200..<300).contains(code) else { throw NASUploadError.http(code, "WebDAV 접속") }
    }

    fileprivate static func upload(fileURL: URL, configuration: NASConfiguration, throttle: ProgressThrottle) async throws {
        let base = try baseURL(for: configuration)
        let session = makeSession(configuration, throttle: throttle)
        defer { session.finishTasksAndInvalidate() }

        // 1) 올릴 폴더를 한 단계씩 만든다. 이미 있으면 405 가 오는데 그건 성공으로 본다.
        let folders = configuration.folderComponents
        for depth in folders.indices {
            guard let folderURL = url(base: base, components: Array(folders[...depth]), isFolder: true) else {
                throw NASUploadError.invalidWebDAVAddress
            }
            let mkcol = request(folderURL, method: "MKCOL", configuration: configuration, timeout: 30)
            let (_, response) = try await session.data(for: mkcol)
            let code = try statusCode(response)
            if code == 401 || code == 403 { throw NASUploadError.unauthorized(code) }
            guard (200..<300).contains(code) || code == 405 || code == 301 else {
                throw NASUploadError.http(code, "폴더 만들기")
            }
        }

        // 2) 파일은 디스크에서 바로 흘려보낸다(메모리에 통째로 올리지 않는다). PUT 은 같은 이름이면 덮어쓴다.
        guard let target = url(base: base, components: folders + [fileURL.lastPathComponent], isFolder: false) else {
            throw NASUploadError.invalidWebDAVAddress
        }
        var put = request(target, method: "PUT", configuration: configuration, timeout: 120)
        put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await session.upload(for: put, fromFile: fileURL)
        let code = try statusCode(response)
        if code == 401 || code == 403 { throw NASUploadError.unauthorized(code) }
        guard (200..<300).contains(code) else { throw NASUploadError.http(code, "파일 올리기") }
        throttle.report(1)
    }
}

// MARK: SMB

enum SMBUploader {
    /// "smb://nas.local:445/share" 같은 입력에서 호스트(:포트)만 꺼낸다.
    static func hostPart(of raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let host = text.split(whereSeparator: { $0 == "/" || $0 == "\\" }).first.map(String.init) ?? ""
        return host.isEmpty ? nil : host
    }

    static func serverURL(for configuration: NASConfiguration) throws -> URL {
        guard let host = hostPart(of: configuration.trimmedServer),
              let url = URL(string: "smb://\(host)"),
              url.host != nil else {
            throw NASUploadError.invalidSMBAddress
        }
        return url
    }

    private static func makeManager(_ configuration: NASConfiguration) throws -> SMB2Manager {
        let url = try serverURL(for: configuration)
        // 사용자 이름이 비어 있으면 손님(guest)으로 접속한다.
        let credential = configuration.trimmedUsername.isEmpty
            ? URLCredential(user: "guest", password: "", persistence: .forSession)
            : URLCredential(user: configuration.trimmedUsername, password: configuration.password, persistence: .forSession)
        guard let manager = SMB2Manager(url: url, credential: credential) else {
            throw NASUploadError.invalidSMBAddress
        }
        manager.timeout = 60
        return manager
    }

    static func test(_ configuration: NASConfiguration) async throws {
        let manager = try makeManager(configuration)
        try await manager.connectShare(name: configuration.trimmedShare)
        _ = try? await manager.disconnectShare()
    }

    fileprivate static func upload(
        fileURL: URL,
        fileSize: Int64,
        configuration: NASConfiguration,
        throttle: ProgressThrottle
    ) async throws {
        let manager = try makeManager(configuration)
        let flag = CancelFlag()
        try await withTaskCancellationHandler {
            try await manager.connectShare(name: configuration.trimmedShare)
            do {
                // 1) 올릴 폴더를 한 단계씩 만든다(이미 있으면 건너뛴다).
                let folders = configuration.folderComponents
                var prefix = ""
                for folder in folders {
                    prefix = prefix.isEmpty ? folder : prefix + "/" + folder
                    if (try? await manager.attributesOfItem(atPath: prefix)) == nil {
                        try await manager.createDirectory(atPath: prefix)
                    }
                }
                let name = fileURL.lastPathComponent
                let target = prefix.isEmpty ? name : prefix + "/" + name
                // 2) 임시 이름으로 다 올린 다음 바꾼다. 중간에 끊겨도 완성본처럼 보이는 반쪽 파일이 남지 않는다.
                let partial = target + ".uploading"
                _ = try? await manager.removeItem(atPath: partial)
                try await manager.uploadItem(at: fileURL, toPath: partial, progress: { written in
                    if fileSize > 0 { throttle.report(Double(written) / Double(fileSize)) }
                    return !flag.isCancelled
                })
                // 진행 콜백에서 멈추면 라이브러리는 오류 없이 돌아오므로 여기서 직접 확인한다.
                if flag.isCancelled || Task.isCancelled {
                    _ = try? await manager.removeItem(atPath: partial)
                    throw CancellationError()
                }
                // 3) 다 올라갔는지 크기로 확인한 뒤 원래 이름으로 바꾼다. 같은 이름이 있으면 새 파일로 덮어쓴다.
                let attributes = try await manager.attributesOfItem(atPath: partial)
                if let uploaded = attributes[.fileSizeKey] as? Int64, uploaded != fileSize {
                    _ = try? await manager.removeItem(atPath: partial)
                    throw NASUploadError.sizeMismatch
                }
                if (try? await manager.attributesOfItem(atPath: target)) != nil {
                    try await manager.removeItem(atPath: target)
                }
                try await manager.moveItem(atPath: partial, toPath: target)
                throttle.report(1)
                _ = try? await manager.disconnectShare()
            } catch {
                _ = try? await manager.disconnectShare()
                throw error
            }
        } onCancel: {
            flag.cancel()
        }
    }
}

// MARK: - 업로드 대기열

extension Notification.Name {
    /// NAS 업로드를 마치고 '업로드 후 폰에서 삭제' 설정으로 원본을 지우기 직전에 보낸다. object: 지울 파일 URL.
    /// 파일 탭은 이걸 받고 그 파일을 가리키던 화면 상태(이름 바꾸기·공유 등)를 비운다.
    static let nasUploadWillRemoveLocalFile = Notification.Name("nasUploadWillRemoveLocalFile")
}

struct NASUploadJob: Equatable {
    let fileURL: URL
    /// 다운로드 완료 뒤 자동으로 들어온 것인지(완료 안내를 띄울지 정할 때 쓴다).
    let automatic: Bool
}

/// NAS 업로드 대기열. 한 번에 한 파일만 올린다.
///
/// 받은 파일은 모두 앱 문서 폴더 한곳에 있으므로 같은 파일인지는 파일 이름으로 판단한다
/// (다운로드 완료 알림의 URL 과 파일 목록의 URL 이 /private 접두어 등으로 달라도 같은 파일로 본다).
@MainActor
final class NASUploadManager: ObservableObject {
    @Published private(set) var current: NASUploadJob?
    @Published private(set) var progress = 0.0
    @Published private(set) var pending: [NASUploadJob] = []
    /// 마지막 실패 내용. 설정 화면에 보여 준다. 다음 성공 때 지운다.
    @Published private(set) var lastFailure: String?

    var currentFileURL: URL? { current?.fileURL }

    private var worker: Task<Void, Never>?
    private weak var localFiles: LocalFilesStore?
    private weak var router: AppRouter?
    /// 앱이 살아 있는 동안 계속 듣는다(@StateObject 로 한 번만 만들어진다).
    private var downloadObserver: NSObjectProtocol?
    private var playerDismissObserver: NSObjectProtocol?
    /// 플레이어가 떠 있는 동안 업로드가 끝나 지우기를 미룬 파일들. 플레이어가 닫히면 지운다.
    private var deferredDeletes: [URL] = []
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    /// 백그라운드 시간이 끝나 멈췄을 때. 앱이 다시 활성화되면 이어서 올린다.
    private var pausedForBackground = false

    /// 뿌리 화면이 처음 나타날 때 붙인다: '업로드됨' 표시·삭제는 파일 목록 저장소로, 안내는 토스트로.
    func attach(localFiles: LocalFilesStore, router: AppRouter) {
        self.localFiles = localFiles
        self.router = router
        guard downloadObserver == nil else { return }
        downloadObserver = NotificationCenter.default.addObserver(
            forName: .downloadDidFinishFile,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let url = note.object as? URL else { return }
            Task { @MainActor in self?.handleFinishedDownload(url) }
        }
        playerDismissObserver = NotificationCenter.default.addObserver(
            forName: .playerDidDismiss,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.flushDeferredDeletes() }
        }
    }

    func isUploading(_ url: URL) -> Bool {
        current.map { Self.isSameFile($0.fileURL, url) } ?? false
    }

    func isQueued(_ url: URL) -> Bool {
        pending.contains { Self.isSameFile($0.fileURL, url) }
    }

    /// 대기열 끝에 넣는다. 이미 올리는 중이거나 기다리는 파일이면 무시한다.
    @discardableResult
    func enqueue(_ url: URL, automatic: Bool = false) -> Bool {
        guard !isUploading(url), !isQueued(url) else { return false }
        pending.append(NASUploadJob(fileURL: url, automatic: automatic))
        AppDiagnostics.shared.log("NAS", "대기열 추가 \(automatic ? "자동" : "수동") file=\(url.lastPathComponent) 대기=\(pending.count)")
        pump()
        return true
    }

    /// 지금 올리는 파일을 멈춘다. 대기 중인 파일은 이어서 올린다.
    func cancelCurrent() {
        guard let current else { return }
        AppDiagnostics.shared.log("NAS", "업로드 취소 요청 file=\(current.fileURL.lastPathComponent)")
        worker?.cancel()
    }

    /// 폰에서 지운 파일은 대기열에서 빼고, 올리는 중이었으면 멈춘다.
    func forget(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        // 대기열에 없으면 아무것도 바꾸지 않는다(밀어서 삭제 중에 쓸데없는 화면 갱신을 만들지 않는다).
        let matches: (NASUploadJob) -> Bool = { job in urls.contains { Self.isSameFile($0, job.fileURL) } }
        if pending.contains(where: matches) {
            pending.removeAll(where: matches)
        }
        if let current, urls.contains(where: { Self.isSameFile($0, current.fileURL) }) {
            worker?.cancel()
        }
    }

    func applicationDidBecomeActive() {
        guard pausedForBackground else { return }
        pausedForBackground = false
        AppDiagnostics.shared.log("NAS", "앱 활성화: 멈췄던 업로드 이어서 시작 대기=\(pending.count)")
        pump()
    }

    // MARK: 내부

    private static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.lastPathComponent == rhs.lastPathComponent
    }

    private func handleFinishedDownload(_ url: URL) {
        guard UserDefaults.standard.bool(forKey: NASConnection.autoUploadKey) else { return }
        guard NASConnection.isConfigured else {
            AppDiagnostics.shared.log("NAS", "자동 업로드 건너뜀: NAS 설정이 비어 있음 file=\(url.lastPathComponent)")
            router?.showToast("NAS 설정이 없어 자동 업로드를 건너뛰었습니다", duration: 4, symbol: "externaldrive.badge.exclamationmark", target: nil)
            return
        }
        enqueue(url, automatic: true)
    }

    private func pump() {
        guard worker == nil, !pausedForBackground else { return }
        guard !pending.isEmpty else {
            endBackgroundTask()
            return
        }
        let job = pending.removeFirst()
        current = job
        progress = 0
        beginBackgroundTaskIfNeeded()
        worker = Task { [weak self] in
            await self?.run(job)
        }
    }

    private func run(_ job: NASUploadJob) async {
        let name = job.fileURL.lastPathComponent
        let configuration = NASConfiguration.saved()
        let started = Date()
        AppDiagnostics.shared.log("NAS", "업로드 시작 \(configuration.kind.title) file=\(name)")
        do {
            try await NASTransfer.upload(fileURL: job.fileURL, configuration: configuration) { [weak self] fraction in
                Task { @MainActor in
                    guard let manager = self, manager.current == job else { return }
                    manager.progress = fraction
                }
            }
            let seconds = Int(Date().timeIntervalSince(started))
            AppDiagnostics.shared.log("NAS", "업로드 완료 file=\(name) \(seconds)초")
            handleSuccess(job)
        } catch {
            let cancelled = Task.isCancelled
                || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            if cancelled {
                AppDiagnostics.shared.log("NAS", "업로드 멈춤 file=\(name)\(pausedForBackground ? " (백그라운드 시간 만료)" : "")")
            } else {
                handleFailure(job, error: error)
            }
        }
        current = nil
        progress = 0
        worker = nil
        pump()
    }

    private func handleSuccess(_ job: NASUploadJob) {
        lastFailure = nil
        let local = localFiles?.files.first { Self.isSameFile($0, job.fileURL) } ?? job.fileURL
        localFiles?.markUploaded(local)
        let name = local.lastPathComponent
        // 서버가 성공을 확인한 뒤에만, 그리고 설정이 켜져 있을 때만 폰에서 지운다.
        if UserDefaults.standard.bool(forKey: NASConnection.deleteAfterUploadKey), PlayerPresence.isPresented {
            // 재생 중이거나 재생목록에 있을 수 있으니 플레이어가 닫힌 뒤에 지운다.
            if !deferredDeletes.contains(where: { Self.isSameFile($0, local) }) { deferredDeletes.append(local) }
            AppDiagnostics.shared.log("NAS", "업로드 후 삭제를 플레이어 닫힐 때까지 미룸 file=\(name)")
            if job.automatic {
                router?.showToast("NAS 업로드 완료: \(name)", duration: 3, symbol: "externaldrive.fill", target: .files)
            }
        } else if UserDefaults.standard.bool(forKey: NASConnection.deleteAfterUploadKey) {
            NotificationCenter.default.post(name: .nasUploadWillRemoveLocalFile, object: local)
            if let localFiles {
                withAnimation { localFiles.delete([local]) }
            } else {
                try? FileManager.default.removeItem(at: local)
            }
            AppDiagnostics.shared.log("NAS", "업로드 후 폰에서 삭제 file=\(name)")
            router?.showToast("NAS에 올리고 폰에서 지웠습니다: \(name)", duration: 3, symbol: "externaldrive.fill", target: nil)
        } else if job.automatic {
            router?.showToast("NAS 업로드 완료: \(name)", duration: 3, symbol: "externaldrive.fill", target: .files)
        }
    }

    private func flushDeferredDeletes() {
        guard !deferredDeletes.isEmpty else { return }
        let targets = deferredDeletes
        deferredDeletes.removeAll()
        for url in targets {
            NotificationCenter.default.post(name: .nasUploadWillRemoveLocalFile, object: url)
        }
        if let localFiles {
            withAnimation { localFiles.delete(targets) }
        } else {
            for url in targets { try? FileManager.default.removeItem(at: url) }
        }
        AppDiagnostics.shared.log("NAS", "미뤄 둔 업로드 후 삭제 \(targets.count)개 처리")
        router?.showToast("NAS에 올린 파일 \(targets.count)개를 폰에서 지웠습니다", duration: 3, symbol: "externaldrive.fill", target: nil)
    }

    private func handleFailure(_ job: NASUploadJob, error: Error) {
        let name = job.fileURL.lastPathComponent
        let message = error.localizedDescription
        lastFailure = "\(name): \(message)"
        AppDiagnostics.shared.log("NAS", "업로드 실패 file=\(name) error=\(message)")
        router?.showToast("NAS 업로드 실패 · \(message)", duration: 5, symbol: "exclamationmark.triangle.fill", target: .files)
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NASUpload") { [weak self] in
            Task { @MainActor in self?.expireBackgroundExecution() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    /// 백그라운드 시간이 끝나면 지금 파일을 대기열 맨 앞에 되돌려 두고 멈춘다. 앱이 다시 켜지면 처음부터 다시 올린다.
    private func expireBackgroundExecution() {
        if let current {
            pending.insert(current, at: 0)
            pausedForBackground = true
            worker?.cancel()
        }
        endBackgroundTask()
    }
}
