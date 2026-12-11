import SwiftUI
import AVFoundation
import UIKit

struct LocalVideoThumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.blue.opacity(0.10))
                    .overlay {
                        Image(systemName: "film")
                            .font(.title2)
                            .foregroundStyle(.blue)
                    }
            }
        }
        .task(id: url) {
            guard image == nil else { return }
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 180)
            do {
                let frame = try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600))
                image = UIImage(cgImage: frame.image)
            } catch {
                image = nil
            }
        }
    }
}

/// 파일 탭에서 연 동영상 하나와, 그때 화면에 보이던 순서의 동영상 목록.
struct LocalPlayback: Identifiable {
    let id = UUID()
    let url: URL
    let playlist: [URL]
}

/// 파일 탭: 받은 파일 목록. 오른쪽 위 톱니바퀴에서 설정을 연다.
struct FilesScreen: View {
    @EnvironmentObject private var localFiles: LocalFilesStore
    @EnvironmentObject private var alistUploader: AListUploadManager
    @AppStorage(AListConnection.baseURLKey) private var alistBaseURL = ""
    @AppStorage(AListConnection.usernameKey) private var alistUsername = ""
    @AppStorage(AListConnection.targetDirectoryKey) private var alistTargetDirectory = "/"
    @AppStorage(AListConnection.chooseDirectoryKey) private var alistChooseDirectoryOnUpload = false

