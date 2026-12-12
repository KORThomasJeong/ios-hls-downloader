import Foundation
import MetricKit
import UIKit
import os

extension Notification.Name {
    /// 메모리 경고를 받았을 때 메인 스레드에서 보낸다. 들고 있는 큰 캐시를 비울 곳에서 받는다.
    static let appMemoryPressure = Notification.Name("appMemoryPressure")
}

/// 충돌·강제 종료 원인과 메모리 사용량을 진단 로그에 남긴다.
///
/// - MetricKit: 다음 실행 때 iOS가 넘겨 주는 충돌/멈춤 보고와 하루치 종료 사유 통계.
/// - 메모리: phys_footprint(젯샘이 보는 값)와 os_proc_available_memory()를 같이 적는다.
/// - 메모리 경고: 30초 동안 isUnderPressure 를 켜고, URL 메모리 캐시를 비우고, appMemoryPressure 를 알린다.
/// - 이전 실행이 포그라운드에서 끝났는데 정상 종료 표시가 없으면 비정상 종료로 기록한다.
enum MemoryDiagnostics {
    // MARK: - 공개 API

    /// 앱 시작 때 한 번 부른다. (HLSDownloaderApp.init)
    static func start() {
        guard !started else { return }
        started = true

        checkPreviousSession()
        writeSessionState(.foreground)

        let physicalMB = Double(ProcessInfo.processInfo.physicalMemory) / 1_048_576
        emit("APP", "기기 메모리 \(Int(physicalMB))MB · 버전 \(appVersion)")
        log("앱 시작")

        registerLifecycleObservers()

        // MetricKit 보고 수신 등록, 그리고 이미 와 있던 보고를 한 번 훑는다(중복은 걸러진다).
        MXMetricManager.shared.add(metricReceiver)
        metricQueue.async {
            MemoryDiagnostics.handleDiagnosticPayloads(MXMetricManager.shared.pastDiagnosticPayloads, source: "지난 보고")
            MemoryDiagnostics.handleMetricPayloads(MXMetricManager.shared.pastPayloads, source: "지난 보고")
        }
    }

    /// 지금 메모리 사용량을 진단 로그에 남긴다. 어느 스레드에서 불러도 된다.
    static func log(_ context: String) {
        let footprint = currentFootprintBytes()
        stateLock.lock()
        if let footprint { lastLoggedFootprint = footprint }
        stateLock.unlock()
        if let footprint {
            UserDefaults.standard.set(megabytes(footprint), forKey: Keys.lastFootprintMB)
        }
        emit("MEM", "\(context) footprint=\(footprint.map { formatMB($0) } ?? "?")MB available=\(availableMemoryText())MB")
    }

