import Foundation
import Combine
import CommonCrypto
import AVFoundation
import CryptoKit

enum HLSDownloadError: LocalizedError {
    case invalidResponse
    case httpStatus(Int)
    case unsupportedPlaylist
    case livePlaylist
    case unsupportedEncryption
    case invalidKey
    case invalidRange
    case emptyDownload
    case alreadyDownloading

    var errorDescription: String? {
        switch self {
        case .alreadyDownloading: return String(localized: "이미 다운로드가 진행 중입니다")
        case .invalidResponse: return String(localized: "服务器返回了无效响应")
        case .httpStatus(let code): return String(localized: "HTTP 请求失败：\(code)")
        case .unsupportedPlaylist: return String(localized: "暂不支持该播放列表格式或加密方式")
        case .livePlaylist: return String(localized: "当前版本仅支持已结束的点播列表（VOD）")
        case .unsupportedEncryption: return String(localized: "仅支持 identity 格式的 AES-128-CBC；不支持 DRM 或 SAMPLE-AES")
        case .invalidKey: return String(localized: "AES-128 密钥无效（应为 16 字节）")
        case .invalidRange: return String(localized: "服务器未能提供请求的字节范围")
        case .emptyDownload: return String(localized: "下载结果为空")
        }
    }
}

/// 다운로드 요청에 공통으로 붙이는 헤더 값. 액터 격리가 없는 곳(직접 파일 다운로드)에서도 쓰므로 클래스 밖에 둔다.
enum HLSRequestDefaults {
    /// 웹뷰(모바일 Safari)와 같은 계열로 보이게 하는 고정 User-Agent.
    private static let fallbackUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
    private static let userAgentLock = NSLock()
    private static var observedUserAgent: String?

    /// 다운로드 요청에 쓰는 User-Agent. 웹뷰가 실제로 보낸 값을 알게 되면 그것을 쓴다.
    /// 쿠키(봇 검사 통과 기록 등)가 User-Agent 에 묶여 있는 서버는 값이 다르면 거부한다.
    static var userAgent: String {
        userAgentLock.lock(); defer { userAgentLock.unlock() }
        return observedUserAgent ?? fallbackUserAgent
    }

    static func noteWebViewUserAgent(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("Mozilla/") else { return }
        userAgentLock.lock(); observedUserAgent = trimmed; userAgentLock.unlock()
    }

    static let segmentConcurrencyKey = "hlsSegmentConcurrency"

    /// 다운로드가 끝난 TS 를 자동으로 MP4 로 바꿀지(기본 끔). 끄면 TS 그대로 두고 앱 안에서 VLC 로 재생한다.
    static let autoRemuxToMP4Key = "autoRemuxToMP4"

    /// 조각을 동시에 몇 개씩 받을지(1~6, 기본 6).
    static var segmentConcurrency: Int {
        let stored = UserDefaults.standard.integer(forKey: segmentConcurrencyKey)
        return stored == 0 ? 6 : min(6, max(1, stored))
    }

    /// 페이지 주소에서 Origin 헤더 값(scheme://host[:port])을 만든다. http/https가 아니면 nil.
    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        var origin = scheme + "://" + host
        if let port = url.port { origin += ":" + String(port) }
        return origin
    }
}

