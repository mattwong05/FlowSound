import CoreAudio
import Foundation
import Testing
@testable import FlowSound

@Test func detectorRequiresSustainedActivityAndReleasesAfterQuiet() {
    var detector = AudioSignalDetector()
    #expect(detector.record(rms: 0.2, threshold: 0.1, activeDuration: 1, now: 0) == nil)
    #expect(detector.record(rms: 0.2, threshold: 0.1, activeDuration: 1, now: 0.5) == nil)
    #expect(detector.record(rms: 0.2, threshold: 0.1, activeDuration: 1, now: 1) == .active)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 1.1) == nil)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 2) == nil)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 2.36) == .quiet)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 3) == nil)
}

@Test func outputObservationSupportsConfigurableIdleDuration() {
    var observation = OutputProcessObservation()
    observation.record(hasOutput: false, now: 0)
    observation.record(hasOutput: false, now: 0.5)
    #expect(!observation.confirmsIdle(forAtLeast: 1.0, now: 0.9))
    observation.record(hasOutput: false, now: 1.0)
    #expect(observation.confirmsIdle(forAtLeast: 1.0, now: 1.0))
    #expect(!observation.confirmsIdle(now: 1.0))
    observation.record(hasOutput: true, now: 1.2)
    #expect(!observation.confirmsIdle(forAtLeast: 1.0, now: 1.2))
    observation.record(hasOutput: false, now: 1.5)
    observation.record(hasOutput: nil, now: 2.0)
    #expect(!observation.confirmsIdle(forAtLeast: 1.0, now: 2.6))
}

@Test func detectorUsesHysteresisToKeepQuietPassagesActive() {
    var detector = AudioSignalDetector()
    // 空闲时低于触发阈值（0.02）的轻声不应误触发。
    #expect(detector.record(rms: 0.01, threshold: 0.02, activeDuration: 0.5, now: 0) == nil)
    #expect(detector.record(rms: 0.01, threshold: 0.02, activeDuration: 0.5, now: 0.6) == nil)
    #expect(detector.activity == .quiet)

    // 超过触发阈值并持续够久后进入活跃状态。
    #expect(detector.record(rms: 0.05, threshold: 0.02, activeDuration: 0.5, now: 1.0) == nil)
    #expect(detector.record(rms: 0.05, threshold: 0.02, activeDuration: 0.5, now: 1.5) == .active)

    // 活跃后轻声/弱环境音（高于保持阈值 0.005 但低于触发阈值 0.02）不应进入安静倒计时。
    #expect(detector.record(rms: 0.008, threshold: 0.02, activeDuration: 0.5, now: 2.0) == nil)
    #expect(!detector.isQuietCandidate(forAtLeast: 0.1, now: 2.0))
    #expect(detector.record(rms: 0.008, threshold: 0.02, activeDuration: 0.5, now: 3.5) == nil)
    #expect(detector.activity == .active)

    // 真正低于保持阈值（< 0.005）后才累计安静时长，且需满 monitorQuietReleaseDuration 才释放。
    #expect(detector.record(rms: 0.002, threshold: 0.02, activeDuration: 0.5, now: 4.0) == nil)
    #expect(!detector.isQuietCandidate(forAtLeast: FlowSoundConstants.shortAudioQuietProbeDuration, now: 4.5))
    #expect(detector.record(rms: 0.002, threshold: 0.02, activeDuration: 0.5, now: 4.8) == nil)
    #expect(detector.isQuietCandidate(forAtLeast: FlowSoundConstants.shortAudioQuietProbeDuration, now: 4.8))
    #expect(detector.record(rms: 0.002, threshold: 0.02, activeDuration: 0.5, now: 5.3) == .quiet)
}

@Test func detectorReportsEarlyQuietCandidateWithoutChangingConfirmedActivity() {
    var detector = AudioSignalDetector()
    #expect(detector.record(rms: 0.2, threshold: 0.1, activeDuration: 0.5, now: 0) == nil)
    #expect(detector.record(rms: 0.2, threshold: 0.1, activeDuration: 0.5, now: 0.5) == .active)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 0.5, now: 0.6) == nil)
    #expect(!detector.isQuietCandidate(forAtLeast: 0.3, now: 0.8))
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 0.5, now: 0.91) == nil)
    #expect(detector.isQuietCandidate(forAtLeast: 0.3, now: 0.91))
    #expect(detector.activity == .active)
    // Stale sample timestamps must not report quiet.
    #expect(!detector.isQuietCandidate(forAtLeast: 0.3, now: 2.5))
}

@Test func detectorDoesNotAccumulateIsolatedBursts() {
    var detector = AudioSignalDetector()
    for time in [0.0, 1.0, 2.0, 3.0] {
        #expect(detector.record(rms: 0.2, threshold: 0.1, activeDuration: 1, now: time) == nil)
    }
    #expect(detector.activity == .quiet)
}

@Test func detectorToleratesBriefAudioDynamics() {
    var detector = AudioSignalDetector()
    _ = detector.record(rms: 0.2, threshold: 0.1, activeDuration: 1, now: 0)
    _ = detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 0.2)
    _ = detector.record(rms: 0.2, threshold: 0.1, activeDuration: 1, now: 0.5)
    #expect(detector.record(rms: 0.2, threshold: 0.1, activeDuration: 1, now: 1) == .active)
}

@Test func initialQuietRequiresObservedSamplesAndIsReportedOnce() {
    var detector = AudioSignalDetector()
    for time in [100.0, 100.5, 101.0] {
        #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: time) == nil)
    }
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 101.25) == .quiet)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 102) == nil)
}

