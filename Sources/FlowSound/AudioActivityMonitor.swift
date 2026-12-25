import Foundation

enum AudioActivity: Sendable, Equatable {
    case active
    case quiet
}

enum QuietReason: Sendable, Equatable {
    /// 仍有受监听进程在输出音频，仅采样持续低于保持阈值（如视频中间静音）。
    case signalQuiet
    /// 所有受监听进程均已确认停止音频输出（如语音播完、视频关闭）。
    case sourceIdle
}

enum AudioMonitorStatus: Sendable, Equatable {
    case stopped
    case starting
    case running
    case recovering
    case failed(String)
}

protocol AudioActivityMonitor: AnyObject {
    @MainActor var onActivityChanged: (@MainActor (AudioActivity) -> Void)? { get set }
    @MainActor var onQuietDetected: (@MainActor (_ elapsedQuiet: TimeInterval) -> Void)? { get set }
    @MainActor var onSourceIdleDetected: (@MainActor () -> Void)? { get set }
    @MainActor var onStatusChanged: (@MainActor (AudioMonitorStatus) -> Void)? { get set }

    @MainActor func start(settings: FlowSoundSettings) async throws
    @MainActor func stop()
    @MainActor func isAudioCurrentlyQuiet() -> Bool
}

extension AudioActivityMonitor {
    @MainActor var onQuietDetected: (@MainActor (_ elapsedQuiet: TimeInterval) -> Void)? {
        get { nil }
        set { }
    }
    @MainActor var onSourceIdleDetected: (@MainActor () -> Void)? {
        get { nil }
        set { }
    }
    @MainActor var onStatusChanged: (@MainActor (AudioMonitorStatus) -> Void)? {
        get { nil }
        set { }
    }
    @MainActor func isAudioCurrentlyQuiet() -> Bool { false }
}

protocol SimulatableAudioActivityMonitor: AudioActivityMonitor {
    @MainActor func simulateActive()
    @MainActor func simulateQuiet()
}

enum AudioActivityMonitorError: LocalizedError {
    case processTapUnavailable
    case coreAudioFailure(operation: String, status: OSStatus)
    case missingTapUID
    case missingProcessBundleID
    case invalidFormat

    var errorDescription: String? {
        switch self {
        case .processTapUnavailable:
            "Core Audio process tap monitoring is not wired yet."
        case .coreAudioFailure(let operation, let status):
            "\(operation) failed with Core Audio status \(status) (\(Self.fourCharacterCode(status)))."
        case .missingTapUID:
            "Core Audio did not return a tap UID."
        case .missingProcessBundleID:
            "Core Audio did not return a process bundle identifier."
        case .invalidFormat:
            "Core Audio returned an unsupported tap format."
        }
    }

    private static func fourCharacterCode(_ status: OSStatus) -> String {
        let value = UInt32(bitPattern: status)
        let characters: [UInt8] = [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ]
        guard characters.allSatisfy({ $0 >= 32 && $0 <= 126 }) else {
            return "\(status)"
        }
        return String(bytes: characters, encoding: .macOSRoman) ?? "\(status)"
    }
}

@MainActor final class ManualAudioActivityMonitor: SimulatableAudioActivityMonitor {
    var onActivityChanged: (@MainActor (AudioActivity) -> Void)?

    private(set) var isRunning = false

    func start(settings: FlowSoundSettings) throws {
        isRunning = true
    }

    func stop() {
        isRunning = false
    }

    func simulateActive() {
        guard isRunning else { return }
        onActivityChanged?(.active)
    }

    func simulateQuiet() {
        guard isRunning else { return }
        onActivityChanged?(.quiet)
    }
}