    /// 메모리 경고를 받은 직후처럼 여유가 없는 상태인지. 백그라운드 스레드에서 읽어도 된다.
    static var isUnderPressure: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let until = pressureUntil else { return false }
        return Date() < until
    }

    /// 현재 phys_footprint(바이트). 젯샘(메모리 한도 강제 종료)은 이 값을 기준으로 한다.
    static func currentFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }

    // MARK: - 내부 상태

    private static var started = false
    private static let stateLock = NSLock()
    /// stateLock 으로 보호.
    private static var pressureUntil: Date?
    /// stateLock 으로 보호.
    private static var lastLoggedFootprint: UInt64 = 0
    /// 메인 스레드에서만 만진다.
    private static var periodicTimer: Timer?
    private static var observerTokens: [NSObjectProtocol] = []

    private static let pressureDuration: TimeInterval = 30
    private static let periodicInterval: TimeInterval = 60
    /// 주기 점검에서는 직전 기록보다 이만큼 넘게 변했을 때만 남긴다.
    private static let periodicThreshold: UInt64 = 50 * 1_048_576

    private static let metricReceiver = MetricKitReceiver()
    /// MetricKit 보고 해석(JSON 파싱)과 중복 확인을 한 줄로 처리하는 큐.
    fileprivate static let metricQueue = DispatchQueue(label: "MemoryDiagnostics.metrics", qos: .utility)

    private enum Keys {
        static let sessionState = "diag.session.state"
        static let sessionUpdatedAt = "diag.session.updatedAt"
        static let sessionVersion = "diag.session.version"
        static let lastFootprintMB = "diag.session.lastFootprintMB"
        static let seenPayloads = "diag.metrickit.seenPayloads"
    }

    private enum SessionState: String {
        case foreground
        case background
        case terminated
    }

    // MARK: - 로그 출력

    /// AppDiagnostics 는 메인 액터라서 항상 메인 큐로 넘겨 적는다.
    private static func emit(_ category: String, _ message: String) {
        DispatchQueue.main.async {
            AppDiagnostics.shared.log(category, message)
        }
    }

    private static func megabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / 1_048_576
    }

    private static func formatMB(_ bytes: UInt64) -> String {
        String(format: "%.0f", megabytes(bytes))
    }

    private static func availableMemoryText() -> String {
        // 시뮬레이터에서는 0 이 나온다.
        let available = os_proc_available_memory()
        return String(format: "%.0f", Double(available) / 1_048_576)
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short)(\(build))"
    }

    // MARK: - 이전 실행 확인

    private static func checkPreviousSession() {
        let defaults = UserDefaults.standard
        guard let raw = defaults.string(forKey: Keys.sessionState) else { return }
        let state = SessionState(rawValue: raw)
        let updatedAt = defaults.object(forKey: Keys.sessionUpdatedAt) as? Date
        let version = defaults.string(forKey: Keys.sessionVersion) ?? "?"
        let lastMB = defaults.object(forKey: Keys.lastFootprintMB) as? Double
        let whenText: String = {
            guard let updatedAt else { return "?" }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.string(from: updatedAt)
        }()
        let memoryText = lastMB.map { String(format: "%.0fMB", $0) } ?? "?"

        switch state ?? .terminated {
        case .foreground:
            emit("CRASH", "이전 실행이 비정상 종료됨 (마지막 상태: 포그라운드, 마지막 기록 \(whenText), 그때 메모리 \(memoryText), 버전 \(version)) — 자세한 원인은 MetricKit 보고가 오면 CRASH 항목으로 남는다")
        case .background:
            emit("APP", "이전 실행은 백그라운드에서 끝남 (마지막 기록 \(whenText), 그때 메모리 \(memoryText)) — iOS가 정리했을 수 있음")
        case .terminated:
            break
        }
    }

    private static func writeSessionState(_ state: SessionState) {
        let defaults = UserDefaults.standard
        defaults.set(state.rawValue, forKey: Keys.sessionState)
        defaults.set(Date(), forKey: Keys.sessionUpdatedAt)
        defaults.set(appVersion, forKey: Keys.sessionVersion)
        if let footprint = currentFootprintBytes() {
            defaults.set(megabytes(footprint), forKey: Keys.lastFootprintMB)
        }
    }

    // MARK: - 앱 상태·메모리 경고

    private static func registerLifecycleObservers() {
        let center = NotificationCenter.default
        observerTokens.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MemoryDiagnostics.writeSessionState(.foreground)
            MemoryDiagnostics.log("앱 활성화")
            MemoryDiagnostics.startPeriodicTimer()
        })
        observerTokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MemoryDiagnostics.stopPeriodicTimer()
            MemoryDiagnostics.log("백그라운드 진입")
            MemoryDiagnostics.writeSessionState(.background)
        })
        observerTokens.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MemoryDiagnostics.stopPeriodicTimer()
            MemoryDiagnostics.writeSessionState(.terminated)
        })
        observerTokens.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MemoryDiagnostics.handleMemoryWarning()
        })
    }

    private static func startPeriodicTimer() {
        periodicTimer?.invalidate()
        let timer = Timer(timeInterval: periodicInterval, repeats: true) { _ in
            MemoryDiagnostics.periodicCheck()
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    private static func stopPeriodicTimer() {
        periodicTimer?.invalidate()
        periodicTimer = nil
    }

    /// 1분마다 재 보고, 직전 기록보다 50MB 넘게 변했을 때만 남긴다. 마지막 값은 비정상 종료 판단용으로 저장한다.
    private static func periodicCheck() {
        guard let footprint = currentFootprintBytes() else { return }
        UserDefaults.standard.set(megabytes(footprint), forKey: Keys.lastFootprintMB)
        UserDefaults.standard.set(Date(), forKey: Keys.sessionUpdatedAt)
        stateLock.lock()
        let previous = lastLoggedFootprint
        stateLock.unlock()
        let delta = footprint > previous ? footprint - previous : previous - footprint
        if delta > periodicThreshold {
            let sign = footprint > previous ? "+" : "-"
            log("주기 점검(변화 \(sign)\(formatMB(delta))MB)")
        }
    }

    private static func handleMemoryWarning() {
        stateLock.lock()
        pressureUntil = Date().addingTimeInterval(pressureDuration)
        stateLock.unlock()
        log("메모리 경고 수신")

        // URLCache 에는 메모리 부분만 비우는 함수가 없어서, 용량을 0 으로 내렸다가 되돌린다(디스크 캐시는 그대로).
        let cache = URLCache.shared
        let memoryCapacity = cache.memoryCapacity
        cache.memoryCapacity = 0
        cache.memoryCapacity = memoryCapacity

        NotificationCenter.default.post(name: .appMemoryPressure, object: nil)

        // 비운 효과가 있었는지 잠시 뒤 한 번 더 잰다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MemoryDiagnostics.log("메모리 경고 5초 후")
        }
    }

    // MARK: - MetricKit

    /// 같은 보고를 두 번 적지 않도록, 처리한 보고의 키를 최근 80개까지 기억한다. metricQueue 에서만 부른다.
    private static func markSeen(_ key: String) -> Bool {
        let defaults = UserDefaults.standard
        var seen = defaults.stringArray(forKey: Keys.seenPayloads) ?? []
        if seen.contains(key) { return false }
        seen.append(key)
        if seen.count > 80 { seen.removeFirst(seen.count - 80) }
        defaults.set(seen, forKey: Keys.seenPayloads)
        return true
    }

    private static func payloadKey(_ kind: String, begin: Date, end: Date, extra: Int) -> String {
        "\(kind)-\(Int(begin.timeIntervalSince1970))-\(Int(end.timeIntervalSince1970))-\(extra)"
    }

    private static func periodText(begin: Date, end: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return "\(formatter.string(from: begin))~\(formatter.string(from: end))"
    }

    fileprivate static func handleDiagnosticPayloads(_ payloads: [MXDiagnosticPayload], source: String) {
        for payload in payloads {
            let crashes = payload.crashDiagnostics ?? []
            let hangs = payload.hangDiagnostics ?? []
            let cpu = payload.cpuExceptionDiagnostics ?? []
            let disk = payload.diskWriteExceptionDiagnostics ?? []
            let launches = payload.appLaunchDiagnostics ?? []
            let total = crashes.count + hangs.count + cpu.count + disk.count + launches.count
            let key = payloadKey("diag", begin: payload.timeStampBegin, end: payload.timeStampEnd, extra: total)
            guard total > 0, markSeen(key) else { continue }

            let period = periodText(begin: payload.timeStampBegin, end: payload.timeStampEnd)
            emit("CRASH", "MetricKit 진단 보고(\(source), \(period)): 충돌 \(crashes.count) · 멈춤 \(hangs.count) · CPU 초과 \(cpu.count) · 디스크 쓰기 초과 \(disk.count) · 느린 실행 \(launches.count)")

            for crash in crashes {
                emit("CRASH", crashSummary(crash))
                emit("CRASH", "충돌 스레드 스택: " + stackSummary(crash.callStackTree, maxFrames: 20))
            }
            for hang in hangs.prefix(3) {
                let seconds = hang.hangDuration.converted(to: .seconds).value
                emit("CRASH", "멈춤 \(String(format: "%.1f", seconds))초 (버전 \(hang.applicationVersion)): " + stackSummary(hang.callStackTree, maxFrames: 8))
            }
            for item in cpu.prefix(3) {
                let cpuSeconds = item.totalCPUTime.converted(to: .seconds).value
                let sampled = item.totalSampledTime.converted(to: .seconds).value
                emit("CRASH", "CPU 사용 초과 \(Int(cpuSeconds))초 / 측정 \(Int(sampled))초 (버전 \(item.applicationVersion)): " + stackSummary(item.callStackTree, maxFrames: 6))
            }
            for item in disk.prefix(3) {
                let written = item.totalWritesCaused.converted(to: .megabytes).value
                emit("CRASH", "디스크 쓰기 초과 \(Int(written))MB (버전 \(item.applicationVersion))")
            }
            for item in launches.prefix(3) {
                let seconds = item.launchDuration.converted(to: .seconds).value
                emit("CRASH", "느린 실행 \(String(format: "%.1f", seconds))초 (버전 \(item.applicationVersion))")
            }
        }
    }

    private static func crashSummary(_ crash: MXCrashDiagnostic) -> String {
        var parts: [String] = ["충돌"]
        parts.append("버전=\(crash.applicationVersion)")
        parts.append("빌드=\(crash.metaData.applicationBuildVersion)")
        parts.append("OS=\(crash.metaData.osVersion)")
        parts.append("기기=\(crash.metaData.deviceType)")
        if let type = crash.exceptionType {
            parts.append("exceptionType=\(type.intValue)(\(exceptionTypeName(type.intValue)))")
        }
        if let code = crash.exceptionCode {
            parts.append("exceptionCode=0x\(String(code.uint64Value, radix: 16))")
        }
        if let signal = crash.signal {
            parts.append("signal=\(signal.intValue)(\(signalName(signal.intValue)))")
        }
        if let reason = crash.terminationReason, !reason.isEmpty {
            parts.append("terminationReason=\(compact(reason, limit: 300))")
        }
        if let region = crash.virtualMemoryRegionInfo, !region.isEmpty {
            parts.append("vmRegion=\(compact(region, limit: 300))")
        }
        if #available(iOS 17.0, *), let reason = crash.exceptionReason {
            parts.append("objcException=\(reason.exceptionName): \(compact(reason.composedMessage, limit: 300))")
        }
        return parts.joined(separator: " ")
    }

    fileprivate static func handleMetricPayloads(_ payloads: [MXMetricPayload], source: String) {
        for payload in payloads {
            let key = payloadKey("metric", begin: payload.timeStampBegin, end: payload.timeStampEnd, extra: 0)
            guard markSeen(key) else { continue }
            let period = periodText(begin: payload.timeStampBegin, end: payload.timeStampEnd)

            var summary = "MetricKit 하루 통계(\(source), \(period), 버전 \(payload.latestApplicationVersion))"
            if let peak = payload.memoryMetrics?.peakMemoryUsage {
                summary += String(format: " 최대 메모리=%.0fMB", peak.converted(to: .megabytes).value)
            }
            emit("METRIC", summary)

            if let exits = payload.applicationExitMetrics {
                let foreground = exits.foregroundExitData
                emit("METRIC", "포그라운드 종료: " + countsText([
                    ("정상", foreground.cumulativeNormalAppExitCount),
                    ("메모리한도", foreground.cumulativeMemoryResourceLimitExitCount),
                    ("잘못된메모리접근", foreground.cumulativeBadAccessExitCount),
                    ("잘못된명령", foreground.cumulativeIllegalInstructionExitCount),
                    ("비정상", foreground.cumulativeAbnormalExitCount),
                    ("워치독", foreground.cumulativeAppWatchdogExitCount),
                ]))
                let background = exits.backgroundExitData
                emit("METRIC", "백그라운드 종료: " + countsText([
                    ("정상", background.cumulativeNormalAppExitCount),
                    ("메모리한도", background.cumulativeMemoryResourceLimitExitCount),
                    ("메모리압박", background.cumulativeMemoryPressureExitCount),
                    ("잘못된메모리접근", background.cumulativeBadAccessExitCount),
                    ("잘못된명령", background.cumulativeIllegalInstructionExitCount),
                    ("비정상", background.cumulativeAbnormalExitCount),
                    ("워치독", background.cumulativeAppWatchdogExitCount),
                    ("CPU한도", background.cumulativeCPUResourceLimitExitCount),
                    ("잠긴파일", background.cumulativeSuspendedWithLockedFileExitCount),
                    ("백그라운드작업시간초과", background.cumulativeBackgroundTaskAssertionTimeoutExitCount),
                ]))
            }
        }
    }

    /// 0 이 아닌 항목만 적는다. 전부 0 이면 "없음".
    private static func countsText(_ items: [(String, Int)]) -> String {
        let nonZero = items.filter { $0.1 > 0 }
        guard !nonZero.isEmpty else { return "없음" }
        return nonZero.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
    }

    private static func compact(_ text: String, limit: Int) -> String {
        let flattened = text
            .replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " | ")
        guard flattened.count > limit else { return flattened }
        return String(flattened.prefix(limit)) + "…"
    }

    /// 콜스택 JSON 전체는 크니까, 충돌한(또는 첫) 스레드의 위쪽 프레임만 "바이너리+0x오프셋" 으로 줄인다.
    /// 앱 바이너리 프레임이 있으면 심볼 복원용 UUID 도 붙인다.
    private static func stackSummary(_ tree: MXCallStackTree, maxFrames: Int) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: tree.jsonRepresentation()) as? [String: Any],
              let stacks = object["callStacks"] as? [[String: Any]],
              !stacks.isEmpty else {
            return "스택 없음"
        }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        guard let roots = stack["callStackRootFrames"] as? [[String: Any]], var frame = roots.first else {
            return "스택 없음"
        }

        let appBinary = Bundle.main.infoDictionary?["CFBundleExecutable"] as? String
        var appUUID: String?
        var frames: [String] = []
        var remaining = 0
        while true {
            if frames.count < maxFrames {
                let name = frame["binaryName"] as? String ?? "?"
                let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value ?? 0
                frames.append("\(name)+0x\(String(offset, radix: 16))")
                if appUUID == nil, let appBinary, name == appBinary {
                    appUUID = frame["binaryUUID"] as? String
                }
            } else {
                remaining += 1
            }
            guard let next = (frame["subFrames"] as? [[String: Any]])?.first else { break }
            frame = next
            if remaining > 500 { break }
        }

        var text = frames.joined(separator: " ← ")
        if remaining > 0 { text += " ← …(\(remaining)개 더)" }
        if let appUUID { text += " [앱 UUID \(appUUID)]" }
        return text
    }

    private static func exceptionTypeName(_ value: Int) -> String {
        switch value {
        case 1: return "EXC_BAD_ACCESS"
        case 2: return "EXC_BAD_INSTRUCTION"
        case 3: return "EXC_ARITHMETIC"
        case 4: return "EXC_EMULATION"
        case 5: return "EXC_SOFTWARE"
        case 6: return "EXC_BREAKPOINT"
        case 10: return "EXC_CRASH"
        case 11: return "EXC_RESOURCE"
        case 12: return "EXC_GUARD"
        default: return "?"
        }
    }

    private static func signalName(_ value: Int) -> String {
        switch value {
        case 4: return "SIGILL"
        case 5: return "SIGTRAP"
        case 6: return "SIGABRT"
        case 7: return "SIGEMT"
        case 8: return "SIGFPE"
        case 9: return "SIGKILL"
        case 10: return "SIGBUS"
        case 11: return "SIGSEGV"
        case 13: return "SIGPIPE"
        case 15: return "SIGTERM"
        default: return "?"
        }
    }
}

/// MetricKit 이 보고를 넘겨 주는 대상. 콜백은 임의의 스레드에서 오므로 전용 큐로 옮겨 처리한다.
private final class MetricKitReceiver: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXMetricPayload]) {
        MemoryDiagnostics.metricQueue.async {
            MemoryDiagnostics.handleMetricPayloads(payloads, source: "수신")
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        MemoryDiagnostics.metricQueue.async {
            MemoryDiagnostics.handleDiagnosticPayloads(payloads, source: "수신")
        }
    }
}
