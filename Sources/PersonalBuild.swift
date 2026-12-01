import Foundation

/// 개인 빌드 전용 스위치. 원본 저장소에는 없는 파일이다.
///
/// `upstreamServicesEnabled` 가 false 이면 앱이 원작자 쪽 서버로 스스로 접속하는 경로
/// (자체 업데이트 확인·OTA 설치 등)를 모두 끈다. 사용자가 직접 여는 사이트, 공개 광고 차단
/// 목록 구독, 사용자가 직접 입력한 TVBox/AList 주소는 이 스위치와 무관하다.
enum PersonalBuild {
    static let upstreamServicesEnabled = false
}
