import SwiftUI
import AVKit
import AVFoundation
import WebKit
import UIKit

private struct BrowserShortcut: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var icon: String
    var url: String
    var isTVBox: Bool

    static let defaults: [BrowserShortcut] = [
        BrowserShortcut(title: "TVBox", icon: "play.tv", url: "", isTVBox: true),
        BrowserShortcut(title: String(localized: "百度"), icon: "magnifyingglass", url: "https://www.baidu.com", isTVBox: false),
        BrowserShortcut(title: String(localized: "必应"), icon: "sparkle.magnifyingglass", url: "https://www.bing.com", isTVBox: false),
        BrowserShortcut(title: "GitHub", icon: "chevron.left.forwardslash.chevron.right", url: "https://github.com", isTVBox: false),
        BrowserShortcut(title: "YouTube", icon: "play.rectangle", url: "https://www.youtube.com", isTVBox: false)
    ]
}

private struct BrowserShortcutEditor: View {
    @Environment(\.dismiss) private var dismiss
    let shortcut: BrowserShortcut
    let onSave: (BrowserShortcut) -> Void
    let onDelete: (UUID) -> Void
    let suggestions: [BrowserShortcut]
    @State private var title: String
    @State private var url: String
    @State private var icon: String
    @State private var shortcutType: String

