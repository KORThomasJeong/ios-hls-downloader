import CryptoKit
import SwiftUI
import UIKit

/// 개인 빌드: 앱을 열 때 암호를 묻는다.
///
/// 암호 자체는 저장하지 않고 소금을 섞어 여러 번 해시한 값만 UserDefaults 에 둔다.
/// 키체인을 쓰지 않는 이유: 키체인 항목은 앱을 지워도 남아서, 암호를 잊으면
/// 다시 설치해도 못 여는 상태가 된다. 여기서는 앱을 지우면 암호도 함께 지워진다.
@MainActor
final class AppLockStore: ObservableObject {
    static let shared = AppLockStore()

    static let minimumLength = 4
    static let maximumLength = 8
    private static let hashKey = "appLock.hash"
    private static let saltKey = "appLock.salt"
    private static let failureKey = "appLock.failures"
    private static let blockedUntilKey = "appLock.blockedUntil"
    private static let freeAttempts = 5

    @Published private(set) var isLocked: Bool
    @Published private(set) var hasPasscode: Bool
    @Published private(set) var blockedUntil: Date?

    private let defaults = UserDefaults.standard

    private init() {
        let exists = defaults.data(forKey: Self.hashKey) != nil
        hasPasscode = exists
        // 암호가 아직 없으면 설정 화면부터 띄워야 하므로 잠긴 상태로 시작한다.
        isLocked = true
        let until = defaults.double(forKey: Self.blockedUntilKey)
        blockedUntil = until > 0 ? Date(timeIntervalSince1970: until) : nil
    }

    static func isValid(_ passcode: String) -> Bool {
        (minimumLength...maximumLength).contains(passcode.count) && passcode.allSatisfy(\.isNumber)
    }

    private static func digest(_ passcode: String, salt: Data) -> Data {
        var value = Data(SHA256.hash(data: salt + Data(passcode.utf8)))
        for _ in 0..<20_000 {
            value = Data(SHA256.hash(data: value + salt))
        }
        return value
    }

    func setPasscode(_ passcode: String) {
        guard Self.isValid(passcode) else { return }
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        let salt = Data(bytes)
        defaults.set(salt, forKey: Self.saltKey)
        defaults.set(Self.digest(passcode, salt: salt), forKey: Self.hashKey)
        hasPasscode = true
        clearFailures()
    }

    /// 암호가 맞는지만 본다(잠금 상태는 바꾸지 않는다). 틀리면 실패 횟수를 올린다.
    func verify(_ passcode: String) -> Bool {
        if let blockedUntil, blockedUntil > Date() { return false }
        guard let salt = defaults.data(forKey: Self.saltKey),
              let stored = defaults.data(forKey: Self.hashKey) else { return false }
        if Self.digest(passcode, salt: salt) == stored {
            clearFailures()
            return true
        }
        let failures = defaults.integer(forKey: Self.failureKey) + 1
        defaults.set(failures, forKey: Self.failureKey)
        if failures >= Self.freeAttempts {
            // 5번째부터 30초, 그 뒤로 틀릴 때마다 두 배(최대 1시간).
            let delay = min(3600.0, 30.0 * pow(2.0, Double(failures - Self.freeAttempts)))
            let until = Date().addingTimeInterval(delay)
            defaults.set(until.timeIntervalSince1970, forKey: Self.blockedUntilKey)
            blockedUntil = until
        }
        return false
    }

    func unlock(with passcode: String) -> Bool {
        guard verify(passcode) else { return false }
        isLocked = false
        return true
    }

    func finishSetup() { isLocked = false }

    func lock() {
        isLocked = true
    }

    private func clearFailures() {
        defaults.removeObject(forKey: Self.failureKey)
        defaults.removeObject(forKey: Self.blockedUntilKey)
        blockedUntil = nil
    }
}

