import Foundation

enum HLSParserError: LocalizedError {
    case invalidURL
    case emptyPlaylist
    case invalidIV

    var errorDescription: String? {
        switch self {
        case .invalidURL: return String(localized: "播放列表包含无效的媒体地址")
        case .emptyPlaylist: return String(localized: "播放列表为空或没有可下载的分片")
        case .invalidIV: return String(localized: "재생목록의 암호화 IV 값을 해석할 수 없습니다")
        }
    }
}

enum HLSParser {
    static func parse(_ text: String, baseURL: URL) throws -> HLSPlaylist {
        let normalizedText = text.replacingOccurrences(of: "\u{FEFF}", with: "")
        let lines = normalizedText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first(where: { !$0.isEmpty }) == "#EXTM3U" else { throw HLSParserError.emptyPlaylist }

        var variants: [HLSVariant] = []
        var segments: [HLSSegment] = []
        var pendingVariant: [String: String]?
        var pendingDuration = 0.0
        var pendingRange: String?
        var currentKey: HLSKey?
        var currentMap: HLSMap?
        var mediaSequence = 0
        var nextSequence = 0
        var rangeEnds: [String: Int64] = [:]
        var isEndList = false
        var pendingDiscontinuity = false
        var isAdBreak = false
        var adBreakRemaining: Double?
        // 현재 광고 구간에서 이미 광고로 표시한 조각 수. 길이가 없는 구간을 다음 DISCONTINUITY에서 끝낼 때 쓴다.
        var adBreakSegmentCount = 0
        // 화질(variants)과 같은 순서로 쌓는 AUDIO 그룹 이름.
        var variantAudioGroups: [String?] = []
        // URI가 있는(= 별도 재생목록인) 오디오 그룹 / URI 없는(= 영상에 섞여 있는) 항목이 있는 그룹.
        var audioGroupsWithURI = Set<String>()
        var audioGroupsMuxed = Set<String>()

        for line in lines where !line.isEmpty {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
                nextSequence = mediaSequence
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingVariant = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                // 탐색용 I-프레임 전용 재생목록이다. 일반 화질이 아니므로 화질 목록에 넣지 않는다.
                continue
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                if (attrs["TYPE"] ?? "").uppercased() == "AUDIO", let group = attrs["GROUP-ID"] {
                    if let uri = attrs["URI"], !uri.isEmpty {
                        audioGroupsWithURI.insert(group)
                    } else {
                        audioGroupsMuxed.insert(group)
                    }
                }
            } else if line.hasPrefix("#EXTINF:") {
                let raw = String(line.dropFirst("#EXTINF:".count)).components(separatedBy: ",").first ?? "0"
                pendingDuration = Double(raw) ?? 0
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    currentKey = nil
                } else {
                    let keyURL = attrs["URI"].flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
                    let keyFormat = attrs["KEYFORMAT"] ?? "identity"
                    var keyIV: Data?
                    if let rawIV = attrs["IV"] {
                        // IV가 적혀 있는데 해석하지 못하면 순번 IV로 조용히 바꾸지 않고 오류로 처리한다.
                        guard let parsedIV = parseIV(rawIV) else { throw HLSParserError.invalidIV }
                        keyIV = parsedIV
                    }
                    currentKey = HLSKey(method: method, url: keyURL, iv: keyIV, keyFormat: keyFormat)
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                guard let rawURL = attrs["URI"], let mapURL = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL else {
                    throw HLSParserError.invalidURL
                }
                let range = attrs["BYTERANGE"].flatMap { parseRange($0, uri: mapURL.absoluteString, ends: &rangeEnds) }
                currentMap = HLSMap(url: mapURL, byteRange: range)
            } else if line.hasPrefix("#EXT-X-CUE-OUT-CONT") {
                // 광고 구간이 계속된다는 표시. 이미 구간 안이면 남은 길이를 건드리지 않는다.
                if !isAdBreak {
                    isAdBreak = true
                    adBreakRemaining = nil
                    adBreakSegmentCount = 0
                }
            } else if line.hasPrefix("#EXT-X-CUE-OUT") || line.hasPrefix("#EXT-X-SCTE35-OUT:") {
                isAdBreak = true
                adBreakSegmentCount = 0
                adBreakRemaining = cueOutDuration(line)
            } else if line.hasPrefix("#EXT-X-CUE-IN") || line.hasPrefix("#EXT-X-SCTE35-IN:") {
                isAdBreak = false
                adBreakRemaining = nil
            } else if line.hasPrefix("#EXT-X-DATERANGE:") {
                // 확실한 신호만 광고로 본다: SCTE35-OUT 속성, 또는 CLASS가 알려진 광고용 값과 정확히 같을 때.
                // "ad"가 들어간 단어 전부를 잡는 부분 문자열 일치는 쓰지 않는다.
                let attrs = attributes(String(line.dropFirst("#EXT-X-DATERANGE:".count)))
                let rangeClass = (attrs["CLASS"] ?? "").lowercased()
                // X-ASSET-URI/X-ASSET-LIST가 있는 인터스티셜은 광고가 별도 자산이라 이 재생목록의 조각은 본편이다.
                let isInlineInterstitial = knownAdDateRangeClasses.contains(rangeClass)
                    && attrs["X-ASSET-URI"] == nil && attrs["X-ASSET-LIST"] == nil
                if attrs["SCTE35-OUT"] != nil || isInlineInterstitial {
                    isAdBreak = true
                    adBreakSegmentCount = 0
                    adBreakRemaining = positiveDuration(attrs["DURATION"] ?? attrs["PLANNED-DURATION"])
                } else if attrs["SCTE35-IN"] != nil {
                    isAdBreak = false
                    adBreakRemaining = nil
                }
            } else if line == "#EXT-X-DISCONTINUITY" {
                pendingDiscontinuity = true
                // 길이를 모르는 광고 구간은 (조각을 하나 이상 지난 뒤) 다음 불연속 지점에서 끝낸다.
                if isAdBreak, adBreakRemaining == nil, adBreakSegmentCount > 0 {
                    isAdBreak = false
                }
            } else if line == "#EXT-X-ENDLIST" {
                isEndList = true
            } else if !line.hasPrefix("#") {
                guard let mediaURL = URL(string: line, relativeTo: baseURL)?.absoluteURL else {
                    throw HLSParserError.invalidURL
                }
                if let attrs = pendingVariant {
                    let bandwidth = Int(attrs["AVERAGE-BANDWIDTH"] ?? attrs["BANDWIDTH"] ?? "0") ?? 0
                    variants.append(HLSVariant(
                        url: mediaURL,
                        bandwidth: bandwidth,
                        resolution: attrs["RESOLUTION"]
                    ))
                    variantAudioGroups.append(attrs["AUDIO"])
                    pendingVariant = nil
                    continue
                }

                let range = pendingRange.flatMap { parseRange($0, uri: mediaURL.absoluteString, ends: &rangeEnds) }
                segments.append(HLSSegment(
                    id: segments.count,
                    sequence: nextSequence,
                    url: mediaURL,
                    duration: pendingDuration,
                    byteRange: range,
                    key: currentKey,
                    map: currentMap,
                    startsDiscontinuity: pendingDiscontinuity,
                    isAd: isAdBreak
                ))
                if isAdBreak { adBreakSegmentCount += 1 }
                if let remaining = adBreakRemaining {
                    let nextRemaining = max(0, remaining - pendingDuration)
                    adBreakRemaining = nextRemaining
                    if nextRemaining <= 0 { isAdBreak = false; adBreakRemaining = nil }
                }
                nextSequence += 1
                pendingDuration = 0
                pendingRange = nil
                pendingDiscontinuity = false
            }
        }