@Test func missingSamplesAndInvalidMeasurementsDoNotConfirmInitialQuiet() {
    var detector = AudioSignalDetector()
    _ = detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 0)
    #expect(detector.record(rms: .nan, threshold: 0.1, activeDuration: 1, now: 0.5) == nil)
    #expect(detector.record(rms: .infinity, threshold: 0.1, activeDuration: 1, now: 1) == nil)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 1, now: 10) == nil)
}

@Test func pcmAnalyzerDistinguishesFloatAndSignedIntegerFormats() {
    let float = measurePCM([Float32(0.5), -0.5], format: pcmFormat(bits: 32, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked))
    #expect(float == PCMMeasurement(rms: 0.5, peak: 0.5, sampleCount: 2))
    let integer = measurePCM([Int16.min, Int16(0)], format: pcmFormat(bits: 16, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked))
    #expect(integer?.peak == 1)
    #expect(abs((integer?.rms ?? 0) - sqrt(0.5)) < 0.00001)
}

@Test func pcmAnalyzerRejectsUnknownFlagsUnsupportedFormatsAndInvalidSamples() {
    #expect(!PCMAnalyzer.isSupported(pcmFormat(bits: 16, flags: kAudioFormatFlagIsPacked)))
    #expect(!PCMAnalyzer.isSupported(pcmFormat(bits: 24, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked)))
    #expect(!PCMAnalyzer.isSupported(pcmFormat(bits: 32, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian)))
    #expect(measurePCM([Float32.nan], format: pcmFormat(bits: 32, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked)) == nil)
    #expect(measurePCM([Float32](), format: pcmFormat(bits: 32, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked)) == nil)
}

@Test func callbackGenerationRejectsQueuedEventsFromPreviousSession() {
    let generation = AudioCallbackGeneration()
    let previous = generation.replace()
    #expect(generation.isCurrent(previous))
    let current = generation.replace()
    #expect(!generation.isCurrent(previous))
    #expect(generation.isCurrent(current))
}

@Test func captureHealthWaitsForIdleSourcesWithoutInventingSilence() {
    var health = AudioCaptureHealth()
    health.beginSession(now: 0)
    #expect(health.check(now: 4, hasOutput: false) == nil)
    #expect(health.check(now: 5, hasOutput: false) == .waitForSamples)
    #expect(health.check(now: 30, hasOutput: false) == nil)
    let resumed = health.recordSample(now: 31)
    #expect(resumed)
    #expect(health.check(now: 31.1, hasOutput: false) == nil)
}

@Test func captureHealthBoundsSuccessfulRestartsThatStillProduceNoSamples() {
    var health = AudioCaptureHealth()
    health.beginSession(now: 0)
    _ = health.recordSample(now: 1)
    #expect(health.check(now: 6, hasOutput: true) == .recover)
    health.beginSession(now: 6)
    #expect(health.check(now: 11, hasOutput: true) == .recover)
    health.beginSession(now: 11)
    #expect(health.check(now: 16, hasOutput: true) == .fail)
}

@Test func aLostStreamAfterLoudAudioNeedsMeasuredQuietOrConfirmedIdleOutput() {
    var detector = AudioSignalDetector()
    var health = AudioCaptureHealth()
    var observation = OutputProcessObservation()
    health.beginSession(now: 0)
    _ = health.recordSample(now: 1)
    #expect(detector.record(rms: 0.8, threshold: 0.1, activeDuration: 0, now: 1) == .active)
    #expect(detector.record(rms: 0, threshold: 0.1, activeDuration: 0, now: 6) == nil)
    observation.record(hasOutput: false, now: 6)
    observation.record(hasOutput: nil, now: 6.5)
    #expect(!observation.confirmsIdle(now: 7.5))
    #expect(detector.activity == .active)
    for time in [8.0, 8.5, 9, 9.5] { observation.record(hasOutput: false, now: time) }
    #expect(observation.confirmsIdle(now: 9.5))
    detector.confirmQuiet()
    #expect(detector.activity == .quiet)
    #expect(health.check(now: 9.5, hasOutput: observation.hasOutput) == .waitForSamples)
    #expect(health.check(now: 60, hasOutput: false) == nil)
    #expect(!observation.confirmsIdle(now: 60))
    observation.record(hasOutput: true, now: 60)
    #expect(!observation.confirmsIdle(now: 60))
    health.waitForSamples(now: 60)
    #expect(health.check(now: 60, hasOutput: true) == nil)
    #expect(health.check(now: 65, hasOutput: true) == .recover)
}

@Test func captureHealthGivesNewOutputSourcesTimeToDeliverFirstBuffer() {
    var health = AudioCaptureHealth()
    health.beginSession(now: 0)
    #expect(health.check(now: 5, hasOutput: false) == .waitForSamples)
    #expect(health.check(now: 10, hasOutput: true) == nil)
    #expect(health.check(now: 14, hasOutput: true) == nil)
    #expect(health.check(now: 15, hasOutput: true) == .recover)
}

private func pcmFormat(bits: UInt32, flags: AudioFormatFlags) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags, mBytesPerPacket: bits / 8, mFramesPerPacket: 1, mBytesPerFrame: bits / 8, mChannelsPerFrame: 1, mBitsPerChannel: bits, mReserved: 0)
}

private func measurePCM<T>(_ samples: [T], format: AudioStreamBasicDescription) -> PCMMeasurement? {
    samples.withUnsafeBytes { bytes in
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
        return withUnsafePointer(to: &list) { PCMAnalyzer.measure($0, format: format) }
    }
}