/// 앱 전체를 감싸는 문.
///
/// 잠금 화면과 앱 전환 가림막은 별도 UIWindow(windowLevel = .alert + 1)에 띄운다.
/// 그래야 시트나 전체 화면 플레이어(fullScreenCover)가 떠 있어도 그 위까지 덮는다.
/// 잠금 창을 아직 붙이지 못했을 때(장면을 못 찾은 첫 순간)만 이 안에서 직접 잠금 화면을 그린다.
struct AppLockGate<Content: View>: View {
    @StateObject private var store = AppLockStore.shared
    @StateObject private var lockWindow = AppLockWindowController.shared
    @Environment(\.scenePhase) private var scenePhase
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        ZStack {
            content()
                // 잠긴 동안에는 아래 화면을 건드릴 수도, 읽을 수도 없게 한다.
                .allowsHitTesting(!store.isLocked)
                .accessibilityHidden(store.isLocked)
            if store.isLocked {
                if lockWindow.isInstalled {
                    // 잠금 창이 뜨기 직전 한 프레임에도 내용이 비치지 않게 밑에 한 겹 깐다.
                    Color(uiColor: .systemBackground).ignoresSafeArea().zIndex(1)
                } else {
                    AppLockScreen(store: store)
                        .transition(.opacity)
                        .zIndex(2)
                }
            }
        }
        .onAppear { syncLockWindow(phase: scenePhase) }
        .onChange(of: scenePhase) { phase in
            if phase == .background, store.hasPasscode { store.lock() }
            syncLockWindow(phase: phase)
        }
        .onChange(of: store.isLocked) { _ in syncLockWindow(phase: scenePhase) }
    }

    private func syncLockWindow(phase: ScenePhase) {
        lockWindow.update(isLocked: store.isLocked, isSceneActive: phase == .active)
    }
}

/// 잠금 화면 전용 창. 장면(UIWindowScene)에 붙어 모든 창 위(.alert + 1)에 뜬다.
/// 잠겼거나 앱이 활성 상태가 아닐 때만 보이고, 그 밖에는 숨겨서 아래 화면 터치를 막지 않는다.
@MainActor
final class AppLockWindowController: ObservableObject {
    static let shared = AppLockWindowController()

    @Published private(set) var isSceneActive = true
    @Published private(set) var isInstalled = false
    private var window: UIWindow?

    private init() {}

    func update(isLocked: Bool, isSceneActive active: Bool) {
        if isSceneActive != active { isSceneActive = active }
        guard let window = installWindowIfNeeded() else { return }
        let style = AppearanceMode.current.interfaceStyle
        if window.overrideUserInterfaceStyle != style { window.overrideUserInterfaceStyle = style }
        if isLocked || !active {
            if window.isHidden { window.isHidden = false }
            // 암호 입력 칸에 키보드가 뜨려면 이 창이 키 창이어야 한다.
            if isLocked, !window.isKeyWindow { window.makeKey() }
        } else if !window.isHidden {
            window.isHidden = true
            // 키 창을 원래 앱 창으로 돌려준다.
            let mainWindow = window.windowScene?.windows.first(where: { candidate in
                candidate !== window && !candidate.isHidden && candidate.windowLevel == .normal
            })
            mainWindow?.makeKey()
        }
    }

    private func installWindowIfNeeded() -> UIWindow? {
        if let window, window.windowScene != nil { return window }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return nil
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level.alert + 1
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = AppearanceMode.current.interfaceStyle
        let host = UIHostingController(rootView: AppLockOverlay(store: AppLockStore.shared, controller: self))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = true
        self.window = window
        if !isInstalled { isInstalled = true }
        return window
    }
}

/// 잠금 창의 내용: 잠겼으면 암호 화면, 앱이 비활성이면 가림막.
private struct AppLockOverlay: View {
    @ObservedObject var store: AppLockStore
    @ObservedObject var controller: AppLockWindowController

    var body: some View {
        ZStack {
            if store.isLocked {
                AppLockScreen(store: store)
                    .transition(.opacity)
            } else if !controller.isSceneActive {
                // 앱 전환 화면에 내용이 비치지 않게 가린다.
                PrivacyCover()
            }
        }
    }
}

private struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.secondary)
        }
        .ignoresSafeArea()
    }
}

