import SwiftUI
import UIKit

/// 다운로드 탭: 주소 직접 넣기, 다운로드 대기열, 다운로드 기록.
struct DownloadsScreen: View {
    @EnvironmentObject private var downloadQueue: DownloadQueueManager
    @EnvironmentObject private var library: BrowserLibraryStore
    @StateObject private var downloader = HLSDownloadManager()

    @State private var directURL = ""
    @State private var directFileURL = ""
    @State private var selectedQueueCategory: DownloadFileCategory = .all
    @State private var isInspecting = false
    @State private var pendingDownload: PendingHLSDownload?
    @State private var errorMessage: String?
    @State private var localPlayingURL: URL?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("添加下载").font(.title2.bold())
                        Text("粘贴 M3U8 地址解析清晰度，也可以从网页嗅探结果直接加入队列。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("https://example.com/video.m3u8", text: $directURL, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .lineLimit(1...3)
                                .padding(12)
                                .background(Color(uiColor: .secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Button {
                                if let value = UIPasteboard.general.string { directURL = value }
                            } label: {
                                Image(systemName: "doc.on.clipboard").font(.title3).frame(width: 42, height: 46)
                            }.buttonStyle(.bordered)
                        }
                        Button(action: parseDirectURL) {
                            if isInspecting { ProgressView().frame(maxWidth: .infinity) }
                            else { Label("解析 M3U8 地址", systemImage: "text.magnifyingglass").frame(maxWidth: .infinity) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(directURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isInspecting)
                    }
                    .padding()
                    .background(.background, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(uiColor: .separator).opacity(0.25)))

                    VStack(alignment: .leading, spacing: 10) {
                        Text("直接下载文件").font(.title3.bold())
                        Text("输入任意 HTTP/HTTPS 文件直链，无需网页嗅探。支持视频、音频、APK、压缩包和文档。")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("粘贴文件下载地址（MP4 / MP3 / PDF / ZIP / APK…）", text: $directFileURL, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .lineLimit(1...3)
                                .padding(12)
                                .background(Color(uiColor: .secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Button {
                                if let value = UIPasteboard.general.string { directFileURL = value }
                            } label: {
                                Image(systemName: "doc.on.clipboard").font(.title3).frame(width: 42, height: 46)
                            }.buttonStyle(.bordered)
                        }
                        Button(action: startDirectFileURLDownload) {
                            Label("加入文件下载队列", systemImage: "arrow.down.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(directFileURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding()
                    .background(.background, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(uiColor: .separator).opacity(0.25)))

                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("下载队列").font(.title3.bold())
                            Text("最多同时下载 3 个任务，其余自动排队")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(downloadQueue.activeCount) 进行中 · \(downloadQueue.queuedCount) 排队")
                            .font(.caption.weight(.medium)).foregroundStyle(.blue)
                    }

                    FileCategoryChips(counts: queueCategoryCounts, selection: $selectedQueueCategory)
                        .padding(.horizontal, -16)

                    if downloadQueue.items.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle").font(.system(size: 38)).foregroundStyle(.tertiary)
                            Text("队列为空").font(.headline)
                            Text("从网页嗅探视频，或粘贴 M3U8 地址开始下载。")
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 28)
                        .background(.background, in: RoundedRectangle(cornerRadius: 16))
                    } else {
                        VStack(spacing: 8) {
                            let visibleItems = downloadQueue.items.filter { selectedQueueCategory == .all || $0.fileCategory == selectedQueueCategory }
                            if visibleItems.isEmpty {
                                Text("该分类暂无任务").font(.caption).foregroundStyle(.secondary).padding()
                            }
                            ForEach(visibleItems) { item in
                                DownloadQueueRow(
                                    item: item,
                                    onPause: { downloadQueue.pause(item) },
                                    onResume: { downloadQueue.resume(item) },
                                    onCancel: { downloadQueue.cancel(item) },
                                    onRetry: { downloadQueue.retry(item) },
                                    onRemove: { downloadQueue.remove(item) }
                                )
                                .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(Color(uiColor: .separator).opacity(0.22), lineWidth: 0.5)
                                )
                            }
                        }
                        Button("清理已完成 / 失败 / 已取消记录") {
                            downloadQueue.clearFinished()
                        }
                        .font(.caption)
                        .disabled(!downloadQueue.items.contains { [.completed, .failed, .cancelled].contains($0.state) })
                    }

                    if !library.history.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("下载历史").font(.title3.bold())
                                Spacer()
                                Button("清空") {
                                    let oldEntries = library.history
                                    for entry in oldEntries { library.removeHistory(entry.id) }
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                            VStack(spacing: 0) {
                                ForEach(Array(library.history.prefix(30))) { entry in
                                    HStack(spacing: 10) {
                                        Image(systemName: "film").foregroundStyle(.blue)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.fileName).font(.subheadline.weight(.medium)).lineLimit(1)
                                            Text(entry.completedAt.formatted(date: .numeric, time: .shortened))
                                                .font(.caption2).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if let url = URL(string: entry.fileURL), FileManager.default.fileExists(atPath: url.path) {
                                            Button { openLocalPlayer(url) } label: { Image(systemName: "play.circle").font(.title3) }
                                            ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                                        }
                                        Button(role: .destructive) { library.removeHistory(entry.id) } label: {
                                            Image(systemName: "trash")
                                        }.buttonStyle(.plain)
                                    }.padding(.vertical, 8)
                                    if entry.id != library.history.prefix(30).last?.id { Divider() }
                                }
                            }
                            .padding(.horizontal, 12)
                            .background(.background, in: RoundedRectangle(cornerRadius: 16))
                        }
                    }

