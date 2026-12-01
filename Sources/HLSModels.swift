import Foundation

struct HLSVariant: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let bandwidth: Int
    let resolution: String?
    /// 오디오가 별도 재생목록(EXT-X-MEDIA TYPE=AUDIO + URI)에만 있어, 이 화질만 받으면 무음이 되는 경우 true.
    var hasSeparateAudio: Bool = false
}

struct HLSByteRange: Hashable {
    let length: Int64
    let offset: Int64
}

struct HLSKey: Hashable {
    let method: String
    let url: URL?
    let iv: Data?
    let keyFormat: String
}

struct HLSMap: Hashable {
    let url: URL
    let byteRange: HLSByteRange?
}

struct HLSSegment: Identifiable {
    let id: Int
    let sequence: Int
    let url: URL
    let duration: Double
    let byteRange: HLSByteRange?
    let key: HLSKey?
    let map: HLSMap?
    let startsDiscontinuity: Bool
    let isAd: Bool
}

struct HLSPlaylist {
    let variants: [HLSVariant]
    let segments: [HLSSegment]
    let mediaSequence: Int
    let isEndList: Bool
    /// 광고로 판정된 조각이 전체의 30%를 넘어, 오판으로 보고 광고 표시를 모두 해제한 경우 true.
    var adDetectionSuppressed: Bool = false
}


struct HLSInspection {
    let variants: [HLSVariant]
    let segmentCount: Int
    let duration: Double
    let isEndList: Bool
    /// 선택 가능한 화질 중 하나라도 오디오가 별도 트랙이면 true.
    var hasSeparateAudio: Bool = false
}
