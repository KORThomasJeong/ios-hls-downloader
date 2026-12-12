import SwiftUI
import UIKit

/// 앱의 뿌리 화면: 하단 탭 3개(브라우저 / 다운로드 / 파일).
/// 여러 화면이 같이 쓰는 저장소는 여기서 한 번만 만들고 environmentObject 로 내려 준다.
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var router = AppRouter()
    @StateObject private var library = BrowserLibraryStore()
    @StateObject private var localFiles = LocalFilesStore()
    @StateObject private var tabManager = BrowserTabManager()
    @StateObject private var downloadQueue = DownloadQueueManager()
    @StateObject private var nasUploader = NASUploadManager()
    @StateObject private var appUpdateService = AppUpdateService()
    @AppStorage(AppearanceMode.storageKey) private var appearanceMode = AppearanceMode.system.rawValue
    @AppStorage("adBlockBuiltinEnabled") private var adBlockBuiltinEnabled = true
    @AppStorage("adBlockFullRules") private var adBlockFullRules = false
    /// 是否额外编译 WebKit 内容拦截器（挡图片/脚本）。默认关：真机上万条规则要编几十秒到十几分钟。
    @AppStorage("adBlockResourceRulesEnabled") private var adBlockResourceRulesEnabled = false
    @AppStorage("adRulesAutoUpdate") private var adRulesAutoUpdate = "never"
    @State private var didCheckAppUpdateThisLaunch = false
    @State private var showingAppUpdatePrompt = false

    private var currentAppearance: AppearanceMode {
        AppearanceMode(rawValue: appearanceMode) ?? .system
    }

    /// 다운로드 탭 아이콘의 숫자: 받는 중 + 기다리는 중.
    private var downloadBadgeCount: Int {
        downloadQueue.activeCount + downloadQueue.queuedCount
    }

    var body: some View {
        TabView(selection: $router.selectedTab) {
            BrowserScreen()
                .tabItem { Label("브라우저", systemImage: "safari") }
                .tag(AppTab.browser)
            DownloadsScreen()
                .tabItem { Label("다운로드", systemImage: "arrow.down.circle") }
                .badge(downloadBadgeCount)
                .tag(AppTab.downloads)
            FilesScreen()
                .tabItem { Label("파일", systemImage: "folder") }
                .tag(AppTab.files)
        }
        .environmentObject(router)
        .environmentObject(library)
        .environmentObject(localFiles)
        .environmentObject(tabManager)
        .environmentObject(downloadQueue)
        .environmentObject(nasUploader)
        .preferredColorScheme(currentAppearance.colorScheme)
        .overlay(alignment: .bottom) {
            if let toast = router.toast {
                downloadToastBanner(toast)
                    .padding(.horizontal, 14)
                    // 탭 막대(브라우저 탭은 그 위 도구 막대까지) 위에 띄운다.
                    .padding(.bottom, router.selectedTab == .browser ? 112 : 60)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            if PersonalBuild.upstreamServicesEnabled, showingAppUpdatePrompt, let latest = appUpdateService.latest {
                AppUpdatePromptCard(
                    version: latest.version,
                    build: latest.build,
                    releaseNotes: latest.releaseNotes,
                    publishedAt: appUpdateService.publishedAtText,
                    onUpdate: {
                        showingAppUpdatePrompt = false
                        appUpdateService.openOTA()
                    },
                    onLater: { showingAppUpdatePrompt = false }
                )
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showingAppUpdatePrompt)
        .onAppear {
            // 파일 목록은 다운로드 기록과 맞춰 정리해야 해서 같은 기록 저장소를 붙인다.
            localFiles.attach(library: library)
            localFiles.refresh()
            // NAS 업로드: '업로드됨' 표시·업로드 후 삭제는 파일 목록으로, 결과 안내는 토스트로 보낸다.
            nasUploader.attach(localFiles: localFiles, router: router)
            checkAdRulesAutoUpdate()
            configureAdRules()
            AppearanceMode.applyToAllWindows()
            downloadQueue.onCompleted = { url, sourceURL in
                library.recordDownload(fileURL: url, sourceURL: sourceURL)
                localFiles.refresh()
            }
            AppDiagnostics.shared.log("APP", "ContentView appeared")
            if PersonalBuild.upstreamServicesEnabled, !didCheckAppUpdateThisLaunch {
                didCheckAppUpdateThisLaunch = true
                Task {
                    await appUpdateService.checkForUpdates()
                    if appUpdateService.hasUpdate {
                        showingAppUpdatePrompt = true
                    }
                }
            }
        }
        .onChange(of: appearanceMode) { _ in AppearanceMode.applyToAllWindows() }
        .onChange(of: adBlockBuiltinEnabled) { _ in configureAdRules() }
        .onChange(of: adBlockFullRules) { _ in configureAdRules() }
        .onChange(of: adBlockResourceRulesEnabled) { _ in configureAdRules() }
        .onChange(of: scenePhase) { phase in
            AppDiagnostics.shared.log("APP", "scenePhase=\(String(describing: phase))")
            if phase == .active {
                downloadQueue.applicationDidBecomeActive()
                nasUploader.applicationDidBecomeActive()
            }
        }
    }

    private func configureAdRules() {
        AdRuleEngine.shared.configure(
            text: AdBlockStore.shared.mergedText,
            includeBuiltIn: adBlockBuiltinEnabled,
            full: adBlockFullRules,
            resourceRules: adBlockResourceRulesEnabled
        )
    }

    private func checkAdRulesAutoUpdate() {
        let interval: TimeInterval
        switch adRulesAutoUpdate {
        case "daily": interval = 24 * 60 * 60
        case "weekly": interval = 7 * 24 * 60 * 60
        default: return
        }
        AdBlockStore.shared.refreshIfNeeded(interval: interval)
    }

    private func openTabFromToast(_ tab: AppTab) {
        router.dismissToast()
        router.selectedTab = tab
    }

    /// 짧은 안내 막대: 「查看」은 안내가 가리키는 탭(다운로드 안내면 다운로드 탭)으로 옮겨 가고, ×는 닫는다.
    private func downloadToastBanner(_ toast: DownloadToastMessage) -> some View {
        HStack(spacing: 6) {
            Image(systemName: toast.symbol)
                .font(.system(size: 19))
                .foregroundStyle(.blue)
                .padding(.leading, 6)
            Text(toast.text)
                .font(.footnote)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let target = toast.target {
                Button {
                    openTabFromToast(target)
                } label: {
                    Text("查看")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button(action: { router.dismissToast() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 5)
        .padding(.trailing, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color(uiColor: .separator).opacity(0.25), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
    }
}