    @State private var selectedFileCategory: DownloadFileCategory = .all
    @State private var fileSortOrder: FileSortOrder = .time
    @State private var packagingFiles: Set<String> = []
    @State private var pendingDeleteSourceURL: URL?
    @State private var showingDeleteSourcePrompt = false
    @State private var renameTarget: URL?
    @State private var renameText = ""
    @State private var showingRename = false
    @State private var sharingFile: ShareRequest?
    @State private var playback: LocalPlayback?
    @State private var pendingAListUploadURL: URL?
    @State private var errorMessage: String?
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            Group {
                if localFiles.files.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "folder")
                            .font(.system(size: 44))
                            .foregroundStyle(.tertiary)
                        Text("还没有下载文件").font(.headline)
                        Text("完成下载的视频会显示在这里。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemGroupedBackground))
                } else {
                    VStack(spacing: 0) {
                        FileCategoryChips(counts: fileCategoryCounts, selection: $selectedFileCategory)
                        List {
                            if fileGroups.isEmpty {
                                Text("「\(selectedFileCategory.localizedTitle)」里还没有文件")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 30)
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                            }
                            ForEach(fileGroups) { group in
                                Section {
                                    ForEach(group.files, id: \.absoluteString) { url in
                                        fileRow(url)
                                    }
                                } header: {
                                    Text(group.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .refreshable { localFiles.refresh() }
                    }
                    .background(Color(uiColor: .systemGroupedBackground))
                }
            }
            .navigationTitle("已下载")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("排序", selection: $fileSortOrder) {
                            ForEach(FileSortOrder.allCases) { order in
                                Text(order.localizedTitle).tag(order)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("排序方式")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { localFiles.refresh() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .navigationDestination(isPresented: $showingSettings) {
                SettingsScreen()
            }
            .sheet(item: $sharingFile) { request in
                FileShareSheet(url: request.url)
            }
            .sheet(isPresented: Binding(
                get: { pendingAListUploadURL != nil },
                set: { if !$0 { pendingAListUploadURL = nil } }
            )) {
                AListDirectoryPicker(
                    uploader: alistUploader,
                    initialPath: alistTargetDirectory.isEmpty ? "/" : alistTargetDirectory,
                    onSelect: { path in
                        alistTargetDirectory = path.isEmpty ? "/" : path
                        let fileURL = pendingAListUploadURL
                        pendingAListUploadURL = nil
                        if let fileURL { performAListUpload(fileURL, targetDirectory: alistTargetDirectory) }
                    },
                    onCancel: { pendingAListUploadURL = nil }
                )
            }
            .confirmationDialog(
                "已生成 MP4",
                isPresented: $showingDeleteSourcePrompt,
                titleVisibility: .visible
            ) {
                Button("删除源 TS", role: .destructive) {
                    if let url = pendingDeleteSourceURL {
                        deleteFiles([url])
                    }
                    pendingDeleteSourceURL = nil
                }
                Button("保留", role: .cancel) { pendingDeleteSourceURL = nil }
            } message: {
                Text("是否删除源文件 \(pendingDeleteSourceURL?.lastPathComponent ?? "TS")？")
            }
            .alert("重命名文件", isPresented: $showingRename) {
                TextField("文件名", text: $renameText)
                Button("保存") { renameSelectedFile() }
                Button("取消", role: .cancel) { renameTarget = nil }
            } message: {
                Text("文件扩展名会自动保留。")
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
            .fullScreenCover(item: $playback) { item in
                HLSPlayerScreen(url: item.url, playlist: item.playlist, onClose: { playback = nil })
                    .background(.black)
            }
        }
    }

    // MARK: - 文件列表：行、排序、分组

    private func fileRow(_ url: URL) -> some View {
        DownloadedFileRow(
            url: url,
            sizeText: fileSize(url),
            dateText: Self.fileTimeFormatter.string(from: fileDate(url)),
            isUploaded: localFiles.isUploaded(url),
            isUploading: alistUploader.currentFilePath == url.path,
            uploadProgress: alistUploader.progress,
            isPackaging: packagingFiles.contains(url.path),
            onOpen: {
                if DownloadFileCategory.classify(url) == .video { openLocalVideo(url) }
            },
            onUpload: { uploadToAList(url) }
        )
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color(uiColor: .separator).opacity(0.22), lineWidth: 0.5)
        )
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            fileSwipeActions(for: url)
        }
    }

    // MARK: - 밀어서 나오는 동작 (삭제 / MP4 변환 / 이름 바꾸기 / 공유 / 업로드)

    /// 파일 한 줄을 왼쪽으로 밀었을 때 나오는 버튼들. 업로드 버튼은 NAS 업로드로 바뀔 자리다.
    @ViewBuilder
    private func fileSwipeActions(for url: URL) -> some View {
        Button(role: .destructive) { deleteFiles([url]) } label: {
            Label("删除", systemImage: "trash")
        }
        if url.pathExtension.lowercased() == "ts" {
            Button { packageExistingTS(url) } label: {
                Label("封装 MP4", systemImage: "arrow.triangle.2.circlepath")
            }
            .tint(.indigo)
        }
        Button { beginRename(url) } label: {
            Label("重命名", systemImage: "pencil")
        }
        .tint(.orange)
        Button { sharingFile = ShareRequest(url: url) } label: {
            Label("分享", systemImage: "square.and.arrow.up")
        }
        .tint(.blue)
        // AList 업로드(나중에 NAS 업로드로 바뀐다)
        Button { uploadToAList(url) } label: {
            Label("上传到 AList", systemImage: "icloud.and.arrow.up")
        }
        .tint(.green)
    }

    // MARK: - 재생

    /// 파일 탭에서 동영상을 여는 유일한 길. 지금 화면에 보이는 순서대로 동영상만 골라 목록으로 넘긴다.
    private func openLocalVideo(_ url: URL) {
        guard playback == nil else { return }
        let playlist = fileGroups.flatMap(\.files).filter { DownloadFileCategory.classify($0) == .video }
        AppDiagnostics.shared.log("PLAYER", "从本地文件管理器直接打开：\(url.lastPathComponent)")
        playback = LocalPlayback(url: url, playlist: playlist)
    }

    // MARK: - 삭제·이름 바꾸기·변환

    /// 지우기는 한 번에: 파일을 지우고 목록·기록·업로드 표시를 한 번씩만 갱신한다.
    /// 지운 파일을 가리키던 화면 상태(공유·이름 바꾸기·업로드 대기 등)도 함께 비운다.
    private func deleteFiles(_ urls: [URL]) {
        let removed = Set(urls)
        if let target = renameTarget, removed.contains(target) {
            renameTarget = nil
            showingRename = false
        }
        if let request = sharingFile, removed.contains(request.url) { sharingFile = nil }
        if let pending = pendingAListUploadURL, removed.contains(pending) { pendingAListUploadURL = nil }
        if let pending = pendingDeleteSourceURL, removed.contains(pending), !showingDeleteSourcePrompt {
            pendingDeleteSourceURL = nil
        }
        withAnimation {
            localFiles.delete(urls)
        }
    }

    private func packageExistingTS(_ url: URL) {
        // 连点两次会各起一轮封装，产出一堆 -UUID.mp4；同一文件只允许跑一轮。
        guard !packagingFiles.contains(url.path) else { return }
        packagingFiles.insert(url.path)
        Task {
            let packager = HLSDownloadManager()
            do {
                _ = try await packager.packageExistingTransportStream(url)
                localFiles.refresh()
                // 转换成功再问一次要不要删源 TS：不同文件情况不一样，别用一个全局开关替用户决定。
                pendingDeleteSourceURL = url
                showingDeleteSourcePrompt = true
            } catch {
                errorMessage = String(localized: "TS 封装失败：\(error.localizedDescription)")
            }
            packagingFiles.remove(url.path)
        }
    }

    private func beginRename(_ url: URL) {
        renameTarget = url
        renameText = url.deletingPathExtension().lastPathComponent
        showingRename = true
    }

    private func renameSelectedFile() {
        guard let source = renameTarget else { return }
        if let failure = localFiles.rename(source, to: renameText) {
            errorMessage = failure
            return
        }
        renameTarget = nil
    }

    // MARK: - AList 업로드 (NAS 업로드로 바뀔 자리)

    private func uploadToAList(_ fileURL: URL) {
        let password = AListConnection.storedPassword
        guard !alistBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !alistUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !password.isEmpty else {
            errorMessage = String(localized: "请先到设置 → AList 连接，填写服务器地址、账号和密码并测试连接。")
            return
        }
        if alistChooseDirectoryOnUpload {
            pendingAListUploadURL = fileURL
        } else {
            performAListUpload(fileURL, targetDirectory: alistTargetDirectory)
        }
    }

    private func performAListUpload(_ fileURL: URL, targetDirectory: String) {
        let password = AListConnection.storedPassword
        Task {
            do {
                try await alistUploader.upload(
                    fileURL: fileURL,
                    serverAddress: alistBaseURL,
                    username: alistUsername,
                    password: password,
                    otpCode: AListConnection.otpCode,
                    targetDirectory: targetDirectory
                )
                localFiles.markUploaded(fileURL)
            } catch {
                errorMessage = String(localized: "AList 上传失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 分类、排序、分组

    private var fileCategoryCounts: [DownloadFileCategory: Int] {
        var counts: [DownloadFileCategory: Int] = [:]
        for url in localFiles.files {
            let category = DownloadFileCategory.classify(url)
            counts[category, default: 0] += 1
            counts[.all, default: 0] += 1
        }
        return counts
    }

    private var filteredFiles: [URL] {
        localFiles.files
            .filter { selectedFileCategory.includes($0) }
            .sorted { lhs, rhs in
                switch fileSortOrder {
                case .time: return fileDate(lhs) > fileDate(rhs)
                case .name: return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
                case .size: return fileBytes(lhs) > fileBytes(rhs)
                }
            }
    }

    /// 按时间排序时按「今天 / 昨天 / 本周 / 更早」分组；按名称或大小时就是一整组。
    /// 분류의 id 는 개수가 들어가지 않는 고정 키다. 제목(「共 N 个文件」)에 개수가 들어가 있어
    /// 예전처럼 제목을 id 로 쓰면 지울 때마다 섹션이 새로 바뀌어 밀어서 삭제 도중 앱이 죽었다.
    private var fileGroups: [FileGroup] {
        let files = filteredFiles
        guard fileSortOrder == .time else {
            return files.isEmpty ? [] : [FileGroup(id: "all", title: String(localized: "共 \(files.count) 个文件"), files: files)]
        }
        var order: [String] = []
        var buckets: [String: [URL]] = [:]
        for url in files {
            let key = fileGroupKey(for: fileDate(url))
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(url)
        }
        return order.map { FileGroup(id: $0, title: fileGroupTitle(for: $0), files: buckets[$0] ?? []) }
    }

    private static let fileTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateFormat = String(localized: "M月d日 HH:mm")
        return formatter
    }()

    private func fileDate(_ url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? .distantPast
    }

    private func fileBytes(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private func fileGroupKey(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "today" }
        if calendar.isDateInYesterday(date) { return "yesterday" }
        if let week = calendar.dateInterval(of: .weekOfYear, for: Date()), week.contains(date) { return "week" }
        return "older"
    }

    private func fileGroupTitle(for key: String) -> String {
        switch key {
        case "today": return String(localized: "今天")
        case "yesterday": return String(localized: "昨天")
        case "week": return String(localized: "本周")
        default: return String(localized: "更早")
        }
    }

    private func fileSize(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}
