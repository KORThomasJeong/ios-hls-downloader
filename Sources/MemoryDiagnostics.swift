import Foundation

/// 메모리 진단(자리만 잡아 둔 것). 충돌·메모리 경고 기록은 뒤에서 채운다.
enum MemoryDiagnostics {
    /// 앱 시작 때 한 번 부른다.
    static func start() {}

    /// 지금 메모리 사용량을 진단 로그에 남긴다.
    static func log(_ context: String) {}

    /// 메모리 경고를 받은 직후처럼 여유가 없는 상태인지.
    static var isUnderPressure: Bool { false }
}
