import SwiftUI

/// 설정 › 다운로드.
struct DownloadSettingsSection: View {
    @EnvironmentObject private var downloadQueue: DownloadQueueManager
    /// 켜면 브라우저에서 다운로드를 누를 때마다 화질을 고른다. 끄면(기본) 가장 높은 화질로 바로 받는다.
    @AppStorage("askQualityEachTime") private var askQualityEachTime = false
    @AppStorage(HLSRequestDefaults.segmentConcurrencyKey) private var hlsSegmentConcurrency = 6

    var body: some View {
        Section {
            Toggle("화질 매번 묻기", isOn: $askQualityEachTime)
            NavigationLink {
                DownloadSettingsPage()
            } label: {
                SettingsRow(title: String(localized: "下载与转封装"), subtitle: "조각 \(hlsSegmentConcurrency)개 동시 · 앱 안에 저장", icon: "arrow.down.circle")
            }
            Button {
                downloadQueue.requestNotificationPermission()
            } label: {
                SettingsRow(title: String(localized: "下载完成通知"), subtitle: String(localized: "点按申请通知权限"), icon: "bell.badge")
                    .foregroundStyle(.primary)
            }
        } header: {
            Text("下载")
        } footer: {
            Text(askQualityEachTime
                 ? "다운로드를 누를 때마다 화질을 고릅니다."
                 : "다운로드를 누르면 가장 높은 화질로 바로 받습니다.")
        }
    }
}

/// 설정 › 다운로드 › 下载与转封装.
struct DownloadSettingsPage: View {
    @AppStorage(HLSRequestDefaults.segmentConcurrencyKey) private var hlsSegmentConcurrency = 6

    var body: some View {
        List {
            Section("下载") {
                Stepper(value: $hlsSegmentConcurrency, in: 1...6) {
                    LabeledContent("分片并发", value: "\(hlsSegmentConcurrency)")
                }
                Text("한 번에 하나만 허용하는 사이트에서 받다가 끊기면 1로 낮추세요. 다음 다운로드부터 적용됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("失败重试", value: String(localized: "最多 3 次"))
                LabeledContent("输出位置", value: String(localized: "App 文稿目录"))
            }
            Section {
                // 数据源在 DownloadCapabilities，和「检查更新」页共用一份。
                ForEach(DownloadCapabilities.items) { item in
                    DownloadCapabilityRow(item: item)
                }
            } header: {
                Text("支持情况")
            }
        }
        .navigationTitle("下载与转封装")
        .navigationBarTitleDisplayMode(.inline)
    }
}
