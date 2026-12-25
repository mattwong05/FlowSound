import CoreAudio
import Foundation
import os

/// Pure sample-accurate cosine gain ramp shared by the real-time IO callback and unit tests.
struct ProcessGainRamp: Sendable {
    private(set) var currentGain: Float
    private(set) var generation: UInt64 = 0
    private var startGain: Float
    private var targetGain: Float
    private var totalFrames: Int64
    private var completedFrames: Int64

    init(initialGain: Float = 1.0) {
        let clamped = max(0, min(1, initialGain))
        self.currentGain = clamped
        self.startGain = clamped
        self.targetGain = clamped
        self.totalFrames = 0
        self.completedFrames = 0
    }

    var isComplete: Bool {
        completedFrames >= totalFrames
    }

    mutating func begin(to target: Float, duration: TimeInterval, sampleRate: Double) {
        let clampedTarget = max(0, min(1, target))
        let safeRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        let frames = Int64((max(0, duration) * safeRate).rounded())
        generation &+= 1
        startGain = currentGain
        targetGain = clampedTarget
        completedFrames = 0
        if frames <= 0 || abs(targetGain - startGain) < 0.0001 {
            totalFrames = 0
            currentGain = clampedTarget
        } else {
            totalFrames = frames
        }
    }

    mutating func nextGain() -> Float {
        guard totalFrames > 0, completedFrames < totalFrames else {
            currentGain = targetGain
            return currentGain
        }
        completedFrames += 1
        let progress = Double(completedFrames) / Double(totalFrames)
        let eased = 0.5 * (1.0 - cos(Double.pi * progress))
        currentGain = Float(Double(startGain) + (Double(targetGain) - Double(startGain)) * eased)
        if completedFrames >= totalFrames {
            currentGain = targetGain
        }
        return currentGain
    }
}

/// Real-time per-process Core Audio fader using CATapDescription(.mutedWhenTapped).
/// Only active during fade transitions so normal playback goes straight to hardware.
final class ProcessAudioFader: @unchecked Sendable {
    enum FaderError: LocalizedError {
        case noMatchingProcess(String)
        case unsupportedFormat(String)
        case coreAudioFailure(operation: String, status: OSStatus)
        case missingProperty(String)

        var errorDescription: String? {
            switch self {
            case .noMatchingProcess(let bundleID):
                "No active Core Audio process matched \(bundleID)."
            case .unsupportedFormat(let detail):
                "Unsupported Core Audio format for fading: \(detail)."
            case .coreAudioFailure(let operation, let status):
                "\(operation) failed with OSStatus \(status)."
            case .missingProperty(let detail):
                "Missing Core Audio property: \(detail)."
            }
        }
    }