/// 앱 전체에서 MP4 변환(다운로드 후 자동 변환·파일 목록의 수동 변환)은 한 번에 하나만 돌린다.
/// 변환은 TS 전체를 읽고 쓰며 메모리를 많이 쓰기 때문에, 여러 개가 겹치면 시스템이 앱을 강제로 종료한다.
/// 번호표를 받은 순서대로 자리를 넘겨준다. 기다리는 쪽이 취소(일시정지 등)되면 번호표를 버리고 바로 빠진다.
actor RemuxGate {
    static let shared = RemuxGate()

    private var busy = false
    private var nextTicket = 0
    /// 아직 자리를 못 얻고 기다리는 번호표(받은 순서).
    private var waiting: [Int] = []

    /// 지금 다른 변환이 돌고 있는지(기다림 안내 문구용).
    var isBusy: Bool { busy || !waiting.isEmpty }

    /// 자리를 얻을 때까지 기다린다. 얻었으면 반드시 `release()` 로 돌려줘야 한다.
    /// 취소되면 CancellationError 를 던지고, 이때는 자리를 얻지 않은 것이므로 돌려줄 필요가 없다.
    func acquire() async throws {
        let ticket = nextTicket
        nextTicket += 1
        waiting.append(ticket)
        while true {
            if Task.isCancelled {
                waiting.removeAll { $0 == ticket }
                throw CancellationError()
            }
            if !busy, waiting.first == ticket {
                waiting.removeFirst()
                busy = true
                return
            }
            // 기다리는 동안에는 액터를 놓아 준다(그래야 release 가 들어올 수 있다).
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    func release() {
        busy = false
    }
}

@MainActor
final class HLSDownloadManager: ObservableObject {
    @Published private(set) var progress: Double = 0
    @Published private(set) var status = String(localized: "等待下载")
    @Published private(set) var outputURL: URL?
    @Published private(set) var isDownloading = false
    @Published private(set) var conversionWarning: String?

    private var keyCache: [URL: Data] = [:]
    private var lastTaskDirectory: URL?
    /// 本次下载保留分片的时长总和；广告被摘掉后 MP4 容器时长会虚长，用它来判定封装是否完整。
    private var expectedContentSeconds: Double?

    /// 마스터 재생목록을 읽다가 "오디오가 별도 트랙"으로 확인된 화질 재생목록 주소.
    /// 화질을 골라 그 주소만 대기열에 넣어도 다운로드 시작 때 경고할 수 있게 앱 실행 동안 기억한다.
    private static var separateAudioPlaylistURLs = Set<String>()
    /// 오래된 작업 폴더 정리. 앱 실행당 한 번만 돌리고, 모든 다운로드가 끝나기를 기다린 뒤 시작한다.
    private static var stalePurgeTask: Task<Void, Never>?

    private static func rememberSeparateAudio(in playlist: HLSPlaylist) {
        for variant in playlist.variants where variant.hasSeparateAudio {
            separateAudioPlaylistURLs.insert(variant.url.absoluteString)
        }
    }

    func inspectPlaylist(_ url: URL, cookies: [HTTPCookie] = [], referer: URL? = nil) async throws -> HLSInspection {
        status = String(localized: "解析播放列表…")
        let fetched = try await fetchText(url, cookies: cookies, referer: referer)
        let parsed = try HLSParser.parse(fetched.text, baseURL: fetched.finalURL)
        Self.rememberSeparateAudio(in: parsed)
        return HLSInspection(
            variants: parsed.variants,
            segmentCount: parsed.segments.count,
            duration: parsed.segments.reduce(0) { $0 + $1.duration },
            isEndList: parsed.variants.isEmpty ? parsed.isEndList : true,
            hasSeparateAudio: parsed.variants.contains { $0.hasSeparateAudio }
        )
    }

    func variants(for url: URL, cookies: [HTTPCookie] = [], referer: URL? = nil) async throws -> [HLSVariant] {
        try await inspectPlaylist(url, cookies: cookies, referer: referer).variants
    }

    func start(url: URL, cookies: [HTTPCookie] = [], fileName: String? = nil, stripMarkedAds: Bool = true, referer: URL? = nil) async throws -> URL {
        guard !isDownloading else { throw HLSDownloadError.alreadyDownloading }
        isDownloading = true
        progress = 0
        outputURL = nil
        conversionWarning = nil
        keyCache.removeAll()
        status = String(localized: "读取播放列表…")
        defer { isDownloading = false }
        MemoryDiagnostics.log("HLS 다운로드 시작")

        // 실패·취소로 남은 작업 폴더 중 3일 넘게 손대지 않은 것을 지운다(이어받기용이라 즉시 지우지는 않는다).
        if Self.stalePurgeTask == nil {
            Self.stalePurgeTask = Task.detached(priority: .utility) {
                HLSDownloadManager.purgeStaleTaskDirectories()
            }
        }
        if let purge = Self.stalePurgeTask {
            await purge.value
        }

        var playlistURL = url
        var playlist: HLSPlaylist?
        var separateAudio = Self.separateAudioPlaylistURLs.contains(url.absoluteString)
        for _ in 0..<4 {
            let fetched = try await fetchText(playlistURL, cookies: cookies, referer: referer)
            let parsed = try HLSParser.parse(fetched.text, baseURL: fetched.finalURL)
            Self.rememberSeparateAudio(in: parsed)
            if parsed.variants.isEmpty {
                playlist = parsed
                break
            }
            guard let best = parsed.variants.first else { throw HLSDownloadError.unsupportedPlaylist }
            if best.hasSeparateAudio { separateAudio = true }
            playlistURL = best.url
            status = String(localized: "选择清晰度：\(best.resolution ?? String(localized: "自动"))")
        }

        guard let mediaPlaylist = playlist else { throw HLSDownloadError.unsupportedPlaylist }
        guard mediaPlaylist.isEndList else { throw HLSDownloadError.livePlaylist }
        guard !mediaPlaylist.segments.isEmpty else { throw HLSParserError.emptyPlaylist }
        let markedAdCount = mediaPlaylist.segments.filter(\.isAd).count
        let downloadSegments = mediaPlaylist.segments.filter { !stripMarkedAds || !$0.isAd }
        guard !downloadSegments.isEmpty else { throw HLSDownloadError.emptyDownload }

        // 지원하지 않는 암호화는 조각을 다 받은 뒤가 아니라 여기서 바로 걸러낸다.
        // (아래 조립 단계의 검사와 같은 조건이다.)
        var checkedMap: HLSMap?
        for segment in downloadSegments {
            if let map = segment.map, map != checkedMap {
                if let key = segment.key {
                    guard key.method == "AES-128", key.keyFormat == "identity", key.iv != nil else {
                        throw HLSDownloadError.unsupportedEncryption
                    }
                }
                checkedMap = map
            }
            if let key = segment.key {
                guard key.method == "AES-128", key.keyFormat == "identity", key.url != nil else {
                    throw HLSDownloadError.unsupportedEncryption
                }
            }
        }

        if mediaPlaylist.adDetectionSuppressed {
            await AppDiagnostics.shared.log("HLSAds", "광고로 판정된 조각이 전체의 30%를 넘어 오판으로 보고 광고 제거를 적용하지 않음")
        }
        // 오디오가 별도 재생목록에만 있으면 영상만 받게 된다. 조용히 무음 파일을 만들지 않도록 경고를 남긴다.
        let audioWarning: String? = separateAudio
            ? String(localized: "이 영상은 오디오가 별도 트랙이라 소리 없이 저장될 수 있습니다")
            : nil
        if let audioWarning {
            conversionWarning = audioWarning
            await AppDiagnostics.shared.log("HLSAudio", "별도 오디오 트랙 감지: \(audioWarning)")
        }

        if stripMarkedAds && markedAdCount > 0 {
            status = String(localized: "已识别 \(markedAdCount) 个广告分片，正在跳过…")
        }

        let hasMap = downloadSegments.contains { $0.map != nil }
        let ext = hasMap ? "mp4" : "ts"
        let safeBase = Self.safeFileName(fileName ?? url.deletingPathExtension().lastPathComponent)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var filename = "\(safeBase).\(ext)"
        var destination = documents.appendingPathComponent(filename)
        var suffix = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            filename = "\(safeBase) (\(suffix)).\(ext)"
            destination = documents.appendingPathComponent(filename)
            suffix += 1
        }
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw HLSDownloadError.invalidResponse
        }
        let output = try FileHandle(forWritingTo: destination)
        var preserveDestination = false
        defer {
            try? output.close()
            if !preserveDestination { try? FileManager.default.removeItem(at: destination) }
        }

        let total = downloadSegments.count
        let taskDirectory = persistentTaskDirectory(for: playlistURL)
        lastTaskDirectory = taskDirectory
        try FileManager.default.createDirectory(at: taskDirectory, withIntermediateDirectories: true)
        var signatureLines: [String] = []
        signatureLines.reserveCapacity(downloadSegments.count)
        for segment in downloadSegments {
            let range: String
            if let byteRange = segment.byteRange {
                range = String(byteRange.offset) + ":" + String(byteRange.length)
            } else {
                range = "-"
            }

            let key: String
            if let encryption = segment.key {
                let keyURL = encryption.url?.absoluteString ?? "-"
                let iv = encryption.iv?.base64EncodedString() ?? "sequence-iv"
                key = encryption.method + ":" + keyURL + ":" + iv + ":" + encryption.keyFormat
            } else {
                key = "clear"
            }

            let map: String
            if let initialization = segment.map {
                let offset = initialization.byteRange?.offset ?? 0
                let length = initialization.byteRange?.length ?? 0
                map = initialization.url.absoluteString + ":" + String(offset) + ":" + String(length)
            } else {
                map = "-"
            }

            let line = String(segment.sequence) + "|" + segment.url.absoluteString + "|" + range + "|" + key + "|" + map
            signatureLines.append(line)
        }
        let signature = signatureLines.joined(separator: "\n")
        let signatureURL = taskDirectory.appendingPathComponent("playlist.signature")
        if let saved = try? String(contentsOf: signatureURL, encoding: String.Encoding.utf8), saved != signature {
            try? FileManager.default.removeItem(at: taskDirectory)
            try FileManager.default.createDirectory(at: taskDirectory, withIntermediateDirectories: true)
        }
        try signature.write(to: signatureURL, atomically: true, encoding: String.Encoding.utf8)

        status = String(localized: "并发下载分片…")
        var completed = 0
        try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            var nextIndex = 0
            // 설정 › 다운로드에서 고른 동시 연결 수(1~6). 한 번에 하나만 받아 주는 사이트는 1로 둔다.
            let concurrency = HLSRequestDefaults.segmentConcurrency
            while nextIndex < min(concurrency, total) {
                let index = nextIndex
                let segment = downloadSegments[index]
                group.addTask {
                    try await self.downloadSegmentToCache(
                        segment, index: index, directory: taskDirectory, cookies: cookies, referer: referer
                    )
                }
                nextIndex += 1
            }
            while let _ = try await group.next() {
                completed += 1
                self.progress = Double(completed) / Double(total) * 0.75
                if nextIndex < total {
                    let index = nextIndex
                    let segment = downloadSegments[index]
                    // 처음 묶음 뒤에 들어가는 조각도 Referer 를 똑같이 붙인다.
                    // (예전에는 여기서 빠져서, 동시 연결 수보다 뒤에 있는 조각이 Referer 없이 요청되어 거부당했다.)
                    group.addTask {
                        try await self.downloadSegmentToCache(
                            segment, index: index, directory: taskDirectory, cookies: cookies, referer: referer
                        )
                    }
                    nextIndex += 1
                }
            }
        }

        status = String(localized: "后台按顺序组装视频…")
        MemoryDiagnostics.log("HLS 조각 조립 시작(\(total)개)")
        var lastMap: HLSMap?
        var discontinuityOffsets: [UInt64] = []
        // 逐片把 PTS 拉直：源站剪掉内容/我们摘掉广告后，正文的时间戳会凭空跳一大段，
        // 这种洞会让 VLC 封出「容器 189 秒、视频 82 秒」的坏 MP4。
        let timelineShaper = TSTimelineShaper()
        for (index, segment) in downloadSegments.enumerated() {
            try Task.checkCancellation()
            if let map = segment.map, map != lastMap {
                let mapTemp = try await fetchTemporaryFile(map.url, range: map.byteRange, cookies: cookies, referer: referer)
                defer { try? FileManager.default.removeItem(at: mapTemp.fileURL) }
                var mapKeyData: Data?
                if let key = segment.key {
                    guard key.method == "AES-128", key.keyFormat == "identity", key.iv != nil else {
                        throw HLSDownloadError.unsupportedEncryption
                    }
                    mapKeyData = try await fetchKey(key, cookies: cookies, referer: referer)
                }
                let mapIV = segment.key?.iv
                try await Task.detached(priority: .utility) {
                    if let mapKeyData, let mapIV {
                        let bytes = try Self.readDownloadedBytes(mapTemp, range: map.byteRange)
                        let clear = try Self.decryptAES128(bytes, key: mapKeyData, iv: mapIV)
                        try output.write(contentsOf: clear)
                    } else {
                        try Self.appendDownloadedFile(mapTemp, range: map.byteRange, to: output)
                    }
                }.value
                lastMap = map
            }
            let cached = cachedSegmentURL(index: index, directory: taskDirectory)
            let statusCode = (try? String(contentsOf: cachedStatusURL(index: index, directory: taskDirectory), encoding: .utf8))
                .flatMap(Int.init) ?? 200
            let item = (fileURL: cached, statusCode: statusCode)
            var segmentKeyData: Data?
            var segmentIV: Data?
            if let key = segment.key {
                guard key.method == "AES-128", key.keyFormat == "identity", key.url != nil else {
                    throw HLSDownloadError.unsupportedEncryption
                }
                segmentKeyData = try await fetchKey(key, cookies: cookies, referer: referer)
                segmentIV = key.iv ?? Self.sequenceIV(segment.sequence)
            }
            // 이 조각을 쓰기 직전의 파일 위치. 분할 여부는 아래에서 이 조각의 타임라인 보정이 끝난 뒤에 판단한다.
            let segmentStartOffset = output.offsetInFile
            try await Task.detached(priority: .utility) {
                // 先拿到「落盘前的明文」，逐片检查内容，再一次性写出去：
                // 被拦截/签名过期时服务器常回 200 + 空内容或网页，这种片子拼进 TS
                // 只会让 AVFoundation 在后面报 Cannot Open，问题被拖到很远的地方。
                let clear: Data
                if let segmentKeyData, let segmentIV {
                    let encrypted = try Self.readDownloadedBytes(item, range: segment.byteRange)
                    clear = try Self.decryptAES128(encrypted, key: segmentKeyData, iv: segmentIV)
                } else {
                    clear = try Self.readDownloadedBytes(item, range: segment.byteRange)
                }
                let expectsTransportStream = !hasMap
                try Self.checkSegmentPayload(clear, sequence: segment.sequence, expectsTransportStream: expectsTransportStream)
                var payload = clear
                if expectsTransportStream {
                    _ = timelineShaper.shape(&payload, duration: segment.duration)
                }
                try output.write(contentsOf: payload)
            }.value
            // 时间线已经被拉直，就不再把断点交给分段转封装，省一次全片重写。
            // (이 검사는 예전에 보정보다 먼저 실행되어, 이 조각 자체가 보정된 경우를 놓치고 항상 분할 경로로 갔다.)
            if !hasMap, index > 0, segment.startsDiscontinuity, timelineShaper.shiftedSegments == 0 {
                discontinuityOffsets.append(segmentStartOffset)
            }
            progress = 0.75 + Double(index + 1) / Double(total) * 0.25
        }

        try output.synchronize()
        try output.close()
        if timelineShaper.shiftedSegments > 0 {
            await AppDiagnostics.shared.log("HLSRemux", "时间线拉直：\(timelineShaper.shiftedSegments) 个分片平移了 PTS（最后一次 \(String(format: "%.2f", timelineShaper.lastShiftSeconds)) 秒）")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        guard ((attributes[FileAttributeKey.size] as? NSNumber)?.int64Value ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw HLSDownloadError.emptyDownload
        }

        var finalURL = destination
        // 기본은 받은 TS 를 그대로 최종 파일로 둔다(앱 안에서 VLC 로 바로 재생된다).
        // 설정 › 다운로드 › "다운로드 후 자동 MP4 변환"을 켠 경우에만 MP4 로 바꾼다.
        // fMP4(EXT-X-MAP) 스트림은 조립 결과가 이미 .mp4 라 변환하지 않는다.
        let autoRemux = UserDefaults.standard.bool(forKey: HLSRequestDefaults.autoRemuxToMP4Key)
        var remuxFailed = false
        if !hasMap, !autoRemux {
            await AppDiagnostics.shared.log("HLSRemux", "자동 MP4 변환 꺼짐: TS 그대로 저장 \(destination.lastPathComponent)")
        }
        if !hasMap, autoRemux {
            let hasDiscontinuity = mediaPlaylist.segments.contains(where: \.startsDiscontinuity)
            var breakText = ""
            if hasDiscontinuity {
                let leading = mediaPlaylist.segments.prefix { !$0.startsDiscontinuity }
                let seconds = leading.reduce(0) { $0 + $1.duration }
                if seconds > 0 { breakText = String(localized: "（约 \(Self.timecode(seconds)) 处）") }
            }
            status = hasDiscontinuity
                ? String(localized: "检测到 HLS 时间线断点\(breakText)，正在尝试 MP4 转封装并加强校验…")
                : String(localized: "正在尝试 MP4 转封装…")
            expectedContentSeconds = downloadSegments.reduce(0.0) { $0 + max(0, $1.duration) }
            do {
                finalURL = try await remuxTransportStream(
                    destination,
                    discontinuityOffsets: discontinuityOffsets,
                    expectedSeconds: expectedContentSeconds
                )
            } catch {
                // 取消（后台时间到期、用户暂停）不是“转换失败”，往上抛让队列按暂停处理，
                // 否则用户看到的是一句假的“转换失败、已保留 TS”。
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                // 무손실 변환이 안 되면 재인코딩하지 않고 받은 TS 를 그대로 최종 파일로 둔다(다운로드는 성공 처리).
                remuxFailed = true
                finalURL = destination
                let failureWarning = String(localized: "MP4 完整性验证/转换失败，已保留原始 TS 文件：\(Self.detail(of: error))")
                if let audioWarning {
                    conversionWarning = audioWarning + "\n" + failureWarning
                } else {
                    conversionWarning = failureWarning
                }
            }
        }
        outputURL = finalURL
        preserveDestination = true
        // 转封装成功后是否保留中间产物 TS，交给「下载后删除源 TS」这个开关决定（默认删除）。
        // 以前是无条件删，用户想留一份原始 TS 就没机会。
        if finalURL != destination, finalURL.pathExtension.lowercased() == "mp4",
           destination.pathExtension.lowercased() == "ts" {
            let deleteSource = UserDefaults.standard.object(forKey: "hlsDeleteSourceAfterDownload") as? Bool ?? true
            if deleteSource {
                try? FileManager.default.removeItem(at: destination)
            } else {
                await AppDiagnostics.shared.log("HLSRemux", "转封装完成，按设置保留源 TS：\(destination.lastPathComponent)")
            }
        }
        try? FileManager.default.removeItem(at: taskDirectory)
        let adSummary = stripMarkedAds && markedAdCount > 0 ? String(localized: "（已跳过 \(markedAdCount) 个广告分片）") : ""
        // 별도 오디오 경고만 있는 경우를 "변환 실패"로 잘못 표시하지 않도록 실제 변환 실패 여부로 가른다.
        if finalURL.pathExtension.lowercased() == "mp4" {
            status = String(localized: "下载完成（MP4）\(adSummary)")
        } else if remuxFailed, conversionWarning?.contains("时间线断点") == true {
            status = String(localized: "下载完成（TS，保留原始时间线）\(adSummary)")
        } else if remuxFailed {
            status = String(localized: "下载完成（TS，MP4 转换失败）\(adSummary)")
        } else {
            status = String(localized: "下载完成（TS）\(adSummary)")
        }
        return finalURL
    }

    func packageExistingTransportStream(_ sourceURL: URL) async throws -> URL {
        guard sourceURL.pathExtension.lowercased() == "ts",
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw HLSDownloadError.invalidResponse
        }
        expectedContentSeconds = nil
        let result = try await remuxTransportStream(sourceURL, discontinuityOffsets: [], expectedSeconds: nil)
        outputURL = result
        return result
    }

    func discardResumeCache() {
        if let directory = lastTaskDirectory {
            try? FileManager.default.removeItem(at: directory)
            lastTaskDirectory = nil
        }
    }

    /// Application Support/HLSDownloadTasks 아래에서 마지막 수정이 `maxAge`(기본 3일)보다 오래된 작업 폴더를 지운다.
    /// 실패·취소한 다운로드의 조각이 이어받기용으로 남는데, 다시 시도하지 않으면 영영 디스크를 차지하기 때문이다.
    nonisolated static func purgeStaleTaskDirectories(olderThan maxAge: TimeInterval = 3 * 24 * 60 * 60) {
        let fileManager = FileManager.default
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let root = support.appendingPathComponent("HLSDownloadTasks", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: []
        ) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]),
                  values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? fileManager.removeItem(at: entry)
        }
    }

    private static func safeFileName(_ value: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\\\:?%*|\"<>")
            .union(.controlCharacters)
        let cleaned = value.components(separatedBy: forbidden).filter { !$0.isEmpty }.joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let shortened = String(cleaned.prefix(100))
        return shortened.isEmpty ? "Video" : shortened
    }

    private func persistentTaskDirectory(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HLSDownloadTasks", isDirectory: true)
        return root.appendingPathComponent(digest, isDirectory: true)
    }

    private func cachedSegmentURL(index: Int, directory: URL) -> URL {
        directory.appendingPathComponent(String(format: "segment-%06d.bin", index))
    }

    private func cachedStatusURL(index: Int, directory: URL) -> URL {
        directory.appendingPathComponent(String(format: "segment-%06d.status", index))
    }

    private func downloadSegmentToCache(
        _ segment: HLSSegment, index: Int, directory: URL, cookies: [HTTPCookie], referer: URL?
    ) async throws -> (Int, Int) {
        let destination = cachedSegmentURL(index: index, directory: directory)
        let statusFile = cachedStatusURL(index: index, directory: directory)
        if FileManager.default.fileExists(atPath: destination.path),
           let raw = try? String(contentsOf: statusFile, encoding: .utf8),
           let status = Int(raw),
           (200..<300).contains(status),
           let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value,
           size > 0 {
            let validRange: Bool
            if let range = segment.byteRange {
                if status == 206 { validRange = size == range.length }
                else if status == 200 { validRange = size >= range.offset + range.length }
                else { validRange = false }
            } else { validRange = true }
            if validRange { return (index, status) }
        }
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.removeItem(at: statusFile)

        var lastError: Error = HLSDownloadError.invalidResponse
        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                let temp = try await fetchTemporaryFile(segment.url, range: segment.byteRange, cookies: cookies, referer: referer)
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temp.fileURL, to: destination)
                try String(temp.statusCode).write(to: statusFile, atomically: true, encoding: .utf8)
                return (index, temp.statusCode)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                lastError = error
                if attempt < 3 {
                    try await Task.sleep(for: .seconds(attempt))
                }
            }
        }
        throw lastError
    }

    /// TS → MP4 무손실 변환. 자동 변환과 수동 변환이 모두 여기로 들어온다.
    /// 앱 전체에서 한 번에 하나만 돌도록 `RemuxGate` 자리를 얻은 뒤에 시작하고, 끝나면(실패·취소 포함) 돌려준다.
    private func remuxTransportStream(_ sourceURL: URL, discontinuityOffsets: [UInt64], expectedSeconds: Double?) async throws -> URL {
        let statusBeforeWaiting = status
        if await RemuxGate.shared.isBusy {
            status = "다른 파일의 MP4 변환이 끝나기를 기다리는 중…"
            await AppDiagnostics.shared.log("HLSRemux", "변환 대기(다른 변환 진행 중)：\(sourceURL.lastPathComponent)")
        }
        try await RemuxGate.shared.acquire()
        do {
            try await waitForMemoryHeadroom(sourceURL)
            status = statusBeforeWaiting
            MemoryDiagnostics.log("MP4 변환 시작 \(sourceURL.lastPathComponent)")
            let result = try await performRemux(sourceURL, discontinuityOffsets: discontinuityOffsets, expectedSeconds: expectedSeconds)
            MemoryDiagnostics.log("MP4 변환 끝(성공) \(result.lastPathComponent)")
            await RemuxGate.shared.release()
            return result
        } catch {
            MemoryDiagnostics.log("MP4 변환 끝(실패·취소) \(sourceURL.lastPathComponent)")
            await RemuxGate.shared.release()
            throw error
        }
    }

    /// 메모리 경고 직후라면 바로 변환하지 않고 3초 간격으로 최대 60초까지 기다린다.
    /// 그래도 여유가 없으면 그냥 진행한다(변환이 실패해도 원본 TS 는 남는다).
    private func waitForMemoryHeadroom(_ sourceURL: URL) async throws {
        guard MemoryDiagnostics.isUnderPressure else { return }
        status = "메모리가 부족해 MP4 변환을 잠시 기다리는 중…"
        await AppDiagnostics.shared.log("HLSRemux", "메모리 부족: 변환 대기 시작 \(sourceURL.lastPathComponent)")
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            if !MemoryDiagnostics.isUnderPressure {
                await AppDiagnostics.shared.log("HLSRemux", "메모리 여유 회복: 변환 진행")
                return
            }
        }
        await AppDiagnostics.shared.log("HLSRemux", "메모리 부족이 60초 넘게 이어져 그대로 변환 진행")
    }

    private func performRemux(_ sourceURL: URL, discontinuityOffsets: [UInt64], expectedSeconds: Double?) async throws -> URL {
        var destination = sourceURL.deletingPathExtension().appendingPathExtension("mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            destination = sourceURL.deletingLastPathComponent().appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(8)).mp4")
        }
        try? FileManager.default.removeItem(at: destination)
        do {
            let boundaries = Array(Set(discontinuityOffsets)).sorted()
            if boundaries.isEmpty {
                let asset = AVURLAsset(url: sourceURL)
                try await exportAssetToMP4(asset, destination: destination, expectedSeconds: expectedSeconds)
                try await Self.validateRemuxedVideo(destination, sourceURL: sourceURL, expectedSeconds: expectedSeconds)
                return destination
            }

            status = String(localized: "检测到时间线断点，正在分段转封装…")
            let temporaryDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("HLSRemux-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

            // TS 전체를 복사하는 무거운 작업이라 메인 액터 밖에서 돌린다.
            let chunks = try await Task.detached(priority: .utility) {
                try Self.splitTransportStream(sourceURL, boundaries: boundaries, into: temporaryDirectory)
            }.value
            var chunkMP4s: [URL] = []
            for (index, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                status = String(localized: "分段转封装：\(index + 1)/\(chunks.count)")
                let partMP4 = temporaryDirectory.appendingPathComponent("part-\(index + 1).mp4")
                let asset = AVURLAsset(url: chunk)
                try await exportAssetToMP4(asset, destination: partMP4, expectedSeconds: nil)
                try await Self.validateRemuxedVideo(partMP4, sourceURL: chunk, expectedSeconds: nil)
                chunkMP4s.append(partMP4)
            }

            status = String(localized: "正在合并 MP4 时间线…")
            try await Self.mergeMP4Segments(chunkMP4s, destination: destination)
            try await Self.validateRemuxedVideo(destination, sourceURL: sourceURL, expectedSeconds: expectedSeconds)
            return destination
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // 무손실 변환(직통·VLC·구간별)이 모두 안 되면 재인코딩(H.264/AAC 트랜스코딩)은 하지 않는다.
            // 재인코딩은 메모리를 많이 써서 앱이 강제 종료되는 원인이었다. 원본 TS 는 지우지 않고 그대로 둔다.
            let remuxError = error
            try? FileManager.default.removeItem(at: destination)
            let summary = await Self.describeSource(sourceURL)
            // 진단용으로 파일 앞부분(최대 2MB)을 읽는다. 메인 액터 밖에서 돌린다.
            let audit = await Task.detached(priority: .utility) {
                Self.auditTransportStream(sourceURL)
            }.value
            let message = "무손실 MP4 변환 실패: \(Self.detail(of: remuxError)). 원본 스트림: \(summary). 파일: \(audit). 원본 TS 는 그대로 남아 있고 앱에서 바로 재생됩니다."
            await AppDiagnostics.shared.log("HLSRemux", message)
            throw NSError(domain: "HLSRemuxLossless", code: 1, userInfo: [
                NSLocalizedDescriptionKey: message
            ])
        }
    }

    private func exportAssetToMP4(_ asset: AVAsset, destination: URL, expectedSeconds: Double? = nil) async throws {
        var errors: [String] = []
        // 先试 AVAssetReader + AVAssetWriter 直通：不经过导出会话，
        // 能绕开导出会话对该 TS 的拒绝（-11800，连 Passthrough 预设都不可用）。
        if let urlAsset = asset as? AVURLAsset, urlAsset.url.isFileURL {
            do {
                try await Self.passthroughRemux(sourceURL: urlAsset.url, destination: destination)
                return
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                errors.append(String(localized: "reader/writer 直通: \(Self.detail(of: error))"))
                try? FileManager.default.removeItem(at: destination)
            }

            // AVFoundation 连轨道都读不出来时（loadTracks 抛 Cannot Open），
            // 换成 VLC 自己的 demuxer/muxer 封装——同一个文件 VLC 能播就能封。
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("VLCRemux-\(UUID().uuidString).mp4")
            // 취소로 빠져나갈 때도 임시 파일이 남지 않게 한다(성공 시에는 이미 옮겨져서 지울 것이 없다).
            defer { try? FileManager.default.removeItem(at: staged) }
            let vlcRemuxer = VLCTSRemuxer()
            do {
                _ = try await vlcRemuxer.remux(source: urlAsset.url, destination: staged, timeout: 1800)
                // 大文件收尾慢：解析失败先别判死，多给几轮时间。
                var validationError: Error?
                for attempt in 0..<8 {
                    do {
                        try await Self.validateRemuxedVideo(staged, expectedSeconds: expectedSeconds)
                        validationError = nil
                        break
                    } catch {
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        validationError = error
                        if attempt < 7 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                    }
                }
                if let validationError { throw validationError }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: staged, to: destination)
                return
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                errors.append(String(localized: "VLC 直封: \(Self.detail(of: error))"))
                // 진단용으로 파일 끝부분(최대 8MB)을 읽는다. 메인 액터 밖에서 돌린다.
                let stagedAudit = await Task.detached(priority: .utility) {
                    Self.auditMP4(staged)
                }.value
                errors.append(String(localized: "VLC 产物: \(stagedAudit)"))
                try? FileManager.default.removeItem(at: staged)
            }
        }

        // 마지막으로 내보내기 세션의 Passthrough(무손실)만 시도한다.
        // HighestQuality/MediumQuality 는 재인코딩이라 메모리를 많이 써서 뺐다.
        let compatible = AVAssetExportSession.exportPresets(compatibleWith: asset)
        let presets = [AVAssetExportPresetPassthrough]
            .filter { compatible.contains($0) }
        guard !presets.isEmpty else {
            let detail = errors.isEmpty ? "" : errors.joined(separator: " | ") + String(localized: "；")
            throw NSError(domain: "HLSRemuxExporter", code: 4, userInfo: [
                NSLocalizedDescriptionKey: detail + "AVFoundation Passthrough(무손실) MP4 내보내기를 쓸 수 없음"
            ])
        }
        for preset in presets {
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: destination)
            guard let exporter = AVAssetExportSession(asset: asset, presetName: preset),
                  exporter.supportedFileTypes.contains(.mp4) else {
                errors.append("\(preset): MP4 export unsupported")
                continue
            }
            exporter.outputURL = destination
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    exporter.exportAsynchronously {
                        switch exporter.status {
                        case .completed: continuation.resume(returning: ())
                        case .failed, .cancelled:
                            let e = exporter.error as NSError?
                            let detail = e.map { "\($0.domain) code=\($0.code): \($0.localizedDescription)" } ?? "no underlying error"
                            continuation.resume(throwing: NSError(domain: "HLSRemuxExporter", code: e?.code ?? 1,
                                userInfo: [NSLocalizedDescriptionKey: "\(preset) failed status=\(exporter.status.rawValue): \(detail)"]))
                        default:
                            continuation.resume(throwing: NSError(domain: "HLSRemuxExporter", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "Unexpected export status \(exporter.status.rawValue)"]))
                        }
                    }
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0 else { throw HLSDownloadError.emptyDownload }
                return
            } catch {
                errors.append("\(preset): \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: destination)
            }
        }
        throw NSError(domain: "HLSRemuxExporter", code: 3,
            userInfo: [NSLocalizedDescriptionKey: "AVFoundation MP4 export failed: " + errors.joined(separator: " | ")])
    }

    /// 直接把压缩样本从 TS 搬到 MP4，不重编码，也不经过 AVAssetExportSession。
    nonisolated private static func passthroughRemux(sourceURL: URL, destination: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw remuxError(String(localized: "源文件没有视频轨道"))
        }
        let videoFormats = try await videoTrack.load(.formatDescriptions)
        let videoRange = try await videoTrack.load(.timeRange)
        var startTime = videoRange.start
        let audioTrack = (try await asset.loadTracks(withMediaType: .audio)).first
        var audioFormats: [CMFormatDescription] = []
        if let audioTrack {
            audioFormats = try await audioTrack.load(.formatDescriptions)
            // 两条轨起点可能差几十毫秒，取更早的那个，避免剪掉开头。
            let audioStart = try await audioTrack.load(.timeRange).start
            if CMTimeCompare(audioStart, startTime) < 0 { startTime = audioStart }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try pumpRemux(
                        asset: asset,
                        videoTrack: videoTrack,
                        videoHint: videoFormats.first,
                        audioTrack: audioTrack,
                        audioHint: audioFormats.first,
                        startTime: startTime,
                        destination: destination
                    )
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw remuxError(String(localized: "直通写出的 MP4 为空")) }
    }

    nonisolated private static func pumpRemux(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        videoHint: CMFormatDescription?,
        audioTrack: AVAssetTrack?,
        audioHint: CMFormatDescription?,
        startTime: CMTime,
        destination: URL
    ) throws {
        try? FileManager.default.removeItem(at: destination)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)

        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoHint)
        videoInput.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOutput) else { throw remuxError(String(localized: "读取器不接受该视频轨")) }
        reader.add(videoOutput)
        guard writer.canAdd(videoInput) else {
            throw remuxError(String(localized: "写入器不接受该视频编码（\(describe(videoHint))），MP4 容器无法承载"))
        }
        writer.add(videoInput)

        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if let audioTrack {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioHint)
            input.expectsMediaDataInRealTime = false
            // 音频装不进 MP4 就只搬视频，至少不整体失败。
            if reader.canAdd(output), writer.canAdd(input) {
                reader.add(output)
                writer.add(input)
                audioOutput = output
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            throw remuxError(String(localized: "无法开始写 MP4：\(writer.error?.localizedDescription ?? String(localized: "未知原因"))"))
        }
        writer.startSession(atSourceTime: startTime)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw remuxError(String(localized: "无法读取源文件：\(reader.error?.localizedDescription ?? String(localized: "未知原因"))"))
        }

        let queue = DispatchQueue(label: "app.hls.remux.pump")
        let group = DispatchGroup()
        var failure: Error?
        let lock = NSLock()

        func startPump(_ output: AVAssetReaderTrackOutput, _ input: AVAssetWriterInput) {
            group.enter()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    lock.lock()
                    let stopped = failure != nil
                    lock.unlock()
                    if stopped {
                        input.markAsFinished()
                        group.leave()
                        return
                    }

                    guard let sample = output.copyNextSampleBuffer() else {
                        input.markAsFinished()
                        group.leave()
                        return
                    }
                    if !input.append(sample) {
                        lock.lock()
                        failure = remuxError(String(localized: "写入样本失败：\(writer.error?.localizedDescription ?? String(localized: "未知原因"))"))
                        lock.unlock()
                        reader.cancelReading()
                        input.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }

        startPump(videoOutput, videoInput)
        if let audioOutput, let audioInput { startPump(audioOutput, audioInput) }

        // 兜底：写入器卡死时不能无限等，直接放弃这条路径交给后面的预设。
        if group.wait(timeout: .now() + 900) == .timedOut {
            reader.cancelReading()
            writer.cancelWriting()
            throw remuxError(String(localized: "直通超时（900 秒），写入器未完成"))
        }

        lock.lock()
        let pending = failure
        lock.unlock()
        if let pending {
            reader.cancelReading()
            writer.cancelWriting()
            throw pending
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw remuxError(String(localized: "读取中途失败：\(reader.error?.localizedDescription ?? String(localized: "未知原因"))"))
        }

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw remuxError(String(localized: "MP4 写盘未完成（status=\(writer.status.rawValue)）：\(writer.error?.localizedDescription ?? String(localized: "未知原因"))"))
        }
    }

    nonisolated private static func remuxError(_ message: String) -> NSError {
        NSError(domain: "HLSRemuxReaderWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// 失败信息里只写 localizedDescription 没法定位，把 domain/code 和底层错误一起带上。
    nonisolated private static func detail(of error: Error) -> String {
        let ns = error as NSError
        var text = "\(ns.domain) code=\(ns.code): \(ns.localizedDescription)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += String(localized: "；底层 \(underlying.domain) code=\(underlying.code): \(underlying.localizedDescription)")
        }
        return text
    }

    /// 逐片自检：空内容、或被拦截后回 200 的网页，都在这里当场报出来。
    /// 这种片子拼进 TS 之后只会让 AVFoundation 报 Cannot Open，问题被拖到很远的地方。
    nonisolated private static func checkSegmentPayload(_ data: Data, sequence: Int, expectsTransportStream: Bool) throws {
        guard !data.isEmpty else {
            throw NSError(domain: "HLSSegmentCheck", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "第 \(sequence) 片解密后是空内容（服务器回 0 字节或签名已过期）")
            ])
        }
        guard expectsTransportStream, let first = data.first, first == 0x3C else { return }
        let preview = (String(data: data.prefix(160), encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        throw NSError(domain: "HLSSegmentCheck", code: 2, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "第 \(sequence) 片是网页不是视频（被拦截或要求登录）：\(preview)")
        ])
    }

    /// VLC 产物自检：有 ftyp 但没有 moov，就是索引没写完。
    nonisolated private static func auditMP4(_ url: URL) -> String {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard size > 0, let handle = try? FileHandle(forReadingFrom: url) else {
            return size == 0 ? String(localized: "没有产物（0 B）") : String(localized: "\(size) B，打不开")
        }
        defer { try? handle.close() }
        var headText = ""
        do {
            if let head = try handle.read(upToCount: 24) {
                headText = String(data: head, encoding: .ascii)?
                    .replacingOccurrences(of: "\0", with: ".") ?? ""
            }
        } catch {}
        var tags: [String] = []
        let window: Int64 = 8 * 1024 * 1024
        let start = size > window ? size - window : 0
        do {
            try handle.seek(toOffset: UInt64(start))
            if let tail = try handle.readToEnd() {
                for tag in ["ftyp", "moov", "mdat", "mvhd", "free"] where tail.range(of: Data(tag.utf8)) != nil {
                    tags.append(tag)
                }
            }
        } catch {}
        return String(localized: "\(size) B，头部「\(headText)」，尾部 8 MB 含 [\(tags.joined(separator: ","))]")
    }

    /// 只读文件头和长度，用来判断写出来的 TS 本身是不是对齐的。
    nonisolated private static func auditTransportStream(_ url: URL) -> String {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return String(localized: "\(size) B，打不开")
        }
        defer { try? handle.close() }
        let head: Data
        do {
            head = try handle.read(upToCount: 188 * 4) ?? Data()
        } catch {
            head = Data()
        }
        let firstByte = head.first.map { String(format: "0x%02X", $0) } ?? String(localized: "空")
        var pids: [String] = []
        var index = 0
        while index < 3, (index + 1) * 188 <= head.count {
            let base = index * 188
            let pid = (UInt16(head[base + 1] & 0x1f) << 8) | UInt16(head[base + 2])
            pids.append(String(format: "0x%04X", pid))
            index += 1
        }
        return String(localized: "\(size) B，188 整除余 \(size % 188)，首字节 \(firstByte)，前三个 PID \(pids.joined(separator: ","))，节目流 \(Self.describeProgramStreams(url))")
    }

    /// 自己解 PAT/PMT 拿到 stream_type：AVFoundation 读不了 TS，
    /// 这里就不能靠它判断编码，否则换成 HEVC 片源都看不出来。
    nonisolated private static func describeProgramStreams(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return String(localized: "未知") }
        defer { try? handle.close() }
        var buffer = Data()
        do {
            if let head = try handle.read(upToCount: 2 * 1024 * 1024) { buffer = head }
        } catch {
            return String(localized: "未知")
        }
        var pmtPID: Int?
        var streams: [String] = []
        var offset = 0
        while offset + 188 <= buffer.count {
            let packet = buffer.subdata(in: offset..<(offset + 188))
            offset += 188
            guard packet[0] == 0x47 else { continue }
            let payloadStart = packet[1] & 0x40 != 0
            let pid = (Int(packet[1] & 0x1f) << 8) | Int(packet[2])
            let adaptation = (packet[3] >> 4) & 0x03
            guard adaptation == 1 || adaptation == 3, payloadStart else { continue }
            var start = 4
            if adaptation == 3 {
                start += 1 + Int(packet[4])
            }
            guard start + 4 < 188 else { continue }
            let payload = packet.subdata(in: start..<188)
            let pointer = Int(payload[0])
            let base = 1 + pointer
            guard base + 12 < payload.count else { continue }
            let tableID = payload[base]
            if pid == 0, tableID == 0x00, pmtPID == nil {
                pmtPID = (Int(payload[base + 10] & 0x1f) << 8) | Int(payload[base + 11])
            } else if let target = pmtPID, pid == target, tableID == 0x02 {
                let programInfoLength = (Int(payload[base + 10] & 0x0f) << 8) | Int(payload[base + 11])
                let sectionLength = (Int(payload[base + 1] & 0x0f) << 8) | Int(payload[base + 2])
                let sectionEnd = min(base + 3 + sectionLength - 4, payload.count)
                var cursor = base + 12 + programInfoLength
                while cursor + 5 <= sectionEnd {
                    let streamType = payload[cursor]
                    let esPID = (Int(payload[cursor + 1] & 0x1f) << 8) | Int(payload[cursor + 2])
                    let esInfoLength = (Int(payload[cursor + 3] & 0x0f) << 8) | Int(payload[cursor + 4])
                    streams.append("\(String(format: "0x%04X", esPID))=\(streamTypeName(streamType))")
                    cursor += 5 + esInfoLength
                }
                if !streams.isEmpty { break }
            }
        }
        return streams.isEmpty ? String(localized: "PMT 未解析") : streams.joined(separator: ",")
    }

    /// mm:ss / h:mm:ss，用在断点位置提示里。
    nonisolated private static func timecode(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    nonisolated private static func streamTypeName(_ type: UInt8) -> String {
        switch type {
        case 0x1B: return "H.264"
        case 0x24: return "HEVC"
        case 0x02: return "MPEG-2"
        case 0x0F: return "AAC(ADTS)"
        case 0x11: return "AAC(LATM)"
        case 0x03, 0x04: return "MP3/MPEG-Audio"
        case 0x81: return "AC-3"
        case 0x87: return "E-AC-3"
        default: return String(format: "0x%02X", type)
        }
    }

    /// 供失败信息使用：把 codec/profile/分辨率/像素格式、采样率/声道压成一行。
    nonisolated private static func describeSource(_ url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        var parts: [String] = []
        if let video = (try? await asset.loadTracks(withMediaType: .video))?.first,
           let format = try? await video.load(.formatDescriptions).first {
            parts.append(describe(format))
        }
        if let audio = (try? await asset.loadTracks(withMediaType: .audio))?.first,
           let format = try? await audio.load(.formatDescriptions).first {
            parts.append(describe(format))
        }
        return parts.isEmpty ? String(localized: "无法读取轨道信息") : parts.joined(separator: " + ")
    }

    nonisolated private static func describe(_ format: CMFormatDescription?) -> String {
        guard let format else { return String(localized: "未知格式") }
        let code = fourCC(CMFormatDescriptionGetMediaSubType(format))
        switch CMFormatDescriptionGetMediaType(format) {
        case kCMMediaType_Video:
            let size = CMVideoFormatDescriptionGetDimensions(format)
            let profile = describeVideoProfile(format)
            return "\(code) \(size.width)x\(size.height)\(profile.isEmpty ? "" : " " + profile)"
        case kCMMediaType_Audio:
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                let rate = Int(asbd.mSampleRate.rounded())
                return "\(code) \(rate)Hz \(Int(asbd.mChannelsPerFrame))ch"
            }
            return code
        default:
            return code
        }
    }

    nonisolated private static func describeVideoProfile(_ format: CMFormatDescription) -> String {
        // iOS 26 SDK 没暴露 ProfileLevel 的 Swift 常量，按后缀从扩展字典里取；
        // 取不到就只报 codec，不影响转封装主流程。
        guard let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any],
              let level = extensions.first(where: { $0.key.hasSuffix("ProfileLevel") })?.value as? Int
        else { return "" }
        let profile = (level >> 16) & 0xff
        var parts: [String] = []
        switch profile {
        case 66: parts.append("Baseline")
        case 77: parts.append("Main")
        case 88: parts.append("Extended")
        case 100: parts.append("High")
        case 110: parts.append("High10")
        case 122: parts.append("High422")
        case 244: parts.append("High444")
        default: parts.append("profile=\(profile)")
        }
        let levelIDC = level & 0xff
        if levelIDC > 0 { parts.append("L\(Double(levelIDC) / 10.0)") }
        return parts.joined(separator: " ")
    }

    nonisolated private static func fourCC(_ value: FourCharCode) -> String {
        let scalars = [24, 16, 8, 0].map { shift -> Character in
            let byte = UInt8((value >> UInt32(shift)) & 0xff)
            return (32...126).contains(byte) ? Character(UnicodeScalar(byte)) : "?"
        }
        return String(scalars)
    }

    nonisolated private static func splitTransportStream(_ sourceURL: URL, boundaries: [UInt64], into directory: URL) throws -> [URL] {
        let size = (try FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let validBoundaries = boundaries.filter { $0 > 0 && $0 < size }
        let offsets = [UInt64(0)] + validBoundaries + [size]
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        var chunks: [URL] = []

        for index in 0..<(offsets.count - 1) {
            let start = offsets[index]
            var remaining = offsets[index + 1] - start
            guard remaining > 0 else { continue }
            let destination = directory.appendingPathComponent("part-\(index + 1).ts")
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw HLSDownloadError.invalidResponse
            }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            try input.seek(toOffset: start)
            while remaining > 0 {
                let amount = Int(min(UInt64(1024 * 1024), remaining))
                let data = try input.read(upToCount: amount) ?? Data()
                guard !data.isEmpty else { throw HLSDownloadError.invalidRange }
                try output.write(contentsOf: data)
                remaining -= UInt64(data.count)
            }
            try output.synchronize()
            chunks.append(destination)
        }
        guard chunks.count > 1 else { throw HLSDownloadError.invalidRange }
        return chunks
    }

    private static func mergeMP4Segments(_ segments: [URL], destination: URL) async throws {
        guard !segments.isEmpty else { throw HLSDownloadError.emptyDownload }
        let composition = AVMutableComposition()
        guard let videoCompositionTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { throw HLSDownloadError.invalidResponse }
        let audioCompositionTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        )
        var cursor = CMTime.zero

        for segmentURL in segments {
            let asset = AVURLAsset(url: segmentURL)
            let sourceVideoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let sourceVideoTrack = sourceVideoTracks.first else {
                throw NSError(domain: "HLSRemux", code: 10, userInfo: [NSLocalizedDescriptionKey: String(localized: "分段 MP4 缺少视频轨道")])
            }
            let videoRange = try await sourceVideoTrack.load(.timeRange)
            try videoCompositionTrack.insertTimeRange(videoRange, of: sourceVideoTrack, at: cursor)

            if let audioCompositionTrack {
                let sourceAudioTracks = try await asset.loadTracks(withMediaType: .audio)
                if let sourceAudioTrack = sourceAudioTracks.first {
                    let audioRange = try await sourceAudioTrack.load(.timeRange)
                    try audioCompositionTrack.insertTimeRange(audioRange, of: sourceAudioTrack, at: cursor)
                }
            }
            cursor = CMTimeAdd(cursor, videoRange.duration)
        }

        try? FileManager.default.removeItem(at: destination)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw HLSDownloadError.invalidResponse
        }
        exporter.outputURL = destination
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    continuation.resume(returning: ())
                case .failed, .cancelled:
                    continuation.resume(throwing: exporter.error ?? NSError(
                        domain: "HLSRemux",
                        code: 11,
                        userInfo: [NSLocalizedDescriptionKey: String(localized: "分段 MP4 合并失败")]
                    ))
                default:
                    continuation.resume(throwing: NSError(
                        domain: "HLSRemux",
                        code: 12,
                        userInfo: [NSLocalizedDescriptionKey: String(localized: "MP4 合并未正常完成")]
                    ))
                }
            }
        }
    }

    private static func validateRemuxedVideo(_ url: URL, sourceURL: URL? = nil, expectedSeconds: Double? = nil) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks)
        guard let videoTrack = tracks.first(where: { $0.mediaType == .video }) else {
            throw NSError(domain: "HLSRemuxValidation", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "转换结果没有视频轨道")])
        }
        let assetDuration = CMTimeGetSeconds(try await asset.load(.duration))
        let videoRange = try await videoTrack.load(.timeRange)
        let videoDuration = CMTimeGetSeconds(videoRange.duration)
        // 广告分片被摘掉以后，正文的 PTS 会在中间空出一大段，MP4 容器时长按时间轴算
        // 就会虚长（例如视频 82 秒 / 文件 189 秒），这并不是索引损坏。
        // 下载时我们知道保留分片的时长总和，用它对得上就算封装完整。
        let matchesContainer = assetDuration.isFinite && videoDuration >= assetDuration * 0.90
        var matchesContent = false
        if let expectedSeconds, expectedSeconds > 1 {
            let tolerance = max(5, expectedSeconds * 0.15)
            matchesContent = abs(videoDuration - expectedSeconds) <= tolerance
        }
        guard assetDuration.isFinite, videoDuration.isFinite, videoDuration > 0,
              matchesContainer || matchesContent else {
            let expectedText = expectedSeconds.map { String(localized: "，分片总时长 \(Int($0)) 秒") } ?? ""
            throw NSError(domain: "HLSRemuxValidation", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "视频轨道时长明显短于文件总时长（视频 \(Int(max(0, videoDuration))) 秒 / 文件 \(Int(max(0, assetDuration))) 秒\(expectedText)）")])
        }
        if !matchesContainer, matchesContent {
            await AppDiagnostics.shared.log("HLSRemux", "容器时长含广告缺口：视频 \(Int(videoDuration)) 秒 / 文件 \(Int(assetDuration)) 秒，按分片总时长 \(Int(expectedSeconds ?? 0)) 秒判定通过")
        }
        if let sourceURL {
            // 源 TS 打不开是另一件事，不能让它把「输出 MP4 是否合格」的结论带偏：
            // 读不到源音频轨就跳过音频比对，而不是直接判失败。
            let source = AVURLAsset(url: sourceURL)
            if let sourceAudioTracks = try? await source.loadTracks(withMediaType: .audio),
               !sourceAudioTracks.isEmpty {
                let outputAudioTracks = try await asset.loadTracks(withMediaType: .audio)
                guard let audioTrack = outputAudioTracks.first else {
                    throw NSError(domain: "HLSRemuxValidation", code: 7, userInfo: [NSLocalizedDescriptionKey: String(localized: "原始 TS 含音频，但 MP4 输出缺少音频轨道")])
                }
                let audioRange = try await audioTrack.load(.timeRange)
                let audioDuration = CMTimeGetSeconds(audioRange.duration)
                guard audioDuration.isFinite, audioDuration > 0,
                      audioDuration >= assetDuration * 0.80 else {
                    throw NSError(domain: "HLSRemuxValidation", code: 8, userInfo: [NSLocalizedDescriptionKey: String(localized: "MP4 音频轨道时长异常或明显不完整")])
                }
            }
        }
        // 抽样解码头尾两段：以前是整片 32BGRA 全解，500 MB 的片子会把主线程
        // 焊死几分钟，系统看门狗直接杀进程（表现为“卡死→闪退”）。
        _ = try await Self.decodeWindows(url)
    }

    /// 头 3 秒 + 尾 3 秒各解若干帧，跑在后台线程，代价和片长无关。
    nonisolated private static func decodeWindows(_ url: URL) async throws -> Int {
        try await Task.detached(priority: .utility) { () -> Int in
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first else {
                throw NSError(domain: "HLSRemuxValidation", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "转换结果没有视频轨道")])
            }
            let duration = CMTimeGetSeconds(asset.duration)
            guard duration.isFinite, duration > 0 else {
                throw NSError(domain: "HLSRemuxValidation", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "转换结果没有有效时长")])
            }
            let span = CMTime(seconds: 3, preferredTimescale: 600)
            let windows: [CMTimeRange] = [
                CMTimeRange(start: .zero, duration: span),
                CMTimeRange(start: CMTime(seconds: max(0, duration - 3), preferredTimescale: 600), duration: span)
            ]
            var decoded = 0
            for window in windows {
                let reader = try AVAssetReader(asset: asset)
                reader.timeRange = window
                let output = AVAssetReaderTrackOutput(
                    track: track,
                    outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                )
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw NSError(domain: "HLSRemuxValidation", code: 3, userInfo: [NSLocalizedDescriptionKey: String(localized: "无法建立视频解码读取器")])
                }
                reader.add(output)
                guard reader.startReading() else {
                    throw reader.error ?? NSError(domain: "HLSRemuxValidation", code: 4, userInfo: [NSLocalizedDescriptionKey: String(localized: "视频解码器无法启动")])
                }
                var windowFrames = 0
                while let sample = output.copyNextSampleBuffer() {
                    if let pixelBuffer = CMSampleBufferGetImageBuffer(sample),
                       CVPixelBufferGetWidth(pixelBuffer) > 0,
                       CVPixelBufferGetHeight(pixelBuffer) > 0 {
                        decoded += 1
                        windowFrames += 1
                    }
                    if windowFrames >= 90 {
                        reader.cancelReading()
                        break
                    }
                }
                if reader.status == .failed {
                    throw reader.error ?? NSError(domain: "HLSRemuxValidation", code: 6, userInfo: [NSLocalizedDescriptionKey: String(localized: "MP4 解码校验失败")])
                }
            }
            guard decoded > 0 else {
                throw NSError(domain: "HLSRemuxValidation", code: 5, userInfo: [NSLocalizedDescriptionKey: String(localized: "MP4 视频轨道存在但画面解码失败")])
            }
            return decoded
        }.value
    }

    private func fetchText(_ url: URL, cookies: [HTTPCookie], referer: URL?) async throws -> (text: String, finalURL: URL) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        applyRequestHeaders(cookies: cookies, referer: referer, for: url, to: &request)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HLSDownloadError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw HLSDownloadError.httpStatus(http.statusCode) }
        guard let text = String(data: data, encoding: .utf8) else { throw HLSDownloadError.invalidResponse }
        return (text, http.url ?? url)
    }

    private func fetchKey(_ key: HLSKey, cookies: [HTTPCookie], referer: URL?) async throws -> Data {
        guard let url = key.url else { throw HLSDownloadError.unsupportedEncryption }
        if let cached = keyCache[url] { return cached }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        applyRequestHeaders(cookies: cookies, referer: referer, for: url, to: &request)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HLSDownloadError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw HLSDownloadError.httpStatus(http.statusCode) }
        guard data.count == kCCKeySizeAES128 else { throw HLSDownloadError.invalidKey }
        keyCache[url] = data
        return data
    }

    private func fetchTemporaryFile(_ url: URL, range: HLSByteRange?, cookies: [HTTPCookie], referer: URL?) async throws -> (fileURL: URL, statusCode: Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        applyRequestHeaders(cookies: cookies, referer: referer, for: url, to: &request)
        if let range {
            request.setValue("bytes=\(range.offset)-\(range.offset + range.length - 1)", forHTTPHeaderField: "Range")
        }
        let (fileURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw HLSDownloadError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw HLSDownloadError.httpStatus(http.statusCode) }
        if range != nil && http.statusCode != 200 && http.statusCode != 206 {
            throw HLSDownloadError.invalidRange
        }
        let downloadedSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard downloadedSize > 0 else {
            try? FileManager.default.removeItem(at: fileURL)
            throw HLSDownloadError.emptyDownload
        }
        if let range, http.statusCode == 206, downloadedSize != range.length {
            try? FileManager.default.removeItem(at: fileURL)
            throw HLSDownloadError.invalidRange
        }
        return (fileURL, http.statusCode)
    }

    nonisolated private static func appendDownloadedFile(_ item: (fileURL: URL, statusCode: Int), range: HLSByteRange?, to output: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: item.fileURL)
        defer { try? input.close() }

        var remaining: Int64?
        if let range {
            if item.statusCode == 200 {
                try input.seek(toOffset: UInt64(range.offset))
            }
            remaining = range.length
        }

        while true {
            let requested = remaining.map { Int(min(Int64(1024 * 1024), $0)) } ?? (1024 * 1024)
            if requested == 0 { break }
            let chunk = try input.read(upToCount: requested) ?? Data()
            if chunk.isEmpty { break }
            try output.write(contentsOf: chunk)
            if let count = remaining {
                remaining = count - Int64(chunk.count)
            }
        }
        if let remaining, remaining != 0 { throw HLSDownloadError.invalidRange }
    }

    nonisolated private static func readDownloadedBytes(_ item: (fileURL: URL, statusCode: Int), range: HLSByteRange?) throws -> Data {
        let input = try FileHandle(forReadingFrom: item.fileURL)
        defer { try? input.close() }
        if let range {
            if item.statusCode == 200 { try input.seek(toOffset: UInt64(range.offset)) }
            guard let data = try input.read(upToCount: Int(range.length)), data.count == Int(range.length) else {
                throw HLSDownloadError.invalidRange
            }
            return data
        }
        return try Data(contentsOf: item.fileURL, options: [.mappedIfSafe])
    }


    /// 재생목록·키·map·조각 요청에 공통으로 붙이는 헤더: Cookie, 모바일 Safari User-Agent,
    /// 그리고 감지된 페이지 주소가 있으면 Referer와 그 origin의 Origin.
    private func applyRequestHeaders(cookies: [HTTPCookie], referer: URL?, for url: URL, to request: inout URLRequest) {
        applyCookies(cookies, for: url, to: &request)
        request.setValue(HLSRequestDefaults.userAgent, forHTTPHeaderField: "User-Agent")
        if let referer, let origin = HLSRequestDefaults.origin(of: referer) {
            // 브라우저 기본 정책(strict-origin-when-cross-origin)과 같게 보낸다:
            // 같은 출처면 전체 주소, 다른 출처면 출처만. Origin 은 다른 출처일 때만 붙는다.
            if HLSRequestDefaults.origin(of: url) == origin {
                request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
            } else {
                request.setValue(origin + "/", forHTTPHeaderField: "Referer")
                request.setValue(origin, forHTTPHeaderField: "Origin")
            }
        }
    }

    private func applyCookies(_ cookies: [HTTPCookie], for url: URL, to request: inout URLRequest) {
        guard let host = url.host?.lowercased() else { return }
        let matching = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let domainMatches = host == domain || host.hasSuffix("." + domain)
            let pathMatches = url.path.hasPrefix(cookie.path)
            let secureMatches = !cookie.isSecure || url.scheme?.lowercased() == "https"
            return domainMatches && pathMatches && secureMatches
        }
        if let cookieHeader = HTTPCookie.requestHeaderFields(with: matching)["Cookie"] {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
    }

    nonisolated private static func sequenceIV(_ sequence: Int) -> Data {
        var value = UInt64(max(0, sequence)).bigEndian
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: &value) { raw in
            bytes.replaceSubrange(8..<16, with: raw)
        }
        return Data(bytes)
    }

    nonisolated private static func decryptAES128(_ input: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else {
            throw HLSDownloadError.invalidKey
        }
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var moved: size_t = 0
        let outputCapacity = output.count
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                input.withUnsafeBytes { inputBytes in
                    output.withUnsafeMutableBytes { outputBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            inputBytes.baseAddress,
                            input.count,
                            outputBytes.baseAddress,
                            outputCapacity,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw HLSDownloadError.invalidResponse }
        return Data(output.prefix(Int(moved)))
    }
}
