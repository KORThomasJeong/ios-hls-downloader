import SwiftUI

/// 분석을 마친 재생목록. 화질 고르기 시트에 그대로 넘긴다.
struct PendingHLSDownload: Identifiable {
    let id = UUID()
    let url: URL
    let cookies: [HTTPCookie]
    let referer: URL?
    let variants: [HLSVariant]
    let segmentCount: Int
    let duration: Double
    let isEndList: Bool

    /// 고를 화질이 없고 끝도 없는(라이브) 재생목록이면 받을 수 없다.
    var isDownloadable: Bool { isEndList || !variants.isEmpty }

    /// 비트레이트(BANDWIDTH)가 가장 높은 화질. 화질 목록이 없으면 nil.
    var bestVariant: HLSVariant? {
        variants.max { $0.bandwidth < $1.bandwidth }
    }
}

/// 화질 고르기. 설정의 '화질 매번 묻기'를 켰거나, 다운로드 탭에서 주소를 직접 분석했을 때만 뜬다.
struct HLSVariantPickerSheet: View {
    let pending: PendingHLSDownload
    let onStart: (URL) -> Void
    let onClose: () -> Void
    @State private var selectedVariantURL: URL?

    init(pending: PendingHLSDownload, onStart: @escaping (URL) -> Void, onClose: @escaping () -> Void) {
        self.pending = pending
        self.onStart = onStart
        self.onClose = onClose
        _selectedVariantURL = State(initialValue: pending.bestVariant?.url ?? pending.variants.first?.url)
    }

    var body: some View {
        NavigationStack {
            List {
                if pending.variants.isEmpty {
                    Section("播放列表信息") {
                        LabeledContent("分片数量", value: "\(pending.segmentCount)")
                        LabeledContent("时长", value: Self.formattedDuration(pending.duration))
                        LabeledContent("类型", value: pending.isEndList ? String(localized: "VOD 点播") : String(localized: "非完整列表"))
                    }
                } else {
                    Section("选择清晰度") {
                        ForEach(pending.variants) { variant in
                            Button { selectedVariantURL = variant.url } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(variant.resolution ?? String(localized: "清晰度未知")).font(.headline)
                                        Text(variant.bandwidth > 0 ? String(format: "%.2f Mbps", Double(variant.bandwidth) / 1_000_000) : String(localized: "码率未知"))
                                            .font(.caption).foregroundStyle(.secondary)
                                        if variant.hasSeparateAudio {
                                            Text(String(localized: "오디오 별도 트랙 · 소리 없이 저장될 수 있음"))
                                                .font(.caption2).foregroundStyle(.orange)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: selectedVariantURL == variant.url ? "largecircle.fill.circle" : "circle")
                                        .foregroundStyle(selectedVariantURL == variant.url ? .blue : .secondary)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    onStart(selectedVariantURL ?? pending.url)
                } label: {
                    Label("开始下载", systemImage: "arrow.down.to.line").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).padding()
                    .disabled(!pending.isDownloadable)
                    .background(.regularMaterial)
            }
            .navigationTitle("视频信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭", action: onClose) } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    static func formattedDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return String(localized: "未知") }
        let total = Int(seconds.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }
}