private struct PasscodeField: View {
    let title: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        SecureField(title, text: $text)
            .keyboardType(.numberPad)
            .textContentType(.oneTimeCode)
            .multilineTextAlignment(.center)
            .font(.title2.monospacedDigit())
            .padding(.vertical, 12)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .focused(focused)
            .onChange(of: text) { value in
                let digits = String(value.filter(\.isNumber).prefix(AppLockStore.maximumLength))
                if digits != value { text = digits }
            }
    }
}

private struct AppLockScreen: View {
    @ObservedObject var store: AppLockStore
    @State private var passcode = ""
    @State private var confirmation = ""
    @State private var message: String?
    @State private var now = Date()
    @FocusState private var focused: Bool
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var remainingSeconds: Int {
        guard let until = store.blockedUntil else { return 0 }
        return max(0, Int(until.timeIntervalSince(now).rounded(.up)))
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(.blue)
                Text(store.hasPasscode ? "암호를 입력하세요" : "앱 암호 만들기")
                    .font(.title3.weight(.semibold))
                if !store.hasPasscode {
                    Text("숫자 4~8자리. 앱을 열 때마다 입력합니다.\n잊으면 앱을 지우고 다시 설치해야 하며, 받은 파일도 함께 지워집니다.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                PasscodeField(title: "암호", text: $passcode, focused: $focused)
                if !store.hasPasscode {
                    PasscodeField(title: "암호 다시 입력", text: $confirmation, focused: $focused)
                }
                if remainingSeconds > 0 {
                    Text("여러 번 틀렸습니다. \(remainingSeconds)초 뒤에 다시 시도하세요.")
                        .font(.footnote).foregroundStyle(.red)
                } else if let message {
                    Text(message).font(.footnote).foregroundStyle(.red)
                }
                Button(action: submit) {
                    Text(store.hasPasscode ? "열기" : "암호 저장").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(remainingSeconds > 0 || !AppLockStore.isValid(passcode))
            }
            .padding(.horizontal, 36)
            .frame(maxWidth: 420)
        }
        .onAppear { focused = true }
        .onReceive(timer) { now = $0 }
    }

    private func submit() {
        if store.hasPasscode {
            if store.unlock(with: passcode) {
                message = nil
            } else {
                message = "암호가 맞지 않습니다."
            }
            passcode = ""
            return
        }
        guard passcode == confirmation else {
            message = "두 암호가 서로 다릅니다."
            confirmation = ""
            return
        }
        store.setPasscode(passcode)
        store.finishSetup()
        passcode = ""
        confirmation = ""
        message = nil
    }
}

/// 설정 › 보안: 암호 바꾸기.
struct AppLockSettingsView: View {
    @ObservedObject private var store = AppLockStore.shared
    @State private var current = ""
    @State private var replacement = ""
    @State private var confirmation = ""
    @State private var message: String?
    @State private var succeeded = false
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                PasscodeField(title: "현재 암호", text: $current, focused: $focused)
                PasscodeField(title: "새 암호 (숫자 4~8자리)", text: $replacement, focused: $focused)
                PasscodeField(title: "새 암호 다시 입력", text: $confirmation, focused: $focused)
            } footer: {
                if let message {
                    Text(message).foregroundStyle(succeeded ? Color.green : Color.red)
                } else {
                    Text("앱을 열 때와 다른 앱에 다녀온 뒤에 암호를 묻습니다. 암호를 잊으면 앱을 지우고 다시 설치해야 합니다.")
                }
            }
            Section {
                Button("암호 바꾸기", action: change)
                    .disabled(!AppLockStore.isValid(current) || !AppLockStore.isValid(replacement))
                Button("지금 잠그기") { store.lock() }
            }
        }
        .navigationTitle("앱 잠금")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func change() {
        succeeded = false
        guard replacement == confirmation else {
            message = "새 암호 두 개가 서로 다릅니다."
            return
        }
        guard store.verify(current) else {
            message = "현재 암호가 맞지 않습니다."
            current = ""
            return
        }
        store.setPasscode(replacement)
        current = ""
        replacement = ""
        confirmation = ""
        succeeded = true
        message = "암호를 바꿨습니다."
    }
}
