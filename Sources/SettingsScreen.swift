import SwiftUI
import UIKit

/// 설정 화면의 한 줄: 색 아이콘 + 제목 + 한 줄 요약.
struct SettingsRow: View {
    let title: String
    let subtitle: String
    let icon: String

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(name: icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

struct SettingsIcon: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .frame(width: 26, height: 26)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// 설정. 파일 탭 오른쪽 위 톱니바퀴(또는 브라우저 메뉴)에서 밀어 넣는 화면이라 자체 NavigationStack 이 없다.
struct SettingsScreen: View {
    @EnvironmentObject private var library: BrowserLibraryStore
    @AppStorage(AppearanceMode.storageKey) private var appearanceMode = AppearanceMode.system.rawValue
    @AppStorage("hlsSniffingEnabled") private var hlsSniffingEnabled = true
    @AppStorage("videoSniffingEnabled") private var videoSniffingEnabled = true
    @AppStorage("popupBlockingEnabled") private var popupBlockingEnabled = false
    @AppStorage("adRedirectBlockingEnabled") private var adRedirectBlockingEnabled = false
    @AppStorage("adBlockSummary") private var adBlockSummary = ""
    @AppStorage("defaultSearchEngine") private var defaultSearchEngine = "bing"
    @AppStorage("browserHomePage") private var browserHomePage = "start"
    @AppStorage("browserCustomHomeURL") private var browserCustomHomeURL = ""

    var body: some View {
        List {
            Section {
                Picker("화면 모드", selection: $appearanceMode) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
            } header: {
                Text("화면")
            }
            Section {
                NavigationLink {
                    BrowsingSettingsPage()
                } label: {
                    SettingsRow(title: String(localized: "主页与搜索"), subtitle: browsingSummary, icon: "safari")
                }
                NavigationLink {
                    SniffingSettingsPage()
                } label: {
                    SettingsRow(title: String(localized: "嗅探与拦截"), subtitle: sniffingSummary, icon: "dot.radiowaves.left.and.right")
                }
                NavigationLink {
                    AdFilterSettingsPage()
                } label: {
                    SettingsRow(title: String(localized: "广告拦截"), subtitle: adFilterSummary, icon: "shield.lefthalf.filled")
                }
                NavigationLink {
                    BrowserDataView(library: library)
                } label: {
                    SettingsRow(title: String(localized: "隐私与数据"), subtitle: String(localized: "Cookie、网站存储、缓存与历史"), icon: "trash")
                }
            } header: {
                Text("浏览")
            }
            DownloadSettingsSection()
            PlayerSettingsSection()
            NASSettingsSection()
            Section("보안") {
                NavigationLink {
                    AppLockSettingsView()
                } label: {
                    SettingsRow(title: "앱 잠금", subtitle: "앱을 열 때 암호 입력", icon: "lock")
                }
            }
            Section {
                NavigationLink {
                    DiagnosticsSettingsPage()
                } label: {
                    SettingsRow(title: String(localized: "运行状态与日志"), subtitle: String(localized: "诊断日志 · 重建浏览器"), icon: "stethoscope")
                }
            } header: {
                Text("诊断")
            }
            Section("关于") {
                NavigationLink {
                    AppUpdateView()
                } label: {
                    SettingsRow(title: PersonalBuild.upstreamServicesEnabled ? String(localized: "检查更新") : String(localized: "버전 정보"), subtitle: String(localized: "当前 \(BuildIdentity.appVersion) (\(BuildIdentity.buildNumber))"), icon: "arrow.down.circle")
                }
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 广告拦截有自己的设置行，这里不再重复报它的状态，只留嗅探与弹窗两类开关。
    private var sniffingSummary: String {
        [
            hlsSniffingEnabled ? String(localized: "HLS 嗅探开") : String(localized: "HLS 嗅探关"),
            videoSniffingEnabled ? String(localized: "普通视频开") : String(localized: "普通视频关"),
            popupBlockingEnabled ? String(localized: "弹窗拦截开") : String(localized: "弹窗拦截关"),
        ].joined(separator: " · ")
    }

    private var browsingSummary: String {
        let home: String
        if browserHomePage == "custom" {
            home = browserCustomHomeURL.isEmpty ? String(localized: "自定义主页未填写") : String(localized: "自定义主页")
        } else {
            home = String(localized: "起始页")
        }
        let engines = ["bing": String(localized: "必应"), "baidu": String(localized: "百度"), "google": "Google", "duckduckgo": "DuckDuckGo"]
        return "\(home) · \(engines[defaultSearchEngine] ?? defaultSearchEngine)"
    }

    private var adFilterSummary: String {
        guard adRedirectBlockingEnabled else { return String(localized: "已关闭") }
        return adBlockSummary.isEmpty ? String(localized: "未下载订阅规则") : adBlockSummary
    }
}

/// 설정 › 主页与搜索.
struct BrowsingSettingsPage: View {
    @EnvironmentObject private var tabManager: BrowserTabManager
    @AppStorage("browserHomePage") private var browserHomePage = "start"
    @AppStorage("browserCustomHomeURL") private var browserCustomHomeURL = ""
    @AppStorage("defaultSearchEngine") private var defaultSearchEngine = "bing"
    @AppStorage("restoreTabsOnLaunch") private var restoreTabsOnLaunch = true
    @AppStorage("browserZoomLevel") private var browserZoomLevel = 1.0

    /// 「页面显示」里这两个开关现在只改当前活动标签页：写入统一走 BrowserTabManager，
    /// 关掉桌面版时由 setSiteDisplay 把「去 m. 前缀」一起归零。
    private var activeDesktopModeBinding: Binding<Bool> {
        Binding(
            get: { tabManager.activeTab.desktopMode },
            set: { newValue in
                tabManager.setSiteDisplay(
                    tabID: tabManager.activeTabID,
                    desktopMode: newValue,
                    stripMobilePrefix: tabManager.activeTab.stripMobilePrefix
                )
            }
        )
    }

    private var activeStripMobilePrefixBinding: Binding<Bool> {
        Binding(
            get: { tabManager.activeTab.stripMobilePrefix },
            set: { newValue in
                tabManager.setSiteDisplay(
                    tabID: tabManager.activeTabID,
                    desktopMode: tabManager.activeTab.desktopMode,
                    stripMobilePrefix: newValue
                )
            }
        )
    }

    private func applyBrowserZoom() {
        let script = "document.documentElement.style.zoom = '\(browserZoomLevel)'"
        tabManager.activeController.webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    var body: some View {
        List {
            Section("主页") {
                Picker("主页内容", selection: $browserHomePage) {
                    Text("起始页").tag("start")
                    Text("自定义网址").tag("custom")
                }
                if browserHomePage == "custom" {
                    TextField("https://example.com", text: $browserCustomHomeURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
            }
            Section("地址栏与搜索") {
                Picker("默认搜索引擎", selection: $defaultSearchEngine) {
                    Text("必应").tag("bing")
                    Text("百度").tag("baidu")
                    Text("Google").tag("google")
                    Text("DuckDuckGo").tag("duckduckgo")
                }
            }
            // 这两个开关原来在浏览器菜单里，现在统一收到设置里；绑定的是当前活动标签页
            // （BrowserTab.desktopMode / stripMobilePrefix），改的只是这一个标签。
            Section {
                Toggle("桌面版网站", isOn: activeDesktopModeBinding)
                Toggle("桌面版时去除 m. 前缀", isOn: activeStripMobilePrefixBinding)
                    .disabled(!tabManager.activeTab.desktopMode)
                HStack {
                    Text("网页缩放")
                    Spacer()
                    Button { browserZoomLevel = max(0.5, browserZoomLevel - 0.1); applyBrowserZoom() } label: { Image(systemName: "minus.circle") }
                    Text("\(Int(browserZoomLevel * 100))%").monospacedDigit().frame(minWidth: 48)
                    Button { browserZoomLevel = min(2.0, browserZoomLevel + 0.1); applyBrowserZoom() } label: { Image(systemName: "plus.circle") }
                    Button("重置") { browserZoomLevel = 1; applyBrowserZoom() }.font(.caption)
                }
                .buttonStyle(.borderless)
            } header: {
                Text("页面显示")
            } footer: {
                Text("桌面版以电脑版身份请求网页，切换后当前页面会重新加载；网页缩放只作用于浏览页面，设置页与播放器不受影响。")
            }
            Section {
                Toggle("恢复上次打开的标签页", isOn: $restoreTabsOnLaunch)
            } footer: {
                Text(restoreTabsOnLaunch
                     ? String(localized: "下次启动会按上次的标签顺序恢复并重新加载页面。")
                     : String(localized: "下次启动只打开一个起始页。"))
            }
        }
        .navigationTitle("主页与搜索")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 설정 › 嗅探与拦截.
struct SniffingSettingsPage: View {
    @AppStorage("hlsSniffingEnabled") private var hlsSniffingEnabled = true
    @AppStorage("videoSniffingEnabled") private var videoSniffingEnabled = true
    @AppStorage("adRedirectBlockingEnabled") private var adRedirectBlockingEnabled = false
    @AppStorage("popupBlockingEnabled") private var popupBlockingEnabled = false

    var body: some View {
        List {
            Section {
                Toggle("HLS 视频嗅探", isOn: $hlsSniffingEnabled)
                Toggle("普通视频嗅探（MP4 等）", isOn: $videoSniffingEnabled)
            } header: {
                Text("嗅探")
            }
            Section {
                // 开关本身只在「去广告」页里留一份，这里给个入口带状态，避免同一个开关摆两处。
                NavigationLink {
                    AdFilterSettingsPage()
                } label: {
                    HStack {
                        Text("广告域名拦截")
                        Spacer()
                        Text(adRedirectBlockingEnabled ? String(localized: "已开启") : String(localized: "已关闭"))
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle("弹窗 / 新窗口拦截", isOn: $popupBlockingEnabled)
            } header: {
                Text("拦截")
            }
        }
        .navigationTitle("嗅探与拦截")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 설정 › 广告拦截. 规则改动由根视图监听同名 @AppStorage 后重新配置引擎。
struct AdFilterSettingsPage: View {
    @AppStorage("adRedirectBlockingEnabled") private var adRedirectBlockingEnabled = false
    @AppStorage("adBlockBuiltinEnabled") private var adBlockBuiltinEnabled = true
    @AppStorage("adBlockFullRules") private var adBlockFullRules = false
    /// 是否额外编译 WebKit 内容拦截器（挡图片/脚本）。默认关：真机上万条规则要编几十秒到十几分钟。
    @AppStorage("adBlockResourceRulesEnabled") private var adBlockResourceRulesEnabled = false

    /// 只读引用，不订阅：订阅页 `AdSubscriptionsPage` 自己观察这个单例。
    private var adStore: AdBlockStore { AdBlockStore.shared }

    var body: some View {
        List {
            Section {
                Toggle("广告拦截", isOn: $adRedirectBlockingEnabled)
                Toggle("启用内建规则", isOn: $adBlockBuiltinEnabled)
                Toggle("完整规则", isOn: $adBlockFullRules)
                Toggle("网页资源拦截（较慢）", isOn: $adBlockResourceRulesEnabled)
            } footer: {
                Text(adBlockFullRules
                     ? String(localized: "完整规则最多使用 30,000 个广告域名，只拦截整站跳转，不编译到 WebKit。")
                     : String(localized: "默认使用 12,000 个广告域名和 3,000 条元素隐藏规则，只拦截整站跳转，页面打开速度不受规则条数影响。"))
                Text("“网页资源拦截”会额外编译 WebKit 内容拦截器去挡图片、脚本等资源，首次编译较慢，一般不需要开。")
            }
            Section {
                NavigationLink {
                    AdCustomRulesPage()
                } label: {
                    HStack {
                        Text("自定义规则")
                        Spacer()
                        Text("\(adStore.customRules.count) 条")
                            .foregroundStyle(.secondary)
                    }
                }
                NavigationLink {
                    AdSubscriptionsPage()
                } label: {
                    HStack {
                        Text("规则订阅")
                        Spacer()
                        Text(adStore.activeRuleCount > 0 ? String(localized: "\(adStore.activeRuleCount.formatted()) 条") : String(localized: "未更新"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("广告拦截")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 설정 › 广告拦截 › 自定义规则.
struct AdCustomRulesPage: View {
    @ObservedObject private var adStore = AdBlockStore.shared
    @State private var showingAddAdRule = false
    @State private var newAdRule = ""

    var body: some View {
        List {
            if adStore.customRules.isEmpty {
                Text("还没有自定义规则。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(adStore.customRules, id: \.self) { rule in
                Text(rule)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(2)
            }
            .onDelete { adStore.removeCustomRules(at: $0) }
        }
        .navigationTitle("自定义规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddAdRule = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .alert("添加规则", isPresented: $showingAddAdRule) {
            TextField("||example.com^", text: $newAdRule)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("添加") {
                adStore.addCustomRule(newAdRule)
                newAdRule = ""
            }
            Button("取消", role: .cancel) { newAdRule = "" }
        } message: {
            Text("一行一条：||域名^ 拦截请求，域名##选择器 隐藏元素。")
        }
    }
}

/// 설정 › 运行状态与日志.
struct DiagnosticsSettingsPage: View {
    @EnvironmentObject private var tabManager: BrowserTabManager

    var body: some View {
        List {
            Section("当前加载状态") {
                Text(tabManager.activeController.diagnostic)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    tabManager.activeController.rebuildWebView()
                } label: {
                    Label("重建浏览器", systemImage: "arrow.clockwise")
                }
            }
            Section("诊断日志") {
                NavigationLink {
                    AppDiagnosticsLogView()
                } label: {
                    Label("查看诊断日志", systemImage: "doc.text.magnifyingglass")
                }
            }
        }
        .navigationTitle("运行状态与日志")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 诊断日志二级页：只有点进来才读取日志正文，避免设置页每次开都加载几万字。
struct AppDiagnosticsLogView: View {
    @ObservedObject private var diagnostics = AppDiagnostics.shared
    @State private var showFullLog = false
    @State private var copyFeedback: String?

    private func copyLog(maxLines: Int) {
        let text = diagnostics.copyRecent(maxLines: maxLines)
        UIPasteboard.general.string = text
        let count = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
        copyFeedback = count == 0 ? "복사할 로그가 없습니다" : "\(count)줄을 복사했습니다"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { copyFeedback = nil }
    }

    private var previewText: String {
        let text = diagnostics.recentText
        guard !showFullLog else { return text.isEmpty ? String(localized: "暂无日志") : text }
        guard !text.isEmpty else { return String(localized: "暂无日志") }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(120).joined(separator: "\n")
    }

    var body: some View {
        List {
            Section {
                Button {
                    copyLog(maxLines: 200)
                } label: {
                    Label("复制最近 200 行", systemImage: "doc.on.doc")
                }
                Button {
                    copyLog(maxLines: 100_000)
                } label: {
                    Label("전체 복사", systemImage: "doc.on.doc.fill")
                }
                if let copyFeedback {
                    Text(copyFeedback).font(.caption).foregroundStyle(.green)
                }
                ShareLink(item: diagnostics.exportURL()) {
                    Label("导出日志文件", systemImage: "square.and.arrow.up")
                }
                Button {
                    diagnostics.refresh()
                } label: {
                    Label("刷新日志", systemImage: "arrow.clockwise")
                }
                Button(role: .destructive) {
                    diagnostics.clear()
                } label: {
                    Label("로그 지우기", systemImage: "trash")
                }
            }

            Section {
                Text(previewText)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(showFullLog ? String(localized: "只看最近 120 行") : String(localized: "加载完整日志")) {
                    showFullLog.toggle()
                    if showFullLog { diagnostics.refresh() }
                }
                .font(.caption)
            } header: {
                Text(showFullLog ? String(localized: "完整日志") : String(localized: "最近 120 行"))
            } footer: {
                Text("从应用启动开始记录，最多约 2MB；相同事件自动合并；复制仅包含最近 200 行。")
            }
        }
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { diagnostics.refresh() }
    }
}