        if !variants.isEmpty {
            // EXT-X-MEDIA는 STREAM-INF 뒤에 올 수도 있어서, 별도 오디오 여부는 다 읽은 뒤에 판정한다.
            var resolvedVariants = variants
            for index in resolvedVariants.indices where index < variantAudioGroups.count {
                if let group = variantAudioGroups[index],
                   audioGroupsWithURI.contains(group), !audioGroupsMuxed.contains(group) {
                    resolvedVariants[index].hasSeparateAudio = true
                }
            }
            return HLSPlaylist(variants: resolvedVariants.sorted { $0.bandwidth > $1.bandwidth }, segments: [], mediaSequence: mediaSequence, isEndList: isEndList)
        }
        guard !segments.isEmpty else { throw HLSParserError.emptyPlaylist }
        let markedSegments = markLikelyAdSegments(segments)
        let safeguarded = suppressingImplausibleAds(markedSegments)
        return HLSPlaylist(
            variants: [],
            segments: safeguarded.segments,
            mediaSequence: mediaSequence,
            isEndList: isEndList,
            adDetectionSuppressed: safeguarded.suppressed
        )
    }

    /// CLASS 값이 정확히 일치할 때만 광고로 보는, 알려진 광고용 DATERANGE 분류.
    private static let knownAdDateRangeClasses: Set<String> = ["com.apple.hls.interstitial"]

    /// 디렉터리 이름이 정확히 일치할 때만 광고로 보는 경로 구성요소.
    private static let adDirectoryNames: Set<String> = [
        "ad", "ads", "advert", "adverts", "advertisement", "advertisements",
        "preroll", "pre-roll", "midroll", "mid-roll", "postroll", "post-roll",
        "vast", "commercial", "commercials"
    ]

    private static func positiveDuration(_ raw: String?) -> Double? {
        guard let raw, let value = Double(raw.trimmingCharacters(in: .whitespaces)),
              value.isFinite, value > 0 else { return nil }
        return value
    }

    /// `#EXT-X-CUE-OUT:30` 과 `#EXT-X-CUE-OUT:DURATION=30` 두 형태를 모두 읽는다. 길이가 없으면 nil.
    private static func cueOutDuration(_ line: String) -> Double? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let raw = String(line[line.index(after: colon)...])
        let firstToken = raw.split(separator: ",").first.map(String.init)
        if let value = positiveDuration(firstToken) { return value }
        return positiveDuration(attributes(raw)["DURATION"])
    }

    /// 광고로 판정된 조각의 총 길이가 전체의 30%를 넘으면 오판으로 보고 광고 표시를 모두 해제한다.
    private static func suppressingImplausibleAds(_ segments: [HLSSegment]) -> (segments: [HLSSegment], suppressed: Bool) {
        let adSegments = segments.filter { $0.isAd }
        guard !adSegments.isEmpty else { return (segments, false) }
        let totalDuration = segments.reduce(0.0) { $0 + max(0, $1.duration) }
        let adDuration = adSegments.reduce(0.0) { $0 + max(0, $1.duration) }
        let fraction: Double
        if totalDuration > 0 {
            fraction = adDuration / totalDuration
        } else {
            fraction = Double(adSegments.count) / Double(segments.count)
        }
        guard fraction > 0.30 else { return (segments, false) }
        let cleared = segments.map { segment in
            HLSSegment(
                id: segment.id,
                sequence: segment.sequence,
                url: segment.url,
                duration: segment.duration,
                byteRange: segment.byteRange,
                key: segment.key,
                map: segment.map,
                startsDiscontinuity: segment.startsDiscontinuity,
                isAd: false
            )
        }
        return (cleared, true)
    }

    private static func markLikelyAdSegments(_ segments: [HLSSegment]) -> [HLSSegment] {
        // 只按“明确证据”判广告，不单凭 CDN/host 变化下结论——正文换 CDN 很常见。
        // 这里的两条证据都带互证：加密状态 + 目录身份 + 时长占比。
        // URL 휴리스틱은 부분 문자열이 아니라 디렉터리 이름(경로 구성요소)의 정확 일치로만 본다.
        var adIndices = Set<Int>()
        for (index, segment) in segments.enumerated() {
            let directories = segment.url.pathComponents.dropLast().map { $0.lowercased() }
            if directories.contains(where: { adDirectoryNames.contains($0) }) { adIndices.insert(index) }
        }
        guard segments.count > 1 else { return applying(adIndices, to: segments) }

        // 按 EXT-X-DISCONTINUITY 切块，逐块判定
        var blocks: [[Int]] = []
        for (index, segment) in segments.enumerated() {
            if segment.startsDiscontinuity || blocks.isEmpty { blocks.append([]) }
            blocks[blocks.count - 1].append(index)
        }
        func duration(_ block: [Int]) -> Double { block.reduce(0) { $0 + segments[$1].duration } }
        func encryptedFraction(_ block: [Int]) -> Double {
            guard !block.isEmpty else { return 0 }
            return Double(block.filter { segments[$0].key != nil }.count) / Double(block.count)
        }
        func signature(_ index: Int) -> String {
            let url = segments[index].url
            return (url.host ?? "") + url.deletingLastPathComponent().path
        }

        let total = segments.reduce(0) { $0 + $1.duration }
        if let body = blocks.max(by: { duration($0) < duration($1) }) {
            let bodySignature = body.first.map(signature) ?? ""
            let bodyEncrypted = encryptedFraction(body)
            for block in blocks where block.count >= 2 && block != body {
                let blockDuration = duration(block)
                let blockSignature = block.first.map(signature) ?? ""
                // 硬证据：整块明文，而正文是加密的——这类站的广告就是明文挂另一台 CDN
                if encryptedFraction(block) == 0, bodyEncrypted > 0.5 {
                    adIndices.formUnion(block)
                    continue
                }
                // 软证据：≤30 秒的短插播 + 目录身份不同 + 只占全长一小段
                if blockDuration <= 30, blockSignature != bodySignature, total >= blockDuration * 3 {
                    adIndices.formUnion(block)
                }
            }
        }
        return applying(adIndices, to: segments)
    }

    private static func applying(_ adIndices: Set<Int>, to segments: [HLSSegment]) -> [HLSSegment] {
        segments.enumerated().map { index, segment in
            HLSSegment(
                id: segment.id,
                sequence: segment.sequence,
                url: segment.url,
                duration: segment.duration,
                byteRange: segment.byteRange,
                key: segment.key,
                map: segment.map,
                startsDiscontinuity: segment.startsDiscontinuity,
                isAd: segment.isAd || adIndices.contains(index)
            )
        }
    }

    private static func attributes(_ source: String) -> [String: String] {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for character in source {
            if character == "\"" { quoted.toggle() }
            if character == "," && !quoted {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { parts.append(current) }

        var result: [String: String] = [:]
        for part in parts {
            guard let equal = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<equal]).trimmingCharacters(in: .whitespaces)
            var value = String(part[part.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value.removeFirst()
                value.removeLast()
            }
            result[key] = value
        }
        return result
    }

    private static func parseRange(_ raw: String, uri: String, ends: inout [String: Int64]) -> HLSByteRange? {
        let values = raw.split(separator: "@", maxSplits: 1).compactMap { Int64($0) }
        guard let length = values.first, length > 0 else { return nil }
        let offset = values.count > 1 ? values[1] : (ends[uri] ?? 0)
        guard offset >= 0 else { return nil }
        ends[uri] = offset + length
        return HLSByteRange(length: length, offset: offset)
    }

    private static func parseIV(_ raw: String) -> Data? {
        var hex = raw.lowercased().replacingOccurrences(of: "0x", with: "")
        if hex.count > 32 { hex = String(hex.suffix(32)) }
        if hex.count % 2 == 1 { hex = "0" + hex }
        if hex.count < 32 { hex = String(repeating: "0", count: 32 - hex.count) + hex }
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let value = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(value)
            index = next
        }
        return Data(bytes)
    }
}
