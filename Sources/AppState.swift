import SwiftUI
import UIKit

/// 하단 탭 3개: 브라우저 / 다운로드 / 파일. 설정은 파일 탭 오른쪽 위 톱니바퀴에서 연다.
enum AppTab: Hashable {
    case browser
    case downloads
    case files
}

/// 下载入队后的轻提示内容；身份用它来判断「这条提示是否已经被新提示替换」。
struct DownloadToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    /// 앞에 붙는 SF Symbol. 기본은 다운로드 아이콘.
    var symbol: String = "arrow.down.circle.fill"
    /// 「查看」을 누르면 옮겨 갈 탭. nil 이면 「查看」 버튼을 숨긴다.
    var target: AppTab? = .downloads
}

/// 화면 사이에서 같이 쓰는 상태: 지금 선택된 탭과 짧은 안내(토스트).
/// 다운로드를 시작했다고 해서 탭을 바꾸지 않는다. 탭 이동은 사용자가 누른 경우에만 한다.
@MainActor
final class AppRouter: ObservableObject {
    @Published var selectedTab: AppTab = .browser
    @Published private(set) var toast: DownloadToastMessage?

    /// symbol·target 을 주지 않으면 다운로드 안내(다운로드 아이콘, 「查看」 → 다운로드 탭)로 보인다.
    func showToast(
        _ text: String,
        duration: TimeInterval = 2.5,
        symbol: String = "arrow.down.circle.fill",
        target: AppTab? = .downloads
    ) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            toast = DownloadToastMessage(text: text, symbol: symbol, target: target)
        }
        let token = toast?.id
        // 정해진 시간이 지나면 사라진다. 그사이 새 안내가 오면 새 것을 존중한다.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard let self, self.toast?.id == token else { return }
            self.dismissToast()
        }
    }

    func dismissToast() {
        withAnimation(.easeOut(duration: 0.2)) { toast = nil }
    }
}

/// 앱 문서 폴더에 받은 파일 목록. 다운로드·파일 탭과 브라우저 메뉴가 같은 목록을 본다.
///
/// 삭제·이름 바꾸기는 여기서 한 번에 처리한다: 디스크에서 지우고, 새 목록을 한 번만 계산하고,
/// 다운로드 기록과 '업로드됨' 표시도 각각 한 번만(바뀐 경우에만) 갱신한다.
/// 예전에는 지울 때마다 상태가 여러 번 바뀌어 밀어서 삭제 애니메이션 도중 목록이 흔들렸다.
@MainActor
final class LocalFilesStore: ObservableObject {
    @Published private(set) var files: [URL] = []
    /// 업로드를 마친 파일(절대 URL 문자열). 예전 @AppStorage("uploadedFileURLs.v1")와 같은 키·형식을 쓴다.
    @Published private(set) var uploadedFileURLs: Set<String>

    static let uploadedKey = "uploadedFileURLs.v1"
    /// 다운로드 기록 저장소. 뿌리 화면이 처음 나타날 때 붙인다.
    private var library: BrowserLibraryStore?

    init() {
        let raw = UserDefaults.standard.string(forKey: Self.uploadedKey) ?? ""
        uploadedFileURLs = Set(raw.split(separator: "\n").map(String.init))
    }

    func attach(library: BrowserLibraryStore) {
        self.library = library
    }

    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func refresh() {
        apply(scan())
    }

    /// 여러 파일을 한 번에 지운다. 목록·기록·업로드 표시는 끝에 한 번씩만 바뀐다.
    func delete(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
        AppDiagnostics.shared.log("FILES", "파일 \(urls.count)개 삭제")
        apply(scan())
    }

    func isUploaded(_ url: URL) -> Bool {
        uploadedFileURLs.contains(url.absoluteString)
    }

    func markUploaded(_ url: URL) {
        var values = uploadedFileURLs
        values.insert(url.absoluteString)
        setUploaded(values)
    }

    /// 이름을 바꾼다. 실패하면 사용자에게 보여 줄 문구를 돌려준다.
    func rename(_ source: URL, to stem: String) -> String? {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "文件名不能为空。") }
        let safeStem = trimmed.replacingOccurrences(of: "/", with: "_")
        let destination = source.deletingLastPathComponent()
            .appendingPathComponent(safeStem)
            .appendingPathExtension(source.pathExtension)
        guard destination != source else { return nil }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            return String(localized: "同名文件已存在，请换一个名称。")
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            return String(localized: "重命名失败：\(error.localizedDescription)")
        }
        if uploadedFileURLs.contains(source.absoluteString) {
            var values = uploadedFileURLs
            values.remove(source.absoluteString)
            values.insert(destination.absoluteString)
            setUploaded(values)
        }
        if let library, let entry = library.history.first(where: { $0.fileURL == source.absoluteString }) {
            library.removeHistory(entry.id)
            library.recordDownload(fileURL: destination, sourceURL: entry.sourceURL.flatMap { URL(string: $0) })
        }
        apply(scan())
        return nil
    }

    private func scan() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: Self.documentsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.filter { !$0.hasDirectoryPath && $0.pathExtension.lowercased() != "log" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
    }

    private func apply(_ newFiles: [URL]) {
        if newFiles != files { files = newFiles }
        let existing = Set(newFiles.map(\.absoluteString))
        library?.reconcileDownloadHistory(existingFileURLs: existing)
        let uploaded = uploadedFileURLs.intersection(existing)
        if uploaded != uploadedFileURLs { setUploaded(uploaded) }
    }

    private func setUploaded(_ values: Set<String>) {
        guard values != uploadedFileURLs else { return }
        uploadedFileURLs = values
        UserDefaults.standard.set(values.sorted().joined(separator: "\n"), forKey: Self.uploadedKey)
    }
}

/// 화면 모드: 시스템 / 라이트 / 다크.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "appearanceMode"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "시스템"
        case .light: return "라이트"
        case .dark: return "다크"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }

    static var current: AppearanceMode {
        AppearanceMode(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .system
    }

    /// 잠금 창·시트까지 같은 모드가 되도록 장면에 붙은 모든 창에 직접 건다.
    /// (.preferredColorScheme(nil)만으로는 다크 → 시스템으로 돌아올 때 원래대로 안 돌아오는 경우가 있다.)
    @MainActor
    static func applyToAllWindows() {
        let style = current.interfaceStyle
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.overrideUserInterfaceStyle != style {
                window.overrideUserInterfaceStyle = style
            }
        }
    }
}

extension Notification.Name {
    /// 플레이어가 화면에 올라올 때 보낸다. 브라우저는 이걸 받고 웹 페이지의 소리·영상을 멈춘다.
    static let playerDidPresent = Notification.Name("playerDidPresent")
    /// 플레이어가 닫힐 때 보낸다. NAS 「업로드 후 삭제」가 미뤄 둔 파일을 이때 지운다.
    static let playerDidDismiss = Notification.Name("playerDidDismiss")
}

/// 지금 플레이어가 떠 있는지. 재생 중(또는 재생목록에 있는) 파일을 지우지 않기 위해 쓴다.
@MainActor
enum PlayerPresence {
    static private(set) var isPresented = false
    static func set(_ presented: Bool) {
        guard isPresented != presented else { return }
        isPresented = presented
        NotificationCenter.default.post(name: presented ? .playerDidPresent : .playerDidDismiss, object: nil)
    }
}