                    Label("最多 3 个任务并行；HLS 暂停后保留已下载分片，继续时从缓存恢复。切到后台会申请有限执行时间，时间耗尽后自动暂停，回到应用可继续。", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("下载管理")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $pendingDownload) { pending in
                HLSVariantPickerSheet(
                    pending: pending,
                    onStart: { url in
                        pendingDownload = nil
                        directURL = ""
                        downloadQueue.enqueueHLS(url, cookies: pending.cookies, stripMarkedAds: stripMarkedAdsOnDownload, referer: pending.referer)
                    },
                    onClose: { pendingDownload = nil }
                )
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
            .fullScreenCover(isPresented: Binding(
                get: { localPlayingURL != nil },
                set: { if !$0 { localPlayingURL = nil } }
            )) {
                if let url = localPlayingURL {
                    HLSPlayerScreen(url: url, onClose: { localPlayingURL = nil })
                        .background(.black)
                }
            }
        }
    }

    @AppStorage("hlsDownloadStripMarkedAds") private var stripMarkedAdsOnDownload = true

    private var queueCategoryCounts: [DownloadFileCategory: Int] {
        var counts: [DownloadFileCategory: Int] = [:]
        for item in downloadQueue.items {
            counts[item.fileCategory, default: 0] += 1
            counts[.all, default: 0] += 1
        }
        return counts
    }

    private func openLocalPlayer(_ url: URL) {
        guard localPlayingURL == nil else { return }
        AppDiagnostics.shared.log("PLAYER", "从本地文件管理器直接打开：\(url.lastPathComponent)")
        localPlayingURL = url
    }

    private func startDirectFileURLDownload() {
        let raw = directFileURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: normalized), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            errorMessage = String(localized: "请输入有效的 HTTP 或 HTTPS 文件直链。")
            return
        }
        downloadQueue.enqueueDirect(url)
        directFileURL = ""
    }

    /// 직접 넣은 M3U8 주소는 분석한 뒤 화질 고르기를 띄운다(사용자가 '분석'을 눌렀으므로).
    private func parseDirectURL() {
        let raw = directURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: normalized), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            errorMessage = String(localized: "请输入有效的 HTTP 或 HTTPS M3U8 地址。")
            return
        }
        errorMessage = nil
        isInspecting = true
        Task {
            do {
                let result = try await downloader.inspectPlaylist(url, cookies: [], referer: nil)
                await MainActor.run {
                    isInspecting = false
                    AppDiagnostics.shared.log("HLS", "분석 완료 화질=\(result.variants.count) 조각=\(result.segmentCount) referer=없음")
                    pendingDownload = PendingHLSDownload(
                        url: url,
                        cookies: [],
                        referer: nil,
                        variants: result.variants,
                        segmentCount: result.segmentCount,
                        duration: result.duration,
                        isEndList: result.isEndList
                    )
                }
            } catch {
                await MainActor.run {
                    isInspecting = false
                    AppDiagnostics.shared.log("HLS", "분석 실패 host=\(url.host ?? "") referer=없음 error=\(error.localizedDescription)")
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