    init(shortcut: BrowserShortcut, suggestions: [BrowserShortcut] = [], onSave: @escaping (BrowserShortcut) -> Void, onDelete: @escaping (UUID) -> Void) {
        self.shortcut = shortcut
        self.onSave = onSave
        self.onDelete = onDelete
        self.suggestions = suggestions
        _title = State(initialValue: shortcut.title)
        _url = State(initialValue: shortcut.url)
        _icon = State(initialValue: shortcut.icon)
        let initialType = shortcut.isTVBox ? "tvbox" : (shortcut.url.hasPrefix("app://") ? String(shortcut.url.dropFirst(6)) : "web")
        _shortcutType = State(initialValue: initialType)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称", text: $title)
                if !suggestions.isEmpty {
                    Section("从现有页面或收藏添加") {
                        Menu("选择已有页面 / 收藏") {
                            ForEach(suggestions) { suggestion in
                                Button(suggestion.title) {
                                    title = suggestion.title
                                    url = suggestion.url
                                    icon = suggestion.icon
                                    shortcutType = suggestion.isTVBox ? "tvbox" : (suggestion.url.hasPrefix("app://") ? String(suggestion.url.dropFirst(6)) : "web")
                                }
                            }
                        }
                    }
                }
                Picker("入口类型", selection: $shortcutType) {
                    Text("网页").tag("web")
                    Text("TVBox").tag("tvbox")
                    Text("下载管理").tag("downloads")
                    Text("已下载文件").tag("files")
                    Text("书签").tag("bookmarks")
                }
                if shortcutType == "web" {
                    TextField("网址", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("SF Symbols 图标名称", text: $icon)
                        .textInputAutocapitalization(.never)
                    Text("例如 globe、play.rectangle、star、house.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("编辑快捷入口")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normalized = raw.contains("://") ? raw : "https://" + raw
                        let validURL = shortcutType != "web" || (URL(string: normalized).map {
                            ["https", "http"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil
                        } ?? false)
                        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, validURL else { return }
                        var updated = shortcut
                        updated.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let specialIcons = ["downloads": "arrow.down.circle", "files": "folder", "bookmarks": "bookmark"]
                        updated.icon = shortcutType == "tvbox" ? "play.tv" : (shortcutType == "web" ? (icon.isEmpty ? "globe" : icon) : (specialIcons[shortcutType] ?? "square.grid.2x2"))
                        updated.url = shortcutType == "tvbox" ? "" : (shortcutType == "web" ? normalized : "app://\(shortcutType)")
                        updated.isTVBox = shortcutType == "tvbox"
                        onSave(updated)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (shortcutType == "web" && url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("删除此入口", role: .destructive) {
                        onDelete(shortcut.id)
                        dismiss()
                    }
                }
            }
        }
    }
}

/// 브라우저 탭 안에서 밀어 넣는 화면들. 메뉴·기록·책갈피·찾은 동영상 목록은 아래에서 올라오는 시트가 아니라 전체 화면으로 연다.
enum BrowserRoute: Hashable {
    case menu
    case candidates
    case history
    case bookmarks
    case tvbox
    case settings
    case diagnostics
}

/// 브라우저 탭.
struct BrowserScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var library: BrowserLibraryStore
    @EnvironmentObject private var tabManager: BrowserTabManager
    @EnvironmentObject private var downloadQueue: DownloadQueueManager
    @EnvironmentObject private var localFiles: LocalFilesStore
    @StateObject private var downloader = HLSDownloadManager()
    @FocusState private var addressBarFocused: Bool
    @State private var refreshSpin = false
    @State private var addressCopyFeedback: String?
    private var browserController: BrowserController { tabManager.activeController }
    @State private var browserPath: [BrowserRoute] = []
    /// 转下载待确认：主文档是文件时先弹改名框，点「下载」才入队。
    @State private var pendingFileDownload: BrowserFileDownload?
    @State private var fileDownloadName = ""
    /// 预填的名字是不是因为重名被自动改过，决定确认框里那行说明怎么写。
    @State private var fileDownloadRenamed = false
    @State private var showingTabOverview = false
    @State private var tabPreviews: [UUID: UIImage] = [:]
    // 桌面版 / 去 m. 前缀改成按标签页保存（BrowserTab），不再读全局 @AppStorage。
    @AppStorage("browserZoomLevel") private var browserZoomLevel = 1.0
    @AppStorage("hlsSniffingEnabled") private var hlsSniffingEnabled = true
    @AppStorage("hlsDownloadStripMarkedAds") private var hlsDownloadStripMarkedAds = true
    @AppStorage("videoSniffingEnabled") private var videoSniffingEnabled = true
    @AppStorage("adRedirectBlockingEnabled") private var adRedirectBlockingEnabled = false
    @AppStorage("popupBlockingEnabled") private var popupBlockingEnabled = false
    @AppStorage("defaultSearchEngine") private var defaultSearchEngine = "bing"
    @AppStorage("browserHomePage") private var browserHomePage = "start"
    @AppStorage("browserCustomHomeURL") private var browserCustomHomeURL = ""
    @AppStorage("browserMenuDownloadOrder") private var browserMenuDownloadOrder = "downloads,files,sniff"
    @AppStorage("browserMenuBrowseOrder") private var browserMenuBrowseOrder = "history,bookmarks,share,refresh,copy"
    /// 켜면 다운로드를 누를 때마다 화질을 고른다. 끄면(기본) 가장 높은 화질로 바로 시작한다.
    @AppStorage("askQualityEachTime") private var askQualityEachTime = false
    @State private var menuEditMode: EditMode = .inactive
    /// 新标签打开时的动作：链接新窗口=由内到外放大（Edge 式），+ 号=从底部升起（Safari/Edge 式），普通切标签=淡入。
    @State private var tabTransitionStyle: TabTransitionStyle = .fade
    @AppStorage("browserHomeShortcuts") private var browserHomeShortcutsData = ""
    @State private var isEditingHomeShortcuts = false
    @State private var editingHomeShortcut: BrowserShortcut?

    // Browser
    @State private var browserAddress = ""
    @State private var candidates: [URL] = []
    @State private var candidateCookies: [String: [HTTPCookie]] = [:]
    @State private var candidateMetadata: [String: String] = [:]
    @State private var candidateSizes: [String: Int64] = [:]
    // 嗅探当下的页面标题与页面地址：下载时用它命名/当 Referer，
    // 避免用户换页后再下载，文件名被当前页标题覆盖。
    @State private var candidateTitles: [String: String] = [:]
    @State private var candidatePages: [String: URL] = [:]
    /// 방금 찾은 동영상을 내려받을지 묻는 안내에 올라 있는 후보.
    @State private var candidatePrompt: URL?
    /// 페이지 자체가 아니라 다른 사이트의 iframe(대개 광고)에서 잡힌 후보.
    @State private var embeddedCandidates: Set<String> = []
    /// 끝이 없는 라이브 재생목록. 이 앱은 받을 수 없으므로 안내에 올리지 않는다.
    @State private var liveCandidates: Set<String> = []

    // 화질 고르기('화질 매번 묻기'를 켰을 때만)
    @State private var pendingDownload: PendingHLSDownload?
    @State private var errorMessage: String?

    // Player
    @State private var playingURL: URL?
    @State private var playingHeaders: [String: String] = [:]
    @State private var playingTitle: String?
    @State private var playingSubtitle: String?
    @State private var playingPreloadedAsset: AVURLAsset?
    @State private var playingDownloadAction: (() -> Void)?

    var body: some View {
        NavigationStack(path: $browserPath) {
            browserContent
                .navigationBarHidden(true)
                .navigationDestination(for: BrowserRoute.self) { route in
                    destination(for: route)
                }
        }
        .onAppear {
            migrateBrowserMenuOrderIfNeeded()
            browserAddress = tabManager.activeTab.url
            // 先把上次的缩略图铺上，标签页里不会是一排空白；点进去照旧重新加载。
            tabPreviews = TabPreviewStore.loadAll(for: tabManager.tabs.map(\.id))
            TabPreviewStore.prune(keeping: Set(tabManager.tabs.map(\.id)))
        }
        .onChange(of: tabManager.activeTabID) { _ in
            browserAddress = tabManager.activeTab.url
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                // 切后台先存一份缩略图：下次冷启动时标签页里还能看到上次的画面。
                captureTabPreviews()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerDidPresent)) { _ in
            pauseWebMedia()
        }
        .overlay(alignment: .top) {
            if let addressCopyFeedback {
                Text(addressCopyFeedback)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
            }
        }
        .alert("操作未完成", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("复制错误信息") {
                UIPasteboard.general.string = errorMessage ?? ""
                errorMessage = nil
            }
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("下载文件", isPresented: Binding(
            get: { pendingFileDownload != nil },
            set: { if !$0 { pendingFileDownload = nil } }
        )) {
            TextField("文件名", text: $fileDownloadName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("下载") { confirmPendingFileDownload() }
            Button("取消", role: .cancel) { pendingFileDownload = nil }
        } message: {
            if let request = pendingFileDownload {
                Text(fileDownloadRenamed
                     ? String(localized: "已有同名文件，名字里自动加了序号。来自 \(request.host)。")
                     : String(localized: "来自 \(request.host)，可以改个名字再下载。"))
            }
        }
        .sheet(item: $pendingDownload) { pending in
            HLSVariantPickerSheet(
                pending: pending,
                onStart: { url in
                    pendingDownload = nil
                    startDownload(url, cookies: pending.cookies, referer: pending.referer, titleSource: pending.url)
                },
                onClose: { pendingDownload = nil }
            )
        }
        .sheet(item: $editingHomeShortcut) { shortcut in
            BrowserShortcutEditor(shortcut: shortcut, suggestions: shortcutSuggestions) { updated in
                var items = homeShortcuts
                if let index = items.firstIndex(where: { $0.id == updated.id }) {
                    items[index] = updated
                } else {
                    items.append(updated)
                }
                saveHomeShortcuts(items)
            } onDelete: { id in
                saveHomeShortcuts(homeShortcuts.filter { $0.id != id })
            }
        }
        .fullScreenCover(isPresented: $showingTabOverview) {
            tabOverviewPage
        }
        .fullScreenCover(isPresented: Binding(
            get: { playingURL != nil },
            set: { if !$0 { closePlayer() } }
        )) {
            if let url = playingURL {
                HLSPlayerScreen(url: url, headers: playingHeaders, title: playingTitle, subtitle: playingSubtitle, preloadedAsset: playingPreloadedAsset, onDownload: playingDownloadAction, onClose: {
                    closePlayer()
                })
                    .background(.black)
            }
        }
    }

    private func closePlayer() {
        playingURL = nil
        playingHeaders = [:]
        playingTitle = nil
        playingSubtitle = nil
        playingPreloadedAsset = nil
        playingDownloadAction = nil
    }

    /// 앱 플레이어가 열리면 모든 탭의 웹 페이지 영상·소리를 멈춘다(겹쳐 들리지 않게, 메모리도 아끼게).
    private func pauseWebMedia() {
        for tab in tabManager.tabs {
            tab.controller.pauseAllMedia()
        }
    }

    /// 规则引擎是单例：这里只做只读引用，**不订阅**，进度变化才不会让整个浏览器视图树跟着重算。
    private var adRuleEngine: AdRuleEngine { AdRuleEngine.shared }

    @ViewBuilder
    private func destination(for route: BrowserRoute) -> some View {
        switch route {
        case .menu:
            browserMenuPage
        case .candidates:
            browserCandidatesPage
        case .history:
            browsingHistoryPage
        case .bookmarks:
            browserBookmarksPage
        case .tvbox:
            TVBoxSourceView(
                downloadQueue: downloadQueue,
                onOpenDownloads: { router.selectedTab = .downloads },
                onOpenFiles: { router.selectedTab = .files }
            )
        case .settings:
            SettingsScreen()
        case .diagnostics:
            DiagnosticsSettingsPage()
        }
    }

    /// 地址栏左侧图标：编辑中或没有页面时是搜索；有页面时按协议显示锁 / 不安全。
    private var addressBarLeadingSymbol: String {
        guard !addressBarFocused, let url = currentPageURL else { return "magnifyingglass" }
        return url.scheme?.lowercased() == "https" ? "lock.fill" : "lock.open"
    }

    private var addressBarLeadingTint: Color {
        guard !addressBarFocused, let url = currentPageURL else { return .secondary }
        return url.scheme?.lowercased() == "https" ? .secondary : .orange
    }

    private var browserContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: addressBarLeadingSymbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(addressBarLeadingTint)
                    .frame(width: 18)
                ZStack(alignment: .leading) {
                    TextField("搜索或输入网址", text: Binding(
                        get: { addressBarDisplayValue },
                        set: { browserAddress = $0 }
                    ))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($addressBarFocused)
                        .onChange(of: addressBarFocused) { focused in
                            // 进入编辑时也按同一套格式回填，避免出现 https://host/ 这种多余斜杠。
                            if focused, let url = currentPageURL {
                                browserAddress = Self.addressText(url.absoluteString)
                            }
                        }
                        .onSubmit {
                            // Submitting ends the edit session, so subsequent navigation
                            // callbacks may update the field again.
                            addressBarFocused = false
                            loadBrowserAddress()
                        }
                    // TextField 自己会吃掉长按（弹放大镜和选择菜单），未编辑时盖一层透明层接管：
                    // 轻点进入编辑，长按直接复制当前网页地址。
                    if !addressBarFocused {
                        Color.clear
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                browserAddress = currentPageURL?.absoluteString ?? browserAddress
                                addressBarFocused = true
                            }
                            .onLongPressGesture(minimumDuration: 0.55) {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                copyCurrentPageURL()
                            }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if browserController.isLoading {
                    Button {
                        tapFeedback()
                        browserController.stopLoading()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                } else {
                    Button {
                        tapFeedback()
                        refreshSpin.toggle()
                        browserController.reload()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { refreshSpin = false }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(refreshSpin ? 360 : 0))
                            .animation(refreshSpin ? .linear(duration: 0.55) : nil, value: refreshSpin)
                            .frame(width: 34, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .disabled(currentPageURL == nil)
                }
                Button {
                    tapFeedback()
                    toggleCurrentBookmark()
                } label: {
                    Image(systemName: currentPageIsBookmarked ? "bookmark.fill" : "bookmark")
                        .frame(width: 34, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .disabled(currentPageURL == nil)
            }
            .font(.system(size: 16))
            .padding(.horizontal, 14)
            .frame(height: 46)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
            .overlay(Capsule().stroke(Color(uiColor: .separator).opacity(0.2)))
            .padding(.horizontal, 14).padding(.vertical, 8)

            if browserController.showsNavigationProgress {
                ProgressView(value: browserController.estimatedProgress)
                    .progressViewStyle(.linear)
                    .tint(.blue)
                    .frame(height: 2)
                    .padding(.horizontal, 14)
                    .padding(.top, -5)
                    .padding(.bottom, 3)
            }

            ZStack {
                // 每次换标签换一个 identity，靠 transition 做「新标签打开」的动作；
                // 外层再包一层 ZStack，动画期间新旧两帧重叠在同一格里，不会挤动工具栏。
                ZStack {
                    BrowserView(
                    address: browserAddress,
                    controller: browserController,
                    onCapture: addCandidate,
                    onAddressChange: { value in
                        // Page navigation callbacks must never overwrite what the user is
                        // typing. While the address field is focused, only the tab state and
                        // visit history are updated; the field keeps the pending input.
                        if !addressBarFocused {
                            browserAddress = value
                        }
                        let title = browserController.webView?.title ?? URL(string: value)?.host ?? value
                        tabManager.update(tabManager.activeTabID, url: value, title: title)
                        if let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                            library.recordVisit(url: url, title: title)
                        }
                    },
                    onNewTab: { url in
                        openNewTabFromLink(url)
                    },
                    onFileDownload: { request in
                        // 主文档是 zip/ipa 时浏览器层已经取消导航，这里先弹确认框让用户改名，确认后才入队。
                        presentFileDownload(request)
                    },
                    isSniffingEnabled: hlsSniffingEnabled,
                    isVideoSniffingEnabled: videoSniffingEnabled,
                    isAdRedirectBlockingEnabled: adRedirectBlockingEnabled,
                    isPopupBlockingEnabled: popupBlockingEnabled,
                    adRuleEngine: adRuleEngine,
                    isDesktopMode: tabManager.activeTab.desktopMode,
                    stripMobilePrefix: tabManager.activeTab.stripMobilePrefix,
                    zoomLevel: browserZoomLevel
                )
                // 冷启动时网页是空的，先藏起来，等页面真正开始呈现再淡入。
                .opacity(browserController.isColdStarting ? 0 : 1)
                .animation(.easeOut(duration: 0.22), value: browserController.isColdStarting)

                if browserController.isColdStarting {
                    coldStartPlaceholder
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }

                if let failure = browserController.failure,
                   !browserController.isColdStarting,
                   !browserController.isShowingStartPage {
                    navigationFailureCard(failure)
                        .transition(.opacity)
                }

                if browserController.isShowingStartPage {
                    ScrollView {
                        VStack(spacing: 24) {
                            VStack(spacing: 8) {
                                Image(systemName: "safari").font(.system(size: 44, weight: .light)).foregroundStyle(.blue)
                                Text("轻装上网").font(.title3.weight(.semibold))
                                Text("搜索，或输入网址开始浏览").font(.caption).foregroundStyle(.secondary)
                            }
                            HStack {
                                Text("快捷入口").font(.headline)
                                Spacer()
                                Button(isEditingHomeShortcuts ? String(localized: "完成") : String(localized: "编辑")) {
                                    isEditingHomeShortcuts.toggle()
                                }.font(.subheadline.weight(.medium))
                            }
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), spacing: 20) {
                                ForEach(homeShortcuts) { shortcut in
                                    Button {
                                        if isEditingHomeShortcuts {
                                            editingHomeShortcut = shortcut
                                        } else if shortcut.isTVBox {
                                            browserPath.append(.tvbox)
                                        } else if shortcut.url == "app://downloads" {
                                            router.selectedTab = .downloads
                                        } else if shortcut.url == "app://files" {
                                            router.selectedTab = .files
                                        } else if shortcut.url == "app://bookmarks" {
                                            browserPath.append(.bookmarks)
                                        } else if let url = URL(string: shortcut.url) {
                                            browserAddress = url.absoluteString
                                            browserController.load(url)
                                        }
                                    } label: {
                                        VStack(spacing: 8) {
                                            Image(systemName: shortcut.icon)
                                                .font(.system(size: 21))
                                                .foregroundStyle(.primary)
                                                .frame(width: 54, height: 54)
                                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 17))
                                            Text(shortcut.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }.frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.plain)
                                    .onLongPressGesture { isEditingHomeShortcuts = true }
                                    .draggable(shortcut.id.uuidString)
                                    .dropDestination(for: String.self) { values, _ in
                                        guard isEditingHomeShortcuts, let raw = values.first,
                                              let sourceID = UUID(uuidString: raw) else { return false }
                                        moveHomeShortcut(sourceID, before: shortcut.id)
                                        return true
                                    }
                                }
                                ForEach(0..<max(0, 8 - homeShortcuts.count), id: \.self) { _ in
                                    Button {
                                        editingHomeShortcut = BrowserShortcut(title: "", icon: "globe", url: "", isTVBox: false)
                                    } label: {
                                        VStack(spacing: 8) {
                                            Image(systemName: "plus")
                                                .font(.system(size: 21))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 54, height: 54)
                                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 17))
                                            Text("添加").font(.caption).foregroundStyle(.secondary)
                                        }.frame(maxWidth: .infinity)
                                    }.buttonStyle(.plain)
                                }
                                if homeShortcuts.count >= 8 && isEditingHomeShortcuts {
                                    Button {
                                        editingHomeShortcut = BrowserShortcut(title: "", icon: "globe", url: "", isTVBox: false)
                                    } label: {
                                        VStack(spacing: 8) {
                                            Image(systemName: "plus")
                                                .font(.system(size: 21))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 54, height: 54)
                                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 17))
                                            Text("添加").font(.caption).foregroundStyle(.secondary)
                                        }.frame(maxWidth: .infinity)
                                    }.buttonStyle(.plain)
                                }
                            }
                            if isEditingHomeShortcuts {
                                Text("编辑模式：长按后拖动排序；点击入口修改或删除，也可从已有标签和收藏中添加。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 38)
                        .padding(.bottom, 28)
                    }
                    .background(Color(uiColor: .systemBackground))
                }
                }
                .id(tabManager.activeTabID.uuidString + browserController.webViewID.uuidString)
                .transition(tabTransition)
            }
            .animation(.easeInOut(duration: 0.22), value: browserController.isColdStarting)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(alignment: .top) {
                if let blocked = browserController.blockedNavigation {
                    blockedDomainBanner(blocked)
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }

            HStack(spacing: 0) {
                browserTool("chevron.left", disabled: !browserController.canGoBack) { browserController.goBack() }
                browserTool("chevron.right", disabled: !browserController.canGoForward) { browserController.goForward() }
                browserTool("house") { openHomePage() }
                Button {
                    tapFeedback()
                    captureTabPreviews()
                    showingTabOverview = true
                } label: {
                    ZStack {
                        Image(systemName: "square")
                            .font(.system(size: 19, weight: .medium))
                        if tabManager.tabs.count > 1 {
                            Text("\(tabManager.tabs.count)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.primary)
                                .minimumScaleFactor(0.7)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                Button {
                    tapFeedback()
                    browserPath.append(.menu)
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 19, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 48)
                        if !candidates.isEmpty {
                            Circle().fill(.blue).frame(width: 7, height: 7).offset(x: -12, y: 9)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
            }
            .padding(.horizontal, 8)
            .background(.ultraThinMaterial)
            .overlay(alignment: .top) {
                Rectangle().fill(Color(uiColor: .separator).opacity(0.2)).frame(height: 0.5)
            }
            // 찾은 동영상 안내는 아래 도구 막대 바로 위에 띄운다.
            .overlay(alignment: .top) {
                candidatePromptBanner
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
            }
            .onReceive(NotificationCenter.default.publisher(for: .browserVideoLongPress)) { note in
                promptForBestCandidate(pressed: note.object as? URL)
            }
        }
        .background(Color(uiColor: .systemBackground))
    }


    private var browserCandidatesPage: some View {
        List {
            if candidates.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "dot.radiowaves.left.and.right").font(.largeTitle).foregroundStyle(.secondary)
                    Text("暂未发现视频").font(.headline)
                    Text("播放网页中的视频后，识别到的资源会显示在这里。")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).padding(.vertical, 28)
            } else {
                ForEach(sortedCandidates, id: \.absoluteString) { url in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "film").foregroundStyle(.blue)
                            Text(url.lastPathComponent.isEmpty ? String(localized: "视频流") : url.lastPathComponent)
                                .font(.subheadline.weight(.semibold)).lineLimit(1)
                            Spacer()
                            if url.pathExtension.lowercased() == "m3u8" {
                                Button("下载") {
                                    AppDiagnostics.shared.log("UI", "点击解析 HLS 候选 url=\(AppDiagnostics.safeURL(url))")
                                    downloadCandidate(url)
                                }.buttonStyle(.borderedProminent).controlSize(.small)
                            }
                        }
                        Text(url.host ?? url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        Text(candidateMetadata[candidateKey(url)] ?? String(localized: "正在识别…"))
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button {
                                AppDiagnostics.shared.log("UI", "点击复制嗅探地址")
                                UIPasteboard.general.string = url.absoluteString
                            } label: {
                                Label("复制地址", systemImage: "doc.on.doc")
                            }.buttonStyle(.bordered).controlSize(.small)
                            Button {
                                let cookies = candidateCookies[candidateKey(url)] ?? []
                                AppDiagnostics.shared.log("PLAYER", "从嗅探列表直接播放 url=\(AppDiagnostics.safeURL(url))")
                                let metadata = candidateMetadata[candidateKey(url)] ?? ""
                                let isHLS = metadata.hasPrefix(String(localized: "主播放列表")) || metadata.hasPrefix(String(localized: "媒体播放列表"))
                                let isDirect = metadata.hasPrefix(String(localized: "普通视频直链"))
                                openPlayer(
                                    url,
                                    cookies: cookies,
                                    referrer: currentPageURL,
                                    downloadAction: (isHLS || isDirect) ? {
                                        if isHLS {
                                            downloadQueue.enqueueHLS(url, cookies: cookies, fileName: downloadTitle(for: url), stripMarkedAds: hlsDownloadStripMarkedAds, referer: downloadReferrer(for: url))
                                        } else {
                                            downloadQueue.enqueueDirect(url, cookies: cookies, referrer: downloadReferrer(for: url), fileName: downloadTitle(for: url))
                                        }
                                    } : nil
                                )
                            } label: { Label("播放", systemImage: "play.fill") }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                            if (candidateMetadata[candidateKey(url)] ?? "").hasPrefix(String(localized: "普通视频直链")) {
                                Button {
                                    AppDiagnostics.shared.log("UI", "点击下载普通视频 url=\(AppDiagnostics.safeURL(url))")
                                    startDirectVideoDownload(url, cookies: candidateCookies[candidateKey(url)] ?? [])
                                } label: { Label("下载", systemImage: "arrow.down.circle") }
                                    .buttonStyle(.bordered).controlSize(.small)
                            }
                        }.font(.caption)
                    }.padding(.vertical, 5)
                }
            }
        }
        .navigationTitle("视频嗅探")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空") {
                    candidates.removeAll()
                    embeddedCandidates.removeAll()
                    liveCandidates.removeAll()
                    candidatePrompt = nil
                    candidateCookies.removeAll()
                    candidateMetadata.removeAll()
                    candidateSizes.removeAll()
                    candidateTitles.removeAll()
                    candidatePages.removeAll()
                }.disabled(candidates.isEmpty)
            }
        }
    }

    /// 브라우저 ≡ 메뉴: 아래에서 올라오는 시트 대신 전체 화면으로 밀어 넣는다.
    private var browserMenuPage: some View {
        List {
            Section {
                ForEach(orderedMenuItems(browserMenuDownloadOrder, defaults: browserMenuDownloadDefaults), id: \.self) { item in
                    browserMenuRow(item)
                }
                .onMove { source, destination in
                    moveMenuItems(source, to: destination, raw: browserMenuDownloadOrder, defaults: browserMenuDownloadDefaults) {
                        browserMenuDownloadOrder = $0
                    }
                }
            } header: {
                Text("下载")
            }
            Section {
                ForEach(orderedMenuItems(browserMenuBrowseOrder, defaults: browserMenuBrowseDefaults), id: \.self) { item in
                    browserMenuRow(item)
                }
                .onMove { source, destination in
                    moveMenuItems(source, to: destination, raw: browserMenuBrowseOrder, defaults: browserMenuBrowseDefaults) {
                        browserMenuBrowseOrder = $0
                    }
                }
            } header: {
                Text("浏览")
            }
            Section {
                menuRow(String(localized: "运行状态与日志"), String(localized: "诊断日志 · 重建浏览器"), "stethoscope") {
                    browserPath.append(.diagnostics)
                }
                menuRow(String(localized: "设置"), String(localized: "下载、浏览、服务与关于"), "gearshape") {
                    browserPath.append(.settings)
                }
            } header: {
                Text("设置")
            }
        }
        .environment(\.editMode, $menuEditMode)
        .listStyle(.insetGrouped)
        .navigationTitle("浏览器菜单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(menuEditMode == .active ? String(localized: "完成排序") : String(localized: "开始排序")) {
                    menuEditMode = menuEditMode == .active ? .inactive : .active
                }
            }
        }
        .onDisappear { menuEditMode = .inactive }
    }

    private var browserMenuDownloadDefaults: [String] { ["downloads", "files", "sniff"] }
    private var browserMenuBrowseDefaults: [String] { ["history", "bookmarks", "share", "refresh", "copy"] }

    /// 메뉴를 닫고 브라우저 화면으로 돌아간다.
    private func closeMenu() {
        browserPath.removeAll()
    }

    @ViewBuilder
    private func browserMenuRow(_ item: String) -> some View {
        switch item {
        case "downloads":
            menuRow(String(localized: "下载管理"), String(localized: "解析与下载任务"), "arrow.down.circle.fill") {
                closeMenu()
                router.selectedTab = .downloads
            }
        case "files":
            menuRow(String(localized: "已下载文件"), String(localized: "\(localFiles.files.count) 个文件"), "folder") {
                closeMenu()
                router.selectedTab = .files
            }
        case "sniff":
            menuRow(String(localized: "视频嗅探"), candidates.isEmpty ? String(localized: "暂无候选地址") : String(localized: "\(candidates.count) 个候选地址"),"dot.radiowaves.left.and.right") {
                browserPath.append(.candidates)
            }
        case "history":
            menuRow(String(localized: "历史记录"), String(localized: "\(library.browsingHistory.count) 条记录"),"clock.arrow.circlepath") {
                browserPath.append(.history)
            }
        case "bookmarks":
            menuRow(String(localized: "书签"), String(localized: "已收藏 \(library.bookmarks.count) 个页面"),"bookmark") {
                browserPath.append(.bookmarks)
            }
        case "share":
            menuRow(String(localized: "分享网页"), String(localized: "复制当前页面地址"),"square.and.arrow.up") {
                if let url = currentPageURL { UIPasteboard.general.string = url.absoluteString }
                closeMenu()
            }
        case "refresh":
            menuRow(String(localized: "刷新网页"), String(localized: "重新加载当前页面"),"arrow.clockwise") {
                browserController.reload()
                closeMenu()
            }
        case "copy":
            menuRow(String(localized: "复制当前网址"), String(localized: "复制到剪贴板"),"doc.on.doc") {
                if let url = currentPageURL { UIPasteboard.general.string = url.absoluteString }
                closeMenu()
            }
        default:
            EmptyView()
        }
    }

    private func menuRow(_ title: String, _ subtitle: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            AppDiagnostics.shared.log("UI", "点击菜单：\(title)")
            action()
        } label: {
            SettingsRow(title: title, subtitle: subtitle, icon: icon)
                .contentShape(Rectangle())
                .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
    }

    /// 旧版本把菜单分成「浏览器 / 网页显示 / 页面操作」三组，升级后并成一组。
    private func migrateBrowserMenuOrderIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "browserMenuBrowseOrder") == nil else { return }
        let legacyKeys = ["browserMenuBrowserOrder", "browserMenuDisplayOrder", "browserMenuActionOrder"]
        let legacy = legacyKeys.compactMap { defaults.string(forKey: $0) }.joined(separator: ",")
        browserMenuBrowseOrder = legacy
        legacyKeys.forEach { defaults.removeObject(forKey: $0) }
    }

    private func orderedMenuItems(_ raw: String, defaults: [String]) -> [String] {
        let saved = raw.split(separator: ",").map(String.init)
        return saved.filter { defaults.contains($0) } + defaults.filter { !saved.contains($0) }
    }

    private func moveMenuItems(_ source: IndexSet, to destination: Int, raw: String, defaults: [String], save: (String) -> Void) {
        var items = orderedMenuItems(raw, defaults: defaults)
        items.move(fromOffsets: source, toOffset: destination)
        save(items.joined(separator: ","))
    }

    private var tabOverviewPage: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 14) {
                    ForEach(tabManager.tabs) { tab in
                        VStack(alignment: .leading, spacing: 9) {
                            ZStack(alignment: .topTrailing) {
                                if !tab.url.isEmpty, let preview = tabPreviews[tab.id] {
                                    Image(uiImage: preview)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 112)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                } else {
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                                        .frame(height: 112)
                                        .overlay {
                                            VStack(spacing: 7) {
                                                Image(systemName: "safari").font(.system(size: 28)).foregroundStyle(.secondary)
                                                Text(tab.url.isEmpty ? String(localized: "起始页") :(URL(string: tab.url)?.host ?? tab.url))
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }.padding(.horizontal, 8)
                                        }
                                }
                                Button {
                                    closeTab(tab.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.title3).symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .gray)
                                }.padding(7)
                            }
                            Text(tab.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(tab.url.isEmpty ? String(localized: "新标签页") : tab.url)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(9)
                        .background(tab.id == tabManager.activeTabID ? Color.blue.opacity(0.10) : Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(tab.id == tabManager.activeTabID ? Color.blue.opacity(0.5) : .clear, lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 16))
                        .onTapGesture {
                            switchTab(tab)
                            showingTabOverview = false
                        }
                        .contextMenu {
                            Button("关闭标签页", role: .destructive) { closeTab(tab.id) }
                            Button("关闭其他标签页") { tabManager.closeOthers(keeping: tab.id) }
                        }
                        .gesture(DragGesture(minimumDistance: 30).onEnded { value in
                            if abs(value.translation.width) > 80 { closeTab(tab.id) }
                        })
                    }
                    Button {
                        openBlankTab()
                    } label: {
                        VStack(spacing: 12) {
                            Image(systemName: "plus").font(.system(size: 28, weight: .medium))
                            Text("新建标签页").font(.subheadline.weight(.medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 158)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }.buttonStyle(.plain)
                }.padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("标签页（\(tabManager.tabs.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { showingTabOverview = false } } }
        }
    }

    private func captureTabPreviews() {
        for tab in tabManager.tabs {
            // 起始页 / 空白页抓下来就是一张纯白图，标签卡上很丑也很刺眼，直接跳过。
            if tab.url.isEmpty || tab.controller.isShowingStartPage {
                tabPreviews[tab.id] = nil
                continue
            }
            guard let webView = tab.controller.webView else { continue }
            webView.takeSnapshot(with: nil) { image, _ in
                // 切后台时快照可能拿到空图，别把上一张好的覆盖掉。
                guard let image, image.size.width > 1, image.size.height > 1 else { return }
                DispatchQueue.main.async {
                    tabPreviews[tab.id] = image
                    TabPreviewStore.save(image, for: tab.id)
                }
            }
        }
    }


    private var browsingHistoryPage: some View {
        Group {
            if library.browsingHistory.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 40)).foregroundStyle(.tertiary)
                    Text("暂无浏览记录").font(.headline)
                    Text("访问过的网页会自动保存在这里。").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(library.browsingHistory) { entry in
                        Button {
                            openLibraryPage(entry.url)
                            browserPath.removeAll()
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(entry.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(entry.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                Text(entry.visitedAt.formatted(date: .numeric, time: .shortened))
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }.padding(.vertical, 3)
                        }.buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) { library.removeBrowsingVisit(entry.id) } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }.listStyle(.insetGrouped)
            }
        }
        .navigationTitle("浏览历史")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", role: .destructive) { library.clearBrowsingHistory() }
                    .disabled(library.browsingHistory.isEmpty)
            }
        }
    }

    private var browserBookmarksPage: some View {
        Group {
            if library.bookmarks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bookmark").font(.system(size: 40)).foregroundStyle(.tertiary)
                    Text("还没有书签").font(.headline)
                    Text("浏览网页时点击地址栏旁的书签图标即可收藏。").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(library.bookmarks) { bookmark in
                        Button {
                            openLibraryPage(bookmark.url)
                            browserPath.removeAll()
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(bookmark.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(bookmark.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }.padding(.vertical, 4)
                        }.buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) { library.removeBookmark(bookmark.id) } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }.listStyle(.insetGrouped)
            }
        }
        .navigationTitle("书签")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func openLibraryPage(_ value: String) {
        guard let url = URL(string: value) else { return }
        browserAddress = url.absoluteString
        browserController.load(url)
    }

    private func tapFeedback() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// 网页在 App 里打不开时，让用户在 Safari 里再试一次。
    private func openCurrentPageInSafari() {
        guard let url = browserController.lastRequestedURL ?? currentPageURL else { return }
        UIApplication.shared.open(url)
    }

    private func navigationFailureCard(_ failure: BrowserNavigationFailure) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.icloud")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 5) {
                Text(failure.stage)
                    .font(.headline)
                Text("\(failure.elapsed) · 错误 \(failure.code)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let url = failure.url {
                    Text(url)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }

            HStack(spacing: 12) {
                Button {
                    tapFeedback()
                    browserController.retryLastFailure()
                } label: {
                    Text("重试")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 72)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    tapFeedback()
                    openCurrentPageInSafari()
                } label: {
                    Text("用 Safari 打开")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(22)
        .frame(maxWidth: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color(uiColor: .separator).opacity(0.3), lineWidth: 0.6)
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
    }

    private func browserTool(_ symbol: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            AppDiagnostics.shared.log("UI", "点击底部浏览器按钮：\(symbol)")
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
        }
        .foregroundStyle(disabled ? .tertiary : .primary)
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var homeShortcuts: [BrowserShortcut] {
        guard let data = browserHomeShortcutsData.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([BrowserShortcut].self, from: data),
              !decoded.isEmpty else { return BrowserShortcut.defaults }
        return decoded
    }

    private var shortcutSuggestions: [BrowserShortcut] {
        var values: [BrowserShortcut] = [
            BrowserShortcut(title: String(localized: "下载管理"), icon: "arrow.down.circle", url: "app://downloads", isTVBox: false),
            BrowserShortcut(title: String(localized: "已下载文件"), icon: "folder", url: "app://files", isTVBox: false),
            BrowserShortcut(title: String(localized: "书签"), icon: "bookmark", url: "app://bookmarks", isTVBox: false)
        ]
        values += tabManager.tabs.compactMap { tab -> BrowserShortcut? in
            guard let url = URL(string: tab.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
            return BrowserShortcut(title: tab.title.isEmpty ? (url.host ?? String(localized: "网页")) : tab.title, icon: "globe", url: url.absoluteString, isTVBox: false)
        }
        values += library.bookmarks.compactMap { bookmark in
            guard let url = URL(string: bookmark.url) else { return nil }
            return BrowserShortcut(title: bookmark.title, icon: "bookmark", url: url.absoluteString, isTVBox: false)
        }
        var seen = Set<String>()
        return values.filter { !$0.url.isEmpty && seen.insert($0.url).inserted }
    }

    private func moveHomeShortcut(_ sourceID: UUID, before targetID: UUID) {
        var items = homeShortcuts
        guard let source = items.firstIndex(where: { $0.id == sourceID }),
              let target = items.firstIndex(where: { $0.id == targetID }), source != target else { return }
        let moved = items.remove(at: source)
        let destination = items.firstIndex(where: { $0.id == targetID }) ?? items.count
        items.insert(moved, at: destination)
        saveHomeShortcuts(items)
    }

    private func saveHomeShortcuts(_ shortcuts: [BrowserShortcut]) {
        guard let data = try? JSONEncoder().encode(shortcuts),
              let value = String(data: data, encoding: .utf8) else { return }
        browserHomeShortcutsData = value
    }

    private enum TabTransitionStyle {
        case linkZoom
        case plusSlide
        case fade
    }

    private var tabTransition: AnyTransition {
        switch tabTransitionStyle {
        case .linkZoom:
            return .asymmetric(
                insertion: .scale(scale: 0.86, anchor: .center).combined(with: .opacity),
                removal: .scale(scale: 0.98).combined(with: .opacity)
            )
        case .plusSlide:
            return .asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .opacity
            )
        case .fade:
            return .opacity
        }
    }

    private func openNewTabFromLink(_ url: URL?) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tabTransitionStyle = .linkZoom
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            tabManager.addTab(url: url, fromLink: true)
            browserAddress = url?.absoluteString ?? ""
            showingTabOverview = false
        }
    }

    private func openBlankTab() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tabTransitionStyle = .plusSlide
        withAnimation(.spring(response: 0.36, dampingFraction: 0.9)) {
            tabManager.addTab()
            browserAddress = ""
            showingTabOverview = false
        }
    }

    private func switchTab(_ tab: BrowserTab) {
        tabTransitionStyle = .fade
        withAnimation(.easeInOut(duration: 0.18)) {
            tabManager.activate(tab.id)
            browserAddress = tab.url
        }
    }

    // MARK: - 转下载确认

    /// 主文档被判定成文件（zip / ipa 等）时先弹确认框：用户看了眼文件名才知道发生了什么，
    /// 也顺手能在入队前改名。
    private func presentFileDownload(_ request: BrowserFileDownload) {
        AppDiagnostics.shared.log(
            "DOWNLOAD",
            "转下载待确认：\(request.suggestedFileName) 来自 \(request.host) 空标签=\(request.isBlankTab)"
        )
        // 预填时就带上「(1)」：同名文件已经在时就该在这一步看出来，而不是等下载完去列表里数。
        let proposed = downloadQueue.proposedFileName(request.suggestedFileName)
        fileDownloadRenamed = proposed != request.suggestedFileName
        fileDownloadName = proposed
        pendingFileDownload = request
        // 关的是「触发下载的那个标签」，不是当前激活的标签：后台标签也可能加载到文件。
        // 放在下一轮执行：先让确认框稳定出现，再换掉底下的 WebView。
        if tabManager.tabs.count > 1,
           let downloadTab = tabManager.tabs.first(where: { $0.controller === request.controller }),
           shouldCloseDownloadTab(downloadTab, request: request) {
            let blankTabID = downloadTab.id
            DispatchQueue.main.async {
                guard tabManager.tabs.contains(where: { $0.id == blankTabID }) else { return }
                tabManager.close(blankTabID)
            }
        }
    }

    /// 只关「纯粹为这次下载开出来」的标签。
    /// 只看「没显示过内容」不够：网盘页常常先 commit 一个 HTML 再 JS 跳转到文件，
    /// 那种标签也算白开一张，但 hasPresentedContent 已经是 true 了。
    private func shouldCloseDownloadTab(_ tab: BrowserTab, request: BrowserFileDownload) -> Bool {
        if request.isBlankTab { return true }
        // 点链接新开、且之后没再翻过别的页面（有返回历史说明用户还在用它）
        return tab.openedAsLinkTarget && !tab.controller.canGoBack
    }

    private func confirmPendingFileDownload() {
        guard let request = pendingFileDownload else { return }
        let name = fileDownloadName.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingFileDownload = nil
        let item = downloadQueue.enqueueDirect(
            request.url,
            cookies: request.cookies,
            referrer: request.referrer,
            fileName: name.isEmpty ? nil : name
        )
        AppDiagnostics.shared.log("DOWNLOAD", "已转入下载队列：\(item.title) 来自 \(request.host)")
        router.showToast(String(localized: "已加入下载队列：\(item.title)"), duration: 4)
    }

    /// 广告规则拦掉一次导航时的提示：以前静默 cancel，页面看起来就是「点了没反应」。
    private func blockedDomainBanner(_ blocked: BrowserController.BlockedNavigation) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("已按广告规则拦截")
                    .font(.caption.weight(.semibold))
                Text(blocked.host)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Button {
                tapFeedback()
                browserController.allowBlockedNavigation()
            } label: {
                Text("放行")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Color.accentColor.opacity(0.16), in: Capsule())
            Button {
                tapFeedback()
                browserController.dismissBlockedNavigation()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(Color.primary.opacity(0.07), lineWidth: 1))
    }

    private func downloadTitle(for url: URL) -> String? {
        if let sniffed = candidateTitles[candidateKey(url)], !sniffed.isEmpty { return sniffed }
        return currentPageTitle
    }

    private func downloadReferrer(for url: URL) -> URL? {
        candidatePages[candidateKey(url)] ?? currentPageURL
    }

    private func candidateKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if (components.scheme == "https" && components.port == 443) ||
            (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? url.absoluteString
    }

    private func addCandidate(_ url: URL, cookies: [HTTPCookie], isDirectVideoResponse: Bool = false, frameURL: URL? = nil) {
        AppDiagnostics.shared.log("SNIFF", "候选进入列表回调 url=\(AppDiagnostics.safeURL(url)) direct=\(isDirectVideoResponse)")
        let key = candidateKey(url)
        candidateCookies[key] = cookies
        if let sniffTitle = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sniffTitle.isEmpty {
            candidateTitles[key] = sniffTitle
        }
        // iframe 플레이어가 요청한 재생목록은 그 프레임 주소가 Referer 여야 한다.
        if let page = frameURL ?? currentPageURL { candidatePages[key] = page }
        if let frameHost = frameURL?.host?.lowercased(), let pageHost = currentPageURL?.host?.lowercased(),
           frameHost != pageHost {
            embeddedCandidates.insert(key)
        } else {
            embeddedCandidates.remove(key)
        }
        guard !candidates.contains(where: { candidateKey($0) == key }) else { return }
        candidates.insert(url, at: 0)
        let ext = url.pathExtension.lowercased()
        let isDirectVideo = isDirectVideoResponse || ["mp4", "m4v", "mov", "webm", "mkv", "avi"].contains(ext)
        candidateMetadata[key] = isDirectVideo
            ? String(localized: "普通视频直链") + " · " + String(localized: "正在获取大小…")
            : String(localized: "正在识别播放列表…")
        if candidates.count > 20 {
            let removed = candidates.suffix(from: 20)
            for item in removed {
                let removedKey = candidateKey(item)
                candidateCookies.removeValue(forKey: removedKey)
                candidateMetadata.removeValue(forKey: removedKey)
                candidateSizes.removeValue(forKey: removedKey)
                candidateTitles.removeValue(forKey: removedKey)
                candidatePages.removeValue(forKey: removedKey)
            }
            candidates = Array(candidates.prefix(20))
        }

        guard !isDirectVideo else {
            Task {
                var request = URLRequest(url: url)
                request.httpMethod = "HEAD"
                request.timeoutInterval = 10
                if let page = candidatePages[key] ?? currentPageURL { request.setValue(page.absoluteString, forHTTPHeaderField: "Referer") }
                if let host = url.host?.lowercased() {
                    let matching = cookies.filter { cookie in
                        let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        return (host == domain || host.hasSuffix("." + domain)) && url.path.hasPrefix(cookie.path)
                    }
                    for (name, value) in HTTPCookie.requestHeaderFields(with: matching) {
                        request.setValue(value, forHTTPHeaderField: name)
                    }
                }
                var bytes: Int64 = -1
                do {
                    let (_, response) = try await URLSession.shared.data(for: request)
                    bytes = response.expectedContentLength
                    if let http = response as? HTTPURLResponse,
                       let raw = http.value(forHTTPHeaderField: "Content-Length"),
                       let value = Int64(raw), value > 0 { bytes = value }
                } catch {}
                await MainActor.run {
                    guard candidates.contains(where: { candidateKey($0) == key }) else { return }
                    // 미리보기·광고용 짧은 영상에는 안내를 띄우지 않는다.
                    if bytes > 20_000_000 { offerCandidatePrompt(url) }
                    if bytes > 0 {
                        candidateSizes[key] = bytes
                        let formatter = ByteCountFormatter()
                        formatter.countStyle = .file
                        candidateMetadata[key] = String(localized: "普通视频直链") + " · " + formatter.string(fromByteCount: bytes)
                    } else {
                        candidateMetadata[key] = String(localized: "普通视频直链") + " · " + String(localized: "大小未知")
                    }
                }
            }
            return
        }

        Task {
            do {
                let result = try await downloader.inspectPlaylist(url, cookies: cookies, referer: downloadReferrer(for: url))
                guard candidates.contains(where: { candidateKey($0) == key }) else { return }
                // 받을 수 있는 것만 안내한다. 화질 목록이면 첫 화질을 열어 끝이 있는지(라이브가 아닌지) 본다.
                var isLive = result.variants.isEmpty && result.segmentCount > 0 && !result.isEndList
                if let firstVariant = result.variants.first,
                   let media = try? await downloader.inspectPlaylist(firstVariant.url, cookies: cookies, referer: downloadReferrer(for: url)) {
                    isLive = media.segmentCount > 0 && !media.isEndList
                }
                guard candidates.contains(where: { candidateKey($0) == key }) else { return }
                if isLive {
                    liveCandidates.insert(key)
                    candidateMetadata[key] = "라이브 스트림 · 받을 수 없음"
                    if candidatePrompt == url { candidatePrompt = nil }
                    return
                }
                if !result.variants.isEmpty || result.segmentCount > 0 {
                    offerCandidatePrompt(url)
                }
                if !result.variants.isEmpty {
                    candidateMetadata[key] = String(localized: "主播放列表") + " · " + String(localized: "\(result.variants.count) 个清晰度")
                    for variant in result.variants {
                        let variantKey = candidateKey(variant.url)
                        let resolution = variant.resolution ?? String(localized: "分辨率未知")
                        let bitrate = variant.bandwidth > 0
                            ? String(format: "%.2f Mbps", Double(variant.bandwidth) / 1_000_000)
                            : String(localized: "码率未知")
                        candidateMetadata[variantKey] = "\(resolution) · \(bitrate)"
                    }
                } else if result.segmentCount > 0 {
                    if candidateMetadata[key] == nil || candidateMetadata[key] == String(localized: "正在识别播放列表…") {
                        candidateMetadata[key] = String(localized: "媒体播放列表") + " · " + String(localized: "\(result.segmentCount) 个分片")
                    }
                } else if candidateMetadata[key] == nil || candidateMetadata[key] == String(localized: "正在识别播放列表…") {
                    candidateMetadata[key] = String(localized: "播放列表已读取，未发现清晰度信息")
                }
            } catch {
                if candidates.contains(where: { candidateKey($0) == key }),
                   candidateMetadata[key] == nil || candidateMetadata[key] == String(localized: "正在识别播放列表…") {
                    candidateMetadata[key] = String(localized: "暂时无法读取播放列表")
                }
            }
        }
    }

    private func showCandidatePrompt(_ url: URL) {
        withAnimation(.easeOut(duration: 0.2)) { candidatePrompt = url }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            if candidatePrompt == url { withAnimation { candidatePrompt = nil } }
        }
    }

    /// 자동 안내: 페이지 자체의 동영상을 우선하고, 다른 사이트 iframe 의 것은 아무것도 없을 때만 올린다.
    private func offerCandidatePrompt(_ url: URL) {
        let embedded = embeddedCandidates.contains(candidateKey(url))
        if let current = candidatePrompt {
            let currentEmbedded = embeddedCandidates.contains(candidateKey(current))
            guard currentEmbedded && !embedded else { return }
        }
        showCandidatePrompt(url)
    }

    /// 길게 눌렀을 때 안내에 올릴 후보: 페이지 자체의 것, 그중 화질을 고를 수 있는 주 재생목록을 우선한다.
    private func promptForBestCandidate(pressed: URL? = nil) {
        func isMaster(_ url: URL) -> Bool {
            (candidateMetadata[candidateKey(url)] ?? "").hasPrefix(String(localized: "主播放列表"))
        }
        let usable = candidates.filter { !liveCandidates.contains(candidateKey($0)) }
        // 누른 동영상 자체의 주소를 알고 받을 수 있는 것이면 그것을 올린다.
        if let pressed, let match = usable.first(where: { candidateKey($0) == candidateKey(pressed) }) {
            showCandidatePrompt(match)
            return
        }
        let own = usable.filter { !embeddedCandidates.contains(candidateKey($0)) }
        let best = own.first(where: isMaster) ?? own.first ?? usable.first(where: isMaster) ?? usable.first
        if let url = best {
            showCandidatePrompt(url)
        } else if browserPath.last != .candidates {
            browserPath.append(.candidates)
        }
    }

    private func downloadCandidate(_ url: URL) {
        let key = candidateKey(url)
        let cookies = candidateCookies[key] ?? []
        AppDiagnostics.shared.log("UI", "안내에서 다운로드 선택 url=\(AppDiagnostics.safeURL(url))")
        candidatePrompt = nil
        if (candidateMetadata[key] ?? "").hasPrefix(String(localized: "普通视频直链")) {
            startDirectVideoDownload(url, cookies: cookies)
        } else {
            inspect(url, cookies: cookies)
        }
    }

    @ViewBuilder
    private var candidatePromptBanner: some View {
        if let url = candidatePrompt {
            HStack(spacing: 10) {
                Image(systemName: "film").foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("发现视频，要下载吗？").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(candidateMetadata[candidateKey(url)] ?? (url.host ?? ""))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    candidatePrompt = nil
                    if browserPath.last != .candidates { browserPath.append(.candidates) }
                }
                Spacer(minLength: 4)
                Button("下载") { downloadCandidate(url) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                Button { withAnimation { candidatePrompt = nil } } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.semibold)).frame(width: 28, height: 28)
                }
                .foregroundStyle(.secondary)
            }
            .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.horizontal, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var sortedCandidates: [URL] {
        candidates.sorted { left, right in
            let leftSize = candidateSizes[candidateKey(left)] ?? -1
            let rightSize = candidateSizes[candidateKey(right)] ?? -1
            if leftSize != rightSize { return leftSize > rightSize }
            return left.absoluteString < right.absoluteString
        }
    }

    private var addressBarDisplayValue: String {
        // While editing, the TextField must read back its own state. Reading
        // WKWebView.url here would overwrite every keystroke with the old page URL.
        let raw = addressBarFocused
            ? browserAddress
            : (currentPageURL?.absoluteString ?? browserAddress)
        if !addressBarFocused && !browserController.isLoading,
           let title = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty { return title }
        return Self.addressText(raw)
    }

    /// 地址栏里保留 https://，只把根路径多余的结尾斜杠去掉。
    private static func addressText(_ raw: String) -> String {
        guard var components = URLComponents(string: raw), components.host != nil else { return raw }
        if components.path == "/" {
            components.path = ""
        }
        guard let value = components.string else { return raw }
        return value
    }

    /// 新标签页正在打开时的占位：显示目标域名，避免白屏或闪一帧起始页。
    private var coldStartPlaceholder: some View {
        let raw = browserAddress
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        let host = raw.split(separator: "/").first.map(String.init) ?? String(localized: "新标签页")
        return VStack(spacing: 14) {
            ProgressView(value: browserController.showsNavigationProgress ? browserController.estimatedProgress : 0)
                .progressViewStyle(.linear)
                .tint(.blue)
                .frame(width: 140)
            ProgressView()
                .controlSize(.large)
            Text(host)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text("正在打开新标签页…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .opacity(0.75)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }

    /// 关掉最后一个标签页时不能留在原来那个页面：重建的空标签会复用已有 WebView 的当前状态，
    /// 看起来像“刷新”。这里显式把地址栏清空并让新标签直接显示起始页。
    private func closeTab(_ id: UUID) {
        let closingLastTab = tabManager.tabs.count <= 1
        tabTransitionStyle = .fade
        tabManager.close(id)
        tabPreviews[id] = nil
        TabPreviewStore.prune(keeping: Set(tabManager.tabs.map(\.id)))
        guard closingLastTab else { return }
        addressBarFocused = false
        browserAddress = ""
        tabManager.activeController.showStartPage()
    }

    private func copyCurrentPageURL() {
        guard let url = currentPageURL else { return }
        UIPasteboard.general.string = url.absoluteString
        addressCopyFeedback = String(localized: "已复制网页地址")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { addressCopyFeedback = nil }
    }

    private var currentPageURL: URL? {
        let url = browserController.webView?.url ?? URL(string: browserAddress)
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private var currentPageTitle: String? {
        let title = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return title }
        return currentPageURL?.deletingPathExtension().lastPathComponent
    }

    private var currentPageIsBookmarked: Bool {
        guard let url = currentPageURL else { return false }
        return library.isBookmarked(url)
    }

    private func toggleCurrentBookmark() {
        guard let url = currentPageURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        if let existing = library.bookmarks.first(where: { $0.url == url.absoluteString }) {
            library.removeBookmark(existing.id)
        } else {
            let title = browserController.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = (title?.isEmpty == false ? title! : (url.host ?? url.absoluteString))
            library.addBookmark(url: url, title: value)
        }
    }

    private func openPlayer(
        _ url: URL,
        cookies: [HTTPCookie] = [],
        referrer: URL? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        preloadedAsset: AVURLAsset? = nil,
        downloadAction: (() -> Void)? = nil
    ) {
        guard playingURL == nil else { return }
        var headers = HTTPCookie.requestHeaderFields(with: cookies)
        if let referrer { headers["Referer"] = referrer.absoluteString }
        playingHeaders = headers
        playingTitle = title
        playingSubtitle = subtitle
        playingPreloadedAsset = preloadedAsset
        playingDownloadAction = downloadAction
        AppDiagnostics.shared.log("PLAYER", "请求播放资源 title=\(title ?? url.lastPathComponent) remote=\(url.isFileURL ? "false" : "true") headers=\(headers.keys.sorted().joined(separator: ","))")
        playingURL = url
    }


    // MARK: - 다운로드 시작

    /// 브라우저에서 다운로드를 누르면 바로 시작한다: 화면을 바꾸지 않고 짧은 안내만 띄운다.
    /// '화질 매번 묻기'를 켰을 때만 분석 뒤 화질 고르기를 띄우고, 아니면 가장 높은 비트레이트를 고른다.
    private func inspect(_ url: URL, cookies: [HTTPCookie]) {
        errorMessage = nil
        // 감지된 페이지에서 온 재생목록이면 그 페이지 주소를 Referer로 쓴다.
        let referer = candidatePages[candidateKey(url)]
        let askQuality = askQualityEachTime
        Task {
            do {
                let result = try await downloader.inspectPlaylist(url, cookies: cookies, referer: referer)
                await MainActor.run {
                    AppDiagnostics.shared.log("HLS", "분석 완료 화질=\(result.variants.count) 조각=\(result.segmentCount) referer=\(referer?.host ?? "없음")")
                    let pending = PendingHLSDownload(
                        url: url,
                        cookies: cookies,
                        referer: referer,
                        variants: result.variants,
                        segmentCount: result.segmentCount,
                        duration: result.duration,
                        isEndList: result.isEndList
                    )
                    guard !askQuality, pending.isDownloadable else {
                        // 매번 묻기를 켰거나, 끝이 없는 재생목록이라 정보만 보여 줄 때.
                        pendingDownload = pending
                        return
                    }
                    let target = pending.bestVariant?.url ?? url
                    startDownload(target, cookies: cookies, referer: referer, titleSource: url)
                }
            } catch {
                await MainActor.run {
                    AppDiagnostics.shared.log("HLS", "분석 실패 host=\(url.host ?? "") referer=\(referer?.host ?? "없음") error=\(error.localizedDescription)")
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    /// titleSource: 파일 이름을 정할 때 볼 후보 주소(고른 화질 주소가 아니라 감지된 재생목록 주소).
    private func startDownload(_ url: URL, cookies: [HTTPCookie], referer: URL? = nil, titleSource: URL? = nil) {
        downloadQueue.enqueueHLS(url, cookies: cookies, fileName: downloadTitle(for: titleSource ?? url), stripMarkedAds: hlsDownloadStripMarkedAds, referer: referer)
        router.showToast("다운로드 시작됨")
    }

    private func startDirectVideoDownload(_ url: URL, cookies: [HTTPCookie]) {
        downloadQueue.enqueueDirect(url, cookies: cookies, referrer: downloadReferrer(for: url), fileName: downloadTitle(for: url))
        router.showToast("다운로드 시작됨")
    }

    private func openHomePage() {
        AppDiagnostics.shared.log("UI", "主页按钮执行，主页类型=\(browserHomePage)")
        if browserHomePage == "custom" {
            let raw = browserCustomHomeURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                browserAddress = ""
                tabManager.update(tabManager.activeTabID, url: "", title: String(localized: "起始页"))
                browserController.showStartPage()
                return
            }
            let normalized = raw.contains("://") ? raw : "https://" + raw
            guard let url = URL(string: normalized), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
                errorMessage = String(localized: "主页网址无效，请在设置中检查。")
                return
            }
            browserAddress = url.absoluteString
            tabManager.update(tabManager.activeTabID, url: url.absoluteString, title: url.host ?? String(localized: "主页"))
            browserController.load(url)
        } else {
            browserAddress = ""
            tabManager.update(tabManager.activeTabID, url: "", title: String(localized: "起始页"))
            browserController.showStartPage()
        }
    }

    private func loadBrowserAddress() {
        let raw = browserAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let hasWhitespace = raw.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
        let normalized = raw.contains("://") ? raw : "https://" + raw
        if !hasWhitespace, let url = URL(string: normalized),
           let host = url.host, host.contains("."), !host.hasPrefix(".") {
            var targetURL = url
            if tabManager.activeTab.desktopMode && tabManager.activeTab.stripMobilePrefix,
               let host = url.host, host.lowercased().hasPrefix("m."),
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.host = String(host.dropFirst(2))
                if let stripped = components.url { targetURL = stripped }
            }
            browserAddress = targetURL.absoluteString
            browserController.load(targetURL)
            return
        }
        let query = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
        let prefix: String
        switch defaultSearchEngine {
        case "baidu": prefix = "https://www.baidu.com/s?wd="
        case "google": prefix = "https://www.google.com/search?q="
        case "duckduckgo": prefix = "https://duckduckgo.com/?q="
        default: prefix = "https://www.bing.com/search?q="
        }
        if let url = URL(string: prefix + query) {
            browserAddress = url.absoluteString
            browserController.load(url)
        }
    }
}

/// 图标按钮的按下反馈：轻微缩小 + 变暗，配合轻震动，点一下就有回应。
private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