    private let lifecycleQueue = DispatchQueue(label: "com.flowsound.process-fader", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.flowsound.process-fader-io", qos: .userInteractive)
    private let rampLock = OSAllocatedUnfairLock(initialState: ProcessGainRamp(initialGain: 1.0))

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Double = 48_000
    private var activeOutputChannels: UInt32 = 0
    private var isActive = false
    private var activeBundleIDs: Set<String> = []
    private var activeOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    deinit {
        stopSync()
    }

    func startOrReuse(bundleIdentifiers: [String], initialGain: Float) throws -> Bool {
        var thrown: Error?
        var createdNew = false
        lifecycleQueue.sync {
            do {
                let targetSet = Set(bundleIdentifiers)
                let currentOutputID = (try? readDefaultOutputDeviceID()) ?? AudioObjectID(kAudioObjectUnknown)
                let currentFormat = (currentOutputID != kAudioObjectUnknown)
                    ? (try? readStreamFormat(objectID: currentOutputID, selector: kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeOutput))
                    : nil
                let matchingObjects = (try? processObjectIDs(matching: targetSet)) ?? []
                if isActive,
                   activeBundleIDs == targetSet,
                   activeOutputDeviceID == currentOutputID,
                   currentFormat.map({ abs($0.mSampleRate - sampleRate) < 1.0 && $0.mChannelsPerFrame == activeOutputChannels }) ?? true,
                   !matchingObjects.isEmpty {
                    // Reuse the live tap without rebuilding the Bluetooth/CoreAudio graph.
                    return
                }
                stopOnQueue()
                try startOnQueue(bundleIdentifiers: bundleIdentifiers, initialGain: initialGain)
                createdNew = true
            } catch {
                stopOnQueue()
                thrown = error
            }
        }
        if let thrown { throw thrown }
        return createdNew
    }

    /// Immediately sets the scalar gain without tearing down the tap (used right before resuming from pause).
    func snapGain(to gain: Float) {
        let clamped = max(0, min(1, gain))
        rampLock.withLock {
            $0.begin(to: clamped, duration: 0, sampleRate: 48_000)
        }
    }

    var currentGain: Float {
        rampLock.withLock { $0.currentGain }
    }

    func fade(to target: Float, duration: TimeInterval) async throws {
        try Task.checkCancellation()
        let rate = lifecycleQueue.sync { sampleRate }
        let clampedDuration = max(0, duration)
        rampLock.withLock {
            $0.begin(to: target, duration: clampedDuration, sampleRate: rate)
        }
        guard clampedDuration > 0 else { return }

        let deadline = ContinuousClock.now + .seconds(clampedDuration)
        // Poll the real-time ramp completion while honoring cancellation promptly.
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if rampLock.withLock({ $0.isComplete }) { break }
            let remaining = ContinuousClock.now.duration(to: deadline)
            let step = min(remaining, .milliseconds(15))
            if step > .zero {
                try await ContinuousClock().sleep(for: step)
            }
        }
        try Task.checkCancellation()
        // Wait a tiny grace margin in case the IO buffer lags one quantum behind wall clock.
        let grace = ContinuousClock.now + .milliseconds(80)
        while !rampLock.withLock({ $0.isComplete }) && ContinuousClock.now < grace {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    func stop() {
        lifecycleQueue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    func stopSync() {
        lifecycleQueue.sync {
            stopOnQueue()
        }
    }

    private func startOnQueue(bundleIdentifiers: [String], initialGain: Float) throws {
        let matchingObjects = try processObjectIDs(matching: Set(bundleIdentifiers))
        guard !matchingObjects.isEmpty else {
            throw FaderError.noMatchingProcess(bundleIdentifiers.joined(separator: ", "))
        }

        let outputDeviceID = try readDefaultOutputDeviceID()
        let outputUID = try readStringProperty(
            objectID: outputDeviceID,
            selector: kAudioDevicePropertyDeviceUID
        )

        let description = CATapDescription(stereoMixdownOfProcesses: matchingObjects)
        description.name = "FlowSound Process Fader"
        description.isMixdown = true
        description.isMono = false
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &createdTapID), operation: "AudioHardwareCreateProcessTap")
        tapID = createdTapID

        let tapUID = try readStringProperty(objectID: tapID, selector: kAudioTapPropertyUID)
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "FlowSound Process Fader",
            kAudioAggregateDeviceUIDKey: "com.flowsound.fader.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    // Same hardware clock as the main sub-device: disabling drift SRC avoids
                    // unnecessary resampling latency and startup/teardown stutter on Bluetooth.
                    kAudioSubTapDriftCompensationKey: false
                ]
            ]
        ]

        var createdAggregateID = AudioObjectID(kAudioObjectUnknown)
        try check(
            AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &createdAggregateID),
            operation: "AudioHardwareCreateAggregateDevice"
        )
        aggregateDeviceID = createdAggregateID

        let inputFormat = try readStreamFormat(objectID: tapID, selector: kAudioTapPropertyFormat, scope: kAudioObjectPropertyScopeGlobal)
        let outputFormat = try readStreamFormat(objectID: outputDeviceID, selector: kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeOutput)

        guard Self.isSupportedFloatPCM(inputFormat), Self.isSupportedFloatPCM(outputFormat) else {
            throw FaderError.unsupportedFormat(
                "in(flags=\(inputFormat.mFormatFlags),bits=\(inputFormat.mBitsPerChannel),ch=\(inputFormat.mChannelsPerFrame)) " +
                "out(flags=\(outputFormat.mFormatFlags),bits=\(outputFormat.mBitsPerChannel),ch=\(outputFormat.mChannelsPerFrame))"
            )
        }

        sampleRate = outputFormat.mSampleRate.isFinite && outputFormat.mSampleRate > 0 ? outputFormat.mSampleRate : 48_000
        rampLock.withLock { $0 = ProcessGainRamp(initialGain: initialGain) }

        let inFormat = inputFormat
        let outFormat = outputFormat
        let lock = rampLock

        var createdIOProcID: AudioDeviceIOProcID?
        let block: AudioDeviceIOBlock = { _, inInputData, _, outOutputData, _ in
            Self.render(
                input: inInputData,
                output: outOutputData,
                inputFormat: inFormat,
                outputFormat: outFormat,
                rampLock: lock
            )
        }

        try check(
            AudioDeviceCreateIOProcIDWithBlock(&createdIOProcID, aggregateDeviceID, ioQueue, block),
            operation: "AudioDeviceCreateIOProcIDWithBlock"
        )
        ioProcID = createdIOProcID

        try check(AudioDeviceStart(aggregateDeviceID, ioProcID), operation: "AudioDeviceStart")
        isActive = true
        activeBundleIDs = Set(bundleIdentifiers)
        activeOutputDeviceID = outputDeviceID
        activeOutputChannels = outFormat.mChannelsPerFrame
        installDeviceChangeListeners(outputDeviceID: outputDeviceID)

        FlowSoundDiagnostics.log(
            "ProcessAudioFader started (keep-alive) for \(bundleIdentifiers.joined(separator: ",")) " +
            "objs=\(matchingObjects) outDev=\(outputDeviceID) sr=\(Int(sampleRate)) " +
            "inCh=\(inFormat.mChannelsPerFrame)/flags=\(inFormat.mFormatFlags) " +
            "outCh=\(outFormat.mChannelsPerFrame)/flags=\(outFormat.mFormatFlags) " +
            "initialGain=\(String(format: "%.2f", initialGain))"
        )
    }

    private func installDeviceChangeListeners(outputDeviceID: AudioObjectID) {
        removeDeviceChangeListeners()
        let resetBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.lifecycleQueue.async { [weak self] in
                guard let self, self.isActive else { return }
                let newOutput = (try? self.readDefaultOutputDeviceID()) ?? AudioObjectID(kAudioObjectUnknown)
                let newFormat = (newOutput != kAudioObjectUnknown)
                    ? (try? self.readStreamFormat(objectID: newOutput, selector: kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeOutput))
                    : nil
                let formatChanged = newFormat.map {
                    abs($0.mSampleRate - self.sampleRate) >= 1.0 || $0.mChannelsPerFrame != self.activeOutputChannels
                } ?? false
                if newOutput != self.activeOutputDeviceID || formatChanged {
                    FlowSoundDiagnostics.log(
                        "ProcessAudioFader output changed (dev \(self.activeOutputDeviceID)->\(newOutput), " +
                        "sr \(Int(self.sampleRate))->\(Int(newFormat?.mSampleRate ?? 0)), " +
                        "ch \(self.activeOutputChannels)->\(newFormat?.mChannelsPerFrame ?? 0)); resetting tap"
                    )
                    self.stopOnQueue()
                }
            }
        }

        let targets: [(AudioObjectID, AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal),
            (outputDeviceID, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (outputDeviceID, kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput)
        ]
        for (objectID, selector, scope) in targets {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectAddPropertyListenerBlock(objectID, &address, lifecycleQueue, resetBlock) == noErr {
                deviceListeners.append((objectID, address, resetBlock))
            }
        }
    }

    private func removeDeviceChangeListeners() {
        for (objectID, var address, block) in deviceListeners {
            AudioObjectRemovePropertyListenerBlock(objectID, &address, lifecycleQueue, block)
        }
        deviceListeners.removeAll()
    }

    private func stopOnQueue() {
        removeDeviceChangeListeners()
        if let ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateDeviceID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
        }
        ioProcID = nil
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        isActive = false
        activeBundleIDs.removeAll()
        activeOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
        activeOutputChannels = 0
    }

    private static func isSupportedFloatPCM(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && (format.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0
            && format.mBitsPerChannel == 32
            && format.mChannelsPerFrame > 0
    }

    /// Real-time safe rendering: zero heap allocations, zero logging, zero blocking I/O.
    private static func render(
        input: UnsafePointer<AudioBufferList>,
        output: UnsafeMutablePointer<AudioBufferList>,
        inputFormat: AudioStreamBasicDescription,
        outputFormat: AudioStreamBasicDescription,
        rampLock: OSAllocatedUnfairLock<ProcessGainRamp>
    ) {
        let outBuffers = UnsafeMutableAudioBufferListPointer(output)
        for index in 0..<outBuffers.count {
            if let data = outBuffers[index].mData, outBuffers[index].mDataByteSize > 0 {
                memset(data, 0, Int(outBuffers[index].mDataByteSize))
            }
        }
        guard outBuffers.count > 0 else { return }

        let inBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard inBuffers.count > 0 else { return }

        let inNonInterleaved = (inputFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let outNonInterleaved = (outputFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let inChannels = Int(inputFormat.mChannelsPerFrame)
        let outChannels = Int(outputFormat.mChannelsPerFrame)
        let sampleSize = MemoryLayout<Float32>.size

        let inFrames: Int
        if inNonInterleaved {
            inFrames = Int(inBuffers[0].mDataByteSize) / sampleSize
        } else {
            inFrames = Int(inBuffers[0].mDataByteSize) / max(1, sampleSize * inChannels)
        }

        let outFrames: Int
        if outNonInterleaved {
            outFrames = Int(outBuffers[0].mDataByteSize) / sampleSize
        } else {
            outFrames = Int(outBuffers[0].mDataByteSize) / max(1, sampleSize * outChannels)
        }

        let frames = min(inFrames, outFrames)
        guard frames > 0 else { return }

        let inPtr0 = inBuffers[0].mData?.assumingMemoryBound(to: Float32.self)
        let inPtr1 = (inNonInterleaved && inBuffers.count > 1)
            ? inBuffers[1].mData?.assumingMemoryBound(to: Float32.self)
            : nil
        let outPtr0 = outBuffers[0].mData?.assumingMemoryBound(to: Float32.self)
        let outPtr1 = (outNonInterleaved && outBuffers.count > 1)
            ? outBuffers[1].mData?.assumingMemoryBound(to: Float32.self)
            : nil
        guard let inPtr0, let outPtr0 else { return }

        var ramp = rampLock.withLock { $0 }
        let channelsToCopy = min(inChannels, outChannels)

        // Fast passthrough path during steady playback (gain == 1.0, no active ramp).
        if ramp.isComplete && ramp.currentGain >= 0.9999 {
            if !inNonInterleaved && !outNonInterleaved && inChannels == outChannels {
                let bytes = frames * inChannels * sampleSize
                memcpy(outPtr0, inPtr0, bytes)
                return
            } else if inNonInterleaved && outNonInterleaved && inChannels == outChannels {
                let bytes = frames * sampleSize
                for ch in 0..<channelsToCopy {
                    if let src = inBuffers[ch].mData, let dst = outBuffers[ch].mData {
                        memcpy(dst, src, bytes)
                    }
                }
                return
            }
        }

        // Fast silence path while paused or muted at gain == 0.0.
        if ramp.isComplete && ramp.currentGain <= 0.0001 {
            return
        }

        for frame in 0..<frames {
            let gain = ramp.nextGain()
            if inChannels >= 2 && outChannels == 1 {
                let left = inNonInterleaved ? inPtr0[frame] : inPtr0[frame * inChannels]
                let right = inNonInterleaved ? (inPtr1?[frame] ?? left) : inPtr0[frame * inChannels + 1]
                outPtr0[frame] = 0.5 * (left + right) * gain
                continue
            }

            if !inNonInterleaved && !outNonInterleaved {
                let inBase = frame * inChannels
                let outBase = frame * outChannels
                if inChannels == 1 && outChannels >= 2 {
                    let mono = inPtr0[inBase] * gain
                    outPtr0[outBase] = mono
                    outPtr0[outBase + 1] = mono
                } else {
                    for ch in 0..<channelsToCopy {
                        outPtr0[outBase + ch] = inPtr0[inBase + ch] * gain
                    }
                }
            } else if inNonInterleaved && outNonInterleaved {
                if inChannels == 1 && outChannels >= 2 {
                    let mono = inPtr0[frame] * gain
                    outPtr0[frame] = mono
                    outPtr1?[frame] = mono
                } else {
                    for ch in 0..<channelsToCopy {
                        if let src = inBuffers[ch].mData?.assumingMemoryBound(to: Float32.self),
                           let dst = outBuffers[ch].mData?.assumingMemoryBound(to: Float32.self) {
                            dst[frame] = src[frame] * gain
                        }
                    }
                }
            } else if !inNonInterleaved && outNonInterleaved {
                let inBase = frame * inChannels
                if inChannels == 1 && outChannels >= 2 {
                    let mono = inPtr0[inBase] * gain
                    outPtr0[frame] = mono
                    outPtr1?[frame] = mono
                } else {
                    for ch in 0..<channelsToCopy {
                        if let dst = outBuffers[ch].mData?.assumingMemoryBound(to: Float32.self) {
                            dst[frame] = inPtr0[inBase + ch] * gain
                        }
                    }
                }
            } else {
                // inNonInterleaved && !outNonInterleaved
                let outBase = frame * outChannels
                if inChannels == 1 && outChannels >= 2 {
                    let mono = inPtr0[frame] * gain
                    outPtr0[outBase] = mono
                    outPtr0[outBase + 1] = mono
                } else {
                    for ch in 0..<channelsToCopy {
                        if let src = inBuffers[ch].mData?.assumingMemoryBound(to: Float32.self) {
                            outPtr0[outBase + ch] = src[frame] * gain
                        }
                    }
                }
            }
        }

        let updatedRamp = ramp
        rampLock.withLock { current in
            if current.generation == updatedRamp.generation {
                current = updatedRamp
            }
        }
    }

    private func processObjectIDs(matching bundleIDs: Set<String>) throws -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        try check(
            AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size),
            operation: "Read process object list size"
        )
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objects = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        try check(
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects),
            operation: "Read process object list"
        )
        return objects.filter { objectID in
            guard let bundleID = try? readStringProperty(objectID: objectID, selector: kAudioProcessPropertyBundleID) else {
                return false
            }
            return bundleIDs.contains(bundleID)
        }
    }

    private func readDefaultOutputDeviceID() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID),
            operation: "Read default output device"
        )
        guard deviceID != kAudioObjectUnknown else {
            throw FaderError.missingProperty("default output device")
        }
        return deviceID
    }

    private func readStringProperty(objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        try check(status, operation: "Read string property \(selector)")
        guard let value else {
            throw FaderError.missingProperty("string property \(selector)")
        }
        return value.takeRetainedValue() as String
    }

    private func readStreamFormat(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &format),
            operation: "Read stream format"
        )
        return format
    }

    private func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw FaderError.coreAudioFailure(operation: operation, status: status)
        }
    }
}
