import CoreAudio
import Foundation

/// Pure timing logic: callers supply monotonic time and validated PCM measurements.
struct AudioSignalDetector {
    private(set) var activity: AudioActivity = .quiet
    private var candidateStartedAt: TimeInterval?
    private var lastAudibleAt: TimeInterval?
    private var quietCandidateStartedAt: TimeInterval?
    private var lastSampleAt: TimeInterval?
    private var hasReportedState = false

    mutating func record(rms: Double, threshold: Double, activeDuration: TimeInterval, now: TimeInterval) -> AudioActivity? {
        guard rms.isFinite, rms >= 0 else { return nil }
        if let lastSampleAt, now - lastSampleAt > 1.0 { quietCandidateStartedAt = nil }
        lastSampleAt = now
        // 触发仍使用完整 threshold 防底噪误触；已活跃后改用较低保持阈值，避免轻声片段误触发恢复。
        let effectiveThreshold = activity == .active
            ? threshold * FlowSoundConstants.activeReleaseThresholdRatio
            : threshold
        if rms >= effectiveThreshold {
            quietCandidateStartedAt = nil
            if let lastAudibleAt, now - lastAudibleAt > FlowSoundConstants.activeCandidateResetDuration, activity != .active {
                candidateStartedAt = nil
            }
            lastAudibleAt = now
            if candidateStartedAt == nil { candidateStartedAt = now }
            if activity != .active, now - (candidateStartedAt ?? now) >= activeDuration {
                activity = .active
                hasReportedState = true
                return .active
            }
        } else {
            if activity != .active, let lastAudibleAt,
               now - lastAudibleAt > FlowSoundConstants.activeCandidateResetDuration { candidateStartedAt = nil }
            if quietCandidateStartedAt == nil { quietCandidateStartedAt = now }
            if (activity == .active || !hasReportedState), now - (quietCandidateStartedAt ?? now) >= FlowSoundConstants.monitorQuietReleaseDuration {
                confirmQuiet()
                return .quiet
            }
        }
        return nil
    }

    mutating func confirmQuiet() {
        activity = .quiet
        candidateStartedAt = nil
        lastAudibleAt = nil
        hasReportedState = true
    }

    /// Real-time silence probe used to skip unnecessary pause->play bounces for short audio.
    func isQuietCandidate(forAtLeast duration: TimeInterval, now: TimeInterval) -> Bool {
        guard let quietCandidateStartedAt, let lastSampleAt, now - lastSampleAt <= 1.0 else {
            return false
        }
        return now - quietCandidateStartedAt >= duration
    }
}

/// Only successive, complete HAL queries can establish that the monitored sources have stopped.
struct OutputProcessObservation {
    private(set) var hasOutput: Bool?
    private var idleSince: TimeInterval?
    private var observedAt: TimeInterval?

    mutating func record(hasOutput: Bool?, now: TimeInterval) {
        if let observedAt, now - observedAt > 1 { idleSince = nil }
        observedAt = now
        self.hasOutput = hasOutput
        idleSince = hasOutput == false ? (idleSince ?? now) : nil
    }

    func confirmsIdle(now: TimeInterval) -> Bool {
        confirmsIdle(forAtLeast: FlowSoundConstants.monitorQuietReleaseDuration, now: now)
    }

    func confirmsIdle(forAtLeast duration: TimeInterval, now: TimeInterval) -> Bool {
        guard let idleSince, let observedAt, now - observedAt <= 1 else { return false }
        return now - idleSince >= duration
    }
}

struct PCMMeasurement: Sendable, Equatable {
    let rms: Double
    let peak: Double
    let sampleCount: Int
}

/// Missing capture data is a health signal, never a silent audio measurement.
struct AudioCaptureHealth {
    enum Action: Equatable { case waitForSamples, recover, fail }
    private var startedAt: TimeInterval = 0
    private var lastSampleAt: TimeInterval?
    private var outputStartedAt: TimeInterval?
    private var hasCapturedSamples = false
    private var isWaiting = false
    private var missingSampleRecoveries = 0

    mutating func beginSession(now: TimeInterval) {
        startedAt = now
        lastSampleAt = nil
        outputStartedAt = nil
        isWaiting = false
    }

    mutating func recordSample(now: TimeInterval) -> Bool {
        let wasWaiting = isWaiting
        lastSampleAt = now
        hasCapturedSamples = true
        isWaiting = false
        missingSampleRecoveries = 0
        return wasWaiting
    }

    mutating func waitForSamples(now: TimeInterval) {
        isWaiting = true
        lastSampleAt = nil
        startedAt = now
    }

    mutating func check(now: TimeInterval, hasOutput: Bool?) -> Action? {
        if hasOutput == true {
            if outputStartedAt == nil { outputStartedAt = now }
        } else { outputStartedAt = nil }
        guard now - (lastSampleAt ?? startedAt) >= 5 else { return nil }
        if (hasCapturedSamples && hasOutput != false) || outputStartedAt.map({ now - $0 >= 5 }) == true {
            isWaiting = true
            guard missingSampleRecoveries < 2 else { return .fail }
            missingSampleRecoveries += 1
            return .recover
        }
        guard !isWaiting else { return nil }
        isWaiting = true
        return .waitForSamples
    }
}

/// Only explicitly supported native-endian, packed PCM is accepted.
enum PCMAnalyzer {
    static func isSupported(_ format: AudioStreamBasicDescription) -> Bool {
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mChannelsPerFrame > 0, format.mSampleRate.isFinite, format.mSampleRate > 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mFormatFlags & kAudioFormatFlagIsPacked != 0 else { return false }
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isSigned = format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let supportedBits = isFloat ? (format.mBitsPerChannel == 32 || format.mBitsPerChannel == 64) : (isSigned && format.mBitsPerChannel == 16)
        let channelsPerBuffer = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : format.mChannelsPerFrame
        return supportedBits && format.mBytesPerFrame == channelsPerBuffer * (format.mBitsPerChannel / 8)
    }

    static func measure(_ input: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription) -> PCMMeasurement? {
        guard isSupported(format) else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let stride = Int(format.mBitsPerChannel / 8)
        var squares = 0.0
        var peak = 0.0
        var count = 0
        for buffer in buffers {
            guard buffer.mDataByteSize > 0 else { continue }
            guard let data = buffer.mData, Int(buffer.mDataByteSize) % stride == 0 else { return nil }
            let bytes = UnsafeRawBufferPointer(start: data, count: Int(buffer.mDataByteSize))
            for offset in Swift.stride(from: 0, to: bytes.count, by: stride) {
                let sample: Double
                if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
                    sample = stride == 4 ? Double(bytes.loadUnaligned(fromByteOffset: offset, as: Float32.self)) : bytes.loadUnaligned(fromByteOffset: offset, as: Float64.self)
                } else {
                    sample = Double(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)) / 32768.0
                }
                guard sample.isFinite else { return nil }
                squares += sample * sample
                peak = max(peak, abs(sample))
                count += 1
            }
        }
        guard count > 0, squares.isFinite else { return nil }
        return PCMMeasurement(rms: sqrt(squares / Double(count)), peak: peak, sampleCount: count)
    }
}
